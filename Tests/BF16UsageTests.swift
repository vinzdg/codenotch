import XCTest
@testable import Codenotch

/// Pinned to the shape `GET https://api.bf16.ai/v1/me` returns.
/// The amounts are synthetic.
final class BF16UsageTests: XCTestCase {
    private let fixture = #"{"object":"account","balance":{"available_usd":12.5,"reserved_usd":0.25},"tier":{"id":"L1","name":"Tier 1","max_concurrent_requests":10,"max_input_tokens":null,"requests_per_minute":60},"concurrency":{"limit":10,"in_use":2},"next_tier":{"id":"L2","name":"Tier 2","max_concurrent_requests":30,"top_up_needed_usd":90.0}}"#

    func testBalanceLeadsWithoutAPercentageAndIncludesConcurrency() throws {
        let windows = try BF16Usage.windows(from: Data(fixture.utf8))
        XCTAssertEqual(windows.count, 2)

        let balance = try XCTUnwrap(windows.first)
        XCTAssertEqual(balance.id, BF16Usage.headlineID)
        XCTAssertEqual(balance.usedText, "$12.50")
        XCTAssertNil(balance.usedFraction)
        XCTAssertTrue(balance.prefersUsedText)
        XCTAssertEqual(balance.detail, "$12.50 · $0.25 reserved")

        let concurrency = windows[1]
        XCTAssertEqual(concurrency.id, BF16Usage.concurrencyID)
        XCTAssertNil(concurrency.usedFraction)
        XCTAssertEqual(concurrency.used, 2)
        XCTAssertEqual(concurrency.usedText, "2/10")
        XCTAssertEqual(concurrency.detail, "2 / 10")
    }

