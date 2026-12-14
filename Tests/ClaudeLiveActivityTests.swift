import XCTest
@testable import Codenotch

final class ClaudeLiveActivityTests: XCTestCase {
    private func tail(_ records: [[String: Any]]) -> Data {
        // A cut first line, as a real tail starts mid-record.
        var text = "{\"type\":\"assist\n"
        for record in records {
            text += String(data: try! JSONSerialization.data(withJSONObject: record), encoding: .utf8)! + "\n"
        }
        return Data(text.utf8)
    }

    private let prompt: [String: Any] = [
        "type": "user", "timestamp": "2026-11-27T03:00:00.000Z",
        "message": ["role": "user", "content": "fix the sidebar"],
    ]

    private func reply(id: String, tokens: Int, blocks: [[String: Any]]) -> [String: Any] {
        ["type": "assistant",
         "message": ["id": id, "content": blocks, "usage": ["output_tokens": tokens]]]
    }

    func testARunningToolIsSaidAsTheTerminalSaysIt() throws {
        let data = tail([prompt, reply(id: "m1", tokens: 120, blocks: [
            ["type": "text", "text": "Let me look."],
            ["type": "tool_use", "name": "Edit", "input": ["file_path": "/x/Sources/DockChatView.swift"]],
        ])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.doing, "Editing DockChatView.swift")
        XCTAssertEqual(live.tokens, 120)
        XCTAssertEqual(live.startedAt, ISO8601DateFormatter().date(from: "2026-11-27T03:00:00Z"))
    }

    func testAnMCPToolIsNamedByItsWholeToolName() {
        // Server and tool names both carry single underscores; only the
        // double one separates them.
        XCTAssertEqual(ClaudeLiveActivity.describe(tool: "mcp__github__create_issue", input: [:]),
                       "Using create_issue")
        XCTAssertEqual(ClaudeLiveActivity.describe(tool: "mcp__Claude_Browser__navigate", input: [:]),
                       "Using navigate")
        XCTAssertEqual(ClaudeLiveActivity.describe(tool: "mcp__claude_ai_Slack__slack_send_message", input: [:]),
                       "Using slack_send_message")
        XCTAssertEqual(ClaudeLiveActivity.describe(tool: "mcp__notes__notes__add_page", input: [:]),
                       "Using notes__add_page", "after the server, the rest is the tool's own name")
        XCTAssertEqual(ClaudeLiveActivity.describe(tool: "ToolSearch", input: [:]), "Using ToolSearch")
    }

    func testAToolResultBackMeansItIsThinkingAgain() throws {
        let result: [String: Any] = ["type": "user", "message": ["content": [
            ["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]]
        let data = tail([prompt,
                         reply(id: "m1", tokens: 50, blocks: [["type": "tool_use", "name": "Read",
                                                               "input": ["file_path": "/a/b.swift"]]]),
                         result])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertNil(live.doing, "between tools it is thinking, which has no description")
        XCTAssertEqual(live.tokens, 50, "the tool result is not a new prompt; the turn goes on")
    }

    func testOneReplyWrittenAsSeveralRecordsIsCountedOnce() throws {
        let data = tail([prompt,
                         reply(id: "m1", tokens: 300, blocks: [["type": "thinking", "thinking": "…"]]),
                         reply(id: "m1", tokens: 300, blocks: [["type": "text", "text": "Done."]]),
                         reply(id: "m2", tokens: 40, blocks: [["type": "tool_use", "name": "Bash",
                                                               "input": ["command": "make build",
                                                                         "description": "Build the app"]]])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.tokens, 340)
        XCTAssertEqual(live.doing, "Running build the app")
    }

    func testOnlyThisTurnCounts() throws {
        let earlier = reply(id: "old", tokens: 9_000, blocks: [["type": "text", "text": "before"]])
        let data = tail([["type": "user", "message": ["content": "first"]], earlier,
                         prompt, reply(id: "new", tokens: 10, blocks: [["type": "text", "text": "hi"]])])
        XCTAssertEqual(try XCTUnwrap(ClaudeLiveActivity.read(tail: data)).tokens, 10)
    }

    func testASubagentsRecordsAreNotTheSessions() throws {
        var side = reply(id: "s1", tokens: 999, blocks: [["type": "tool_use", "name": "Grep",
                                                          "input": ["pattern": "foo"]]])
        side["isSidechain"] = true
        let data = tail([prompt, reply(id: "m1", tokens: 5, blocks: [["type": "tool_use", "name": "Task",
                                                                     "input": ["description": "Explore the code"]]]),
                         side])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.doing, "Agent: Explore the code")
        XCTAssertEqual(live.tokens, 5)
    }

    func testATurnThatStartedBeforeTheTailStillSaysWhatItIsDoing() throws {
        let data = tail([reply(id: "m9", tokens: 70, blocks: [["type": "tool_use", "name": "Read",
                                                               "input": ["file_path": "/a/Notes.md"]]])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.doing, "Reading Notes.md")
        XCTAssertEqual(live.tokens, 0, "only part of the turn is in view: no count that could fall")
        XCTAssertNil(live.startedAt, "the turn's start is not in the tail")
    }

    /// A skill's instructions, an image's note: written by Claude Code into
    /// the conversation, as a user record no one typed.
    private let note: [String: Any] = [
        "type": "user", "isMeta": true, "timestamp": "2026-11-27T03:05:00.000Z",
        "message": ["role": "user", "content": [["type": "text", "text": "Base directory for this skill: /x"]]],
    ]

    private let toolResult: [String: Any] = ["type": "user", "message": ["content": [
        ["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]]

    func testASkillLoadedMidTurnDoesNotRestartIt() throws {
        let data = tail([prompt,
                         reply(id: "m1", tokens: 120, blocks: [["type": "tool_use", "name": "Skill", "input": [:]]]),
                         toolResult, note, note,
                         reply(id: "m2", tokens: 30, blocks: [["type": "text", "text": "Following it."]])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.tokens, 150)
        XCTAssertEqual(live.startedAt, ISO8601DateFormatter().date(from: "2026-11-27T03:00:00Z"))
    }

    func testANoteWrittenBesideThePromptDoesNotMoveItsStart() throws {
        let data = tail([prompt, note, reply(id: "m1", tokens: 30, blocks: [["type": "text", "text": "Hi."]])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.tokens, 30)
        XCTAssertEqual(live.startedAt, ISO8601DateFormatter().date(from: "2026-11-27T03:00:00Z"))
    }

    func testANoteAfterAFinishedReplyStartsATurn() throws {
        // A stop hook sends Claude back to work with a record of the same
        // kind, and no prompt before it.
        let data = tail([prompt, reply(id: "m1", tokens: 120, blocks: [["type": "text", "text": "Done."]]),
                         note, reply(id: "m2", tokens: 30, blocks: [["type": "text", "text": "Again."]])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.tokens, 30)
        XCTAssertEqual(live.startedAt, ISO8601DateFormatter().date(from: "2026-11-27T03:05:00Z"))
    }

    func testATurnCutByTheTailIsNotTimedFromANote() throws {
        let data = tail([toolResult, note, reply(id: "m9", tokens: 70, blocks: [["type": "text", "text": "On."]])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.tokens, 0, "only part of the turn is in view: no count that could fall")
        XCTAssertNil(live.startedAt)
    }

    func testANoteFirstInTheTailIsNotTheTurnsStart() throws {
        let data = tail([note, reply(id: "m9", tokens: 70, blocks: [["type": "text", "text": "On."]])])
        let live = try XCTUnwrap(ClaudeLiveActivity.read(tail: data))
        XCTAssertEqual(live.tokens, 0)
        XCTAssertNil(live.startedAt, "what it was written behind is cut off")
    }

    func testTokensReadLikeTheTerminal() {
        XCTAssertEqual(ClaudeLiveActivity.tokensText(980), "↓ 980")
        XCTAssertEqual(ClaudeLiveActivity.tokensText(2_340), "↓ 2.3k")
    }
}
