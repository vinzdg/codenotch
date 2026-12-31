import XCTest
@testable import Codenotch

@MainActor
final class CodexTokenRefresherTests: XCTestCase {
    private func writeAuth(exp: Double, in dir: URL) throws {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
        }
        let jwt = b64(#"{"alg":"none"}"#) + "." + b64(#"{"exp":\#(Int(exp))}"#) + ".sig"
        let auth = #"{"tokens":{"access_token":"\#(jwt)","account_id":"a"}}"#
        try Data(auth.utf8).write(to: dir.appendingPathComponent("auth.json"))
    }

    private func profile(slug: String? = "test", withExp exp: Double?) throws -> CodexProfile {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-refresher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        if let exp {
            try writeAuth(exp: exp, in: dir)
        }
        return CodexProfile(slug: slug, configDirectory: dir)
    }

    func testReadsExpiryFromAccessToken() throws {
        let p = try profile(withExp: 2_000_000_000)
        XCTAssertEqual(CodexTokenRefresher.expiry(of: p), Date(timeIntervalSince1970: 2_000_000_000))
    }

    func testNoFileMeansNoExpiry() throws {
        XCTAssertNil(CodexTokenRefresher.expiry(of: try profile(withExp: nil)))
    }

    func testNeverLaunchesWithoutCLI() async throws {
        let p = try profile(withExp: 1)
        var launched = 0
        let refresher = CodexTokenRefresher(profiles: [p], cli: nil) { _, _, _, _ in
            launched += 1
        }
        await refresher.renewDue()
        XCTAssertEqual(launched, 0)
        XCTAssertEqual(CodexTokenRefresher.expiry(of: p), Date(timeIntervalSince1970: 1))
    }

    func testRenewsDueSecondaryProfileAndSkipsFreshProfile() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let fresh = try profile(slug: nil, withExp: now.timeIntervalSince1970 + 5 * 24 * 60 * 60)
        let due = try profile(slug: "personal", withExp: now.timeIntervalSince1970 + 3600)
        let renewedExp = now.timeIntervalSince1970 + 10 * 24 * 60 * 60

        var renewedProfiles: [CodexProfile] = []
        let refresher = CodexTokenRefresher(
            profiles: [fresh, due],
            cli: URL(fileURLWithPath: "/usr/local/bin/codex")
        ) { _, profile, _, done in
            renewedProfiles.append(profile)
            try? self.writeAuth(exp: renewedExp, in: profile.configDirectory)
            XCTAssertTrue(done())
        }

        await refresher.renewDue(now: now)
        XCTAssertEqual(renewedProfiles, [due])
        XCTAssertEqual(CodexTokenRefresher.expiry(of: due), Date(timeIntervalSince1970: renewedExp))
    }

    func testAttemptsAtMostOncePerExpiryValue() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let due = try profile(slug: "personal", withExp: now.timeIntervalSince1970 + 60)
        var launches = 0
        let refresher = CodexTokenRefresher(
            profiles: [due],
            cli: URL(fileURLWithPath: "/usr/local/bin/codex")
        ) { _, _, _, done in
            launches += 1
            XCTAssertFalse(done())
        }

        await refresher.renewDue(now: now)
        await refresher.renewDue(now: now.addingTimeInterval(3600))
        XCTAssertEqual(launches, 1, "a failed renewal must not retry the same token expiry")
    }

    func testEnvironmentSetsCodexHomeForProfile() throws {
        let secondary = try profile(slug: "personal", withExp: nil)
        let scratch = URL(fileURLWithPath: "/tmp/scratch")
        let env = CodexTokenRefresher.environment(
            for: secondary,
            base: ["PATH": "/usr/bin", "CODEX_HOME": "/tmp/other"],
            scratch: scratch
        )
        XCTAssertEqual(env["CODEX_HOME"], secondary.configDirectory.path)
        XCTAssertEqual(env["PWD"], scratch.path)
    }

    func testStandaloneFindsNodeManagedCodex() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexCLITests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let bin = root.appendingPathComponent(".nvm/versions/node/v22.22.3/bin/codex")
        try FileManager.default.createDirectory(at: bin.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bin.path, contents: Data(),
                                       attributes: [.posixPermissions: 0o755])

        let found = CodexTokenRefresher.standalone(candidates: [], home: root.path)
        XCTAssertEqual(found?.path.contains("v22.22.3"), true)
    }
}
