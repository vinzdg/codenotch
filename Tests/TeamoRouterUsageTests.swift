import AppKit
import XCTest
@testable import Codenotch

/// Pinned to the response shapes documented in TeamoRouter's Usage and Billing
/// APIs (`GET /v1/billing/balance` and `GET /v1/billing/costs`). The amounts
/// are synthetic.
final class TeamoRouterUsageTests: XCTestCase {
    private let balanceFixture = #"{"balance":{"value":"85.320000","currency":"USD"}}"#
    private let costsFixture = #"{"start_time":1784044800,"end_time":1784131200,"total_amount":{"value":"1.280000","currency":"USD"},"requests":86}"#

    func testBalanceReadsAsDollarHeadlineWithoutAPercentage() throws {
        let windows = try TeamoRouterUsage.windows(fromBalance: Data(balanceFixture.utf8))
        XCTAssertEqual(windows.count, 1)
        let window = try XCTUnwrap(windows.first)
        XCTAssertEqual(window.id, TeamoRouterUsage.headlineID)
        XCTAssertEqual(window.usedText, "$85.32")
        XCTAssertEqual(window.detail, "$85.32")
        XCTAssertNil(window.usedFraction)
        XCTAssertTrue(window.prefersUsedText)
    }

    func testNumericBalanceValueIsAlsoAccepted() throws {
        let windows = try TeamoRouterUsage.windows(
            fromBalance: Data(#"{"balance":{"value":12.5,"currency":"USD"}}"#.utf8)
        )
        let window = try XCTUnwrap(windows.first)
        XCTAssertEqual(window.usedText, "$12.50")
        XCTAssertNil(window.usedFraction)
    }

    func testAnEmptyBalanceFillsTheRing() throws {
        let windows = try TeamoRouterUsage.windows(
            fromBalance: Data(#"{"balance":{"value":"0.000000","currency":"USD"}}"#.utf8)
        )
        let window = try XCTUnwrap(windows.first)
        XCTAssertEqual(window.usedFraction, 1)
        XCTAssertEqual(window.usedText, "$0.00")
    }

    func testNonUSDCurrenciesFormatWithTheirSymbolOrCode() throws {
        let eur = try XCTUnwrap(TeamoRouterUsage.windows(
            fromBalance: Data(#"{"balance":{"value":"10.5","currency":"EUR"}}"#.utf8)
        ).first)
        XCTAssertEqual(eur.usedText, "€10.50")

        let sgd = try XCTUnwrap(TeamoRouterUsage.windows(
            fromBalance: Data(#"{"balance":{"value":"20","currency":"sgd"}}"#.utf8)
        ).first)
        XCTAssertEqual(sgd.usedText, "SGD 20.00")
    }

    func testCostsAppendsCountOnlySpendWindow() throws {
        let windows = try TeamoRouterUsage.windows(
            fromBalance: Data(balanceFixture.utf8),
            costs: Data(costsFixture.utf8)
        )
        XCTAssertEqual(windows.count, 2)
        let spend = try XCTUnwrap(windows.last)
        XCTAssertEqual(spend.id, TeamoRouterUsage.spendID)
        XCTAssertNil(spend.usedFraction)
        XCTAssertEqual(spend.used, 86)
        XCTAssertEqual(spend.usedText, "$1.28")
        XCTAssertEqual(spend.detail, "$1.28 · 86 requests")
        XCTAssertTrue(spend.prefersUsedText)
    }

    func testSingleRequestUsesSingularUnit() throws {
        let spend = try XCTUnwrap(TeamoRouterUsage.spendWindow(
            from: Data(#"{"total_amount":{"value":"0.05","currency":"USD"},"requests":1}"#.utf8)
        ))
        XCTAssertEqual(spend.detail, "$0.05 · 1 request")
    }

    func testMalformedCostsAreIgnoredRatherThanBreakingBalance() throws {
        let windows = try TeamoRouterUsage.windows(
            fromBalance: Data(balanceFixture.utf8),
            costs: Data(#"{"error":{"code":"invalid_request"}}"#.utf8)
        )
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows.first?.id, TeamoRouterUsage.headlineID)
    }

    func testUnknownOrInvalidBalanceShapesThrow() {
        let badBodies = [
            "{}",
            #"{"balance":{}}"#,
            #"{"balance":{"value":""}}"#,
            #"{"balance":{"value":"-5.00","currency":"USD"}}"#,
            #"{"balance":{"value":-1,"currency":"USD"}}"#,
            #"{"balance":{"value":true,"currency":"USD"}}"#,
            #"{"balance":{"value":"NaN","currency":"USD"}}"#
        ]
        for body in badBodies {
            XCTAssertThrowsError(
                try TeamoRouterUsage.windows(fromBalance: Data(body.utf8)),
                "expected throw for \(body)"
            )
        }
    }

    func testCostsEndpointBuildsThirtyDayUnixRange() throws {
        let now = Date(timeIntervalSince1970: 1_784_131_200)
        let url = TeamoRouterUsage.costsEndpoint(endingAt: now)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(components.host, "api.teamorouter.com")
        XCTAssertEqual(components.path, "/v1/billing/costs")
        XCTAssertEqual(items["end_time"], "1784131200")
        XCTAssertEqual(items["start_time"], String(1_784_131_200 - 30 * 86_400))
    }

    func testGlyphAssetIsBundled() {
        XCTAssertEqual(ProviderGlyph.teamorouter.rawValue, "teamorouter")
        XCTAssertEqual(ProviderGlyph.teamorouter.assetName, "glyph-teamorouter")
        XCTAssertNotNil(NSImage(named: ProviderGlyph.teamorouter.assetName))
    }
}

final class TeamoRouterCredentialsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenotch-teamorouter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func writeFile(_ name: String, contents: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testEnvironmentWinsOverAlternateAndKeychain() {
        let sources = TeamoRouterCredentialSources(
            environment: ["TEAMOROUTER_API_KEY": " sk-teamo-env ", "TEAMO_API_KEY": "sk-teamo-alt"],
            settingsKey: { "sk-teamo-kc" },
            settingsPresent: { true },
            claudeSettingsURL: nil,
            openCodeAuthURL: nil
        )
        XCTAssertEqual(TeamoRouterCredentials.load(sources),
                       .init(key: "sk-teamo-env", source: .environment("TEAMOROUTER_API_KEY")))
        XCTAssertEqual(TeamoRouterCredentials.account(sources)?.source, "TEAMOROUTER_API_KEY")
    }

    func testAlternateEnvironmentKeyIsAccepted() {
        let sources = TeamoRouterCredentialSources(
            environment: ["TEAMOROUTER_API_KEY": "  ", "TEAMO_API_KEY": "sk-teamo-alt"],
            settingsKey: { "sk-teamo-kc" },
            settingsPresent: { true },
            claudeSettingsURL: nil,
            openCodeAuthURL: nil
        )
        XCTAssertEqual(TeamoRouterCredentials.load(sources),
                       .init(key: "sk-teamo-alt", source: .environment("TEAMO_API_KEY")))
        XCTAssertEqual(TeamoRouterCredentials.account(sources)?.source, "TEAMO_API_KEY")
    }

    func testSettingsKeychainWinsOverBorrowedConfigs() throws {
        let claudeURL = try writeFile("claude.json", contents: #"{"env":{"ANTHROPIC_BASE_URL":"https://api.teamorouter.com","ANTHROPIC_AUTH_TOKEN":"sk-teamo-claude"}}"#)
        let sources = TeamoRouterCredentialSources(
            environment: [:],
            settingsKey: { "sk-teamo-kc" },
            settingsPresent: { true },
            claudeSettingsURL: claudeURL,
            openCodeAuthURL: nil
        )
        XCTAssertEqual(TeamoRouterCredentials.load(sources),
                       .init(key: "sk-teamo-kc", source: .settings))
        XCTAssertEqual(TeamoRouterCredentials.account(sources)?.manageURL,
                       URL(string: "https://teamorouter.com/dashboard?tab=api-keys"))
    }

    func testClaudeCodeKeyIsClaimedOnlyForTeamoRouterHost() throws {
        let matching = try writeFile("claude-tr.json", contents: #"{"env":{"ANTHROPIC_BASE_URL":"https://api.teamorouter.com","ANTHROPIC_AUTH_TOKEN":"sk-teamo-cc"}}"#)
        let other = try writeFile("claude-other.json", contents: #"{"env":{"ANTHROPIC_BASE_URL":"https://api.anthropic.com","ANTHROPIC_AUTH_TOKEN":"sk-ant-other"}}"#)
        let spoofed = try writeFile("claude-spoof.json", contents: #"{"env":{"ANTHROPIC_BASE_URL":"https://evilteamorouter.com","ANTHROPIC_AUTH_TOKEN":"sk-teamo-bad"}}"#)

        let matchingSources = TeamoRouterCredentialSources(
            environment: [:], settingsKey: { nil }, settingsPresent: { false },
            claudeSettingsURL: matching, openCodeAuthURL: nil
        )
        XCTAssertEqual(TeamoRouterCredentials.load(matchingSources),
                       .init(key: "sk-teamo-cc", source: .claudeCode))
        XCTAssertEqual(TeamoRouterCredentials.account(matchingSources)?.source, "Claude Code")

        XCTAssertNil(TeamoRouterCredentials.claudeCodeKey(at: other))
        XCTAssertNil(TeamoRouterCredentials.claudeCodeKey(at: spoofed))
    }

    func testOpenCodeKeySupportsStringAndDictionaryEntries() throws {
        let dictURL = try writeFile("opencode-dict.json", contents: #"{"teamorouter":{"apiKey":"sk-teamo-oc"}}"#)
        let strURL = try writeFile("opencode-str.json", contents: #"{"teamorouter":"sk-teamo-direct"}"#)

        let sources = TeamoRouterCredentialSources(
            environment: [:], settingsKey: { nil }, settingsPresent: { false },
            claudeSettingsURL: nil, openCodeAuthURL: dictURL
        )
        XCTAssertEqual(TeamoRouterCredentials.load(sources),
                       .init(key: "sk-teamo-oc", source: .openCode))
        XCTAssertEqual(TeamoRouterCredentials.account(sources)?.source, "OpenCode")
        XCTAssertEqual(TeamoRouterCredentials.openCodeKey(at: strURL), "sk-teamo-direct")
    }

    func testNoKeyAnywhereIsNil() {
        let sources = TeamoRouterCredentialSources(
            environment: [:], settingsKey: { nil }, settingsPresent: { false },
            claudeSettingsURL: nil, openCodeAuthURL: nil
        )
        XCTAssertNil(TeamoRouterCredentials.load(sources))
        XCTAssertNil(TeamoRouterCredentials.account(sources))
    }
}

@MainActor
final class TeamoRouterProviderTests: XCTestCase {
    private func provider(key: String?, onForget: @escaping @Sendable () -> Void = {}) -> TeamoRouterProvider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TeamoRouterEndpoint.self]
        let sources = TeamoRouterCredentialSources(
            environment: [:],
            settingsKey: { key },
            settingsPresent: { key != nil },
            claudeSettingsURL: nil,
            openCodeAuthURL: nil,
            forgetCached: onForget
        )
        return TeamoRouterProvider(
            session: URLSession(configuration: config),
            sources: sources,
            now: { Date(timeIntervalSince1970: 1_784_131_200) }
        )
    }

    func testAKeyReadsOfficialBalanceAndThirtyDaySpend() async throws {
        TeamoRouterEndpoint.reset(routes: [
            "/v1/billing/balance": (200, #"{"balance":{"value":"42.500000","currency":"USD"}}"#, [:]),
            "/v1/billing/costs": (200, #"{"start_time":1781539200,"end_time":1784131200,"total_amount":{"value":"3.400000","currency":"USD"},"requests":12}"#, [:])
        ])

        let snapshot = try await provider(key: "sk-teamo-test").fetchSnapshot()
        XCTAssertEqual(snapshot.id, "teamorouter")
        XCTAssertEqual(snapshot.displayName, "TeamoRouter")
        XCTAssertEqual(snapshot.glyph, .teamorouter)
        XCTAssertEqual(snapshot.fidelity, .official)
        XCTAssertEqual(snapshot.windows.count, 2)
        XCTAssertEqual(snapshot.windows.first?.usedText, "$42.50")
        XCTAssertEqual(snapshot.windows.last?.detail, "$3.40 · 12 requests")

        let requests = TeamoRouterEndpoint.recordedRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.url, TeamoRouterUsage.balanceEndpoint)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-teamo-test")
    }

    func testCostsFailureStillReturnsOfficialBalance() async throws {
        TeamoRouterEndpoint.reset(routes: [
            "/v1/billing/balance": (200, #"{"balance":{"value":"19.000000","currency":"USD"}}"#, [:]),
            "/v1/billing/costs": (500, #"{"error":{"code":"internal_error"}}"#, [:])
        ])

        let snapshot = try await provider(key: "sk-teamo-test").fetchSnapshot()
        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.windows.first?.usedText, "$19.00")
    }

    func testNoKeyNeedsAuthWithoutAnyRequest() async {
        TeamoRouterEndpoint.reset(routes: [:])
        do {
            _ = try await provider(key: nil).fetchSnapshot()
            XCTFail("expected needsAuth")
        } catch UsageProviderError.needsAuth {
            XCTAssertTrue(TeamoRouterEndpoint.recordedRequests.isEmpty)
        } catch {
            XCTFail("expected needsAuth, got \(error)")
        }
    }

    func testARefusedKeyNeedsAuthAndForgetsCache() async {
        for status in [401, 403] {
            let forgot = LockFlag()
            TeamoRouterEndpoint.reset(routes: [
                "/v1/billing/balance": (status, #"{"error":{"code":"invalid_api_key"}}"#, [:])
            ])
            do {
                _ = try await provider(key: "sk-teamo-bad", onForget: { forgot.set() }).fetchSnapshot()
                XCTFail("expected needsAuth for \(status)")
            } catch UsageProviderError.needsAuth {
                XCTAssertTrue(forgot.value)
            } catch {
                XCTFail("expected needsAuth, got \(error)")
            }
        }
    }

    func testAThrottledKeyBacksOff() async {
        TeamoRouterEndpoint.reset(routes: [
            "/v1/billing/balance": (429, "{}", ["Retry-After": "120"])
        ])
        do {
            _ = try await provider(key: "sk-teamo-test").fetchSnapshot()
            XCTFail("expected rateLimited")
        } catch UsageProviderError.rateLimited(let retryAfter) {
            XCTAssertEqual(retryAfter, 120)
        } catch {
            XCTFail("expected rateLimited, got \(error)")
        }

        TeamoRouterEndpoint.reset(routes: [
            "/v1/billing/balance": (429, "{}", [:])
        ])
        do {
            _ = try await provider(key: "sk-teamo-test").fetchSnapshot()
            XCTFail("expected rateLimited")
        } catch UsageProviderError.rateLimited(let retryAfter) {
            XCTAssertGreaterThanOrEqual(retryAfter, 60)
        } catch {
            XCTFail("expected rateLimited, got \(error)")
        }
    }

    func testAServerErrorIsBadResponse() async {
        TeamoRouterEndpoint.reset(routes: [
            "/v1/billing/balance": (500, "{}", [:])
        ])
        do {
            _ = try await provider(key: "sk-teamo-test").fetchSnapshot()
            XCTFail("expected badResponse")
        } catch UsageProviderError.badResponse(let status) {
            XCTAssertEqual(status, 500)
        } catch {
            XCTFail("expected badResponse, got \(error)")
        }
    }
}

private final class LockFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

private final class TeamoRouterEndpoint: URLProtocol {
    typealias Reply = (status: Int, body: String, headers: [String: String])
    private static let lock = NSLock()
    private static var routes: [String: Reply] = [:]
    private static var recorded: [URLRequest] = []

    static var recordedRequests: [URLRequest] { lock.withLock { recorded } }

    static func reset(routes: [String: Reply]) {
        lock.withLock {
            self.routes = routes
            self.recorded = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let reply = Self.lock.withLock { () -> Reply in
            Self.recorded.append(request)
            return Self.routes[path] ?? (404, "{}", [:])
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
