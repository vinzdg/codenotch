import Foundation
import os

/// Reads Antigravity quota through the official `agy` CLI (`agy usage --output-format json`).
///
/// Using the unmodified official CLI avoids reading or refreshing Antigravity's
/// OAuth credentials from outside the official runtime, avoids spoofing client
/// headers against internal Cloud Code endpoints, and avoids spawning a private
/// language server. Using the dedicated `usage` subcommand instead of print mode
/// (`-p /usage`) also avoids triggering interactive browser OAuth when signed out
/// or when a token refresh hits a transient network error. The command consumes
/// zero tokens and creates no conversation.
struct AntigravityUsageCLI: Sendable {
    /// Where the official `agy` binary was found.
    let binary: URL
    /// Raw stdout returned by the CLI. Injected in tests so unit tests never
    /// spawn a real subprocess or require network access.
    let output: @Sendable () throws -> Data

    init(binary: URL, output: @escaping @Sendable () throws -> Data) {
        self.binary = binary
        self.output = output
    }

    /// Dedicated non-interactive usage subcommand with JSON output: zero token
    /// cost, no transcript, and fails cleanly instead of launching browser OAuth.
    static let arguments = ["usage", "--output-format", "json"]

    /// Subprocess watchdog timeout.
    static let timeout: TimeInterval = 30

    private static let userSearchPaths = [
        ".local/bin/agy",
        ".gemini/bin/agy",
        "Applications/Antigravity.app/Contents/Resources/bin/agy"
    ]

    private static let systemSearchPaths = [
        "opt/homebrew/bin/agy",
        "usr/local/bin/agy",
        "opt/homebrew/bin/antigravity",
        "usr/local/bin/antigravity",
        "Applications/Antigravity.app/Contents/Resources/bin/agy"
    ]

