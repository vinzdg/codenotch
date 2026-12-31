import XCTest
@testable import Codenotch

/// The language server's quota summary covers the groups it serves, which is
/// not the whole account. These are the two shapes, reduced to what matters.
final class AntigravityQuotaCompletionTests: XCTestCase {
    private var savedFamily: String?
    private var savedLimit: String?

    /// The headline follows the stored family and cadence, so these cases pin
    /// the ones they are about rather than read whatever this Mac has chosen.
    override func setUp() {
        super.setUp()
        savedFamily = UserDefaults.standard.string(forKey: "antigravityHeadlineModel")
        savedLimit = UserDefaults.standard.string(forKey: "antigravityHeadlineLimit")
        UserDefaults.standard.set(AntigravityHeadlineModel.gemini.rawValue, forKey: "antigravityHeadlineModel")
        UserDefaults.standard.set(AntigravityHeadlineLimit.automatic.rawValue, forKey: "antigravityHeadlineLimit")
    }

    override func tearDown() {
        if let savedFamily { UserDefaults.standard.set(savedFamily, forKey: "antigravityHeadlineModel") }
        else { UserDefaults.standard.removeObject(forKey: "antigravityHeadlineModel") }
        if let savedLimit { UserDefaults.standard.set(savedLimit, forKey: "antigravityHeadlineLimit") }
        else { UserDefaults.standard.removeObject(forKey: "antigravityHeadlineLimit") }
        super.tearDown()
    }

    /// The language server answers with the third-party group only.
    private let bridgePayload = Data("""
    {
      "response": {
        "groups": [
          {
            "displayName": "Claude and GPT models",
            "buckets": [
              { "bucketId": "3p-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-10-26T22:00:17Z" },
              { "bucketId": "3p-5h", "displayName": "Five Hour Limit Remaining", "window": "5h", "remainingFraction": 1, "resetTime": "2026-10-20T03:00:17Z" }
            ]
          }
        ]
      }
    }
    """.utf8)

    /// Cloud Code PA answers with both groups.
    private let directPayload = Data("""
    {
      "groups": [
        {
          "displayName": "Gemini Models",
          "buckets": [
            { "bucketId": "gemini-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "remainingFraction": 0.9677128, "resetTime": "2026-10-26T20:29:07Z" },
            { "bucketId": "gemini-5h", "displayName": "Five Hour Limit Remaining", "window": "5h", "remainingFraction": 0.88699496, "resetTime": "2026-10-20T01:29:07Z" }
          ]
        },
        {
          "displayName": "Claude and GPT models",
          "buckets": [
            { "bucketId": "3p-weekly", "displayName": "Weekly Limit Remaining", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-10-26T22:04:57Z" },
            { "bucketId": "3p-5h", "displayName": "Five Hour Limit Remaining", "window": "5h", "remainingFraction": 1, "resetTime": "2026-10-20T03:04:57Z" }
          ]
        }
      ]
    }
    """.utf8)

    private func windows(_ payload: Data) -> [LimitWindow] {
        AntigravityProvider.windows(in: payload, now: Date(timeIntervalSince1970: 1788900000))
    }

    /// The server's answer on its own names one group, so a reader who chose
    /// the Gemini family would be shown the other allowance instead.
    func testTheBridgeAnswerOnItsOwnCoversOnlyOneFamily() {
        let bridged = windows(bridgePayload)
        XCTAssertEqual(bridged.map(\.id).sorted(), ["3p-5h", "3p-weekly"])
        XCTAssertEqual(bridged.first?.group, "Claude and GPT models")
    }

    /// The whole account names both.
    func testTheDirectAnswerCoversBothFamilies() {
        let direct = windows(directPayload)
        XCTAssertEqual(direct.map(\.id).sorted(), ["3p-5h", "3p-weekly", "gemini-5h", "gemini-weekly"])
        XCTAssertEqual(direct.first { $0.id == "gemini-5h" }?.group, "Gemini Models")
    }

    /// Union by id, the direct answer winning, so nothing is lost either way.
    func testTheUnionKeepsEveryWindowAndPrefersTheDirectAnswer() {
        let bridged = windows(bridgePayload)
        let direct = windows(directPayload)

        let merged = AntigravityProvider.union(bridged, direct)

        XCTAssertEqual(merged.map(\.id).sorted(), ["3p-5h", "3p-weekly", "gemini-5h", "gemini-weekly"])
        XCTAssertEqual(merged.first { $0.id == "gemini-5h" }?.group, "Gemini Models")
        // The third-party windows survive the union.
        XCTAssertNotNil(merged.first { $0.id == "3p-5h" })
        XCTAssertNotNil(merged.first { $0.id == "3p-weekly" })
    }

