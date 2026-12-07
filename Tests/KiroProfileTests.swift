import SQLite3
import XCTest
@testable import Codenotch

/// A second kiro-cli account is a second `HOME`. These pin how such a home is
/// found, named, and handed to the CLI.
final class KiroProfileTests: XCTestCase {
    private func makeHome(_ directories: [String] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KiroProfileTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in directories {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name),
                                                    withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func archive() -> UsageArchive {
        let name = "KiroProfileTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return UsageArchive(defaults: defaults)
    }

    func testDefaultIdentityStaysCompatible() {
        let profile = KiroProfile.default(home: URL(fileURLWithPath: "/Users/test"))
        XCTAssertEqual(profile.id, "kiro")
        XCTAssertEqual(profile.displayName, "Kiro")
        XCTAssertEqual(profile.sourceName, "Kiro CLI")
        XCTAssertEqual(profile.signInCommand, "kiro-cli login")
        XCTAssertTrue(profile.environmentOverrides.isEmpty, "the default account runs exactly as before")
        XCTAssertEqual(KiroProvider(archive: archive()).id, "kiro")
    }

    func testDiscoveryNeedsATokenAndIsAlphabetical() throws {
        let root = try makeHome([".kiro-work", ".kiro-alpha", ".kiro-signedout", ".kiro-", "kiro-plain", ".kiro"])
        try Data().write(to: root.appendingPathComponent(".kiro-file"))
        let signedIn: Set<String> = ["work", "alpha", "file", ""]
        let found = KiroProfile.discover(home: root) { profile in
            signedIn.contains(profile.slug ?? "")
        }
        XCTAssertEqual(found.map(\.id), ["kiro", "kiro-alpha", "kiro-work"])
        XCTAssertEqual(found.map(\.displayName), ["Kiro", "Kiro (alpha)", "Kiro (work)"])
        XCTAssertEqual(found.first?.home.path, root.path)
    }

    func testNoExtraHomesLeavesOnlyTheDefault() throws {
        let root = try makeHome()
        XCTAssertEqual(KiroProfile.discover(home: root) { _ in true }.map(\.id), ["kiro"])
    }

    func testAProfileRunsTheCLIUnderItsOwnHome() throws {
        let root = try makeHome([".kiro-work"])
        let profile = KiroProfile(slug: "work", home: root.appendingPathComponent(".kiro-work"))
        XCTAssertEqual(profile.environmentOverrides, ["HOME": profile.home.path])

        let base = ["HOME": "/Users/me", "KIRO_DATA_DIR": "/elsewhere", "KIRO_API_KEY": "k", "PATH": "/usr/bin"]
        let environment = KiroCLI.environment(base: base, overrides: profile.environmentOverrides)
        XCTAssertEqual(environment["HOME"], profile.home.path)
        // Either of these would send every account back to one login.
        XCTAssertNil(environment["KIRO_DATA_DIR"])
        XCTAssertNil(environment["KIRO_API_KEY"])
        XCTAssertEqual(environment["PATH"], "/usr/bin")
    }

    func testTheDefaultProfileKeepsTheEnvironmentItAlwaysHad() {
        let base = ["HOME": "/Users/me", "KIRO_DATA_DIR": "/custom", "KIRO_API_KEY": "k"]
        let profile = KiroProfile.default(home: URL(fileURLWithPath: "/Users/me"))
        XCTAssertEqual(KiroCLI.environment(base: base, overrides: profile.environmentOverrides), base)
    }

    func testAProfileReadsItsOwnDatabase() throws {
        let root = try makeHome()
        let home = root.appendingPathComponent(".kiro-work")
        let directory = home.appendingPathComponent("Library/Application Support/kiro-cli")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("data.sqlite3")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        sqlite3_exec(db, """
            CREATE TABLE auth_kv(key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO auth_kv VALUES ('kirocli:odic:token', '{"access_token":"work-token"}');
            """, nil, nil, nil)
        sqlite3_close(db)

        let profile = KiroProfile(slug: "work", home: home)
        XCTAssertEqual(profile.database.path, database.path)
        XCTAssertEqual(KiroLimits.loadAccessToken(from: profile.database), "work-token")
        XCTAssertEqual(KiroProfile.discover(home: root).map(\.id), ["kiro", "kiro-work"])
    }

    func testProviderIdentityAndSignInRouteFollowTheProfile() throws {
        let root = try makeHome([".kiro-work"])
        let profile = KiroProfile(slug: "work", home: root.appendingPathComponent(".kiro-work"))
        let provider = KiroProvider(profile: profile, cli: { "" }, archive: archive())
        XCTAssertEqual(provider.id, "kiro-work")
        XCTAssertEqual(provider.displayName, "Kiro (work)")
        guard case .command(let command, name: let name, install: _) = provider.signInRoute else {
            return XCTFail("a second account signs in with a command that names its home")
        }
        XCTAssertEqual(name, "Kiro (work)")
        XCTAssertEqual(command, "HOME='\(profile.home.path)' kiro-cli login")
    }

    func testSignInCommandQuotesApostrophes() {
        let profile = KiroProfile(slug: "o'neil", home: URL(fileURLWithPath: "/Users/a b/.kiro-o'neil"))
        XCTAssertEqual(profile.signInCommand, "HOME='/Users/a b/.kiro-o'\"'\"'neil' kiro-cli login")
    }

    func testSlugRoundTripsThroughTheProviderID() {
        XCTAssertEqual(KiroProfile.slug(fromProviderID: "kiro-work"), "work")
        XCTAssertNil(KiroProfile.slug(fromProviderID: "kiro"))
        XCTAssertNil(KiroProfile.slug(fromProviderID: "kiro-"))
        XCTAssertNil(KiroProfile.slug(fromProviderID: "claude-work"))
    }
}
