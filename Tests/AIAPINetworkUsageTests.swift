import XCTest
@testable import Codenotch

/// Pinned to the shape `GET https://api.aiapi.network/v1/credits` returns.
/// The amounts are synthetic.
final class AIAPINetworkUsageTests: XCTestCase {
    private func windows(_ json: String) throws -> [LimitWindow] {
        try AIAPINetworkUsage.windows(from: Data(json.utf8))
    }

    func testBalanceLeadsWithoutAPercentageAndIncludesTheMonth() throws {
        let windows = try windows(#"{"balance_usd":158.53,"spent_this_month_usd":787.53,"auto_topup":true}"#)
        XCTAssertEqual(windows.count, 2)

        let balance = windows[0]
        XCTAssertEqual(balance.id, AIAPINetworkUsage.headlineID)
        XCTAssertEqual(balance.usedText, "$158.53")
        XCTAssertEqual(balance.detail, "$158.53 · auto top-up on")
        XCTAssertNil(balance.usedFraction)
        XCTAssertTrue(balance.prefersUsedText)

        let spend = windows[1]
        XCTAssertEqual(spend.id, AIAPINetworkUsage.spendID)
        XCTAssertEqual(spend.usedText, "$787.53")
        XCTAssertNil(spend.usedFraction)
    }

    func testAnEmptyAccountFillsTheRing() throws {
        let empty = try XCTUnwrap(windows(#"{"balance_usd":0,"spent_this_month_usd":0,"auto_topup":false}"#).first)
        XCTAssertEqual(empty.usedFraction, 1)
        XCTAssertEqual(empty.detail, "$0.00")

        let overdrawn = try XCTUnwrap(windows(#"{"balance_usd":-0.25}"#).first)
        XCTAssertEqual(overdrawn.usedFraction, 1)
        XCTAssertEqual(overdrawn.usedText, "-$0.25")
    }

    func testAShapeWeDoNotKnowIsAnErrorNotAZero() {
        for json in ["{}", #"{"balance_usd":null}"#, #"{"balance_usd":true}"#, #"{"balance_usd":"12.50"}"#, "[]"] {
            XCTAssertThrowsError(try windows(json), json)
        }
    }

    func testTheMarkMatchesTheProviderGlyph() {
        XCTAssertEqual(ProviderGlyph.aiapiNetwork.rawValue, "aiapi-network")
        XCTAssertEqual(ProviderGlyph.aiapiNetwork.assetName, "glyph-aiapi-network")
        XCTAssertTrue(ProviderGlyph.aiapiNetwork.outline.isEmpty)
        XCTAssertNotNil(NSImage(named: ProviderGlyph.aiapiNetwork.assetName))
    }
}

final class AIAPINetworkCredentialsTests: XCTestCase {
    func testTheEnvironmentWinsOverTheKeychain() {
        XCTAssertEqual(AIAPINetworkCredentials.loadAPIKey(environment: ["AIAPI_NETWORK_API_KEY": " env "],
                                                  keychain: { "kc" }), "env")
    }

    func testABlankEnvironmentFallsBackToTheKeychain() {
        XCTAssertEqual(AIAPINetworkCredentials.loadAPIKey(environment: ["AIAPI_NETWORK_API_KEY": " "],
                                                  keychain: { "kc" }), "kc")
    }

    func testNoKeyAnywhereIsNil() {
        XCTAssertNil(AIAPINetworkCredentials.loadAPIKey(environment: [:], keychain: { nil }))
    }
}

@MainActor
final class AIAPINetworkProviderTests: XCTestCase {
    private func provider(key: String?) -> AIAPINetworkProvider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AIAPINetworkEndpoint.self]
        return AIAPINetworkProvider(session: URLSession(configuration: config), loadAPIKey: { key })
    }

    func testAKeyReadsTheBalanceAsOfficial() async throws {
        AIAPINetworkEndpoint.reset(status: 200, body: #"{"balance_usd":7.5,"spent_this_month_usd":2,"auto_topup":false}"#)
        let snapshot = try await provider(key: "aiapi_test").fetchSnapshot()
        XCTAssertEqual(snapshot.id, "aiapi-network")
        XCTAssertEqual(snapshot.displayName, "AI API")
        XCTAssertEqual(snapshot.glyph, .aiapiNetwork)
        XCTAssertEqual(snapshot.fidelity, .official)
        XCTAssertEqual(snapshot.windows.first?.usedText, "$7.50")
        XCTAssertEqual(snapshot.windows.last?.detail, "$2.00")
        XCTAssertEqual(AIAPINetworkEndpoint.lastRequest?.url, AIAPINetworkUsage.endpoint)
        XCTAssertEqual(AIAPINetworkEndpoint.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer aiapi_test")
    }

    func testNoKeyNeedsAuthWithoutAnyRequest() async {
        AIAPINetworkEndpoint.reset(status: 200, body: "{}")
        do {
            _ = try await provider(key: nil).fetchSnapshot()
            XCTFail("expected needsAuth")
        } catch UsageProviderError.needsAuth {
            XCTAssertNil(AIAPINetworkEndpoint.lastRequest)
        } catch { XCTFail("expected needsAuth, got \(error)") }
    }

    func testARefusedKeyNeedsAuth() async {
        for status in [401, 403] {
            AIAPINetworkEndpoint.reset(status: status, body: "{}")
            do {
                _ = try await provider(key: "aiapi_test").fetchSnapshot()
                XCTFail("expected needsAuth for \(status)")
            } catch UsageProviderError.needsAuth {
            } catch { XCTFail("expected needsAuth, got \(error)") }
        }
    }

    func testASubKeyIsNamedRatherThanCalledSignedOut() async {
        AIAPINetworkEndpoint.reset(status: 403, body: #"{"error":{"type":"permission_error","code":"subkeys_not_allowed","message":"Sub-keys cannot see the account balance."},"request_id":"req_test"}"#)
        do {
            _ = try await provider(key: "aiapi_test").fetchSnapshot()
            XCTFail("expected apiError")
        } catch UsageProviderError.apiError(let message) {
            XCTAssertTrue(message.contains("Sub-keys"))
        } catch { XCTFail("expected apiError, got \(error)") }
    }

    func testAThrottledKeyBacksOff() async {
        AIAPINetworkEndpoint.reset(status: 429, body: "{}", headers: ["Retry-After": "120"])
        do {
            _ = try await provider(key: "aiapi_test").fetchSnapshot()
            XCTFail("expected rateLimited")
        } catch UsageProviderError.rateLimited(let retryAfter) {
            XCTAssertEqual(retryAfter, 120)
        } catch { XCTFail("expected rateLimited, got \(error)") }

        AIAPINetworkEndpoint.reset(status: 429, body: "{}")
        do {
            _ = try await provider(key: "aiapi_test").fetchSnapshot()
            XCTFail("expected rateLimited")
        } catch UsageProviderError.rateLimited(let retryAfter) {
            XCTAssertGreaterThanOrEqual(retryAfter, 60)
        } catch { XCTFail("expected rateLimited, got \(error)") }
    }

    func testAServerErrorIsBadResponse() async {
        AIAPINetworkEndpoint.reset(status: 500, body: "{}")
        do {
            _ = try await provider(key: "aiapi_test").fetchSnapshot()
            XCTFail("expected badResponse")
        } catch UsageProviderError.badResponse(let status) {
            XCTAssertEqual(status, 500)
        } catch { XCTFail("expected badResponse, got \(error)") }
    }
}

private final class AIAPINetworkEndpoint: URLProtocol {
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