    /// The reading a reader of the Gemini family gets once the account is
    /// complete: Google's group, not the third-party one.
    func testAGeminiReaderGetsTheGeminiGroup() {
        let provider = AntigravityProvider(session: URLSession.shared)
        let bridged = windows(bridgePayload)
        let direct = windows(directPayload)

        // The whole account answers the reader of the Gemini family.
        let merged = direct
        let headlineAfter = provider.resolveHeadlineID(for: merged)
        XCTAssertEqual(headlineAfter, "gemini-5h")
        XCTAssertEqual(merged.first { $0.id == headlineAfter }?.group, "Gemini Models")
        XCTAssertEqual(provider.resolveWeeklyID(for: merged), "gemini-weekly")
    }

    /// When the bridge omits the chosen Gemini family and the cached OAuth
    /// token is expired, `completedWindows(_:)` refreshes the token before
    /// calling Cloud Code PA instead of failing and locking out for 30 minutes.
    func testCompletedWindowsRefreshesExpiredOAuthTokenBeforeCallingQuota() async throws {
        CompletionRefreshStub.reset()
        defer { AntigravityCredentials.forgetCached() }

        let expired = AntigravityCredentials(
            accessToken: "ya29.expired",
            expiresAt: Date().addingTimeInterval(-3600),
            authMethod: "consumer",
            projectId: "proj-1",
            email: "dev@example.com",
            refreshToken: "1//refresh-token",
            clientID: "client-id",
            clientSecret: "client-secret",
            tokenURI: "https://oauth2.googleapis.com/token"
        )
        let bridged = windows(bridgePayload)
        let provider = AntigravityProvider(
            session: CompletionRefreshStub.session(),
            cli: nil,
            localQuota: { bridged },
            completionCredentials: { expired }
        )

        let snapshot = try await provider.fetchSnapshot()

        XCTAssertEqual(CompletionRefreshStub.refreshCalls, 1)
        XCTAssertEqual(CompletionRefreshStub.quotaAuthHeaders, ["Bearer ya29.fresh"])
        XCTAssertEqual(snapshot.headlineID, "gemini-5h")
        XCTAssertEqual(snapshot.weeklyID, "gemini-weekly")
        XCTAssertEqual(snapshot.windows.map(\.id).sorted(), ["3p-5h", "3p-weekly", "gemini-5h", "gemini-weekly"])
    }

    func testCompletedWindowsDoesNotCallQuotaWhenExpiredWithoutRefreshToken() async {
        CompletionRefreshStub.reset()

        let expired = AntigravityCredentials(
            accessToken: "ya29.expired",
            expiresAt: Date().addingTimeInterval(-3600),
            authMethod: "consumer"
        )
        let provider = AntigravityProvider(
            session: CompletionRefreshStub.session(),
            cli: nil,
            completionCredentials: { expired }
        )

        let completed = await provider.completedWindows(windows(bridgePayload))
        XCTAssertNil(completed)
        XCTAssertEqual(CompletionRefreshStub.refreshCalls, 0)
        XCTAssertTrue(CompletionRefreshStub.quotaAuthHeaders.isEmpty)
    }
}

private final class CompletionRefreshStub: URLProtocol {
    private static let lock = NSLock()
    private static var _refreshCalls = 0
    private static var _quotaAuthHeaders: [String] = []

    static func reset() {
        lock.lock()
        _refreshCalls = 0
        _quotaAuthHeaders = []
        lock.unlock()
    }

    static var refreshCalls: Int {
        lock.lock(); defer { lock.unlock() }
        return _refreshCalls
    }

    static var quotaAuthHeaders: [String] {
        lock.lock(); defer { lock.unlock() }
        return _quotaAuthHeaders
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CompletionRefreshStub.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        if host == "oauth2.googleapis.com" {
            Self.lock.lock(); Self._refreshCalls += 1; Self.lock.unlock()
            let body = #"{"access_token":"ya29.fresh","expires_in":3600,"token_type":"Bearer"}"#
            let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                           httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        Self.lock.lock(); Self._quotaAuthHeaders.append(auth); Self.lock.unlock()
        guard auth == "Bearer ya29.fresh" else {
            let response = HTTPURLResponse(url: request.url!, statusCode: 401,
                                           httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let body = """
        {"groups":[
          {"displayName":"Gemini Models","buckets":[
            {"bucketId":"gemini-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":0.81},
            {"bucketId":"gemini-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.82}
          ]},
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":1},
            {"bucketId":"3p-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":1}
          ]}
        ]}
        """
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
