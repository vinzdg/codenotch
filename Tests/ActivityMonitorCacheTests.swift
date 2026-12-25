import SQLite3
import XCTest
@testable import Codenotch

/// Issue #661: periodic 1-2s activity monitors must skip re-opening unchanged
/// SQLite databases and re-reading unchanged transcript/plugin files while
/// preserving mtime/WAL invalidation, staleness expiry, and liveness checks.
@MainActor
final class ActivityMonitorCacheTests: XCTestCase {
    private var dir: URL!
    private let epoch = Date(timeIntervalSince1970: 1_788_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodenotchActivityCache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func setMtime(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func overwriteInPlace(_ data: Data, at url: URL, preservingMtime date: Date) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
        try handle.synchronize()
        try setMtime(date, of: url)
    }

    private func execSQL(_ sql: String, at url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "sqlite error \(rc)"
            sqlite3_free(err)
            XCTFail(msg)
        }
    }

    // MARK: - AntigravityActivityMonitor

    func testAntigravityCacheSkipsUnchangedTranscriptAndRescansOnMtimeChange() throws {
        let root = dir.appendingPathComponent("antigravity-cli/brain")
        let logs = root.appendingPathComponent("conv-1/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let transcript = logs.appendingPathComponent("transcript.jsonl")

        // Equal-length busy vs finished transcripts so in-place overwrite keeps size identical.
        let busyLine = #"{"type":"USER_INPUT","pad":"12345678901234567890"}"# + "\n"
        let doneLine = #"{"type":"PLANNER_RESPONSE","tool_calls":[]}"# + "       \n"
        XCTAssertEqual(busyLine.utf8.count, doneLine.utf8.count)

        try Data(busyLine.utf8).write(to: transcript)
        try setMtime(epoch, of: transcript)

        let cache = AntigravityActivityCache()
        let now = epoch.addingTimeInterval(20)
        let first = AntigravityActivityMonitor.read(root: root, staleAfter: 45, now: now, cache: cache)
        XCTAssertEqual(first.first?.state, .busy)

        // Mutate in place with identical (inode, mtime, size): cache must hold.
        try overwriteInPlace(Data(doneLine.utf8), at: transcript, preservingMtime: epoch)
        let cached = AntigravityActivityMonitor.read(root: root, staleAfter: 45, now: now, cache: cache)
        XCTAssertEqual(cached.first?.state, .busy,
                       "same (inode, mtime, size) must serve parsed tail from cache without re-reading")

        // Advancing mtime must invalidate the cache and pick up the finished turn.
        let later = epoch.addingTimeInterval(1)
        try setMtime(later, of: transcript)
        let refreshed = AntigravityActivityMonitor.read(root: root, staleAfter: 45, now: now, cache: cache)
        XCTAssertTrue(refreshed.isEmpty, "finished turn older than 9s must drop once mtime changes")
    }

    // MARK: - CursorActivityMonitor

    func testCursorStoreCacheSkipsUnchangedDatabaseAndStillExpiresStaleSessions() throws {
        let dbURL = dir.appendingPathComponent("state.vscdb")
        let nowMs = Int64(epoch.timeIntervalSince1970 * 1000)
        let headerA = #"{"composerId":"c1","name":"AlphaRun","lastUpdatedAt":\#(nowMs),"unfinishedRunAt":\#(nowMs)}"#
        let headerB = #"{"composerId":"c1","name":"BravoRun","lastUpdatedAt":\#(nowMs),"unfinishedRunAt":\#(nowMs)}"#
        XCTAssertEqual(headerA.count, headerB.count)

        try execSQL("""
            PRAGMA page_size = 4096;
            CREATE TABLE composerHeaders (value TEXT, isSubagent INTEGER, isArchived INTEGER, recency INTEGER);
            INSERT INTO composerHeaders VALUES ('\(headerA)', 0, 0, 1);
            """, at: dbURL)
        try setMtime(epoch, of: dbURL)
        let sizeBefore = try XCTUnwrap(FileStamp.ofFile(atPath: dbURL.path)?.size)

        let cache = CursorStoreCache()
        let now = epoch.addingTimeInterval(5)
        let first = CursorActivityMonitor.read(store: dbURL, cursorLaunchedAt: epoch, staleAfter: 60, now: now, cache: cache)
        XCTAssertEqual(first.map(\.name), ["AlphaRun"])

        // Same-size SQLite update + restored mtime: cache must not re-open SQLite.
        try execSQL("UPDATE composerHeaders SET value = '\(headerB)'", at: dbURL)
        try setMtime(epoch, of: dbURL)
        XCTAssertEqual(FileStamp.ofFile(atPath: dbURL.path)?.size, sizeBefore)

        let cached = CursorActivityMonitor.read(store: dbURL, cursorLaunchedAt: epoch, staleAfter: 60, now: now, cache: cache)
        XCTAssertEqual(cached.map(\.name), ["AlphaRun"],
                       "unchanged (inode, mtime, size) must serve composerHeaders from cache")

        // Time-based staleness expiry still runs in memory without re-opening SQLite.
        let expired = CursorActivityMonitor.read(
            store: dbURL, cursorLaunchedAt: epoch, staleAfter: 60,
            now: epoch.addingTimeInterval(120), cache: cache
        )
        XCTAssertTrue(expired.isEmpty, "cached rows must still expire once past staleAfter")

        // Bumping mtime invalidates the cache and reads the new name.
        try setMtime(epoch.addingTimeInterval(2), of: dbURL)
        let refreshed = CursorActivityMonitor.read(store: dbURL, cursorLaunchedAt: epoch, staleAfter: 60, now: now, cache: cache)
        XCTAssertEqual(refreshed.map(\.name), ["BravoRun"])
    }

    // MARK: - OpenCodeGeminiActivity

    func testOpenCodeGeminiActivityCacheSkipsUnchangedDatabaseAndExpiresInMemory() throws {
        let dbURL = dir.appendingPathComponent("opencode.db")
        let nowMs = Int64(epoch.timeIntervalSince1970 * 1000)
        let msg = #"{"role":"assistant","providerID":"google","time":{"created":\#(nowMs)}}"#

        try execSQL("""
            PRAGMA page_size = 4096;
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, title TEXT, directory TEXT, time_updated INTEGER);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            INSERT INTO session VALUES ('s1', NULL, 't1', '/tmp/projA', \(nowMs));
            INSERT INTO message VALUES ('m1', 's1', \(nowMs), \(nowMs), '\(msg)');
            """, at: dbURL)
        try setMtime(epoch, of: dbURL)
        let sizeBefore = try XCTUnwrap(FileStamp.ofFile(atPath: dbURL.path)?.size)

        let cache = OpenCodeGeminiActivityCache()
        let now = epoch.addingTimeInterval(5)
        let first = OpenCodeGeminiActivity.read(database: dbURL, staleAfter: 45, now: now, cache: cache)
        XCTAssertEqual(first.map(\.detail), ["Working in projA"])

        // Same-size update + restored mtime: cache skips opening/scanning opencode.db.
        try execSQL("UPDATE session SET directory = '/tmp/projB' WHERE id = 's1'", at: dbURL)
        try setMtime(epoch, of: dbURL)
        XCTAssertEqual(FileStamp.ofFile(atPath: dbURL.path)?.size, sizeBefore)

        let cached = OpenCodeGeminiActivity.read(database: dbURL, staleAfter: 45, now: now, cache: cache)
        XCTAssertEqual(cached.map(\.detail), ["Working in projA"])

        // Advancing `now` past `staleAfter` expires the cached entry in memory.
        let expired = OpenCodeGeminiActivity.read(
            database: dbURL, staleAfter: 45, now: epoch.addingTimeInterval(60), cache: cache
        )
        XCTAssertTrue(expired.isEmpty)

        // Bumping mtime rescans and picks up projB.
        try setMtime(epoch.addingTimeInterval(2), of: dbURL)
        let refreshed = OpenCodeGeminiActivity.read(database: dbURL, staleAfter: 45, now: now, cache: cache)
        XCTAssertEqual(refreshed.map(\.detail), ["Working in projB"])
    }

    // MARK: - OpenCodeActivityMonitor

    func testOpenCodeActivityMonitorSkipsUnchangedFileAndChecksLiveness() throws {
        let pluginDir = dir.appendingPathComponent("OpenCode")
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
        let file = pluginDir.appendingPathComponent("inst1.json")
        let ts = epoch.timeIntervalSince1970 * 1000

        let instanceID = "11111111-2222-3333-4444-555555555555"
        func payload(title: String) -> Data {
            Data("""
            {"version":1,"instanceID":"\(instanceID)","pid":4242,"startedAt":\(Int64(ts)),"sequence":0,"sessions":[{"sessionID":"s1","title":"\(title)","providerID":"opencode","modelID":"m1","state":"busy","since":\(Int64(ts))}],"events":[]}
            """.utf8)
        }
        let dataA = payload(title: "Alpha")
        let dataB = payload(title: "Bravo")
        XCTAssertEqual(dataA.count, dataB.count)
        try dataA.write(to: file)
        try setMtime(epoch, of: file)

        var alive = true
        let monitor = OpenCodeActivityMonitor(
            providerID: "opencode",
            directory: pluginDir,
            beganAt: epoch.addingTimeInterval(-10),
            isAlive: { _, _ in alive }
        )

        monitor.rescan()
        XCTAssertEqual(monitor.sessions.map(\.name), ["Alpha"])

        // Mutate in place with identical (inode, mtime, size): monitor must not re-read disk.
        try overwriteInPlace(dataB, at: file, preservingMtime: epoch)
        monitor.rescan()
        XCTAssertEqual(monitor.sessions.map(\.name), ["Alpha"],
                       "unchanged plugin JSON must be served from decoded cache")

        // Process death is still detected on the next tick without touching disk.
        alive = false
        monitor.rescan()
        XCTAssertTrue(monitor.sessions.isEmpty)

        // Revive + bump mtime: monitor re-reads and sees Bravo.
        alive = true
        try setMtime(epoch.addingTimeInterval(2), of: file)
        monitor.rescan()
        XCTAssertEqual(monitor.sessions.map(\.name), ["Bravo"])
    }
}