    func testZeroReservedOmitsReservedDetail() throws {
        let windows = try BF16Usage.windows(from: Data(#"{"balance":{"available_usd":12.5,"reserved_usd":0}}"#.utf8))
        XCTAssertEqual(windows.count, 1)
        let balance = try XCTUnwrap(windows.first)
        XCTAssertEqual(balance.usedText, "$12.50")
        XCTAssertEqual(balance.detail, "$12.50")
        XCTAssertNil(balance.usedFraction)
    }

    func testAnEmptyAccountFillsTheRing() throws {
        let windows = try BF16Usage.windows(from: Data(#"{"balance":{"available_usd":0,"reserved_usd":0}}"#.utf8))
        let balance = try XCTUnwrap(windows.first)
        XCTAssertEqual(balance.usedFraction, 1)
        XCTAssertEqual(balance.usedText, "$0.00")
        XCTAssertEqual(balance.detail, "$0.00")
    }

    func testTheTierNamesThePlan() {
        XCTAssertEqual(BF16Usage.tier(from: Data(fixture.utf8)), "Tier 1")
        XCTAssertEqual(BF16Usage.tier(from: Data(#"{"tier":{"id":"L2"}}"#.utf8)), "L2")
        XCTAssertNil(BF16Usage.tier(from: Data(#"{"balance":{"available_usd":1}}"#.utf8)))
    }

    func testAShapeWeDoNotKnowIsAnErrorNotAZero() {
        XCTAssertThrowsError(try BF16Usage.windows(from: Data(#"{}"#.utf8)))
        XCTAssertThrowsError(try BF16Usage.windows(from: Data(#"{"balance":{}}"#.utf8)))
        XCTAssertThrowsError(try BF16Usage.windows(from: Data(#"{"balance":{"available_usd":-3}}"#.utf8)))
        XCTAssertThrowsError(try BF16Usage.windows(from: Data(#"{"balance":{"available_usd":true}}"#.utf8)))
        XCTAssertThrowsError(try BF16Usage.windows(from: Data(#"{"balance":{"available_usd":"12.50"}}"#.utf8)))
        XCTAssertThrowsError(try BF16Usage.windows(from: Data(#"{"balance":{"available_usd":12.5,"reserved_usd":-1}}"#.utf8)))
    }

    func testTheMarkMatchesTheProviderGlyph() {
        XCTAssertEqual(ProviderGlyph.bf16.rawValue, "bf16")
        XCTAssertEqual(ProviderGlyph.bf16.assetName, "glyph-bf16")
        XCTAssertTrue(ProviderGlyph.bf16.outline.isEmpty)
        XCTAssertEqual(ProviderGlyph.bf16.opticalScale, 0.97)
    }
}

final class BF16CredentialsTests: XCTestCase {
    func testTheEnvironmentWinsOverTheKeychain() {
        XCTAssertEqual(BF16Credentials.loadAPIKey(environment: ["BF16_API_KEY": " env "],
                                                  keychain: { "kc" }), "env")
    }

    func testABlankEnvironmentFallsBackToTheKeychain() {
        XCTAssertEqual(BF16Credentials.loadAPIKey(environment: ["BF16_API_KEY": " "],
                                                  keychain: { "kc" }), "kc")
    }

    func testNoKeyAnywhereIsNil() {
        XCTAssertNil(BF16Credentials.loadAPIKey(environment: [:], keychain: { nil }))
    }
}

@MainActor
final class BF16ProviderTests: XCTestCase {
    private func provider(key: String?) -> BF16Provider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BF16Endpoint.self]
        return BF16Provider(session: URLSession(configuration: config), loadAPIKey: { key })
    }

    func testAKeyReadsTheBalanceAsOfficial() async throws {
        BF16Endpoint.reset(
            status: 200,
            body: #"{"object":"account","balance":{"available_usd":7.5,"reserved_usd":0},"tier":{"id":"L1","name":"Tier 1"},"concurrency":{"limit":10,"in_use":1}}"#
        )
        let snapshot = try await provider(key: "sk-bf16-v1-test").fetchSnapshot()
        XCTAssertEqual(snapshot.id, "bf16")
        XCTAssertEqual(snapshot.displayName, "bf16.ai")
        XCTAssertEqual(snapshot.glyph, .bf16)
        XCTAssertEqual(snapshot.fidelity, .official)
        XCTAssertEqual(snapshot.plan, "Tier 1")
        XCTAssertEqual(snapshot.windows.first?.usedText, "$7.50")
        XCTAssertEqual(snapshot.windows.last?.detail, "1 / 10")
        XCTAssertEqual(BF16Endpoint.lastRequest?.url, BF16Usage.endpoint)
        XCTAssertEqual(BF16Endpoint.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-bf16-v1-test")
    }

    func testNoKeyNeedsAuthWithoutAnyRequest() async {
        BF16Endpoint.reset(status: 200, body: "{}")
        do {
            _ = try await provider(key: nil).fetchSnapshot()
            XCTFail("expected needsAuth")
        } catch UsageProviderError.needsAuth {
            XCTAssertNil(BF16Endpoint.lastRequest)
        } catch { XCTFail("expected needsAuth, got \(error)") }
    }

    func testARefusedKeyNeedsAuth() async {
        for status in [401, 403] {
            BF16Endpoint.reset(status: status, body: "{}")
            do {
                _ = try await provider(key: "sk-bf16-v1-test").fetchSnapshot()
                XCTFail("expected needsAuth for \(status)")
            } catch UsageProviderError.needsAuth {
            } catch { XCTFail("expected needsAuth, got \(error)") }
        }
    }

    func testAThrottledKeyBacksOff() async {
        BF16Endpoint.reset(status: 429, body: "{}", headers: ["Retry-After": "120"])
        do {
            _ = try await provider(key: "sk-bf16-v1-test").fetchSnapshot()
            XCTFail("expected rateLimited")
        } catch UsageProviderError.rateLimited(let retryAfter) {
            XCTAssertEqual(retryAfter, 120)
        } catch { XCTFail("expected rateLimited, got \(error)") }

        BF16Endpoint.reset(status: 429, body: "{}")
        do {
            _ = try await provider(key: "sk-bf16-v1-test").fetchSnapshot()
            XCTFail("expected rateLimited")
        } catch UsageProviderError.rateLimited(let retryAfter) {
            XCTAssertGreaterThanOrEqual(retryAfter, 60)
        } catch { XCTFail("expected rateLimited, got \(error)") }
    }

    func testAServerErrorIsBadResponse() async {
        BF16Endpoint.reset(status: 500, body: "{}")
        do {
            _ = try await provider(key: "sk-bf16-v1-test").fetchSnapshot()
            XCTFail("expected badResponse")
        } catch UsageProviderError.badResponse(let status) {
            XCTAssertEqual(status, 500)
        } catch { XCTFail("expected badResponse, got \(error)") }
    }
}

private final class BF16Endpoint: URLProtocol {
    private static let lock = NSLock()
    private static var reply = (status: 200, body: "{}", headers: [String: String]())
    private static var recorded: URLRequest?
    static var lastRequest: URLRequest? { lock.withLock { recorded } }

    static func reset(status: Int, body: String, headers: [String: String] = [:]) {
        lock.withLock { reply = (status, body, headers); recorded = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.lock.withLock { () -> (status: Int, body: String, headers: [String: String]) in
            Self.recorded = request
            return Self.reply
        }
        var headers = ["Content-Type": "application/json"]
        for (key, value) in reply.headers { headers[key] = value }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                       headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
