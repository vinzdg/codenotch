import CFNetwork
import Darwin
import Foundation
import Network
import SystemConfiguration

/// Reads the quota for the account already signed in to the official CLI.
enum AntigravityCLI {
    enum Failure: LocalizedError, Equatable {
        case couldNotStart
        case unreadableOutput
        case outputTooLarge
        case exited(status: Int32)
        case invalidQuota

        var errorDescription: String? {
            switch self {
            case .couldNotStart: return "Could not start Antigravity CLI."
            case .unreadableOutput: return "Could not read Antigravity CLI output."
            case .outputTooLarge: return "Antigravity CLI output exceeded the capture limit."
            case .exited(let status): return "Antigravity CLI exited with status \(status)."
            case .invalidQuota: return "Antigravity CLI did not return a valid quota report."
            }
        }
    }

    // The saved setting can send /usage to the model instead of expanding it.
    // Pin it for this invocation, with no fallback that omits the override.
    private static let arguments = [
        "--sandbox", "--print-timeout", "25s",
        "--settings", #"{"disableSlashCommands":false}"#,
        "--print", "/usage"
    ]
    private static let outputLimit = 64 * 1024

    static func readQuota() async throws -> [LimitWindow]? {
        try await readQuota(locate: { TerminalCommand.location(of: "agy") }, environment: {
            let proxies = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]
            return commandEnvironment(ProcessInfo.processInfo.environment, systemProxy: proxies ?? [:])
        })
    }

    static func readQuota(
        locate: @escaping @Sendable () -> String?,
        environment: @escaping @Sendable () -> [String: String],
        timeout: TimeInterval = 32
    ) async throws -> [LimitWindow]? {
        let cancellation = CancellationState()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: Result<[LimitWindow]?, Error> = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: Result {
                        try cancellation.check()
                        let path = locate()
                        try cancellation.check()
                        guard let path, path.hasPrefix("/"), !path.contains("\0") else { return nil }
                        let files = FileManager.default
                        var isDirectory: ObjCBool = false
                        guard files.fileExists(atPath: path, isDirectory: &isDirectory),
                              !isDirectory.boolValue, files.isExecutableFile(atPath: path) else { return nil }
                        let output = try run(binary: URL(fileURLWithPath: path), environment: environment(),
                                             timeout: timeout, cancellation: cancellation)
                        return try parseQuota(output)
                    })
                }
            }
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            cancellation.cancel()
        }
    }

    static func commandEnvironment(_ inherited: [String: String], systemProxy: [String: Any]) -> [String: String] {
        func configured(_ key: String) -> String? {
            // Go reads the uppercase spelling first. Treat whitespace-only
            // values as empty before deciding which spelling should win.
            [inherited[key], inherited[key.lowercased()]]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }

        var environment = inherited
        var usesSystemProxy = false
        for (key, enabled, host, port) in [
            ("HTTP_PROXY", kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort),
            ("HTTPS_PROXY", kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort)
        ] {
            let proxy: String
            if let explicit = configured(key) {
                proxy = explicit
            } else if let manual = systemProxyURL(systemProxy, enabled: enabled, host: host, port: port) {
                proxy = manual
                usesSystemProxy = true
            } else {
                continue
            }
            environment[key] = proxy
            environment[key.lowercased()] = proxy
        }

        var bypass = (configured("NO_PROXY") ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        bypass += ["localhost", "127.0.0.1", "::1"]
        if usesSystemProxy {
            let exceptions = systemProxy[kSCPropNetProxiesExceptionsList as String] as? [String] ?? []
            bypass += exceptions.compactMap(systemBypass)
        }
        var seen: Set<String> = []
        let noProxy = bypass.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.joined(separator: ",")
        environment["NO_PROXY"] = noProxy
        environment["no_proxy"] = noProxy
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        return environment
    }

    private static func systemProxyURL(_ settings: [String: Any], enabled: CFString, host: CFString, port: CFString) -> String? {
        guard settings[enabled as String] as? Int == 1,
              let hostname = (settings[host as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hostname.isEmpty,
              let portNumber = settings[port as String] as? Int, (1...65535).contains(portNumber) else { return nil }
        var url = URLComponents()
        // A manual HTTPS proxy handles HTTPS destinations via HTTP CONNECT.
        url.scheme = "http"
        url.host = hostname.contains(":") && !hostname.hasPrefix("[") ? "[\(hostname)]" : hostname
        url.port = portNumber
        return url.url?.absoluteString
    }

    private static func systemBypass(_ value: String) -> String? {
        let entry = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = entry.hasPrefix("*.") ? String(entry.dropFirst()) : entry
        if suffix.range(of: #"\A\.[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*\z"#, options: .regularExpression) != nil {
            return suffix
        }
        // Go's bare DNS entries also match subdomains, whereas macOS uses
        // an exact match. Keep the exclusions with equivalent semantics.
        if IPv4Address(entry) != nil || IPv6Address(entry) != nil { return entry }
        let cidr = entry.split(separator: "/", omittingEmptySubsequences: false)
        guard cidr.count == 2, let prefix = Int(cidr[1]) else { return nil }
        if IPv6Address(String(cidr[0])) != nil { return (0...128).contains(prefix) ? entry : nil }

        // macOS accepts abbreviated IPv4 networks such as 169.254/16.
        let octets = cidr[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(octets.count), (0...(octets.count * 8)).contains(prefix) else { return nil }
        let bytes = octets.compactMap { UInt8($0) }
        guard bytes.count == octets.count else { return nil }
        let address = (bytes + Array(repeating: 0, count: 4 - bytes.count)).map(String.init).joined(separator: ".")
        return "\(address)/\(prefix)"
    }

    private static func run(binary: URL, environment: [String: String], timeout: TimeInterval,
                            cancellation: CancellationState) throws -> String {
        let files = FileManager.default
        let workspace = files.temporaryDirectory.appendingPathComponent("codenotch-agy-\(UUID())", isDirectory: true)
        do {
            try files.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.couldNotStart
        }
        defer { try? files.removeItem(at: workspace) }

        let process = Process()
        let pipe = Pipe()
        let output = pipe.fileHandleForReading
        defer { try? output.close() }
        let fd = output.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw Failure.unreadableOutput }
        process.executableURL = binary
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workspace
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try cancellation.check()
        let deadline = DispatchTime.now() + timeout
        do {
            try process.run()
        } catch {
            throw Failure.couldNotStart
        }
        let pid = process.processIdentifier
        // Foundation normally creates this group on macOS. Verify ownership
        // before signalling the group so we can never signal the app's group.
        let ownsGroup = getpgid(pid) == pid
        defer {
            if process.isRunning {
                if ownsGroup { _ = killpg(pid, SIGKILL) }
                else { _ = kill(pid, SIGKILL) }
                _ = exited.wait(timeout: .now() + .seconds(1))
            }
        }

        let data = try capture(fd: fd, process: process, exited: exited, deadline: deadline, cancellation: cancellation)
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw Failure.exited(status: process.terminationStatus)
        }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalidQuota }
        return text
    }

    private static func capture(fd: Int32, process: Process, exited: DispatchSemaphore,
                                deadline: DispatchTime, cancellation: CancellationState) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 8192)
        var data = Data()
        var atEOF = false
        while true {
            try cancellation.check()
            guard DispatchTime.now() < deadline else { throw UsageProviderError.timedOut }
            // Sample before draining so bytes written immediately before exit
            // still get read, even if a child inherits the pipe's write end.
            let running = process.isRunning
            if !atEOF {
                let count = read(fd, &bytes, bytes.count)
                if count > 0 {
                    guard data.count + count <= outputLimit else { throw Failure.outputTooLarge }
                    data.append(contentsOf: bytes.prefix(count))
                    continue
                }
                if count == 0 { atEOF = true }
                else if errno == EINTR { continue }
                else if errno != EAGAIN { throw Failure.unreadableOutput }
            }
            if !running { return data }
            if atEOF {
                _ = exited.wait(timeout: .now() + .milliseconds(50))
            } else {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&descriptor, 1, 50) < 0, errno != EINTR { throw Failure.unreadableOutput }
            }
        }
    }

    private final class CancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() { lock.withLock { cancelled = true } }

        func check() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    private enum Family: String, CaseIterable {
        case gemini = "Gemini Models"
        case thirdParty = "Claude and GPT models"

        var id: String { self == .gemini ? "gemini" : "3p" }
        var label: String { self == .gemini ? L10n.t("Gemini Models") : L10n.t("Claude and GPT models") }
    }

    private enum Cadence: String, CaseIterable {
        case fiveHours = "Five Hour Limit Remaining"
        case weekly = "Weekly Limit Remaining"

        var id: String { self == .fiveHours ? "5h" : "weekly" }
        var label: String { self == .fiveHours ? L10n.t("5-hour Limit") : L10n.t("Weekly Limit") }
        var duration: TimeInterval { self == .fiveHours ? 5 * 3600 : 7 * 86400 }
    }

    static func parseQuota(_ text: String) throws -> [LimitWindow] {
        let clean = text.replacingOccurrences(of: #"\u001B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let lines = clean.split(whereSeparator: \.isNewline)
        let hasTextHeader = lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Quota:" }
        let rows = lines.filter { hasTextHeader || $0.contains("\t") }.map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let windows = Family.allCases.flatMap { family in
            Cadence.allCases.compactMap { cadence -> LimitWindow? in
                let heading = "\(family.rawValue) \(cadence.rawValue)"
                let matches = rows.filter { $0 == heading || $0.hasPrefix(heading + " ") }
                // A window the report states twice, or states without a usable
                // percentage or reset, is dropped on its own. Guessing between
                // two readings would invent a number, and one unusable line
                // says nothing about the windows beside it.
                guard matches.count == 1 else { return nil }
                let values = matches[0].dropFirst(heading.count).split(separator: " ", maxSplits: 1)
                guard values.count == 2, values[0].hasSuffix("%"),
                      let remaining = Double(values[0].dropLast()), (0...100).contains(remaining),
                      let reset = AntigravityCredentials.parse(String(values[1])), reset.timeIntervalSince1970 >= 0 else {
                    return nil
                }
                // The CLI uses Unix epoch when the window has no reset scheduled.
                let resetsAt = reset.timeIntervalSince1970 == 0 ? nil : reset
                return LimitWindow(id: "\(family.id)-\(cadence.id)", group: family.label, label: cadence.label,
                                   usedFraction: 1 - remaining / 100, resetsAt: resetsAt, duration: cadence.duration)
            }
        }
        // Nothing publishable is a failed read, not an empty report.
        guard !windows.isEmpty else { throw Failure.invalidQuota }
        return windows
    }
}
