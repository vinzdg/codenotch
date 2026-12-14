import XCTest
@testable import Codenotch

/// A sign-in command runs its program by full path: found in a directory the
/// user's own shell does not search, the bare name was "command not found".
final class TerminalCommandResolveTests: XCTestCase {
    func testTheProgramIsNamedByItsFullPath() {
        // `ls` is in /bin on every Mac, and /bin is on the test runner's PATH.
        let resolved = TerminalCommand.resolved(command: "ls -la")
        XCTAssertTrue(resolved.hasPrefix("/"), resolved)
        XCTAssertTrue(resolved.hasSuffix("/ls -la"), resolved)
    }

    func testEnvironmentAssignmentsStayInFront() {
        let resolved = TerminalCommand.resolved(command: "GROK_HOME=/tmp/g ls")
        XCTAssertTrue(resolved.hasPrefix("GROK_HOME=/tmp/g /"), resolved)
        XCTAssertTrue(resolved.hasSuffix("/ls"), resolved)
    }

    func testAMissingProgramIsLeftAsWritten() {
        XCTAssertEqual(TerminalCommand.resolved(command: "no-such-tool-xyz login"), "no-such-tool-xyz login")
    }

    func testPathsWithSpacesAreQuoted() {
        XCTAssertEqual(TerminalCommand.shellQuoted("/Users/a b/bin/grok"), "'/Users/a b/bin/grok'")
        XCTAssertEqual(TerminalCommand.shellQuoted("/opt/homebrew/bin/grok"), "/opt/homebrew/bin/grok")
    }

    // A profile folder may have a space in its name (`~/.claude-my work`), and
    // the sign-in command quotes it. Split on every space, the quoted path
    // came apart and its second half was taken for the program.

    func testAQuotedPathWithASpaceIsNotTakenForTheProgram() {
        XCTAssertTrue(TerminalCommand.isInstalled(command: "X='/tmp/a b' ls"))
        let resolved = TerminalCommand.resolved(command: "X='/tmp/a b' ls -la")
        XCTAssertTrue(resolved.hasPrefix("X='/tmp/a b' /"), resolved)
        XCTAssertTrue(resolved.hasSuffix("/ls -la"), resolved)
    }

    func testTheQuotedPathItselfIsNeverRewritten() {
        let resolved = TerminalCommand.resolved(command: "X='/tmp/a ls b' ls")
        XCTAssertTrue(resolved.hasPrefix("X='/tmp/a ls b' /"), resolved)
        XCTAssertTrue(resolved.hasSuffix("/ls"), resolved)
    }

    func testEverySignInCommandNamesItsOwnTool() {
        let dir = URL(fileURLWithPath: "/tmp/it's my work")
        let commands = [
            ("claude", ClaudeProfile(slug: "my work", configDirectory: dir).signInCommand),
            ("codex", CodexProfile(slug: "my work", configDirectory: dir).signInCommand),
            ("grok", GrokProfile(slug: "my work", configDirectory: dir).signInCommand),
            ("commandcode", CommandCodeProfile(slug: "my work", configDirectory: dir).signInCommand),
            ("codex", "codex -c 'cli_auth_credentials_store=\"file\"' login"),
            ("ls", "X=\"/tmp/a \\\" b\" Y=/tmp/c\\ d ls"),
        ]
        for (tool, command) in commands {
            XCTAssertEqual(TerminalCommand.program(in: command), tool, command)
        }
    }

    func testAnOpenQuoteLeavesTheCommandAlone() {
        XCTAssertNil(TerminalCommand.program(in: "X='/tmp/a b ls"))
        XCTAssertEqual(TerminalCommand.resolved(command: "X='/tmp/a b ls"), "X='/tmp/a b ls")
        // `\\` inside double quotes is one escaped backslash, so the quote
        // closes after it and `ls` is the program.
        XCTAssertEqual(TerminalCommand.program(in: "X=\"/tmp/a\\\\\" ls"), "ls")
    }
}
