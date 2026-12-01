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
}
