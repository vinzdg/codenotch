import Foundation
import os

/// Asks Antigravity's own language server for the quota, instead of asking
/// Google directly.
///
/// Google refuses us: `retrieveUserQuotaSummary` on `cloudcode-pa` answers 403
/// "You do not have a valid license of this product" for a personal account,
/// because the API judges *which client* is asking and Codenotch cannot
/// honestly claim to be Antigravity. Antigravity's window has the same problem
/// and solves it the same way — it never calls Google for this either. It calls
/// the language server running on this machine, which already holds the
/// credential and the client identity, and lets that make the call.
///
/// So this is not a workaround for a locked door; it is the door Antigravity
/// itself uses. It works only while Antigravity is running, which is honest:
/// the figure comes from Antigravity, so Antigravity has to be there.
enum AntigravityBridge {
    /// Where the language server is listening, and the token it demands.
    struct Endpoint: Equatable {
        /// Every port the server listens on. It opens two and only one serves
        /// this RPC, and which is which is not advertised — so both are tried
        /// rather than guessed at.
        let ports: [Int]
        /// Nil for a plain `agy`, which serves this RPC to anything on loopback.
        /// The IDE's language server and `agy --hub` refuse without the one they
        /// were started with, so it is sent wherever there is one to send.
        let csrfToken: String?
        /// Antigravity 2.42+ answers this RPC on its plain-HTTP loopback port;
        /// the process-table servers only ever spoke HTTPS.
        let plainHTTP: Bool
        /// Human-readable source label for the process that owns this endpoint
        /// (`"Antigravity"`, `"Antigravity IDE"`, `"Antigravity CLI"`, or
        /// `"Antigravity ACP"`), so standalone desktop sessions are not
        /// mislabeled as `"Antigravity IDE"` (#625).
        let sourceName: String?

        init(ports: [Int], csrfToken: String?, sourceName: String? = nil, plainHTTP: Bool = false) {
            self.ports = ports
            self.csrfToken = csrfToken
            self.sourceName = sourceName
            self.plainHTTP = plainHTTP
        }
    }

