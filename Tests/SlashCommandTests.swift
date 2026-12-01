import XCTest
@testable import Codenotch

final class SlashCommandTests: XCTestCase {
    func testNamesThatStartWithTheQueryComeFirst() {
        let commands = [SlashCommand(name: "context", summary: ""), SlashCommand(name: "compact", summary: ""),
                        SlashCommand(name: "accompany", summary: ""), SlashCommand(name: "model", summary: "")]
        XCTAssertEqual(SlashCommand.matching("comp", in: commands).map(\.name), ["compact", "accompany"])
        XCTAssertEqual(SlashCommand.matching("", in: commands, limit: 2).count, 2)
        XCTAssertTrue(SlashCommand.matching("zzz", in: commands).isEmpty)
    }

    func testARepositorysCommandsAndSkillsAreFound() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let commands = repo.appendingPathComponent(".claude/commands/frontend")
        let skill = repo.appendingPathComponent(".claude/skills/release-notes")
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try "---\ndescription: \"Lint the UI\"\n---\nRun the linter.".write(
            to: commands.appendingPathComponent("lint.md"), atomically: true, encoding: .utf8)
        try "---\nname: notes\ndescription: Write release notes\n---\n".write(
            to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let found = SlashCommand.available(cwd: repo.path)
        XCTAssertEqual(found.first { $0.name == "frontend:lint" }?.summary, "Lint the UI")
        XCTAssertEqual(found.first { $0.name == "notes" }?.summary, "Write release notes")
        XCTAssertNotNil(found.first { $0.name == "compact" }, "the built-ins are always there")
    }

    /// A repository with one skill, whose file reads `text`.
    private func skill(_ folder: String, _ text: String) throws -> SlashCommand? {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let skill = repo.appendingPathComponent(".claude/skills/\(folder)")
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try text.write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        return SlashCommand.available(cwd: repo.path).first { $0.name == folder }
    }

    func testAFoldedDescriptionIsReadFromItsIndentedLines() throws {
        for indicator in [">", ">-", ">+", "|", "|-", "|+", ">2", "|2-"] {
            let found = try skill("codenotch-test-folded", """
            ---
            name: codenotch-test-folded
            description: \(indicator)
              Reads the log: first the errors,

              then the warnings.
            ---
            Body.
            """)
            XCTAssertEqual(found?.summary, "Reads the log: first the errors, then the warnings.", indicator)
        }
    }

    func testTheKeyAfterAFoldedDescriptionIsStillRead() throws {
        let found = try skill("codenotch-test-after", """
        ---
        description: >-
          Checks the build.
        name: codenotch-test-after
        metadata:
          description: nested, not the skill's own
        ---
        """)
        XCTAssertEqual(found?.summary, "Checks the build.")
    }

    func testAFoldedDescriptionEndsWithTheFrontMatter() throws {
        let found = try skill("codenotch-test-fence", """
        ---
        name: codenotch-test-fence
        description: |
          Checks the build.
        ---
          An indented line of the body.
        """)
        XCTAssertEqual(found?.summary, "Checks the build.")
    }

    func testAnEmptyFoldedDescriptionIsEmpty() throws {
        let found = try skill("codenotch-test-empty", "---\ndescription: >\nname: codenotch-test-empty\n---\n")
        XCTAssertEqual(found?.summary, "")
    }

    func testADescriptionThatOnlyStartsLikeAFoldIsKept() throws {
        let found = try skill("codenotch-test-quote", "---\ndescription: \">-\"\n---\n")
        XCTAssertEqual(found?.summary, ">-")
        let plain = try skill("codenotch-test-plain", "---\ndescription: a > b | c\n---\n")
        XCTAssertEqual(plain?.summary, "a > b | c")
    }

    func testACharacterCutByTheReadLimitLosesNoFields() throws {
        let head = "---\ndescription: Checks the build.\n---\n"
        // Two bytes each from an odd or even start, so one of the two puts
        // the read limit inside a character.
        for pad in ["", "x"] {
            let found = try skill("codenotch-test-cut", head + pad + String(repeating: "\u{e9}", count: 4096))
            XCTAssertEqual(found?.summary, "Checks the build.")
        }
    }
}