    /// Persistent working directory so `agy` never runs in an arbitrary folder.
    static func scratchDirectory(
        applicationSupport: URL = FileManager.default.urls(for: .applicationSupportDirectory,
                                                           in: .userDomainMask)[0],
        fileManager: FileManager = .default
    ) throws -> URL {
        let directory = applicationSupport
            .appendingPathComponent("Codenotch", isDirectory: true)
            .appendingPathComponent("antigravity-usage-scratch", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Locates the installed `agy` binary without relying on Finder's minimal `PATH`.
    static func locate(
        home: URL = AntigravityProfile.homeDirectory,
        root: URL = URL(fileURLWithPath: "/"),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> AntigravityUsageCLI? {
        var candidates: [URL] = userSearchPaths.map { home.appendingPathComponent($0) }
            + systemSearchPaths.map { root.appendingPathComponent($0) }

        if root.path == "/", let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                let candidate = URL(fileURLWithPath: String(dir), isDirectory: true)
                    .appendingPathComponent("agy")
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }

        guard let found = candidates.first(where: {
            fileManager.isExecutableFile(atPath: $0.path)
        }) else {
            return nil
        }

        return AntigravityUsageCLI(binary: found) {
            try run(binary: found)
        }
    }

    /// Executes `agy usage --output-format json` off the cooperative pool and
    /// normalizes the returned quota windows.
    func read(now: Date = Date()) async throws -> [LimitWindow] {
        let data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try self.output() })
            }
        }
        return try Self.parse(data, now: now)
    }

    private static func run(binary: URL) throws -> Data {
        let scratch = try scratchDirectory()

        var environment = ProcessInfo.processInfo.environment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment["PWD"] = scratch.path

        let process = Process()
        process.executableURL = binary
        process.arguments = Self.arguments
        process.currentDirectoryURL = scratch
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        // Read as it arrives rather than to end-of-file: a helper `agy` starts
        // can inherit the pipe and hold it open after `agy` itself has gone,
        // and a read to EOF then outlived any timeout. The wait is on `agy`
        // exiting, then a short grace for the last of its output.
        final class Collected: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            private var timedOut = false
            let ended = DispatchSemaphore(value: 0)
            func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
            var value: Data { lock.lock(); defer { lock.unlock() }; return data }
            func markTimedOut() { lock.lock(); timedOut = true; lock.unlock() }
            var didTimeout: Bool { lock.lock(); defer { lock.unlock() }; return timedOut }
        }
        let collected = Collected()
        let reader = stdout.fileHandleForReading
        reader.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                collected.ended.signal()
            } else {
                collected.append(chunk)
            }
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        try process.run()

        if exited.wait(timeout: .now() + Self.timeout) == .timedOut {
            collected.markTimedOut()
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
        }
        // The output's end, or half a second: whichever comes first.
        _ = collected.ended.wait(timeout: .now() + 0.5)
        reader.readabilityHandler = nil
        let data = collected.value
        let timeoutFlag = (didTimeout: collected.didTimeout, ())

        if timeoutFlag.didTimeout {
            Log.usage.debug("agy usage timed out after \(Self.timeout)s")
            throw UsageProviderError.timedOut
        }

        guard process.terminationStatus == 0 else {
            Log.usage.debug("agy usage exited \(process.terminationStatus)")
            throw UsageProviderError.badResponse(status: Int(process.terminationStatus))
        }

        guard !data.isEmpty else {
            throw UsageProviderError.badResponse(status: 0)
        }
        return data
    }

    // MARK: - Parsing

    private struct CLIEnvelope: Decodable {
        let status: String?
        let response: String?
    }

    /// Parses output from `agy usage --output-format json` (or plain text).
    /// Prefers structured `command.data.groups`, falling back to TSV or
    /// space-aligned table lines in `response` (or raw text when non-JSON).
    static func parse(_ data: Data,
                      now: Date = Date(),
                      localTimeZone: TimeZone = .current) throws -> [LimitWindow] {
        let envelope = try? JSONDecoder().decode(CLIEnvelope.self, from: data)
        if let status = envelope?.status?.uppercased(), !status.isEmpty, status != "SUCCESS" {
            throw UsageProviderError.apiError("agy /usage status: \(status)")
        }

        let structured = AntigravityQuotaParser.parse(data, now: now, localTimeZone: localTimeZone)
        if !structured.isEmpty {
            return structured
        }

        if let text = envelope?.response {
            let tsv = parseTSV(text, localTimeZone: localTimeZone)
            if !tsv.isEmpty {
                return tsv
            }
        }

        if envelope == nil, let rawText = String(data: data, encoding: .utf8) {
            let table = parseTSV(rawText, localTimeZone: localTimeZone)
            if !table.isEmpty {
                return table
            }
        }

        throw UsageProviderError.badResponse(status: 0)
    }

    /// Fallback parser for `response` TSV or space-aligned table lines:
    /// `Gemini Models\tWeekly Limit Remaining\t16%\t2026-12-12T21:51:37Z`
    /// `Gemini Models          Weekly Limit Remaining     82%       2026-12-13 19:43 CST`
    /// `Claude and GPT models  Five Hour Limit Remaining  disabled`
    static func parseTSV(_ text: String, localTimeZone: TimeZone = .current) -> [LimitWindow] {
        var windows: [LimitWindow] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let cols = splitColumns(String(rawLine))
            guard cols.count >= 3 else { continue }

            let groupName = cols[0]
            let rawLabel = cols[1]
            let statusColumn = cols[2]
            if statusColumn.caseInsensitiveCompare("disabled") == .orderedSame {
                continue
            }

            let pctString = statusColumn.replacingOccurrences(of: "%", with: "")
            guard let remainingPct = Double(pctString), (0...100).contains(remainingPct) else {
                continue
            }

            let loweredGroup = groupName.lowercased()
            let loweredLabel = rawLabel.lowercased()
            let isGemini = loweredGroup.contains("gemini")
            let isThirdParty = loweredGroup.contains("claude") || loweredGroup.contains("gpt")
            guard isGemini || isThirdParty else { continue }

            let isWeekly = loweredLabel.contains("weekly")
            let isFiveHour = loweredLabel.contains("five hour") || loweredLabel.contains("5-hour") || loweredLabel.contains("5h")
            guard isWeekly || isFiveHour else { continue }

            let id = isGemini
                ? (isWeekly ? "gemini-weekly" : "gemini-5h")
                : (isWeekly ? "3p-weekly" : "3p-5h")
            let group = isGemini ? L10n.t("Gemini Models") : L10n.t("Claude and GPT models")
            let label = isWeekly ? L10n.t("Weekly Limit") : L10n.t("5-hour Limit")

            let resetDate: Date?
            if cols.count >= 4,
               let parsed = AntigravityCredentials.parseTimestamp(cols[3], localTimeZone: localTimeZone),
               parsed.timeIntervalSince1970 > 0 {
                resetDate = parsed
            } else {
                resetDate = nil
            }

            windows.append(LimitWindow(
                id: id,
                group: group,
                label: label,
                usedFraction: max(0, min(1, 1 - remainingPct / 100.0)),
                resetsAt: resetDate,
                duration: isWeekly ? 7 * 86400 : 5 * 3600
            ))
        }
        return windows.sorted { lhs, rhs in
            let order = ["gemini-5h": 0, "gemini-weekly": 1, "3p-5h": 2, "3p-weekly": 3]
            return (order[lhs.id] ?? 99) < (order[rhs.id] ?? 99)
        }
    }

    private static func splitColumns(_ line: String) -> [String] {
        let tabbed = line.split(separator: "\t", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        if tabbed.count >= 3 {
            return tabbed
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              let regex = try? NSRegularExpression(pattern: "\\s{2,}") else {
            return tabbed
        }
        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = regex.matches(in: trimmed, range: nsRange)
        guard !matches.isEmpty else { return tabbed }

        var cols: [String] = []
        var cursor = trimmed.startIndex
        for match in matches {
            guard let range = Range(match.range, in: trimmed) else { continue }
            cols.append(String(trimmed[cursor..<range.lowerBound]).trimmingCharacters(in: .whitespaces))
            cursor = range.upperBound
        }
        cols.append(String(trimmed[cursor...]).trimmingCharacters(in: .whitespaces))
        return cols
    }
}
