import Foundation

/// A web gateway can reject URLSession while the signed-in Codex CLI still
/// reports live limits. Ask the CLI for this profile without opening a thread.
enum CodexLimitsCLI {
    struct Limits: Decodable {
        struct Window: Decodable {
            let usedPercent: Double
            let windowDurationMins: Int?
            let resetsAt: Double?

            func window(id: String) -> LimitWindow {
                let seconds = windowDurationMins.map { Double($0) * 60 }
                return LimitWindow(id: id,
                                   label: CodexUsage.label(windowSeconds: seconds ?? 0, fallback: id),
                                   usedFraction: usedPercent / 100,
                                   resetsAt: resetsAt.map { Date(timeIntervalSince1970: $0) },
                                   duration: seconds)
            }
        }

        let primary: Window?
        let secondary: Window?
        let planType: String?

        var windows: [LimitWindow] {
            [primary?.window(id: "primary"), secondary?.window(id: "secondary")].compactMap { $0 }
        }
    }

    private struct Reply: Decodable {
        struct Result: Decodable { let rateLimits: Limits }
        let id: Int
        let result: Result?
    }

    static func read(home: URL) async throws -> Limits {
        let bundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        guard let path = FileManager.default.isExecutableFile(atPath: bundled)
                ? bundled : TerminalCommand.location(of: "codex") else {
            throw UsageProviderError.badResponse(status: 403)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["app-server"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = home.path
        process.environment = env
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // The server stays alive until stdin closes. Bound the wait even if
        // it hangs before sending a complete JSON line.
        let deadline = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: deadline)
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            else { deadline.cancel() }
        }

        let requests = """
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"codenotch","version":"1"}}}
        {"method":"initialized","params":{}}
        {"id":2,"method":"account/rateLimits/read","params":{}}

        """
        // A CLI that exits at once would otherwise raise SIGPIPE and take the app with it.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try input.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
        for try await line in output.fileHandleForReading.bytes.lines {
            try Task.checkCancellation()
            guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(line.utf8)),
                  reply.id == 2 else { continue }
            if let limits = reply.result?.rateLimits, !limits.windows.isEmpty { return limits }
            break
        }
        throw UsageProviderError.badResponse(status: 403)
    }
}
