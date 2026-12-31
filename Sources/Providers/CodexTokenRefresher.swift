import Foundation

/// Keeps each Codex profile's `auth.json` from ageing out.
///
/// Codenotch only reads that file, and Codex renews it only while someone uses
/// it. A second login left alone for ten days expired, and its ring kept the
/// last reading forever. Asking `codex app-server` for the account with
/// `refreshToken: true` runs Codex's own refresh flow — no model call, nothing
/// counted against a limit — and Codex writes the file itself, so no token is
/// ever handled here.
///
/// The same no-retry-loop gate as `ClaudeTokenRefresher`: one attempt per
/// expiry value, judged on whether the expiry moved, never on an exit status.
@MainActor
final class CodexTokenRefresher {
    typealias Runner = @MainActor (URL, CodexProfile, TimeInterval, @escaping () -> Bool) async -> Void

    nonisolated static let candidates = [
        "~/.local/bin/codex",
        "/opt/homebrew/bin/codex",
        "/usr/local/bin/codex",
        "/usr/bin/codex",
    ]

    private let profiles: [CodexProfile]
    private let cli: URL?
    private let margin: TimeInterval
    private let timeout: TimeInterval
    private let interval: TimeInterval
    private let runner: Runner

    private var timer: Timer?
    private var isRunning = false
    private var attemptedFor: [String: Date] = [:]

    init(
        profiles: [CodexProfile],
        cli: URL? = CodexTokenRefresher.standalone(),
        margin: TimeInterval = 24 * 60 * 60,
        timeout: TimeInterval = 30,
        interval: TimeInterval = 30 * 60,
        runner: @escaping Runner = CodexTokenRefresher.run
    ) {
        self.profiles = profiles
        self.cli = cli
        self.margin = margin
        self.timeout = timeout
        self.interval = interval
        self.runner = runner
    }

    nonisolated static func nodeVersionCandidates(home: String = NSHomeDirectory(),
                                      fileManager: FileManager = .default) -> [String] {
        let versions = (home as NSString).appendingPathComponent(".nvm/versions/node")
        guard let names = try? fileManager.contentsOfDirectory(atPath: versions) else { return [] }
        return names
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { (versions as NSString).appendingPathComponent("\($0)/bin/codex") }
    }

    nonisolated static func nodeToolCandidates(home: String = NSHomeDirectory()) -> [String] {
        [".volta/bin/codex",
         "Library/pnpm/codex",
         ".npm-global/bin/codex",
         ".bun/bin/codex"]
            .map { (home as NSString).appendingPathComponent($0) }
    }

    nonisolated static func standalone(candidates: [String] = candidates,
                           home: String = NSHomeDirectory(),
                           fileManager: FileManager = .default) -> URL? {
        let all = candidates
            + nodeToolCandidates(home: home)
            + nodeVersionCandidates(home: home, fileManager: fileManager)
        for path in all {
            let expanded = (path as NSString).expandingTildeInPath
            if fileManager.isExecutableFile(atPath: expanded) {
                return URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            }
        }
        return nil
    }

    func start() {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        Task { await renewDue() }
    }

    /// When the access token in a profile's `auth.json` stops being accepted.
    static func expiry(of profile: CodexProfile) -> Date? {
        struct Auth: Decodable {
            struct Tokens: Decodable { let access_token: String }
            let tokens: Tokens
        }
        guard let data = try? Data(contentsOf: profile.authURL),
              let auth = try? JSONDecoder().decode(Auth.self, from: data),
              let exp = CodexCredentials.claims(inJWT: auth.tokens.access_token)?["exp"] as? Double
        else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    func renewDue(now: Date = Date()) async {
        guard !isRunning, let cli else { return }
        isRunning = true
        defer { isRunning = false }

        for profile in profiles {
            // Multi-account `codex-auth` entries share one `auth.json`; only
            // the currently active entry owns it.
            guard !profile.isCodexAuth || profile.isCurrentlyActive else { continue }
            let key = profile.configDirectory.path
            let current = Self.expiry(of: profile)
            guard ClaudeTokenRefresher.shouldRenew(
                expiry: current,
                now: now,
                margin: margin,
                attemptedFor: attemptedFor[key],
                lastAttempt: nil,
                cooldown: 0
            ),
            let current else { continue }

            attemptedFor[key] = current

            Log.usage.notice("codex token for \(profile.displayPath, privacy: .public) expires \(current, privacy: .public); renewing")
            await runner(cli, profile, timeout) {
                (Self.expiry(of: profile) ?? current) > current
            }
            if let after = Self.expiry(of: profile), after > current {
                Log.usage.notice("codex token for \(profile.displayPath, privacy: .public) renewed, now expires \(after, privacy: .public)")
            } else {
                Log.usage.error("codex token renewal for \(profile.displayPath, privacy: .public) did not move the expiry")
            }
        }
    }

    // MARK: - Running it

    static let requests = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codenotch","version":"0"}}}"#,
        #"{"jsonrpc":"2.0","method":"initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"account/read","params":{"refreshToken":true}}"#,
    ]

    static func environment(
        for profile: CodexProfile,
        base: [String: String] = ProcessInfo.processInfo.environment,
        scratch: URL? = nil
    ) -> [String: String] {
        var env = base
        if let scratch {
            env["PWD"] = scratch.path
        }
        env["CODEX_HOME"] = profile.configDirectory.path
        return env
    }

    /// Starts the app server for one profile, asks for the refresh, and waits
    /// until `done` says the file moved or the timeout passes. The process is
    /// always stopped before returning.
    static func run(_ cli: URL, profile: CodexProfile, timeout: TimeInterval,
                    done: @escaping () -> Bool) async {
        let process = Process()
        process.executableURL = cli
        process.arguments = ["app-server"]
        let scratch = try? ClaudeUsageCLI.scratchDirectory()
        if let scratch {
            process.currentDirectoryURL = scratch
        }
        process.environment = Self.environment(for: profile, scratch: scratch)
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            Log.usage.error("codex token renewal could not start: \(String(describing: error), privacy: .public)")
            return
        }
        // A CLI that exits at once would otherwise raise SIGPIPE and take the app with it.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let payload = requests.joined(separator: "\n") + "\n"
        try? input.fileHandleForWriting.write(contentsOf: Data(payload.utf8))

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline, !done() {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            try? await Task.sleep(nanoseconds: 500_000_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                while process.isRunning {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }
    }
}
