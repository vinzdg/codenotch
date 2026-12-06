import AppKit
import Foundation

/// A command-line tool's login runs in the user's terminal, because that is
/// where the tool expects to be: it prints a URL, opens the browser and waits
/// for the callback on its own port. Codenotch only has to type the command
/// into a fresh window of whichever terminal is installed.
enum TerminalCommand {
    /// Ghostty and iTerm2 before Terminal, because whoever has installed one
    /// of them has done so to use it instead.
    static let terminals: [(bundleID: String, name: String)] = [
        ("com.mitchellh.ghostty", "Ghostty"), ("com.googlecode.iterm2", "iTerm2"), ("com.apple.Terminal", "Terminal"),
    ]

    static func installed() -> [(bundleID: String, name: String)] {
        terminals.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil }
    }

    private static var installedCache: [String: (at: Date, path: String?)] = [:]
    private static let cacheLock = NSLock()

    /// Whether the program a command starts with is on this Mac — see
    /// `location(of:)`.
    static func isInstalled(command: String) -> Bool {
        guard let binary = program(in: command) else { return false }
        return location(of: binary) != nil
    }

    /// The command with its program named by full path, as found by
    /// `location(of:)`. Found in a directory the user's own shell does not
    /// search — `~/.grok/bin`, say — the bare name in a new Terminal window
    /// was "command not found" though the tool is right there.
    static func resolved(command: String) -> String {
        guard let range = programRange(in: command),
              let path = location(of: String(command[range])) else { return command }
        var resolved = command
        resolved.replaceSubrange(range, with: shellQuoted(path))
        return resolved
    }

    /// The first word of a command that is not an environment assignment.
    static func program(in command: String) -> String? {
        programRange(in: command).map { String(command[$0]) }
    }

    /// Where that word sits in the command. Words are split the way the shell
    /// splits them, because a profile path is quoted and may hold a space:
    /// `CLAUDE_CONFIG_DIR='/Users/a/.claude-my work' claude` split on every
    /// space gave `work'` as the program. Nil when a quote is left open, as
    /// the shell would not run that line either.
    private static func programRange(in command: String) -> Range<String.Index>? {
        var index = command.startIndex
        while index < command.endIndex {
            if command[index] == " " {
                index = command.index(after: index)
                continue
            }
            let start = index
            var quote: Character?
            while index < command.endIndex, quote != nil || command[index] != " " {
                let character = command[index]
                if character == "\\", quote != "'" {
                    // Escaped, a space or quote does not end the word or the quote.
                    index = command.index(after: index)
                    guard index < command.endIndex else { return nil }
                } else if character == quote {
                    quote = nil
                } else if quote == nil, character == "'" || character == "\"" {
                    quote = character
                }
                index = command.index(after: index)
            }
            guard quote == nil else { return nil }
            if !command[start..<index].contains("=") { return start..<index }
        }
        return nil
    }

    /// Where a program is on this Mac: looked up where the usual installers
    /// put binaries and then on the login shell's PATH. A settings row asks on
    /// every redraw, so the answer is kept for a minute.
    static func location(of binary: String) -> String? {
        // The lock guards the cache and nothing else. Held across the shell
        // below, it hung the app: see `loginShellFinds`.
        cacheLock.lock()
        let cached = installedCache[binary]
        cacheLock.unlock()
        if let cached, Date().timeIntervalSince(cached.at) < 60 { return cached.path }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.npm-global/bin",
                    "\(home)/.bun/bin", "\(home)/.cargo/bin", "\(home)/.grok/bin", "/usr/bin"]
        dirs += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var path = dirs.map { "\($0)/\(binary)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        // The login shell knows about version managers (nvm, mise) that the
        // list above does not. Not under test: the suite must not depend on
        // what the host Mac has installed.
        if path == nil, !Runtime.isUnderTest { path = loginShellFinds(binary) }
        cacheLock.lock()
        installedCache[binary] = (Date(), path)
        cacheLock.unlock()
        return path
    }

    static func shellQuoted(_ path: String) -> String {
        path.allSatisfy { $0.isLetter || $0.isNumber || "/._-+~".contains($0) }
            ? path : "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The login shell's own answer, by path.
    private static func loginShellFinds(_ binary: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v \(binary)"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return nil }
        // A shell stuck on its own startup is not a reason to stop the app.
        guard done.wait(timeout: .now() + 3) == .success else {
            p.terminate()
            return nil
        }
        guard p.terminationStatus == 0 else { return nil }
        let found = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // An alias or function prints its definition, not a path; the bare
        // name is what the shell runs then.
        return found.hasPrefix("/") ? found : binary
    }

    /// Run a command in a new window of the first installed terminal.
    @MainActor static func run(_ cmd: String) {
        let choice = installed().first?.bundleID ?? "com.apple.Terminal"
        let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script: String
        switch choice {
        case "com.mitchellh.ghostty":
            // Ghostty has no "do script"; the window needs a moment to have a
            // terminal before text can be typed into it.
            script = """
            tell application "Ghostty"
                activate
                set w to new window
                delay 0.8
                set t to focused terminal of selected tab of front window
                input text "\(escaped)" to t
                send key "enter" to t
            end tell
            """
        case "com.googlecode.iterm2":
            script = """
            tell application "iTerm2"
                activate
                create window with default profile
                delay 0.5
                tell current session of current window to write text "\(escaped)"
            end tell
            """
        default:
            script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            try? p.run()
        }
    }
}