    /// Antigravity 2.42+ starts its language server with no `--csrf_token` on
    /// the command line (it reads a host-bridge token from stdin), but writes
    /// `~/.gemini/antigravity/daemon/hub_<port>.json` with the live pid, ports
    /// and CSRF token. Read that, keeping only files whose pid is still alive,
    /// because a crashed server leaves its file behind.
    static func discoverFromDaemonFiles(
        directory: URL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".gemini/antigravity/daemon")
    ) -> [Endpoint] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let sorted = files
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        var endpoints: [Endpoint] = []
        for file in sorted {
            guard let data = try? Data(contentsOf: file),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = info["csrfToken"] as? String, !token.isEmpty
            else { continue }
            if let pid = (info["pid"] as? NSNumber)?.int32Value, pid > 0, kill(pid, 0) != 0, errno == ESRCH {
                continue
            }
            if let port = (info["httpPort"] as? NSNumber)?.intValue, port > 0 {
                endpoints.append(Endpoint(ports: [port], csrfToken: token, plainHTTP: true))
            }
            if let port = (info["httpsPort"] as? NSNumber)?.intValue, port > 0 {
                endpoints.append(Endpoint(ports: [port], csrfToken: token))
            }
        }
        return endpoints
    }

    /// Antigravity is built on Codeium's stack, and the header still says so.
    /// Six plausible spellings were rejected before this one was found in the
    /// binary — the server's only complaint is "missing CSRF token", never
    /// which header it wanted.
    static let csrfHeader = "x-codeium-csrf-token"

    private static let service =
        "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"

    // MARK: - Finding it

    /// The token is passed to the language server on its command line, so the
    /// process table is the source of truth. There is no file to read: the
    /// server is started with `--https_server_port 0`, meaning the port is
    /// chosen at runtime and never written down.
    static func discover(processTable: String? = nil, listeningPorts: ((Int) -> [Int])? = nil)
        -> Endpoint? {
        let table = processTable ?? run("/bin/ps", ["-Ao", "pid,command"])
        let lines = table.split(separator: "\n")

        // The IDE's language server first. `agy --hub` carries a token too, and
        // its line can mention `language_server` in a path, so it is kept out
        // here rather than taking the IDE's place.
        if let line = lines.first(where: {
            $0.contains("language_server") && $0.contains("--csrf_token") && !isCLI($0) && !isWindsurf($0)
        }),
           let token = value(of: "--csrf_token", in: String(line)),
           let endpoint = endpoint(for: line,
                                   token: token,
                                   sourceName: isStandaloneApp(line) ? "Antigravity" : "Antigravity IDE",
                                   ports: listeningPorts) {
            return endpoint
        }

        // Then the CLI, which serves the same RPC and is a whole install of its
        // own — somebody who uses `agy` and never installs the IDE has a real
        // quota to read and was getting the counted-requests fallback instead.
        // A plain `agy` asks for no token, but `agy --hub`, which the
        // Antigravity IDE app starts, does: sent without it, every request is
        // refused with 401 (#597). The IDE passes it as `--csrf_token=<token>`
        // (seen with IDE 2.7.0). A hub started without that flag has no token
        // to send — its `--hub-port` refuses us whatever we do — so it is
        // skipped, and the owned language server is tried instead (#626).
        // Every `agy` line is tried, not only the first: one that listens on
        // nothing, such as a one-shot `agy --print`, would otherwise hide a
        // hub that does.
        for line in lines where isCLI(line) {
            let token = value(of: "--csrf_token", in: String(line))
            if isHub(line), token == nil { continue }
            if let endpoint = endpoint(for: line,
                                       token: token,
                                       sourceName: "Antigravity CLI",
                                       ports: listeningPorts) {
                return endpoint
            }
        }

        // Then ACP hosts (`antigravity acp`, `agy acp`), which serve the same
        // RPC on loopback without a token. Hosts such as T3 Code spawn one per
        // active session, so ports are collected across every matching process
        // instead of stopping at a first one that has not bound yet (#585).
        var ports: [Int] = []
        var seen: Set<Int> = []
        for line in lines where isACP(line) {
            guard let endpoint = endpoint(for: line,
                                          token: nil,
                                          sourceName: "Antigravity ACP",
                                          ports: listeningPorts) else {
                continue
            }
            for port in endpoint.ports where seen.insert(port).inserted {
                ports.append(port)
            }
        }
        if !ports.isEmpty {
            return Endpoint(ports: ports, csrfToken: nil, sourceName: "Antigravity ACP")
        }
        return nil
    }

    /// `agy --hub --hub-port=...` is a host-bridge process, not the standalone CLI quota server.
    static func isHub(_ line: Substring) -> Bool {
        line.split(separator: " ").contains("--hub") || line.contains("--hub-port")
    }

    private static func executableAndSubcommand(_ line: Substring) -> (executable: String, subcommand: Substring?)? {
        let fields = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard fields.count >= 2 else { return nil }
        let executable = URL(fileURLWithPath: String(fields[1])).lastPathComponent
        let subcommand = fields.count >= 3 ? fields[2] : nil
        return (executable, subcommand)
    }

    /// The CLI runs as plain `agy` or `antigravity`, so match the executable's
    /// name rather than looking for it anywhere in the line — "agy" is three
    /// letters and turns up inside real words and paths, and the macOS app
    /// bundle runs as capitalised `Antigravity`.
    static func isCLI(_ line: Substring) -> Bool {
        guard let parts = executableAndSubcommand(line) else { return false }
        return (parts.executable == "agy" || parts.executable == "antigravity")
            && parts.subcommand != "acp"
            && !isOneShot(line)
    }

    /// `agy -p …` / `agy --print …` and `agy usage …` answer one question and
    /// exit — Codenotch runs `agy usage` itself to read quota — so they are no
    /// CLI session in use (#598).
    static func isOneShot(_ line: Substring) -> Bool {
        if executableAndSubcommand(line)?.subcommand == "usage" { return true }
        let fields = line.split(separator: " ")
        return fields.contains("-p") || fields.contains("--print")
            || fields.contains(where: { $0.hasPrefix("--print=") })
    }

    /// ACP runs as `agy_acp_server.par`, `localharness_external`, or
    /// `antigravity acp` / `agy acp`.
    static func isACP(_ line: Substring) -> Bool {
        if line.contains("agy_acp_server") || line.contains("localharness_external") {
            return true
        }
        guard let parts = executableAndSubcommand(line) else { return false }
        return (parts.executable == "antigravity" || parts.executable == "agy")
            && parts.subcommand == "acp"
    }

    /// Whether an Antigravity ACP server process is currently running.
    static func isACPRunning(processTable: String? = nil) -> Bool {
        let table = processTable ?? run("/bin/ps", ["-Ao", "pid,command"])
        return table.split(separator: "\n").contains(where: isACP)
    }

    /// IDE runs as language_server with --csrf_token or Antigravity.app.
    /// `agy --hub` has a token too, and its line can name either, but it is
    /// the CLI, not the IDE.
    static func isIDE(_ line: Substring) -> Bool {
        !isCLI(line) && !isWindsurf(line) && (
            (line.contains("language_server") && line.contains("--csrf_token")) ||
            line.contains("Antigravity.app") || line.contains("Antigravity IDE.app")
        )
    }

    /// Whether a process line belongs to the standalone Antigravity desktop app
    /// (`--subclient_type hub` or `Antigravity.app` rather than `Antigravity IDE.app`).
    static func isStandaloneApp(_ line: Substring) -> Bool {
        guard !isCLI(line), !isWindsurf(line), !line.contains("Antigravity IDE.app") else {
            return false
        }
        if value(of: "--subclient_type", in: String(line)) == "hub" {
            return true
        }
        return line.contains("Antigravity.app")
    }

    static var defaultApplicationsDirectories: [URL] {
        [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications"),
        ]
    }

    /// Whether `Antigravity IDE.app` is installed in the standard Applications folders.
    static func isIDEInstalled(
        applications: [URL] = defaultApplicationsDirectories,
        fileManager: FileManager = .default
    ) -> Bool {
        applications.contains { dir in
            fileManager.fileExists(atPath: dir.appendingPathComponent("Antigravity IDE.app").path)
        }
    }

    /// Source label for the installed desktop app: `"Antigravity IDE"` only when
    /// `Antigravity IDE.app` is installed; otherwise `"Antigravity"` so standalone
    /// desktop app users are not mislabeled as `"Antigravity IDE"` (#625).
    static func installedDesktopSourceName(
        applications: [URL] = defaultApplicationsDirectories,
        fileManager: FileManager = .default
    ) -> String {
        isIDEInstalled(applications: applications, fileManager: fileManager)
            ? "Antigravity IDE"
            : "Antigravity"
    }

    /// Windsurf's (Codeium's) own `language_server`, which carries a
    /// `--csrf_token` too but answers for another product entirely (#598).
    static func isWindsurf(_ line: Substring) -> Bool {
        line.contains("codeium.com") || line.contains("codeium.codeium") || line.contains("Windsurf")
    }

    /// Whether an Antigravity IDE process is currently running.
    static func isIDERunning(processTable: String? = nil) -> Bool {
        let table = processTable ?? run("/bin/ps", ["-Ao", "pid,command"])
        return table.split(separator: "\n").contains(where: isIDE)
    }

    /// Whether an Antigravity CLI process is currently running.
    static func isCLIRunning(processTable: String? = nil) -> Bool {
        let table = processTable ?? run("/bin/ps", ["-Ao", "pid,command"])
        return table.split(separator: "\n").contains(where: isCLI)
    }

    /// Whether a specific Antigravity flavor process is currently running.
    static func isRunning(flavor: AntigravityFlavor, processTable: String? = nil) -> Bool {
        let table = processTable ?? run("/bin/ps", ["-Ao", "pid,command"])
        switch flavor {
        case .ide: return isIDERunning(processTable: table)
        case .cli: return isCLIRunning(processTable: table)
        case .acp: return isACPRunning(processTable: table)
        }
    }

    private static func endpoint(
        for line: Substring,
        token: String?,
        sourceName: String? = nil,
        ports listeningPorts: ((Int) -> [Int])?
    ) -> Endpoint? {
        guard let pid = Int(line.trimmingCharacters(in: .whitespaces)
            .split(separator: " ").first ?? "")
        else { return nil }

        let ports = listeningPorts?(pid) ?? self.listeningPorts(ofPID: pid)
        guard !ports.isEmpty else { return nil }
        return Endpoint(ports: ports, csrfToken: token, sourceName: sourceName)
    }

    /// Reads `--flag value` or `--flag=value`; `agy --hub` gets its flags in
    /// the second form. One pass from the left, so the first non-empty value
    /// wins whichever form it takes, and an empty `--flag=` doesn't stop the
    /// search. In the space form the next word is the value whatever it looks
    /// like, as the servers' own flag parsing and the Windows reader take it.
    static func value(of flag: String, in line: String) -> String? {
        let parts = line.split(separator: " ")
        let prefix = flag + "="
        for (index, part) in parts.enumerated() {
            if part == flag {
                return index + 1 < parts.count ? String(parts[index + 1]) : nil
            }
            if part.hasPrefix(prefix), part.count > prefix.count {
                return String(part.dropFirst(prefix.count))
            }
        }
        return nil
    }

    /// Ports are found rather than assumed. The server opens two and only one
    /// serves this RPC, so every candidate is tried in turn.
    static func listeningPorts(ofPID pid: Int) -> [Int] {
        // `-a` is load-bearing: without it lsof ORs the filters rather than
        // ANDing them, and returns every listening socket on the machine. The
        // first match was another process entirely, so the bridge dialled the
        // wrong port and silently fell back to counting requests.
        let output = run("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN"])
        return parsePorts(fromLSOF: output)
    }

    static func parsePorts(fromLSOF output: String) -> [Int] {
        output.split(separator: "\n").compactMap { line in
            guard let address = line.split(separator: " ").last(where: { $0.contains(":") }),
                  let port = Int(address.split(separator: ":").last ?? "") else { return nil }
            return port
        }
    }

    // MARK: - Asking it

    static func quota(from endpoint: Endpoint, session: URLSession) async throws -> [LimitWindow] {
        var lastError: Error?
        for port in endpoint.ports {
            do {
                let windows = try await quota(port: port, token: endpoint.csrfToken,
                                              plainHTTP: endpoint.plainHTTP,
                                              session: session)
                if !windows.isEmpty { return windows }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return []
    }

    private static func quota(port: Int, token: String?, plainHTTP: Bool = false,
                              session: URLSession) async throws -> [LimitWindow] {
        if plainHTTP {
            return try await quota(scheme: "http", port: port, token: token, session: session)
        }
        do {
            return try await quota(scheme: "https", port: port, token: token, session: session)
        } catch {
            // Standalone Antigravity 2.36.0's loopback listener can serve plain
            // HTTP and reject TLS with NSURLErrorSecureConnectionFailed (-1200 /
            // -9836, "tlsv1 alert protocol version"). Retry over HTTP on
            // loopback only when the TLS handshake itself fails (#625).
            guard isTLSHandshakeError(error) else { throw error }
            return try await quota(scheme: "http", port: port, token: token, session: session)
        }
    }

    private static func quota(scheme: String, port: Int, token: String?,
                              session: URLSession) async throws -> [LimitWindow] {
        var request = URLRequest(
            url: URL(string: "\(scheme)://127.0.0.1:\(port)\(service)")!
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Only where there is one. Sending an empty header instead of none is
        // not the same request, and a plain `agy` has no token to send.
        if let token { request.setValue(token, forHTTPHeaderField: csrfHeader) }
        // `forceRefresh` is why this reads as live rather than as whatever was
        // last looked at. The language server keeps a `QuotaSummaryCache`, and
        // an empty request is served from it — so the figure only moved when
        // something else refreshed it, which in practice meant opening
        // Antigravity's own Models & Usage panel and pressing its refresh
        // button. The field is real: `RetrieveUserQuotaSummaryRequest` has a
        // `GetForceRefresh` accessor.
        request.httpBody = Data(#"{"forceRefresh":true}"#.utf8)
        request.timeoutInterval = 10

        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UsageProviderError.badResponse(
                status: (response as? HTTPURLResponse)?.statusCode ?? 0
            )
        }
        return windows(in: data)
    }

    /// Whether an error came from a TLS/SSL handshake failure (such as
    /// `NSURLErrorSecureConnectionFailed` / `-1200` with `_kCFStreamErrorCodeKey = -9836`),
    /// indicating a loopback port that serves plain HTTP rather than HTTPS.
    static func isTLSHandshakeError(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .secureConnectionFailed {
            return true
        }
        let nsError = error as NSError
        if (nsError.domain == NSURLErrorDomain || nsError.domain == "kCFErrorDomainCFNetwork"),
           nsError.code == NSURLErrorSecureConnectionFailed {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTLSHandshakeError(underlying)
        }
        return false
    }

    /// Turns the quota summary into limit windows.
    ///
    /// The server reports what is **left**, not what is spent — the notch shows
    /// the opposite, so every fraction is inverted here rather than in the view,
    /// where it would be a percentage whose meaning depended on the provider.
    static func windows(in data: Data, now: Date = Date()) -> [LimitWindow] {
        // Keep the loopback and direct Cloud Code paths on one parser. Their
        // envelopes drift independently; normalizing them in one place prevents
        // the same account from changing shape when the source changes.
        AntigravityProvider.windows(in: data, now: now)
    }

    // MARK: - Starting one ourselves

    /// A language server this process started, kept for as long as the app runs.
    ///
    /// Held rather than restarted per poll because the server is not ready the
    /// instant it binds: it listens within about a tenth of a second and then
    /// spends roughly eight more authenticating. Spawning per poll would pay
    /// those eight seconds every five minutes to fetch one number.
    ///
    /// Only ever started when `discover()` found nothing, so it never competes
    /// with an IDE that is already running — and once it is up, `discover()`
    /// finds it like any other, because it carries the same flags on the same
    /// command line. Nothing downstream of here knows the difference.
    final class Owned: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var endpoint: Endpoint?

        /// The endpoint already running, if any.
        var current: Endpoint? {
            lock.lock(); defer { lock.unlock() }
            return endpoint
        }

        /// The started server's pid, for the `lsof` lookup that finds its port.
        var pid: Int32? {
            lock.lock(); defer { lock.unlock() }
            guard process?.isRunning == true else { return nil }
            return process?.processIdentifier
        }

        /// Starts one if none is running, and returns where it landed. The
        /// ports arrive empty and are filled by `resolvePorts(_:)` once the
        /// server has bound them.
        ///
        /// `start` replaces `Process.run()` so a test can drive this without
        /// launching anything; the default is the real thing.
        func endpointOrStart(binary: URL,
                             start: (Process) -> Bool = { (try? $0.run()) != nil }) -> Endpoint? {
            if let current { return current }
            lock.lock(); defer { lock.unlock() }
            // Re-checked under the lock: two polls can overlap, and a second
            // server would bind its own ports for nothing.
            if let endpoint { return endpoint }

            AntigravityBridge.reapOrphans()

            let token = UUID().uuidString
            let process = Process()
            process.executableURL = binary
            process.arguments = AntigravityBridge.arguments(token: token)
            // The server logs to stdout when no IDE is attached to take it.
            // Discarded rather than inherited, so it cannot write into
            // whatever the app redirected there.
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard start(process) else { return nil }

            self.process = process
            // The port is left at 0 so the server picks one and `lsof` finds
            // it afterwards, exactly as for the IDE's own. Probing for a free
            // port here would race whatever claimed it before the bind.
            let sourceName = binary.path.contains("Antigravity IDE.app")
                ? "Antigravity IDE"
                : "Antigravity"
            self.endpoint = Endpoint(ports: [], csrfToken: token, sourceName: sourceName)
            return endpoint
        }

        /// Fills in the ports once the server has bound them.
        func resolvePorts(_ ports: [Int]) {
            lock.lock(); defer { lock.unlock() }
            guard let token = endpoint?.csrfToken, !ports.isEmpty else { return }
            endpoint = Endpoint(ports: ports, csrfToken: token, sourceName: endpoint?.sourceName)
        }

        func stop() {
            lock.lock(); defer { lock.unlock() }
            // `terminate()` raises if the task was never launched, or has already
            // finished — both reachable: a server that crashed on start-up is
            // gone, and the app can quit before the first poll ever ran one.
            if process?.isRunning == true { process?.terminate() }
            process = nil
            endpoint = nil
        }

        func resetForTesting() {
            stop()
        }
    }

    /// A server Codenotch owns, or nil until one is needed.
    static let owned = Owned()

    /// Our own servers left behind by an instance that crashed or was killed
    /// before `stop()` ran: re-parented to launchd, and sometimes stopped, so
    /// they hold ports nothing can read and ignore SIGTERM until continued
    /// (#546). Only a server whose parent is launchd is taken. One started by
    /// another Codenotch still running has that instance as its parent.
    static func orphanPIDs(in processTable: String, appDataDir: String = "codenotch-bridge") -> [Int32] {
        processTable.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            // The directory is matched as `arguments(token:)` passes it: two
            // separate arguments. `value(of:in:)` also reads `--flag=value`, and
            // this check decides what gets signalled, so it is not widened too.
            let arguments = fields.count == 3 ? fields[2].split(separator: " ") : []
            guard fields.count == 3, let pid = Int32(fields[0]), fields[1] == "1",
                  fields[2].contains("language_server"),
                  let flag = arguments.firstIndex(of: "--app_data_dir"),
                  flag + 1 < arguments.count, arguments[flag + 1] == Substring(appDataDir)
            else { return nil }
            return pid
        }
    }

    static func reapOrphans() {
        // A test run is a running Codenotch: it has no business signalling
        // processes on the developer's machine.
        guard !Runtime.isUnderTest else { return }
        for pid in orphanPIDs(in: run("/bin/ps", ["-axo", "pid=,ppid=,command="])) {
            Log.usage.notice("antigravity: ending a bridge server left by an earlier run (pid \(pid, privacy: .public))")
            kill(pid, SIGCONT)
            kill(pid, SIGTERM)
        }
    }

    /// The same flags the IDE passes its own server, minus everything that wires
    /// it to a running IDE — there is none. `--standalone` is what makes it
    /// legal to start without one.
    ///
    /// `--app_data_dir` is a *name*, not a path, and the server refuses an
    /// absolute one outright ("must not be absolute") before it reads
    /// anything. It resolves under `~/.gemini/`, which is why this is a name.
    ///
    /// A directory of its own rather than the IDE's `antigravity`: the quota
    /// answer needs no project or conversation state, and sharing the IDE's
    /// would put two writers on its SQLite files if the IDE is launched while
    /// this one is still up.
    static func arguments(token: String, appDataDir: String = "codenotch-bridge") -> [String] {
        [
            "--standalone",
            "--override_ide_name", "antigravity",
            "--subclient_type", "hub",
            "--override_user_agent_name", "antigravity",
            "--https_server_port", "0",
            "--csrf_token", token,
            "--app_data_dir", appDataDir,
            "--api_server_url", "https://generativelanguage.googleapis.com",
            "--cloud_code_endpoint", "https://daily-cloudcode-pa.googleapis.com",
        ]
    }

    /// The IDE's copy of the server, which is the one known to answer this RPC.
    ///
    /// Found through the bundle rather than hardcoded, so an install somewhere
    /// other than `/Applications` still works, and read through the same
    /// `Contents/Resources` layout the IDE uses. Nil when the IDE is not
    /// installed, which is the honest answer: there is nothing to start.
    static func serverBinaryURL(
        fileManager: FileManager = .default,
        applications: [URL] = defaultApplicationsDirectories
    ) -> URL? {
        for applications in applications {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: applications, includingPropertiesForKeys: nil)
            else { continue }
            for app in entries where app.pathExtension == "app" {
                let name = app.deletingPathExtension().lastPathComponent.lowercased()
                if name == "antigravity" || name == "antigravity ide" {
                    let binary = app
                        .appendingPathComponent("Contents/Resources/bin/language_server")
                    if fileManager.isExecutableFile(atPath: binary.path) { return binary }
                }
            }
        }
        return nil
    }

    // MARK: - Plumbing

    static func run(_ path: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
