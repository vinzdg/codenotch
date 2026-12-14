import CryptoKit
import SwiftUI
import XCTest
@testable import Codenotch

@MainActor
final class DroidUsageTests: XCTestCase {
    private var directory: URL!
    private var session: URLSession!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let key = Data((0..<32).map { UInt8($0) })

    /// The shape `GET /api/billing/limits` answered with on a live account,
    /// re-dated around `now`.
    private var limits: String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let five = iso.string(from: now.addingTimeInterval(16_545))
        let week = iso.string(from: now.addingTimeInterval(603_345))
        let month = iso.string(from: now.addingTimeInterval(2_590_545))
        return """
        {"usesTokenRateLimitsBilling":true,"hasActiveSubscription":true,"limits":{"standard":{\
        "fiveHour":{"usedPercent":21,"windowEnd":"\(five)","secondsRemaining":16545},\
        "weekly":{"usedPercent":8,"windowEnd":"\(week)","secondsRemaining":603345},\
        "monthly":{"usedPercent":2,"windowEnd":"\(month)","secondsRemaining":2590545}},\
        "core":{"fiveHour":{"usedPercent":0,"windowEnd":null,"secondsRemaining":null},\
        "weekly":{"usedPercent":0,"windowEnd":null,"secondsRemaining":null},\
        "monthly":{"usedPercent":0,"windowEnd":null,"secondsRemaining":null}}},\
        "overagePreference":"droidCore","canManageOverage":true,"extraUsageBalanceCents":0,"extraUsageAllowed":true}
        """
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("droid-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DroidEndpoint.self]
        session = URLSession(configuration: config)
        DroidEndpoint.reset([])
    }

    override func tearDownWithError() throws {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
        DroidEndpoint.reset([])
    }

    // MARK: - Parsing

    func testStandardWindowsAreReadAsDroidReportsThem() throws {
        let reading = try DroidUsage.reading(from: Data(limits.utf8), now: now)
        XCTAssertEqual(reading.windows.map(\.id), ["fiveHour", "weekly", "monthly"],
                       "Core is not shown while nothing has been spent on it")
        XCTAssertEqual(reading.windows.map(\.usedFraction), [0.21, 0.08, 0.02])
        XCTAssertEqual(reading.windows[0].resetsAt, now.addingTimeInterval(16_545))
        XCTAssertTrue(reading.windows[0].isFiveHour)
        XCTAssertEqual(reading.windows[1].duration, 7 * 86_400)
        XCTAssertNil(reading.windows[2].duration)
        XCTAssertNil(reading.block)
    }

    func testAWindowThatHasNotStartedOrHasRolledOverReadsEmpty() throws {
        let json = """
        {"limits":{"standard":{"fiveHour":{"usedPercent":40,"windowEnd":null},\
        "weekly":{"usedPercent":55,"windowEnd":"2020-01-01T00:00:00.000Z"}}}}
        """
        let windows = try DroidUsage.reading(from: Data(json.utf8), now: now).windows
        XCTAssertEqual(windows.map(\.usedFraction), [0, 0])
        XCTAssertEqual(windows.map(\.resetsAt), [nil, nil])
    }

