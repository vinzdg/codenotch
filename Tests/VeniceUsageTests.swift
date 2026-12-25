import XCTest
@testable import Codenotch

/// Pinned to the shape `GET /api/v1/api_keys/rate_limits` is documented with.
/// The amounts are synthetic.
final class VeniceUsageTests: XCTestCase {
    private let fixture = #"{"data":{"accessPermitted":true,"apiTier":{"id":"paid","isCharged":true},"balances":{"USD":50.23,"DIEM":100.023,"BUNDLED_CREDITS":25},"nextEpochBegins":"2026-05-07T00:00:00.000Z"}}"#

    private func window(_ json: String) throws -> LimitWindow {
        let windows = try VeniceUsage.windows(from: Data(json.utf8))
        XCTAssertEqual(windows.count, 1)
        return try XCTUnwrap(windows.first)
    }

    func testTheDollarBalanceLeadsWithoutAPercentage() throws {
        let window = try window(fixture)
        XCTAssertEqual(window.id, VeniceUsage.headlineID)
        XCTAssertEqual(window.usedText, "$50.23")
        XCTAssertNil(window.usedFraction)
        XCTAssertTrue(window.prefersUsedText)
        XCTAssertEqual(window.detail, "$50.23 · 100.02 DIEM · 25.00 bundled credits")
        XCTAssertNotNil(window.resetsAt)
    }

    func testDiemTakesTheHeadlineWhenDollarsAreGone() throws {
        let window = try window(#"{"data":{"balances":{"USD":0,"DIEM":12.5}}}"#)
        XCTAssertEqual(window.usedText, "12.50 DIEM")
        XCTAssertNil(window.usedFraction)
    }

    func testAnEmptyAccountFillsTheRing() throws {
        let window = try window(#"{"data":{"balances":{"USD":0,"DIEM":0,"BUNDLED_CREDITS":0}}}"#)
        XCTAssertEqual(window.usedFraction, 1)
        XCTAssertEqual(window.usedText, "$0.00")
    }

    func testTheTierNamesThePlan() {
        XCTAssertEqual(VeniceUsage.tier(from: Data(fixture.utf8)), "Paid")
    }

    func testAShapeWeDoNotKnowIsAnErrorNotAZero() {
        XCTAssertThrowsError(try VeniceUsage.windows(from: Data(#"{"data":{"balances":{}}}"#.utf8)))
        XCTAssertThrowsError(try VeniceUsage.windows(from: Data(#"{"data":{}}"#.utf8)))
        XCTAssertThrowsError(try VeniceUsage.windows(from: Data(#"{"data":{"balances":{"USD":-3}}}"#.utf8)))
    }
}

final class VeniceCredentialsTests: XCTestCase {
    func testTheEnvironmentWinsOverTheKeychain() {
        XCTAssertEqual(VeniceCredentials.loadAPIKey(environment: ["VENICE_API_KEY": " env "],
                                                    keychain: { "kc" }), "env")
    }

    func testABlankEnvironmentFallsBackToTheKeychain() {
        XCTAssertEqual(VeniceCredentials.loadAPIKey(environment: ["VENICE_API_KEY": " "],
                                                    keychain: { "kc" }), "kc")
    }

    func testNoKeyAnywhereIsNil() {
        XCTAssertNil(VeniceCredentials.loadAPIKey(environment: [:], keychain: { nil }))
    }
}

@MainActor
final class VeniceProviderTests: XCTestCase {
    private func provider(key: String?) -> VeniceProvider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VeniceEndpoint.self]
        return VeniceProvider(session: URLSession(configuration: config), loadAPIKey: { key })
    }

    func testAKeyReadsTheBalanceAsOfficial() async throws {
        VeniceEndpoint.reset(status: 200, body: #"{"data":{"apiTier":{"id":"paid"},"balances":{"USD":7.5}}}"#)
        let snapshot = try await provider(key: "vk").fetchSnapshot()
        XCTAssertEqual(snapshot.id, "venice")
        XCTAssertEqual(snapshot.fidelity, .official)
        XCTAssertEqual(snapshot.plan, "Paid")
        XCTAssertEqual(snapshot.windows.first?.usedText, "$7.50")
        XCTAssertEqual(VeniceEndpoint.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer vk")
    }

    func testNoKeyNeedsAuthWithoutAnyRequest() async {
        VeniceEndpoint.reset(status: 200, body: "{}")
        do {
            _ = try await provider(key: nil).fetchSnapshot()
            XCTFail("expected needsAuth")
        } catch UsageProviderError.needsAuth {
            XCTAssertNil(VeniceEndpoint.lastRequest)
        } catch { XCTFail("expected needsAuth, got \(error)") }
    }

    func testARefusedKeyNeedsAuth() async {
        for status in [401, 403] {
            VeniceEndpoint.reset(status: status, body: "{}")
            do {
                _ = try await provider(key: "vk").fetchSnapshot()
                XCTFail("expected needsAuth for \(status)")
            } catch UsageProviderError.needsAuth {
            } catch { XCTFail("expected needsAuth, got \(error)") }
        }
    }

    func testAThrottledKeyBacksOff() async {
        VeniceEndpoint.reset(status: 429, body: "{}")
        do {
            _ = try await provider(key: "vk").fetchSnapshot()
            XCTFail("expected rateLimited")
        } catch UsageProviderError.rateLimited(let retryAfter) {
            XCTAssertGreaterThanOrEqual(retryAfter, 60)
        } catch { XCTFail("expected rateLimited, got \(error)") }
    }
}

private final class VeniceEndpoint: URLProtocol {
    private static let lock = NSLock()
    private static var reply = (status: 200, body: "{}")
    private static var recorded: URLRequest?
    static var lastRequest: URLRequest? { lock.withLock { recorded } }

    static func reset(status: Int, body: String) {
        lock.withLock { reply = (status, body); recorded = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock { () -> (status: Int, body: String) in
            Self.recorded = request
            return Self.reply
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