    func testCoreAppearsOnceItIsBeingSpent() throws {
        let json = limits.replacingOccurrences(
            of: #""core":{"fiveHour":{"usedPercent":0,"windowEnd":null"#,
            with: #""core":{"fiveHour":{"usedPercent":12,"windowEnd":"2030-01-01T00:00:00Z""#)
        let windows = try DroidUsage.reading(from: Data(json.utf8), now: now).windows
        XCTAssertEqual(windows.map(\.id), ["fiveHour", "weekly", "monthly",
                                           "core.fiveHour", "core.weekly", "core.monthly"])
        XCTAssertEqual(windows[3].usedFraction, 0.12)
        XCTAssertEqual(windows[3].group, "Droid Core")
    }

    func testAnExtraUsageBalanceIsShownInMoney() throws {
        let json = limits.replacingOccurrences(of: #""extraUsageBalanceCents":0"#,
                                               with: #""extraUsageBalanceCents":1250"#)
        let extra = try XCTUnwrap(DroidUsage.reading(from: Data(json.utf8), now: now)
            .windows.first { $0.id == "extra" })
        XCTAssertEqual(extra.used, 1250)
        XCTAssertEqual(extra.usedText, "$12.50")
    }

    func testASpentWindowBlocksUntilTheSoonestReset() throws {
        let json = limits
            .replacingOccurrences(of: #""usedPercent":8"#, with: #""usedPercent":100"#)
            .replacingOccurrences(of: #""usedPercent":2,"#, with: #""usedPercent":100,"#)
        let block = try XCTUnwrap(DroidUsage.reading(from: Data(json.utf8), now: now).block)
        XCTAssertEqual(block.reason, "Standard usage limit reached")
        XCTAssertEqual(block.resetsAt, now.addingTimeInterval(603_345), "the week ends before the month")
    }

    func testNoSubscriptionIsNotAnError() {
        XCTAssertThrowsError(try DroidUsage.reading(from: Data(#"{"hasActiveSubscription":false}"#.utf8))) {
            guard case UsageProviderError.nothingMetered = $0 else { return XCTFail("\($0)") }
        }
    }

    func testAnUnreadableAnswerIsABadResponse() {
        for body in ["not json", "{}", #"{"limits":{"standard":{}}}"#] {
            XCTAssertThrowsError(try DroidUsage.reading(from: Data(body.utf8))) {
                guard case UsageProviderError.badResponse = $0 else { return XCTFail("\(body): \($0)") }
            }
        }
    }

    // MARK: - Credentials

    func testTheLoginOpensWithTheCLIsOwnSealingFormat() throws {
        try writeLogin(store: .keyfile)
        let login = try DroidCredentials.load(from: directory) { _ in XCTFail("no keychain for a key file"); return Data() }
        XCTAssertEqual(login.accessToken, token(expiresIn: 3600))
        XCTAssertEqual(login.organizationID, "org_fixture")
        XCTAssertEqual(login.email, "fixture@example.invalid")
        XCTAssertEqual(login.expiresAt, now.addingTimeInterval(3600))
        XCTAssertEqual(login.apiBaseURL.absoluteString, "https://api.factory.ai")
    }

    func testTheSecureStoreWinsAndAsksForItsOwnKeychainAccount() throws {
        try writeLogin(store: .keyfile, organization: "org_keyfile")
        try writeLogin(store: .loginKeychain, organization: "org_secure")
        var asked: [DroidCredentials.Store] = []
        let login = try DroidCredentials.load(from: directory) { store in asked.append(store); return self.key }
        XCTAssertEqual(asked, [.loginKeychain])
        XCTAssertEqual(DroidCredentials.Store.loginKeychain.keychainAccount, "auth-encryption-key-security-cli")
        XCTAssertEqual(login.organizationID, "org_secure")
    }

    func testAWrongKeyIsASignInNotACrash() throws {
        try writeLogin(store: .loginKeychain)
        XCTAssertThrowsError(try DroidCredentials.load(from: directory) { _ in Data(repeating: 7, count: 32) }) {
            guard case UsageProviderError.needsAuth = $0 else { return XCTFail("\($0)") }
        }
    }

    func testAnEULoginGoesToTheEUHost() throws {
        try writeLogin(store: .keyfile, whoami: ["region": "eu"])
        let login = try DroidCredentials.load(from: directory) { _ in Data() }
        XCTAssertEqual(login.apiBaseURL.absoluteString, "https://api.eu.factory.ai")
    }

    // MARK: - Provider

    func testRequestAndSnapshotUseTheFactoryContract() async throws {
        try writeLogin(store: .loginKeychain)
        DroidEndpoint.reset([.http(200, Data(limits.utf8))])
        let snapshot = try await provider().fetchSnapshot()
        XCTAssertEqual(snapshot.id, "droid")
        XCTAssertEqual(snapshot.glyph, .droid)
        XCTAssertEqual(snapshot.fidelity, .official)
        XCTAssertEqual(snapshot.headlineID, "fiveHour")
        XCTAssertEqual(snapshot.weeklyID, "weekly")
        XCTAssertEqual(snapshot.headlineText, "21%")
        let request = try XCTUnwrap(DroidEndpoint.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.factory.ai/api/billing/limits")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token(expiresIn: 3600))")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Factory-Org-Id"), "org_fixture")
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testNoLoginDoesNotTouchTheNetwork() async throws {
        let provider = provider()
        XCTAssertFalse(provider.isVisibleWhenAbsent)
        XCTAssertNil(provider.account())
        do {
            _ = try await provider.fetchSnapshot()
            XCTFail("expected needsAuth")
        } catch UsageProviderError.needsAuth {}
        XCTAssertTrue(DroidEndpoint.requests.isEmpty)
    }

    func testAnExpiredTokenIsLeftForTheCLIToRenew() async throws {
        try writeLogin(store: .loginKeychain, expiresIn: -60)
        do {
            _ = try await provider().fetchSnapshot()
            XCTFail("expected credentialExpired")
        } catch UsageProviderError.credentialExpired {}
        XCTAssertTrue(DroidEndpoint.requests.isEmpty, "the refresh token is never spent here")
    }

    func testTheAccountIsNamedFromTheLastReadWithoutAPrompt() async throws {
        try writeLogin(store: .loginKeychain)
        DroidEndpoint.reset([.http(200, Data(limits.utf8))])
        var reads = 0
        let provider = provider(reader: { _, _ in reads += 1; return self.key })
        XCTAssertNil(provider.account()?.label, "nothing has been decrypted yet")
        XCTAssertEqual(reads, 0, "the settings row must not read the keychain")
        _ = try await provider.fetchSnapshot()
        XCTAssertEqual(provider.account()?.label, "fixture@example.invalid")
        XCTAssertEqual(provider.account()?.source, "Droid")
    }

    func testRefusalsAndRateLimitsMapToHonestStatuses() async throws {
        try writeLogin(store: .loginKeychain)
        DroidEndpoint.reset([.http(401, Data())])
        do { _ = try await provider().fetchSnapshot(); XCTFail("expected needsAuth") }
        catch UsageProviderError.needsAuth {}

        DroidEndpoint.reset([.http(429, Data(), ["Retry-After": "120"])])
        let limited = provider()
        for _ in 0..<2 {
            do { _ = try await limited.fetchSnapshot(); XCTFail("expected rateLimited") }
            catch UsageProviderError.rateLimited(let delay) { XCTAssertEqual(delay, 120, accuracy: 0.1) }
        }
        XCTAssertEqual(DroidEndpoint.requests.count, 1, "a penalty is waited out, not spent on another attempt")
    }

    func testADeniedKeychainReadIsAccessDeniedNotSignedOut() async throws {
        try writeLogin(store: .loginKeychain)
        let provider = provider(reader: { _, _ in throw UsageProviderError.accessDenied })
        do { _ = try await provider.fetchSnapshot(); XCTFail("expected accessDenied") }
        catch UsageProviderError.accessDenied {}
        XCTAssertTrue(ProviderSummary(id: "droid", name: "Droid", glyph: .droid,
                                      account: nil, signIn: .guidance("")).usesKeychain)
    }

    func testTheGlyphAssetRendersAsAMarkNotASquare() throws {
        XCTAssertEqual(ProviderGlyph.droid.assetName, "glyph-droid")
        XCTAssertNotNil(NSImage(named: ProviderGlyph.droid.assetName))
        let renderer = ImageRenderer(content: ProviderGlyphView(glyph: .droid, size: 32).foregroundStyle(.white))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(renderer.nsImage?.tiffRepresentation)))
        var ink = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { ink += 1 }
        }
        let coverage = Double(ink) / Double(bitmap.pixelsWide * bitmap.pixelsHigh)
        XCTAssertGreaterThan(coverage, 0.05)
        XCTAssertLessThan(coverage, 0.85)
    }

    func testLiveDroidUsageWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["CODENOTCH_TEST_DROID_LIVE"] == "1" else {
            throw XCTSkip("Opt-in live check requires a signed-in droid CLI")
        }
        let snapshot = try await DroidProvider().fetchSnapshot()
        XCTAssertEqual(snapshot.status, .ok)
        for window in snapshot.windows {
            print("Droid live \(window.id): \(window.summary), reset \(window.resetsAt?.description ?? "none")")
        }
    }

    // MARK: - Fixtures

    private func provider(reader: @escaping (String, Bool) throws -> Data = { _, _ in Data((0..<32).map { UInt8($0) }) })
        -> DroidProvider {
        let at = now
        return DroidProvider(directory: directory, session: session,
                             keychain: DroidKeychain(refusals: nil, reader: reader), now: { at })
    }

    private func token(expiresIn: TimeInterval) -> String {
        func encode(_ object: [String: Any]) -> String {
            (try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let claims: [String: Any] = ["email": "fixture@example.invalid",
                                     "exp": Int(now.addingTimeInterval(expiresIn).timeIntervalSince1970)]
        return "\(encode(["alg": "RS256"])).\(encode(claims)).signature"
    }

    private func writeLogin(store: DroidCredentials.Store, organization: String = "org_fixture",
                            whoami: [String: Any] = [:], expiresIn: TimeInterval = 3600) throws {
        let record: [String: Any] = ["access_token": token(expiresIn: expiresIn), "refresh_token": "never-read",
                                     "active_organization_id": organization, "whoami": whoami]
        let plain = try JSONSerialization.data(withJSONObject: record)
        let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: iv))
        let sealed = [iv, box.tag, box.ciphertext].map { $0.base64EncodedString() }.joined(separator: ":")
        try sealed.write(to: directory.appendingPathComponent(store.fileName), atomically: true, encoding: .utf8)
        if store == .keyfile {
            try key.base64EncodedString().write(to: directory.appendingPathComponent(DroidCredentials.keyFileName),
                                                atomically: true, encoding: .utf8)
        }
    }
}

private final class DroidEndpoint: URLProtocol {
    enum Reply {
        case http(Int, Data, [String: String] = [:])
    }
    private static let lock = NSLock()
    private static var replies: [Reply] = []
    private static var recorded: [URLRequest] = []
    static var requests: [URLRequest] { lock.withLock { recorded } }

    static func reset(_ values: [Reply]) {
        lock.withLock { replies = values; recorded = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock { () -> Reply? in
            Self.recorded.append(request)
            return Self.replies.isEmpty ? nil : Self.replies.removeFirst()
        }
        switch reply {
        case .http(let status, let data, let headers):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case nil:
            XCTFail("unexpected Droid request")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        }
    }
    override func stopLoading() {}
}
