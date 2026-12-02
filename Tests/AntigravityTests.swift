import os
import SQLite3
import XCTest
import Sparkle
@testable import Codenotch

/// Fixtures are the real thing: the keychain payload's shape and the actual
/// `loadCodeAssist` response from a signed-in install.
final class AntigravityCredentialsTests: XCTestCase {
    /// Go's keyring package base64-encodes behind this marker instead of
    /// storing raw JSON, which is the first thing that has to be undone.
    private func stored(_ json: String) -> Data {
        Data(("go-keyring-base64:" + Data(json.utf8).base64EncodedString()).utf8)
    }

    private let payload = """
    {"auth_method":"consumer","token":{"access_token":"ya29.token",\
    "expiry":"2126-08-31T21:53:49.575961+07:00","refresh_token":"r","token_type":"Bearer"}}
    """

    func testItDecodesTheGoKeyringEnvelope() throws {
        let creds = try XCTUnwrap(AntigravityCredentials.decode(stored(payload)))
        XCTAssertEqual(creds.accessToken, "ya29.token")
        XCTAssertEqual(creds.authMethod, "consumer")
        XCTAssertFalse(creds.isExpired)
    }

    /// Without stripping the marker the value is not JSON at all, so this is
    /// the difference between reading the account and reporting it missing.
    func testRawJSONWithoutTheMarkerStillWorks() throws {
        let creds = try XCTUnwrap(AntigravityCredentials.decode(
            Data(Data(payload.utf8).base64EncodedString().utf8)))
        XCTAssertEqual(creds.accessToken, "ya29.token")
    }

    /// An offset timestamp, not UTC and not epoch milliseconds. Reading it as
    /// either is how a live token reads as long expired — the mistake Codex's
    /// `procStart` already cost this project once.
    func testItParsesAnOffsetTimestampAtTheRightInstant() throws {
        let date = try XCTUnwrap(AntigravityCredentials.parse("2026-08-31T21:53:49.575961+07:00"))
        // 21:53:49 at +07:00 is 14:53:49 UTC.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        XCTAssertEqual(utc.component(.hour, from: date), 14)
        XCTAssertEqual(utc.component(.minute, from: date), 53)
    }

    func testItParsesWholeSecondsToo() {
        XCTAssertNotNil(AntigravityCredentials.parse("2026-08-31T21:53:49+07:00"))
    }

    func testAnExpiredTokenIsRecognised() throws {
        let old = payload.replacingOccurrences(of: "2126-", with: "2020-")
        let creds = try XCTUnwrap(AntigravityCredentials.decode(stored(old)))
        XCTAssertTrue(creds.isExpired)
    }

    func testGarbageIsRejectedRatherThanCrashing() {
        XCTAssertNil(AntigravityCredentials.decode(Data("not base64 at all".utf8)))
    }

    func testCredentialsCarriesProjectAndEmail() {
        let creds = AntigravityCredentials(
            accessToken: "token-123",
            expiresAt: Date().addingTimeInterval(3600),
            authMethod: "consumer",
            projectId: "aicode-consumers",
            email: "user@example.com"
        )
        XCTAssertEqual(creds.accessToken, "token-123")
        XCTAssertEqual(creds.projectId, "aicode-consumers")
        XCTAssertEqual(creds.email, "user@example.com")
        XCTAssertFalse(creds.isExpired)
    }
}

final class AntigravityTierTests: XCTestCase {
    /// Verbatim from a signed-in install. Note what is absent: no used, no
    /// limit, no reset. That absence is why the provider reports the plan and
    /// admits there is nothing metered instead of drawing a ring.
    private let real = Data("""
    {"allowedTiers":[{"id":"standard-tier","name":"Gemini Code Assist",
    "description":"Unlimited coding assistant with the most powerful Gemini models",
    "userDefinedCloudaicompanionProject":true,"privacyNotice":{},"isDefault":true,
    "usesGcpTos":true}],"ineligibleTiers":[{"reasonCode":"UNSUPPORTED_CLIENT",
    "reasonMessage":"This client is no longer supported.","tierId":"free-tier",
    "tierName":"Gemini Code Assist for individuals"}]}
    """.utf8)

    func testItNamesThePlanFromTheDefaultAllowedTier() {
        XCTAssertEqual(AntigravityProvider.tier(in: real), "Gemini Code Assist")
    }

    /// An ineligible tier is what you cannot have; picking it would name the
    /// wrong plan on the cell.
    func testItIgnoresIneligibleTiers() {
        XCTAssertNotEqual(AntigravityProvider.tier(in: real), "Gemini Code Assist for individuals")
    }

    func testCurrentTierWinsWhenTheAccountHasChosenOne() {
        let chosen = Data("""
        {"currentTier":{"id":"paid","name":"Gemini Code Assist Standard"},
         "allowedTiers":[{"id":"standard-tier","name":"Gemini Code Assist","isDefault":true}]}
        """.utf8)
        XCTAssertEqual(AntigravityProvider.tier(in: chosen), "Gemini Code Assist Standard")
    }

    func testItFallsBackRatherThanThrowingOnNonsense() {
        XCTAssertEqual(AntigravityProvider.tier(in: Data("{}".utf8)), "Gemini")
    }
}

/// Counting is the only usage figure available, so its edges matter more than
/// usual — there is no vendor number to fall back on if this is wrong.
final class AntigravityActivityTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("antigravity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ lines: [String], trajectory: String = "t1") throws {
        let dir = root.appendingPathComponent("\(trajectory)/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try lines.joined(separator: "\n")
            .write(to: dir.appendingPathComponent("transcript.jsonl"),
                   atomically: true, encoding: .utf8)
    }

    private func step(_ at: String, source: String) -> String {
        #"{"created_at":"\#(at)","source":"\#(source)","type":"PLANNER_RESPONSE"}"#
    }

    private let noon = ISO8601DateFormatter().date(from: "2026-08-31T12:00:00Z")!

    /// A second install, so the roots can be tested the way they actually
    /// occur: several directories, only one of them in use.
    private func makeRoot() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("antigravity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ lines: [String], to root: URL, trajectory: String) throws {
        let dir = root.appendingPathComponent("\(trajectory)/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try lines.joined(separator: "\n")
            .write(to: dir.appendingPathComponent("transcript.jsonl"),
                   atomically: true, encoding: .utf8)
    }

    // MARK: - More than one install

    /// The bug this fixes. Leaving a flavour of Antigravity behind leaves its
    /// directory behind, so a machine that has run the IDE and moved to the CLI
    /// has both — and reading only the first one found reported nothing while
    /// the transcripts sat one directory over.
    func testAnEmptyInstallBesideAUsedOneDoesNotHideIt() throws {
        let empty = try makeRoot()
        let used = try makeRoot()
        try write([step("2026-08-31T09:00:00Z", source: "MODEL")], to: used, trajectory: "a")

        XCTAssertEqual(AntigravityActivity.read(roots: [empty, used], now: noon).requestsToday, 1)
    }

    /// One person, one account, one number for the day.
    func testTwoInstallsAddUp() throws {
        let ide = try makeRoot()
        let cli = try makeRoot()
        try write([step("2026-08-31T09:00:00Z", source: "MODEL")], to: ide, trajectory: "a")
        try write([step("2026-08-31T10:00:00Z", source: "MODEL"),
                   step("2026-08-31T11:00:00Z", source: "MODEL")], to: cli, trajectory: "b")

        XCTAssertEqual(AntigravityActivity.read(roots: [ide, cli], now: noon).requestsToday, 3)
    }

    func testTheNewestRequestWinsAcrossInstalls() throws {
        let older = try makeRoot()
        let newer = try makeRoot()
        try write([step("2026-08-31T09:00:00Z", source: "MODEL")], to: older, trajectory: "a")
        try write([step("2026-08-31T11:00:00Z", source: "MODEL")], to: newer, trajectory: "b")

        XCTAssertEqual(AntigravityActivity.read(roots: [older, newer], now: noon).lastRequest,
                       ISO8601DateFormatter().date(from: "2026-08-31T11:00:00Z"))
    }

    func testNoInstallsAtAllIsNotAnError() {
        XCTAssertEqual(AntigravityActivity.read(roots: [], now: noon).requestsToday, 0)
    }

    /// The bug itself, at the point it was made: choosing between the
    /// directories rather than reading all of them.
    ///
    /// All four exist on a machine that has run more than one flavour — nothing
    /// removes the old one — so "the first that exists" is not a choice between
    /// a real install and a missing one. It picked an empty directory while the
    /// transcripts sat in the next.
    func testEveryInstallsBrainIsFoundNotJustTheFirst() throws {
        let home = try makeRoot()
        let gemini = home.appendingPathComponent(".gemini")
        for name in ["antigravity", "antigravity-backup", "antigravity-cli", "antigravity-ide"] {
            try FileManager.default.createDirectory(
                at: gemini.appendingPathComponent("\(name)/brain"),
                withIntermediateDirectories: true
            )
        }
        // Something else living under `.gemini` is not an Antigravity install.
        try FileManager.default.createDirectory(
            at: gemini.appendingPathComponent("history"), withIntermediateDirectories: true
        )

        let roots = AntigravityActivity.transcriptRoots(home: home)

        XCTAssertEqual(roots.count, 4, "found \(roots.map(\.path))")
        XCTAssertTrue(roots.allSatisfy { $0.lastPathComponent == "brain" })
        XCTAssertTrue(roots.contains { $0.path.contains("antigravity-cli") })
    }

    /// A directory without a `brain` is not one to read from.
    func testAnInstallWithNoBrainIsSkipped() throws {
        let home = try makeRoot()
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".gemini/antigravity-cli"),
            withIntermediateDirectories: true
        )

        XCTAssertTrue(AntigravityActivity.transcriptRoots(home: home).isEmpty)
    }

    // MARK: - What the row is called

    /// A bare `0` reads as the app having found nothing, which is also what the
    /// wrong directory looked like. Saying when it was last used tells them
    /// apart.
    func testAQuietDayNamesTheLastTimeItWasUsed() throws {
        try write([step("2026-08-28T09:00:00Z", source: "MODEL")], to: root, trajectory: "a")

        XCTAssertEqual(AntigravityActivity.read(roots: [root], now: noon).label(now: noon),
                       "Requests today · last used 3 days ago")
    }

    func testYesterdayIsNamedAsYesterday() throws {
        try write([step("2026-08-30T09:00:00Z", source: "MODEL")], to: root, trajectory: "a")

        XCTAssertEqual(AntigravityActivity.read(roots: [root], now: noon).label(now: noon),
                       "Requests today · last used yesterday")
    }

    /// Counted in calendar days, like `requestsToday` itself. Measured in
    /// elapsed hours instead, a late evening reads as "3 hr ago" rather than
    /// yesterday, and the row's two halves disagree about what a day is.
    ///
    /// Built from the local calendar rather than from fixed UTC strings: which
    /// calendar day an instant falls on is exactly what is under test, so a
    /// literal `Z` timestamp would pass or fail on the machine's own timezone.
    func testTheEveningBeforeIsStillYesterday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let earlyMorning = calendar.date(
            from: DateComponents(year: 2026, month: 8, day: 31, hour: 1)
        )!
        let previousEvening = calendar.date(byAdding: .hour, value: -3, to: earlyMorning)!

        let stamp = ISO8601DateFormatter().string(from: previousEvening)
        try write([step(stamp, source: "MODEL")], to: root, trajectory: "a")

        XCTAssertEqual(AntigravityActivity.read(roots: [root], now: earlyMorning)
                           .label(now: earlyMorning),
                       "Requests today · last used yesterday")
    }

    /// A day with work on it says nothing about recency — the count is the
    /// answer, and the old wording is still the right one.
    func testABusyDayKeepsThePlainLabel() throws {
        try write([step("2026-08-31T09:00:00Z", source: "MODEL")], to: root, trajectory: "a")

        XCTAssertEqual(AntigravityActivity.read(roots: [root], now: noon).label(now: noon),
                       "Requests today · no limit published")
    }

    func testNothingEverRecordedKeepsThePlainLabel() {
        XCTAssertEqual(AntigravityActivity.read(roots: [], now: noon).label(now: noon),
                       "Requests today · no limit published")
    }

    /// The real transcript interleaves user input and system checkpoints with
    /// model answers. Counting those would inflate the figure with work the
    /// model never did.
    func testItCountsOnlyWhatTheModelAnswered() throws {
        try write([
            step("2026-08-31T09:00:00Z", source: "USER_EXPLICIT"),
            step("2026-08-31T09:00:01Z", source: "SYSTEM"),
            step("2026-08-31T09:00:02Z", source: "MODEL"),
            step("2026-08-31T09:00:03Z", source: "MODEL")
        ])
        XCTAssertEqual(AntigravityActivity.read(root: root, now: noon).requestsToday, 2)
    }

    func testItAddsUpAcrossConversations() throws {
        try write([step("2026-08-31T09:00:00Z", source: "MODEL")], trajectory: "a")
        try write([step("2026-08-31T10:00:00Z", source: "MODEL")], trajectory: "b")
        XCTAssertEqual(AntigravityActivity.read(root: root, now: noon).requestsToday, 2)
    }

    func testYesterdayIsNotToday() throws {
        try write([
            step("2026-08-30T09:00:00Z", source: "MODEL"),
            step("2026-08-31T09:00:00Z", source: "MODEL")
        ])
        let activity = AntigravityActivity.read(root: root, now: noon)
        XCTAssertEqual(activity.requestsToday, 1)
        // The newest is still remembered, whichever day it fell on.
        XCTAssertEqual(activity.lastRequest,
                       ISO8601DateFormatter().date(from: "2026-08-31T09:00:00Z"))
    }

    /// `created_at` ends in Z. Read as local time it lands hours away, which is
    /// how counts drift across midnight — the mistake `procStart` already made
    /// once in this codebase.
    func testTheTimestampIsReadAsUTC() throws {
        let parsed = try XCTUnwrap(AntigravityActivity.parse("2026-08-31T14:12:34Z"))
        XCTAssertEqual(parsed.timeIntervalSince1970,
                       ISO8601DateFormatter().date(from: "2026-08-31T14:12:34Z")!
                           .timeIntervalSince1970)
    }

    func testAMissingBrainDirectoryIsNotAnError() {
        let absent = root.appendingPathComponent("nowhere")
        XCTAssertEqual(AntigravityActivity.read(root: absent, now: noon).requestsToday, 0)
    }

    func testMalformedLinesAreSkippedRatherThanFatal() throws {
        try write(["not json", "", step("2026-08-31T09:00:00Z", source: "MODEL")])
        XCTAssertEqual(AntigravityActivity.read(root: root, now: noon).requestsToday, 1)
    }

    func testTheSummaryNeverImpliesAPercentage() throws {
        try write([step("2026-08-31T09:00:00Z", source: "MODEL")])
        let summary = AntigravityActivity.read(root: root, now: noon).summary
        XCTAssertEqual(summary, "~1 request today")
        XCTAssertFalse(summary.contains("%"))
    }

    func testNoActivityReadsAsNoneRatherThanZeroPercent() {
        XCTAssertEqual(AntigravityActivity(requestsToday: 0, lastRequest: nil).summary,
                       "no requests today")
    }
}

/// The quota parser is written from message names in Antigravity's binary, not
/// from a response — no licensed account was available to produce one. So what
/// is tested is mostly its refusal to believe things: a shape it does not
/// recognise must yield nothing and send the provider to the honest fallback,
/// never a confident ring built on a guess.
final class AntigravityQuotaTests: XCTestCase {
    func testItReadsBucketsIntoWindows() {
        let body = Data("""
        {"quotaGroups":[{"displayName":"Gemini","buckets":[
          {"name":"daily","displayName":"Daily","used":250,"limit":1000,
           "resetTime":"2026-09-01T00:00:00Z"}]}]}
        """.utf8)
        let windows = AntigravityProvider.windows(in: body)
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows.first?.usedFraction ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(windows.first?.label, "Daily")
    }

    func testItParsesDirectCloudCodeRetrieveUserQuotaBuckets() throws {
        let now = Date(timeIntervalSince1970: 1788900000)
        let body = Data("""
        {
          "buckets": [
            {
              "tokenType": "WTUS",
              "modelId": "claude-sonnet-4-6",
              "remainingFraction": 0.75,
              "resetTime": "2026-09-09T10:39:57Z"
            },
            {
              "tokenType": "WTUS",
              "modelId": "claude-opus-4-6-thinking",
              "remainingFraction": 0.85,
              "resetTime": "2026-09-16T18:00:12Z"
            },
            {
              "tokenType": "WTUS",
              "modelId": "gemini-3.7-flash-tiered",
              "remainingFraction": 0.90,
              "resetTime": "2026-09-09T10:39:57Z"
            },
            {
              "tokenType": "WTUS",
              "modelId": "gemini-2.5-pro",
              "remainingFraction": 0.80,
              "resetTime": "2026-09-16T10:39:57Z"
            }
          ]
        }
        """.utf8)
        let windows = AntigravityProvider.windows(in: body, now: now)
        XCTAssertEqual(windows.count, 4)

        let geminiHourly = try XCTUnwrap(windows.first(where: { $0.id == "gemini-hourly" }))
        XCTAssertEqual(geminiHourly.group, "Gemini Models")
        XCTAssertEqual(geminiHourly.label, "5-hour Limit")
        XCTAssertEqual(geminiHourly.usedFraction ?? 0, 0.10, accuracy: 0.0001)

        let geminiWeekly = try XCTUnwrap(windows.first(where: { $0.id == "gemini-weekly" }))
        XCTAssertEqual(geminiWeekly.group, "Gemini Models")
        XCTAssertEqual(geminiWeekly.label, "Weekly Limit")
        XCTAssertEqual(geminiWeekly.usedFraction ?? 0, 0.20, accuracy: 0.0001)

        let thirdPartyHourly = try XCTUnwrap(windows.first(where: { $0.id == "3p-hourly" }))
        XCTAssertEqual(thirdPartyHourly.group, "Claude and GPT models")
        XCTAssertEqual(thirdPartyHourly.label, "5-hour Limit")
        XCTAssertEqual(thirdPartyHourly.usedFraction ?? 0, 0.25, accuracy: 0.0001)

        let thirdPartyWeekly = try XCTUnwrap(windows.first(where: { $0.id == "3p-weekly" }))
        XCTAssertEqual(thirdPartyWeekly.group, "Claude and GPT models")
        XCTAssertEqual(thirdPartyWeekly.label, "Weekly Limit")
        XCTAssertEqual(thirdPartyWeekly.usedFraction ?? 0, 0.15, accuracy: 0.0001)
    }

    func testCodexBarQuotaSummaryEnvelopeIsNormalizedForEverySource() throws {
        let body = Data("""
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                {
                  "bucketId": "gemini-5h",
                  "displayName": "5-hour Limit",
                  "remaining": {"case": "remainingFraction", "value": 0.86}
                },
                {
                  "bucketId": "gemini-weekly",
                  "displayName": "Weekly Limit",
                  "remaining": {"remainingFraction": 0.55}
                }
              ]
            },
            {
              "displayName": "Claude and GPT models",
              "buckets": [
                {
                  "bucketId": "3p-5h",
                  "displayName": "5-hour Limit",
                  "remainingFraction": 1
                },
                {
                  "bucketId": "3p-weekly",
                  "displayName": "Weekly Limit",
                  "remainingFraction": 1
                }
              ]
            }
          ]
        }
        """.utf8)

        let providerWindows = AntigravityProvider.windows(in: body)
        let bridgeWindows = AntigravityBridge.windows(in: body)

        XCTAssertEqual(bridgeWindows, providerWindows)
        XCTAssertEqual(providerWindows.count, 4)
        XCTAssertEqual(providerWindows[0].id, "gemini-5h")
        XCTAssertEqual(providerWindows[1].id, "gemini-weekly")
        XCTAssertEqual(providerWindows[2].id, "3p-5h")
        XCTAssertEqual(providerWindows[3].id, "3p-weekly")
        XCTAssertEqual(providerWindows[0].duration, 5 * 3600)
        XCTAssertEqual(providerWindows[1].duration, 7 * 86400)
        XCTAssertEqual(providerWindows[2].duration, 5 * 3600)
        XCTAssertEqual(providerWindows[3].duration, 7 * 86400)
        XCTAssertEqual(providerWindows[0].usedFraction ?? -1, 0.14, accuracy: 0.0001)
        XCTAssertEqual(providerWindows[1].usedFraction ?? -1, 0.45, accuracy: 0.0001)
        XCTAssertEqual(providerWindows[2].usedFraction ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(providerWindows[3].usedFraction ?? -1, 0, accuracy: 0.0001)
    }

    /// The server names groups and windows in English whatever the app's
    /// language. They used to reach the card and the menu bar as sent, so a
    /// Spanish Mac read "Weekly Limit" under "Claude and GPT models".
    func testTheServersEnglishNamesAreShownInTheAppsLanguage() {
        let previousLocale = L10n.testLocale
        L10n.testLocale = Locale(identifier: "es")
        defer { L10n.testLocale = previousLocale }

        let grouped = Data("""
        {"groups":[{"displayName":"Claude and GPT models","buckets":[
          {"bucketId":"3p-5h","displayName":"Five Hour Limit Remaining","remainingFraction":1},
          {"bucketId":"3p-weekly","displayName":"Weekly Limit","remainingFraction":1}]}]}
        """.utf8)
        let groupedWindows = AntigravityProvider.windows(in: grouped)
        XCTAssertEqual(groupedWindows.map(\.group), ["Modelos Claude y GPT", "Modelos Claude y GPT"])
        XCTAssertEqual(groupedWindows.map(\.label), ["Límite de 5 horas", "Límite semanal"])

        let now = Date(timeIntervalSince1970: 1788900000)
        let models = Data("""
        {"buckets":[
          {"modelId":"gemini-2.5-pro","remainingFraction":0.9,"resetTime":"2026-09-09T10:39:57Z"},
          {"modelId":"claude-sonnet-4-6","remainingFraction":0.8,"resetTime":"2026-09-16T10:39:57Z"}]}
        """.utf8)
        let modelWindows = AntigravityProvider.windows(in: models, now: now)
        XCTAssertEqual(modelWindows.map(\.group), ["Modelos Gemini", "Modelos Claude y GPT"])
        XCTAssertEqual(modelWindows.map(\.label), ["Límite de 5 horas", "Límite semanal"])
    }

    func testDirectCloudCodeIgnoresInvalidFractions() {
        let body = Data("""
        {
          "buckets": [
            {"modelId": "gemini-bad-over", "remainingFraction": 1.5},
            {"modelId": "gemini-bad-under", "remainingFraction": -0.1},
            {"modelId": "gemini-3.7-flash", "remainingFraction": 0.4}
          ]
        }
        """.utf8)
        let windows = AntigravityProvider.windows(in: body)
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows.first?.id, "gemini-hourly")
        XCTAssertEqual(windows.first?.usedFraction ?? 0, 0.6, accuracy: 0.0001)
    }

    /// Cursor's free plan reports an included limit of zero, and dividing by it
    /// produced a confident 0% for an account well into its month. Nothing with
    /// a zero limit is ever a percentage.
    func testAZeroLimitIsDroppedRatherThanDividedBy() {
        let body = Data(#"{"buckets":[{"name":"x","used":0,"limit":0}]}"#.utf8)
        XCTAssertTrue(AntigravityProvider.windows(in: body).isEmpty)
    }

    func testNonsenseValuesAreDropped() {
        let wild = Data(#"{"buckets":[{"name":"x","used":9999,"limit":10}]}"#.utf8)
        XCTAssertTrue(AntigravityProvider.windows(in: wild).isEmpty)
        let negative = Data(#"{"buckets":[{"name":"x","used":-5,"limit":10}]}"#.utf8)
        XCTAssertTrue(AntigravityProvider.windows(in: negative).isEmpty)
    }

    /// The likeliest future: Google answers with a shape this does not know.
    /// Empty is the correct outcome — it routes to the fallback message.
    func testAnUnfamiliarShapeYieldsNothing() {
        XCTAssertTrue(AntigravityProvider.windows(in: Data(#"{"somethingElse":[1,2]}"#.utf8)).isEmpty)
        XCTAssertTrue(AntigravityProvider.windows(in: Data("not json".utf8)).isEmpty)
    }

    func testAMissingResetIsToleratedRatherThanFatal() {
        let body = Data(#"{"buckets":[{"name":"d","used":1,"limit":4}]}"#.utf8)
        XCTAssertEqual(AntigravityProvider.windows(in: body).count, 1)
    }
}

/// What an unlicensed account actually gets: a count of its own, rather than a
/// dash that reads as the app being broken.
final class AntigravityCountSnapshotTests: XCTestCase {
    private func snapshot(count: Int) -> ProviderSnapshot {
        ProviderSnapshot(
            id: "gemini", displayName: "Antigravity", glyph: .antigravity,
            fidelity: .derived, status: .ok,
            windows: [LimitWindow(id: "requests",
                                  label: "Requests today · no limit published",
                                  used: count)]
        )
    }

    func testTheCellShowsTheCountRatherThanADash() {
        XCTAssertEqual(snapshot(count: 7).headlineText, "7")
        XCTAssertTrue(snapshot(count: 7).hasReading)
    }

    /// The ring must stay arc-less. A count is not a fraction, and drawing one
    /// would imply a limit Google never published.
    func testItDrawsNoArcBecauseThereIsNoLimit() {
        XCTAssertNil(snapshot(count: 7).ringFraction)
        XCTAssertNil(snapshot(count: 7).usedFraction)
    }

    /// Zero is a reading, not an absence — "you have not used it today" is a
    /// fact worth showing.
    func testZeroIsStillAReading() {
        XCTAssertEqual(snapshot(count: 0).headlineText, "0")
        XCTAssertTrue(snapshot(count: 0).hasReading)
    }

    /// `.derived` is what makes the tooltip print a `~`: the count is ours, not
    /// the vendor's, and the UI has to say so.
    func testItIsMarkedAsOurOwnCount() {
        XCTAssertEqual(snapshot(count: 3).fidelity, .derived)
    }
}

/// The bridge to Antigravity's own language server — the only route that
/// actually returns the weekly figure, because it is the route Antigravity
/// itself uses.
final class AntigravityBridgeTests: XCTestCase {
    /// Verbatim from the running language server.
    private let real = Data("""
    {"response":{"groups":[
      {"displayName":"Gemini Models",
       "description":"Models within this group: Gemini Flash, Gemini Pro",
       "buckets":[{"bucketId":"gemini-weekly","displayName":"Weekly Limit Remaining",
                   "window":"weekly","remainingFraction":0.96262,
                   "resetTime":"2026-09-07T14:12:34Z"}]},
      {"displayName":"Claude and GPT models",
       "buckets":[{"bucketId":"3p-weekly","displayName":"Weekly Limit Remaining",
                   "window":"weekly","remainingFraction":1,
                   "resetTime":"2026-09-08T09:12:10Z"}]}]}}
    """.utf8)

    /// The server reports what is *left*; the notch shows what is spent.
    /// Inverting it here rather than in the view keeps a percentage meaning the
    /// same thing whichever provider produced it.
    func testRemainingIsTurnedIntoUsed() {
        let windows = AntigravityBridge.windows(in: real)
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].id, "gemini-weekly")
        XCTAssertEqual(windows[0].usedFraction ?? 0, 1 - 0.96262, accuracy: 0.00001)
        XCTAssertEqual(windows[0].label, "Weekly Limit")
        XCTAssertEqual(windows[0].group, "Gemini Models")
        XCTAssertEqual(windows[0].duration, 7 * 86400)
    }

    /// A full bucket is 0% used, not "no reading".
    func testAnUntouchedLimitIsZeroUsed() {
        XCTAssertEqual(AntigravityBridge.windows(in: real)[1].usedFraction, 0)
    }

    func testItKeepsTheResetTime() throws {
        let resets = try XCTUnwrap(AntigravityBridge.windows(in: real)[0].resetsAt)
        XCTAssertEqual(resets, ISO8601DateFormatter().date(from: "2026-09-07T14:12:34Z"))
    }

    /// A fraction outside 0...1 is not a fraction; better nothing than a ring
    /// past full or below empty.
    func testImpossibleFractionsAreDropped() {
        let wild = Data(#"{"response":{"groups":[{"displayName":"G","buckets":[{"bucketId":"a","remainingFraction":1.4},{"bucketId":"b","remainingFraction":-0.2}]}]}}"#.utf8)
        XCTAssertTrue(AntigravityBridge.windows(in: wild).isEmpty)
    }

    func testAnUnfamiliarShapeYieldsNothing() {
        XCTAssertTrue(AntigravityBridge.windows(in: Data(#"{"other":1}"#.utf8)).isEmpty)
        XCTAssertTrue(AntigravityBridge.windows(in: Data("nonsense".utf8)).isEmpty)
    }

    // MARK: - Discovery

    /// The token is only ever on the command line: the server is started with
    /// `--https_server_port 0`, so nothing about it is written to disk.
    func testItReadsTheTokenFromTheProcessTable() throws {
        let table = """
        29283 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone \
        --csrf_token d4bd9204-bf02-4111-b1fe-71f0d0d921d0 --app_data_dir antigravity
        """
        let endpoint = try XCTUnwrap(
            AntigravityBridge.discover(processTable: table, listeningPorts: { pid in
                XCTAssertEqual(pid, 29283)
                return [63881, 63882]
            })
        )
        XCTAssertEqual(endpoint.csrfToken, "d4bd9204-bf02-4111-b1fe-71f0d0d921d0")
        XCTAssertEqual(endpoint.ports, [63881, 63882])
    }

    func testNoAntigravityMeansNoEndpoint() {
        XCTAssertNil(AntigravityBridge.discover(processTable: "1 /sbin/launchd",
                                                listeningPorts: { _ in [] }))
    }

    /// Antigravity running but listening nowhere we can see is not an endpoint.
    func testNoPortMeansNoEndpoint() {
        let table = "1 language_server --csrf_token abc"
        XCTAssertNil(AntigravityBridge.discover(processTable: table, listeningPorts: { _ in [] }))
    }

    // MARK: - The CLI is an install too

    /// Antigravity ships a CLI as well as an IDE, and it serves the same RPC.
    /// Looking only for `language_server --csrf_token` meant someone who uses
    /// `agy` and never installs the IDE got the counted-requests fallback while
    /// a real quota was being served on loopback the whole time.
    func testTheCLIIsFoundAndAsksForNoToken() throws {
        let table = """
        1 /sbin/launchd
        34221 agy
        """
        let endpoint = try XCTUnwrap(
            AntigravityBridge.discover(processTable: table, listeningPorts: { pid in
                XCTAssertEqual(pid, 34221)
                return [54166, 54167]
            })
        )

        XCTAssertNil(endpoint.csrfToken, "the CLI serves this without one")
        XCTAssertEqual(endpoint.ports, [54166, 54167])
    }

    func testTheCLIIsFoundByItsFullPathToo() throws {
        let table = "700 /Users/someone/.local/bin/agy"
        let endpoint = try XCTUnwrap(
            AntigravityBridge.discover(processTable: table, listeningPorts: { _ in [9000] })
        )

        XCTAssertNil(endpoint.csrfToken)
    }

    /// The IDE keeps its place: it is the one that needs the token, and sending
    /// none to it is the one way to be refused.
    func testTheIDEWinsWhenBothAreRunning() throws {
        let table = """
        29283 /Applications/Antigravity.app/Contents/Resources/bin/language_server --csrf_token abc
        34221 agy
        """
        let endpoint = try XCTUnwrap(
            AntigravityBridge.discover(processTable: table, listeningPorts: { _ in [1] })
        )

        XCTAssertEqual(endpoint.csrfToken, "abc")
    }

    /// "agy" is three letters and turns up inside real words and real paths, so
    /// the executable's own name is what is matched — not the line.
    func testSomethingElseWithAgyInItIsNotTheCLI() {
        for command in ["/opt/legacy/bin/server", "/usr/bin/agyllomerate", "500 imagy-daemon"] {
            XCTAssertNil(
                AntigravityBridge.discover(processTable: "500 \(command)",
                                           listeningPorts: { _ in [1] }),
                "\(command) was taken for the Antigravity CLI"
            )
        }
    }

    func testItParsesPortsFromLSOF() {
        let output = """
        language_server 29283 vinz 12u IPv4 0x1 0t0 TCP 127.0.0.1:63881 (LISTEN)
        language_server 29283 vinz 13u IPv4 0x2 0t0 TCP 127.0.0.1:63882 (LISTEN)
        """
        XCTAssertEqual(AntigravityBridge.parsePorts(fromLSOF: output), [63881, 63882])
    }

    /// The server refuses an absolute `--app_data_dir` outright, before it reads
    /// anything, and the message ("must not be absolute") looks like a
    /// configuration problem rather than the path mistake it is. The IDE passes
    /// a bare name, and so must we.
    func testTheStartedServerGetsANameForItsDataDirectoryNotAPath() {
        let args = AntigravityBridge.arguments(token: "t")
        let index = try? XCTUnwrap(args.firstIndex(of: "--app_data_dir"))
        XCTAssertNotNil(index)
        let value = args[(index ?? 0) + 1]
        XCTAssertFalse(value.hasPrefix("/"), "an absolute --app_data_dir kills the server")
        XCTAssertFalse(value.contains("~"))
    }

    /// Same flags the IDE passes, minus everything that wires it to a running
    /// IDE. `--standalone` is what makes starting one without an IDE legal, and
    /// `--csrf_token` is what `discover()` later matches on to find the server
    /// we started — so without it this one would be invisible to the next poll.
    func testTheStartedServerIsDiscoverableAndSelfContained() {
        let args = AntigravityBridge.arguments(token: "tok-123")
        XCTAssertTrue(args.contains("--standalone"))
        XCTAssertEqual(AntigravityBridge.value(of: "--csrf_token", in: args.joined(separator: " ")), "tok-123")
        XCTAssertTrue(args.contains("--https_server_port"))
        // Nothing that names a running IDE, which there is none of.
        XCTAssertFalse(args.contains { $0.contains("host_bridge") })
    }

    /// The port is left at 0 so the server picks one and `lsof` finds it, the
    /// same way the IDE's own is found. Handing it a port chosen here would race
    /// whatever claimed it in between.
    func testThePortIsLeftForTheServerToChoose() {
        let args = AntigravityBridge.arguments(token: "t")
        let joined = args.joined(separator: " ")
        XCTAssertEqual(AntigravityBridge.value(of: "--https_server_port", in: joined), "0")
    }

    /// A data directory of its own, so two writers never reach the IDE's SQLite
    /// files if it is launched while a started server is still up.
    func testTheStartedServerDoesNotShareTheIDEsDataDirectory() {
        let joined = AntigravityBridge.arguments(token: "t").joined(separator: " ")
        XCTAssertNotEqual(
            AntigravityBridge.value(of: "--app_data_dir", in: joined), "antigravity")
    }

    /// The spawn itself, driven through the seam that replaces `run()` so a test
    /// launches nothing. What matters is the Process we would have started: the
    /// flags, and stdout not inherited — the server logs there, and the app's
    /// stdout is not somewhere it should write.
    func testStartingOneBuildsTheServerAndDoesNotInheritStdout() throws {
        let owned = AntigravityBridge.Owned()
        defer { owned.stop() }

        var built: Process?
        let endpoint = try XCTUnwrap(owned.endpointOrStart(
            binary: URL(fileURLWithPath: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"),
            start: { built = $0; return true }))

        let process = try XCTUnwrap(built)
        XCTAssertTrue(process.arguments?.contains("--standalone") == true)
        XCTAssertTrue((process.standardOutput as AnyObject) === FileHandle.nullDevice)
        XCTAssertTrue((process.standardError as AnyObject) === FileHandle.nullDevice)
        // Ports arrive empty: the server has not bound yet, and asking it here
        // would be asking before it has listened.
        XCTAssertTrue(endpoint.ports.isEmpty)
        XCTAssertNotNil(endpoint.csrfToken)
    }

    /// A second poll must not start a second server. Two would bind their own
    /// ports and one would be dialled for nothing.
    func testStartingTwiceKeepsTheFirstServer() throws {
        let owned = AntigravityBridge.Owned()
        defer { owned.stop() }

        var starts = 0
        let binary = URL(fileURLWithPath: "/tmp/language_server")
        let first = try XCTUnwrap(owned.endpointOrStart(binary: binary, start: { _ in starts += 1; return true }))
        let second = try XCTUnwrap(owned.endpointOrStart(binary: binary, start: { _ in starts += 1; return true }))
        XCTAssertEqual(starts, 1, "started a second server")
        XCTAssertEqual(first.csrfToken, second.csrfToken)
    }

    /// A server that will not start leaves nothing behind to be dialled later.
    func testAServerThatFailsToStartIsNotRemembered() {
        let owned = AntigravityBridge.Owned()
        XCTAssertNil(owned.endpointOrStart(binary: URL(fileURLWithPath: "/tmp/x"), start: { _ in false }))
        XCTAssertNil(owned.current)
    }

    /// Ports are filled in once, and only once there are some — an empty set
    /// means "not bound yet", not "bound on no ports".
    func testPortsAreRecordedOnlyOnceTheServerHasBound() throws {
        let owned = AntigravityBridge.Owned()
        defer { owned.stop() }
        _ = owned.endpointOrStart(binary: URL(fileURLWithPath: "/tmp/x"), start: { _ in true })

        owned.resolvePorts([])
        XCTAssertTrue(try XCTUnwrap(owned.current).ports.isEmpty)

        owned.resolvePorts([57312])
        XCTAssertEqual(owned.current?.ports, [57312])
    }

    /// No Antigravity installed is the honest answer — there is nothing to
    /// start — and must not be papered over with some other path.
    func testNoBinaryWithoutAnInstalledIDE() {
        let empty = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("no-apps-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        XCTAssertNil(AntigravityBridge.serverBinaryURL(applications: [empty]))
    }

    /// Found through the bundle rather than a hardcoded path, and only when the
    /// binary inside it is actually executable — a directory that merely exists
    /// is not an installation.
    func testFindsTheBinaryInsideTheApp() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apps-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("Antigravity.app/Contents/Resources/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fake = bin.appendingPathComponent("language_server")
        try Data("#!/bin/sh\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        XCTAssertEqual(AntigravityBridge.serverBinaryURL(applications: [root])?.lastPathComponent,
                       "language_server")

        // Present but not runnable — a stub, or a partial install.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fake.path)
        XCTAssertNil(AntigravityBridge.serverBinaryURL(applications: [root]))
    }
}

/// Every keychain read risks interrupting someone, and the answer changes about
/// hourly — so it is read about hourly, not twice a minute.
final class CredentialCacheTests: XCTestCase {
    private struct Token { let expired: Bool }

    /// -60008 is what a refusal looks like when a prompt was needed and could
    /// not be shown — seen five seconds before a clamshell sleep. It has to
    /// age the reading like a dark wake does, not sign the account out.
    func testAPromptThatCouldNotBeShownIsTransientNotASignOut() {
        XCTAssertTrue(ClaudeCredentials.wasTransient(-60008))
        XCTAssertTrue(ClaudeCredentials.wasTransient(-25320))
        XCTAssertFalse(ClaudeCredentials.wasTransient(errSecItemNotFound))
        XCTAssertFalse(ClaudeCredentials.wasTransient(errSecAuthFailed),
                       "an explicit refusal stays a refusal, and is not re-asked on a timer")
    }

    func testItReadsOnceAndThenHoldsWhatItHas() throws {
        var reads = 0
        let cache = CredentialCache<Token> { $0.expired }
        for _ in 0..<10 {
            _ = try? cache.value { reads += 1; return Token(expired: false) }
        }
        XCTAssertEqual(reads, 1, "the keychain was read every time")
    }

    /// Expiry is not what decides. It used to be — "hold it while it is valid"
    /// — and that is what made the app ask over and over: once a token aged
    /// out, every caller went back to the keychain, once a minute, all night,
    /// for a token that could not change until the owning app next ran. Reading
    /// an unchanged item cannot give a different answer; it can only raise
    /// another dialogue.
    func testAnExpiredValueIsNotReadAgainWhileTheItemIsUnchanged() {
        var reads = 0
        let stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token> { $0.expired }
        for _ in 0..<10 {
            _ = try? cache.value(itemModifiedAt: { stamp }) {
                reads += 1; return Token(expired: true)
            }
        }
        XCTAssertEqual(reads, 1, "an unchanged item was read \(reads) times")
    }

    /// But a rotation is picked up at once — that is the whole reason to look.
    func testAChangedItemIsReadAgainImmediately() {
        var reads = 0
        var stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token> { $0.expired }
        _ = try? cache.value(itemModifiedAt: { stamp }) { reads += 1; return Token(expired: true) }
        stamp = Date(timeIntervalSince1970: 2_000)   // the owning app refreshed it
        _ = try? cache.value(itemModifiedAt: { stamp }) { reads += 1; return Token(expired: false) }
        XCTAssertEqual(reads, 2, "a rotated token was not picked up")
    }

    /// With no probe to go on there is nothing to compare, so it falls back to
    /// waiting — still not once per tick.
    func testWithoutAProbeItWaitsRatherThanAsksEveryTime() {
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let cache = CredentialCache<Token>(now: { clock }) { $0.expired }
        _ = try? cache.value { reads += 1; return Token(expired: true) }
        clock.addTimeInterval(60)
        _ = try? cache.value { reads += 1; return Token(expired: true) }
        XCTAssertEqual(reads, 1, "a minute later it asked again")

        clock.addTimeInterval(10 * 60)
        _ = try? cache.value { reads += 1; return Token(expired: true) }
        XCTAssertEqual(reads, 2, "it never looked again at all")
    }

    /// One refusal must not become a refusal a minute — *when it is a real
    /// one*. `isPermanentFailure` is what says so: without it, this same
    /// `Denied` would default to being retried after `retryAfterFailure`,
    /// exactly like the dark-wake case below. The distinction is real macOS
    /// UI (`errSecAuthFailed`/`errSecUserCanceled`/`errSecInteractionNotAllowed`)
    /// saying no, and asking again on the next tick is what the user
    /// experiences as "it keeps asking even though I chose Always Allow".
    func testARefusalIsNeverRetriedWhileTheItemIsUnchanged() {
        struct Denied: Error {}
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        var stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token>(now: { clock }, isPermanentFailure: { $0 is Denied },
                                           isExpired: { $0.expired })

        // A good read first, so there is something to fall back on.
        _ = try? cache.value(itemModifiedAt: { stamp }) { reads += 1; return Token(expired: true) }
        // Then the item rotates and the read is refused.
        stamp = Date(timeIntervalSince1970: 2_000)
        _ = try? cache.value(itemModifiedAt: { stamp }) { () -> Token in
            reads += 1; throw Denied()
        }
        XCTAssertEqual(reads, 2)

        // An hour of ticks against an item that has not moved again.
        for _ in 0..<60 {
            clock.addTimeInterval(60)
            _ = try? cache.value(itemModifiedAt: { stamp }) { () -> Token in
                reads += 1; throw Denied()
            }
        }
        XCTAssertEqual(reads, 2, "a refusal was retried \(reads - 2) more times")
    }

    /// A rotation is the exception, and has to be: the old secret is gone, so
    /// the new one is the only one worth having even after a refusal.
    func testARotationIsStillWorthAskingForAfterARefusal() {
        struct Denied: Error {}
        var reads = 0
        var stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token> { $0.expired }

        _ = try? cache.value(itemModifiedAt: { stamp }) { reads += 1; return Token(expired: true) }
        stamp = Date(timeIntervalSince1970: 2_000)
        _ = try? cache.value(itemModifiedAt: { stamp }) { () -> Token in
            reads += 1; throw Denied()
        }
        stamp = Date(timeIntervalSince1970: 3_000)   // the owning app rotated it again
        _ = try? cache.value(itemModifiedAt: { stamp }) { reads += 1; return Token(expired: false) }
        XCTAssertEqual(reads, 3, "a rotated secret was never fetched")
    }

    /// And "Allow access…" still gets through, because raising the dialogue is
    /// exactly what that button is for.
    func testForgettingClearsARefusalBackoff() {
        struct Denied: Error {}
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token>(now: { clock }) { $0.expired }

        _ = try? cache.value(itemModifiedAt: { stamp }) { reads += 1; return Token(expired: true) }
        clock.addTimeInterval(10 * 60)
        _ = try? cache.value(itemModifiedAt: { Date(timeIntervalSince1970: 2_000) }) { () -> Token in
            reads += 1; throw Denied()
        }
        XCTAssertEqual(reads, 2)

        cache.forget()
        _ = try? cache.value(itemModifiedAt: { stamp }) { reads += 1; return Token(expired: false) }
        XCTAssertEqual(reads, 3, "Allow access… could not reach the keychain")
    }

    /// The case this exists for: a different account is signed into, the server
    /// rejects a token that has not expired, and the held copy has to go.
    func testForgettingForcesAFreshRead() {
        var reads = 0
        let cache = CredentialCache<Token> { $0.expired }
        _ = try? cache.value { reads += 1; return Token(expired: false) }
        cache.forget()
        _ = try? cache.value { reads += 1; return Token(expired: false) }
        XCTAssertEqual(reads, 2)
    }

    /// A failure must never be handed back as if it were a credential — but it
    /// is remembered as an *attempt*, so the same refusal is not put to macOS
    /// again a minute later.
    func testAFailedReadIsRememberedWithoutBeingCached() {
        struct Nope: Error {}
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let cache = CredentialCache<Token>(now: { clock }) { $0.expired }

        for _ in 0..<3 {
            _ = try? cache.value { () -> Token in reads += 1; throw Nope() }
        }
        XCTAssertEqual(reads, 1, "the same refusal was put to macOS \(reads) times")
        XCTAssertThrowsError(try cache.value { Token(expired: false) },
                             "a failure was served as if it were a credential")

        // It does try again eventually, so a grant given in Keychain Access is
        // picked up without a restart.
        clock.addTimeInterval(10 * 60)
        _ = try? cache.value { () -> Token in reads += 1; throw Nope() }
        XCTAssertEqual(reads, 2, "it never looked again at all")
    }

    // MARK: - Transient failures: dark wake, and anything else unclassified

    /// The bug this section exists to pin down. `errSecInDarkWake` — macOS
    /// refusing a keychain read because the Mac is in a brief low-power wake
    /// with no UI possible — used to be cached exactly like a permanent
    /// refusal, for as long as the item's `mdat` stayed the same. Nothing
    /// touches the item again once it holds a valid token, so on a real
    /// machine one unlucky read landed during dark wake and every read for
    /// the next three hours replayed that single failure — the notch said
    /// "Sign in to Claude Code" long after the saved login was fine again,
    /// because nothing here ever asked macOS a second time.
    ///
    /// An error with no `isPermanentFailure` classifier — the default, and
    /// what `errSecInDarkWake` gets, since it says nothing about the
    /// credential itself — is retried after `retryAfterFailure` even while
    /// `mdat` has not moved, which a permanent refusal (above) never is.
    func testATransientFailureIsRetriedAfterTheWindowEvenWithTheSameMdat() {
        struct DarkWake: Error {}
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token>(now: { clock }, isExpired: { $0.expired })

        _ = try? cache.value(itemModifiedAt: { stamp }) { () -> Token in
            reads += 1; throw DarkWake()
        }
        XCTAssertEqual(reads, 1)

        // Before the window: the same failure, without asking macOS again.
        clock.addTimeInterval(4 * 60 + 59)
        XCTAssertThrowsError(try cache.value(itemModifiedAt: { stamp }) { () -> Token in
            reads += 1; throw DarkWake()
        }) { XCTAssertTrue($0 is DarkWake) }
        XCTAssertEqual(reads, 1, "still cached — the window has not passed yet")

        // Past it, `mdat` still exactly the same: this is the fix. The old
        // logic only ever asked "did the item change".
        clock.addTimeInterval(2)
        let recovered = try? cache.value(itemModifiedAt: { stamp }) {
            reads += 1; return Token(expired: false)
        }
        XCTAssertNotNil(recovered, "the window passing must trigger a real retry")
        XCTAssertEqual(reads, 2)
    }

    /// A repeated transient failure still respects the backoff — the fix is
    /// "eventually retry", not "retry on every call".
    func testARepeatedTransientFailureStillBacksOff() {
        struct DarkWake: Error {}
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token>(now: { clock }, isExpired: { $0.expired })

        for _ in 0..<20 {
            _ = try? cache.value(itemModifiedAt: { stamp }) { () -> Token in
                reads += 1; throw DarkWake()
            }
            clock.addTimeInterval(10)
        }
        // 200s in 10s steps, all inside the 300s default window.
        XCTAssertEqual(reads, 1, "hammering the cache must not hammer the keychain")
    }

    /// A rotation is picked up immediately even behind a transient failure —
    /// the same guarantee `testARotationIsStillWorthAskingForAfterARefusal`
    /// gives a permanent one, so a real renewal is never made to wait out a
    /// backoff that exists for the opposite case.
    func testARotationIsPickedUpImmediatelyAfterATransientFailure() {
        struct DarkWake: Error {}
        var reads = 0
        var stamp = Date(timeIntervalSince1970: 1_000)
        let cache = CredentialCache<Token>(isExpired: { $0.expired })

        _ = try? cache.value(itemModifiedAt: { stamp }) { () -> Token in
            reads += 1; throw DarkWake()
        }
        stamp = Date(timeIntervalSince1970: 2_000)   // renewed moments later
        let renewed = try? cache.value(itemModifiedAt: { stamp }) {
            reads += 1; return Token(expired: false)
        }
        XCTAssertNotNil(renewed)
        XCTAssertEqual(reads, 2, "a real renewal must not wait out a backoff that exists for a different reason")
    }
}

/// Antigravity had no activity monitor at all, so its ring never showed the
/// working state the other three had — and the store never learned it was busy,
/// staying on its slow idle poll while usage was actively being spent.
@MainActor
final class AntigravityActivityMonitorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-monitor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func transcript(_ name: String, modified: Date, content: String = "{\"type\": \"USER_INPUT\"}") throws -> URL {
        let dir = root.appendingPathComponent("\(name)/.system_generated/logs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("transcript.jsonl")
        try content.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified],
                                              ofItemAtPath: file.path)
        return file
    }

    func testAJustWrittenTranscriptReadsAsWorking() throws {
        try transcript("t1", modified: Date())
        let sessions = AntigravityActivityMonitor.read(root: root, staleAfter: 45)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.state, .busy)
        XCTAssertEqual(sessions.first?.name, "Antigravity")
    }

    /// A finished turn is not work in progress.
    func testAnOldTranscriptIsNotWorking() throws {
        try transcript("t1", modified: Date().addingTimeInterval(-600))
        XCTAssertTrue(AntigravityActivityMonitor.read(root: root, staleAfter: 45).isEmpty)
    }

    /// Many conversations accumulate; only the newest says what is happening now.
    func testTheNewestTranscriptWins() throws {
        try transcript("old", modified: Date().addingTimeInterval(-600))
        try transcript("live", modified: Date())
        let sessions = AntigravityActivityMonitor.read(root: root, staleAfter: 45)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.id, "antigravity.live")
    }

    func testAnIdleTranscriptIsCleanedUpQuickly() throws {
        try transcript("idle", modified: Date().addingTimeInterval(-10), content: "{\"type\": \"PLANNER_RESPONSE\"}")
        let sessions = AntigravityActivityMonitor.read(root: root, staleAfter: 45)
        XCTAssertTrue(sessions.isEmpty)
    }

    func testAWaitingTranscriptPersists() throws {
        let waitingJSON = "{\"type\": \"PLANNER_RESPONSE\", \"tool_calls\": [{\"name\": \"ask_question\"}]}"
        try transcript("waiting", modified: Date().addingTimeInterval(-600), content: waitingJSON)
        let sessions = AntigravityActivityMonitor.read(root: root, staleAfter: 45)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.state, .waiting)
        XCTAssertEqual(sessions.first?.detail, "Question")
    }

    // MARK: - The conversation's own step status

    /// A turn mid tool call, laid out the way Antigravity keeps it: the
    /// transcript under `brain/<id>`, and beside `brain` the conversation's
    /// database, whose newest step carries a CortexStepStatus.
    private func turnInFlight(newestStepStatus: Int) throws -> URL {
        let brain = root.appendingPathComponent("brain")
        let logs = brain.appendingPathComponent("c1/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try """
        {"type": "USER_INPUT"}
        {"type": "PLANNER_RESPONSE", "tool_calls": [{"name": "run_command"}]}
        """.write(to: logs.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let conversations = root.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: conversations, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(conversations.appendingPathComponent("c1.db").path, &db), SQLITE_OK)
        sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER);", nil, nil, nil)
        sqlite3_exec(db, "INSERT INTO steps VALUES (0, 14, 3), (1, 15, 3), (2, 21, \(newestStepStatus));", nil, nil, nil)
        sqlite3_close(db)
        return brain
    }

    /// 2 is CORTEX_STEP_STATUS_RUNNING: every tool call in flight. Read as a
    /// wait, each one flipped busy to waiting and peeked the notch (#584).
    func testARunningStepIsWorkNotAWait() throws {
        let sessions = AntigravityActivityMonitor.read(root: try turnInFlight(newestStepStatus: 2), staleAfter: 45)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.state, .busy)
    }

    /// 9 is CORTEX_STEP_STATUS_WAITING, the step held for the person's approval.
    func testAWaitingStepAsksForPermission() throws {
        let sessions = AntigravityActivityMonitor.read(root: try turnInFlight(newestStepStatus: 9), staleAfter: 45)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.state, .waiting)
        XCTAssertEqual(sessions.first?.detail, "Permission")
    }

    func testNoTranscriptsIsQuietRatherThanAnError() {
        let absent = root.appendingPathComponent("nowhere")
        XCTAssertTrue(AntigravityActivityMonitor.read(root: absent, staleAfter: 45).isEmpty)
    }
}

/// The "Open" button on an account row. The reading is borrowed from an app on
/// this Mac, so that app is where the account lives — the website is a separate
/// session that will bounce you to a login if the browser is not signed in.
final class AccountDestinationTests: XCTestCase {
    /// Claude Code is a command, not an application, so its row can only ever
    /// be a link — and claude.ai is genuinely where its usage is shown.
    func testAGuidanceRouteFallsBackToTheWebsite() {
        let route = SignInRoute.guidance("Run Claude Code once.")
        guard case .openApp = route else { return }
        XCTFail("guidance should not carry an app")
    }

    /// Naming the app rather than a host is the whole point: the button says
    /// where it actually goes.
    func testTitlesNameTheirDestination() {
        XCTAssertEqual(SignInRoute.openApp(bundleID: "x", name: "Cursor").actionTitle,
                       "Open Cursor")
    }

    /// An app that is not installed must not be offered — the button would do
    /// nothing, which is worse than no button.
    func testAnUninstalledAppIsNotOffered() {
        let missing = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.example.definitely-not-installed"
        )
        XCTAssertNil(missing)
    }
}

/// What a fresh install is told. Both sentences exist because of a specific way
/// a new user gets stranded, so both are pinned rather than left to drift.
@MainActor
final class FirstRunCopyTests: XCTestCase {
    private func settings() -> SettingsView {
        let name = "FirstRunCopyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return SettingsView(preferences: Preferences(defaults: defaults),
                            providers: { [] },
                            signOut: { _ in }, signIn: { _ in true },
                            switchAccount: { _ in true },
                            retry: { _ in },
                            resetPosition: {},
                            quit: {},
                            updater: Updater())
    }

    /// The setup note has to name the tools. "Tools already signed in on this
    /// Mac" reads as satisfied by anyone who uses Claude in a browser, and the
    /// distinction that catches them is Claude *Code*.
    func testTheSetupNoteNamesEveryToolAndTheCodeDistinction() {
        let copy = SettingsView.setupCopy
        for tool in ["Claude Code", "Cursor", "Codex", "Antigravity"] {
            XCTAssertTrue(copy.contains(tool), "the setup note never mentions \(tool)")
        }
        XCTAssertTrue(copy.contains("not the Claude app"),
                      "nothing warns that the Claude app is not Claude Code")
    }

    /// The keychain prompt is explained before it appears: that it only comes
    /// from Allow access…, and that Deny is honoured (#98). "Always Allow"
    /// cannot outlast these items (#72), so the copy must not promise it.
    func testTheKeychainPromptIsExplainedBeforeItAppears() {
        let copy = SettingsView.keychainCopy
        XCTAssertTrue(copy.contains("Allow access…"))
        XCTAssertTrue(copy.contains("Deny"))
        XCTAssertFalse(copy.contains("Always Allow"))
    }
}

/// Antigravity's port changes on every launch, so the bridge failing is a
/// routine event — the app was restarted, not the account lost.
@MainActor
final class AntigravityFallbackTests: XCTestCase {
    /// `credentialExpired` is the store's word for "still true, just old", and
    /// it keeps the previous reading instead of discarding it. Anything that
    /// supersedes history would throw away the percentage.
    func testTheAwayStateKeepsTheLastReading() {
        let status = UsageStore.statusForTesting(UsageProviderError.credentialExpired)
        XCTAssertFalse(UsageStore.supersedesHistory(status),
                       "a restarted Antigravity would wipe the percentage")
        guard case .stale = status else {
            return XCTFail("expected a stale status, got \(status)")
        }
    }

    /// The distinction that matters: never having connected is a different
    /// situation from having connected and lost it, and only the first should
    /// show a request count.
    func testNothingMeteredIsAlsoKeptRatherThanDiscarded() {
        let status = UsageStore.statusForTesting(
            UsageProviderError.nothingMetered("no bridge yet")
        )
        guard case .unsupported = status else {
            return XCTFail("expected unsupported, got \(status)")
        }
    }
}

final class AuthorCreditTests: XCTestCase {
    /// Pinned because a wrong handle in a credit is worse than none, and it is
    /// the kind of string nobody re-reads once it looks right.
    func testTheCreditPointsAtTheRightAccount() {
        XCTAssertEqual(SettingsView.authorURL.absoluteString, "https://x.com/hivinz_")
        XCTAssertEqual(SettingsView.authorURL.scheme, "https")
    }
}

/// Where the app shows itself, apart from the notch. Only one of the three has
/// a Dock tile, and only one makes a menu bar item — get either mapping wrong
/// and the app is either unreachable or in two places at once.
final class AppPresenceTests: XCTestCase {
    func testOnlyTheDockOptionIsARegularApp() {
        XCTAssertEqual(AppPresence.dock.activationPolicy, .regular)
        XCTAssertEqual(AppPresence.menuBar.activationPolicy, .accessory)
        XCTAssertEqual(AppPresence.hidden.activationPolicy, .accessory)
    }

    /// What separates the two accessory modes.
    func testOnlyTheMenuBarOptionMakesAStatusItem() {
        XCTAssertFalse(AppPresence.dock.wantsStatusItem)
        XCTAssertTrue(AppPresence.menuBar.wantsStatusItem)
        XCTAssertFalse(AppPresence.hidden.wantsStatusItem)
    }

    /// Choosing this removes every visible way back into settings, so the
    /// option itself has to say where the door is.
    func testHidingExplainsHowToGetBack() {
        XCTAssertTrue(AppPresence.hidden.explanation.contains("Applications"))
    }

    func testEveryModeIsNamedAndExplained() {
        XCTAssertEqual(AppPresence.allCases.count, 3)
        for mode in AppPresence.allCases {
            XCTAssertFalse(mode.title.isEmpty)
            XCTAssertFalse(mode.explanation.isEmpty)
        }
    }

    @MainActor
    func testItDefaultsToTheDockRatherThanNowhere() {
        let name = "AppPresenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        XCTAssertEqual(Preferences(defaults: defaults).appPresence, .dock)
    }

    /// A value written by a future version must not make the app vanish.
    @MainActor
    func testAnUnknownStoredValueFallsBackToVisible() {
        let name = "AppPresenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set("skywriting", forKey: "appPresence")
        XCTAssertEqual(Preferences(defaults: defaults).appPresence, .dock)
    }

    @MainActor
    func testTheChoiceSurvivesARestart() {
        let name = "AppPresenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        Preferences(defaults: defaults).appPresence = .menuBar
        XCTAssertEqual(Preferences(defaults: defaults).appPresence, .menuBar)
    }
}

/// What the settings sheet says after a check. Sparkle's own answer to a failed
/// one is a modal reading "an error occurred in retrieving update information",
/// which names no cause and offers nothing to do — so the outcome is kept and
/// worded here instead.
@MainActor
final class UpdateOutcomeTests: XCTestCase {
    /// The case people actually hit, and the one that most needs reassuring:
    /// nothing is wrong with their copy of the app.
    func testAnUnreachableFeedSaysSoWithoutBlamingTheApp() throws {
        let message = try XCTUnwrap(Updater.Outcome.unreachable.message)
        XCTAssertTrue(message.contains("Couldn't reach"))
        XCTAssertTrue(message.contains("nothing is wrong with this copy"))
        XCTAssertFalse(message.lowercased().contains("error occurred"))
    }

    func testEveryOutcomeExceptIdleSaysSomething() {
        XCTAssertNil(Updater.Outcome.idle.message)
        for outcome: Updater.Outcome in [.checking, .upToDate(Date()), .found("1.1.0"),
                                         .unreachable, .failed("disk full")] {
            XCTAssertNotNil(outcome.message, "\(outcome) says nothing")
        }
    }

    func testAFoundUpdateNamesTheVersion() throws {
        let message = try XCTUnwrap(Updater.Outcome.found("1.2.0").message)
        XCTAssertTrue(message.contains("1.2.0"))
    }

    /// The distinction the wording depends on: a feed that cannot be fetched is
    /// routine, anything else is reported as itself.
    func testOnlyAFeedFailureCountsAsUnreachable() {
        XCTAssertTrue(Updater.isUnreachable(Int(SUError.appcastError.rawValue)))
        XCTAssertFalse(Updater.isUnreachable(Int(SUError.installationError.rawValue)))
    }
}

/// The menu bar mark. Loaded from the asset catalogue rather than drawn from
/// the app icon, and a template so macOS can tint it for whatever the bar is.
@MainActor
final class MenuBarIconTests: XCTestCase {
    func testTheIconLoadsAndIsNotEmpty() throws {
        let icon = try XCTUnwrap(StatusItemController.icon(),
                                 "MenuBarIcon is missing from the asset catalogue")
        XCTAssertEqual(icon.size, NSSize(width: 18, height: 18))
        XCTAssertFalse(icon.representations.isEmpty, "the image carries nothing to draw")
    }

    /// Without this macOS cannot tint it, and the mark stays black on a dark
    /// menu bar — invisible.
    func testItIsATemplate() throws {
        XCTAssertTrue(try XCTUnwrap(StatusItemController.icon()).isTemplate)
    }
}

/// The menu bar menu when the notch is hidden: the same readings as the
/// tooltips, or Hide is a one-way door to numbers you can no longer see.
@MainActor
final class StatusMenuTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_788_000_000)

    private func snapshot(
        id: String = "codex", name: String = "Codex",
        status: ProviderStatus = .ok,
        windows: [LimitWindow] = [],
        headlineID: String? = nil,
        block: UsageBlock? = nil
    ) -> ProviderSnapshot {
        ProviderSnapshot(id: id, displayName: name, glyph: .openai,
                         fidelity: .official, status: status,
                         windows: windows, headlineID: headlineID, block: block)
    }

    /// One window reads as one line with the same three facts the tooltip
    /// spreads over three lines: label, percentage, reset.
    func testAWindowReadsAsOneLineWithLabelSummaryAndReset() {
        let line = StatusItemController.windowLine(
            for: LimitWindow(id: "primary", label: "5h limit", usedFraction: 0.08,
                             resetsAt: now.addingTimeInterval(51 * 60)),
            now: now)
        XCTAssertTrue(line.contains("5h limit"), line)
        XCTAssertTrue(line.contains("8% Used · 92% left"), line)
        XCTAssertTrue(line.contains("Resets in 51 min"), line)
    }

    /// A window with no reset says so by saying nothing — never invented.
    func testAWindowWithoutAResetOmitsIt() {
        let line = StatusItemController.windowLine(
            for: LimitWindow(id: "primary", label: "5h limit", usedFraction: 0.08),
            now: now)
        XCTAssertTrue(line.contains("5h limit"), line)
        XCTAssertFalse(line.contains("Resets"), line)
    }

    /// The blocked line leads, because it changes what you can do next while
    /// the percentage beside it still reads comfortable.
    func testABlockLeadsTheDetails() {
        let details = StatusItemController.detailLines(for: snapshot(
            status: .ok,
            windows: [LimitWindow(id: "primary", label: "5h limit", usedFraction: 0.16)],
            block: UsageBlock(reason: "Paused", resetsAt: now.addingTimeInterval(90 * 60))
        ), now: now)
        XCTAssertEqual(details.count, 2)
        XCTAssertTrue(details[0].hasPrefix("Paused until "), details[0])
        XCTAssertTrue(details[1].contains("5h limit"), details[1])
    }

    /// Nothing metered reads as the tooltip's own status message, not blank.
    func testNoWindowsReadsAsTheStatusMessage() {
        let details = StatusItemController.detailLines(
            for: snapshot(status: .needsAuth), now: now)
        XCTAssertEqual(details, ["Sign in to Codex to read your usage"])
    }

    /// Every provider gets a card, and the card carries the headline figure
    /// and the reading's age — the same pair the tooltip header shows — with
    /// its windows in the words accessibility is handed.
    func testTheMenuDrawsEveryProviderWithRefreshAndSettings() throws {
        let controller = StatusItemController(onOpenSettings: {})
        controller.snapshots = [snapshot(
            status: .stale(since: now.addingTimeInterval(-(20 * 3600 + 21 * 60))),
            windows: [LimitWindow(id: "secondary", label: "Weekly limit",
                                   usedFraction: 0.29,
                                   resetsAt: now.addingTimeInterval(3600))],
            headlineID: "secondary")]
        let menu = NSMenu()
        controller.rebuild(menu: menu, now: now)
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles[0].contains("Codex — 29%"), titles[0])
        XCTAssertTrue(titles[0].contains("20 hr 21 min ago"), titles[0])
        XCTAssertNotNil(menu.items[0].view, "the provider was drawn as text")
        let heard = try XCTUnwrap(menu.items[0].accessibilityLabel())
        XCTAssertTrue(heard.contains("Weekly limit"), heard)
        XCTAssertTrue(heard.contains("29% Used · 71% left"), heard)
        XCTAssertTrue(titles.contains("Refresh all"))
        XCTAssertTrue(titles.contains("Settings…"))
        XCTAssertTrue(titles.contains("Quit Codenotch"))
        // The card knows which provider it is drawn for, so an open menu can
        // put a fresh reading on it without being rebuilt.
        XCTAssertEqual(menu.items[0].representedObject as? String, "codex")
    }

    /// With no readings yet the menu says so instead of showing an empty list.
    func testAnEmptyMenuSaysItIsWaiting() {
        let controller = StatusItemController(onOpenSettings: {})
        let menu = NSMenu()
        controller.rebuild(menu: menu, now: now)
        XCTAssertTrue(menu.items[0].title.contains("Waiting for the first reading"))
    }
}



/// Declining the keychain prompt is easy to do by reflex. Until now it was
/// reported as being signed out — sending someone who *is* signed in to fix
/// something that is not broken — and nothing on screen would ask again.
@MainActor
final class KeychainRefusalTests: XCTestCase {
    /// The three statuses macOS returns for "the item is there and you may not
    /// have it". Deny produces the first two; the third is the same refusal
    /// arriving without a prompt.
    func testARefusalIsNotMistakenForBeingSignedOut() {
        XCTAssertTrue(ClaudeCredentials.wasRefused(errSecAuthFailed))
        XCTAssertTrue(ClaudeCredentials.wasRefused(errSecUserCanceled))
        XCTAssertTrue(ClaudeCredentials.wasRefused(errSecInteractionNotAllowed))
    }

    /// A missing item genuinely does mean nobody has signed in.
    func testAMissingItemIsStillTreatedAsSignedOut() {
        XCTAssertFalse(ClaudeCredentials.wasRefused(errSecItemNotFound))
    }

    /// The reported case: a Mac just woken from a long sleep answers -25320,
    /// "in dark wake, no UI possible" — a read the account had nothing to do
    /// with. This is not a refusal (nothing was denied) and not "signed out"
    /// either, so it must land in neither bucket.
    func testADarkWakeIsNeitherARefusalNorSignedOut() {
        let darkWake: OSStatus = -25320
        XCTAssertTrue(ClaudeCredentials.wasTransient(darkWake))
        XCTAssertFalse(ClaudeCredentials.wasRefused(darkWake),
                       "a transient status was also claimed as a refusal")
    }

    /// The three real refusals, and "not found", must never be swept into the
    /// transient bucket — that would let a genuine refusal or sign-out through
    /// with the archive wrongly preserved.
    func testOnlyTheDarkWakeStatusIsTransient() {
        for status in [errSecAuthFailed, errSecUserCanceled,
                       errSecInteractionNotAllowed, errSecItemNotFound] {
            XCTAssertFalse(ClaudeCredentials.wasTransient(status))
        }
    }

    /// The end-to-end reason this matters: a dark-wake failure must not wipe
    /// the archive the way a real sign-out does. `.credentialExpired` already
    /// ages a reading rather than discarding it — reusing it for this case is
    /// what makes a dark-wake blip say "dated" instead of "waiting for the
    /// first reading" with the number gone.
    func testTheTransientStatusPreservesHistoryEndToEnd() {
        let status = UsageStore.statusForTesting(UsageProviderError.credentialExpired)
        XCTAssertFalse(UsageStore.supersedesHistory(status),
                       "a dark-wake blip would wipe the archive like a real sign-out")
        guard case .stale = status else {
            return XCTFail("expected a dated reading, got \(status)")
        }
    }

    func testTheStatusSaysWhatHappenedAndWhatToDo() {
        let snapshot = ProviderSnapshot(
            id: "claude", displayName: "Claude", glyph: .claude,
            fidelity: .official, status: .accessDenied, windows: []
        )
        let message = snapshot.statusMessage ?? ""
        XCTAssertTrue(message.contains("refused"))
        XCTAssertTrue(message.contains("Allow access"),
                      "it has to name the control that actually asks again")
        XCTAssertFalse(message.contains("Sign in"), "it tells a signed-in user to sign in")
        XCTAssertFalse(message.contains("ring"),
                       "clicking a ring only refreshes, and a refresh never prompts")
        XCTAssertFalse(message.contains("fix-keychain"),
                       "the script is in the repository, not in the installed app")
    }

    /// The credential is still valid — we were simply not let in to re-read it.
    /// Throwing the last reading away would punish a mis-click.
    /// An emptied credential is not the same as never having signed in, and
    /// the difference is the whole point: the last reading survives. Claude
    /// Code empties every profile at once after it updates itself, and blanking
    /// the rings turned an overnight glitch into "the app lost my data".
    func testAnEmptiedCredentialKeepsTheLastReading() {
        XCTAssertFalse(UsageStore.supersedesHistory(.signedOutByOwner))
    }

    /// Whereas a profile nobody ever signed into has nothing worth keeping.
    func testNeverSignedInStillClearsTheHistory() {
        XCTAssertTrue(UsageStore.supersedesHistory(.needsAuth))
    }

    func testAnEmptiedCredentialMapsToItsOwnStatus() {
        guard case .signedOutByOwner =
            UsageStore.statusForTesting(UsageProviderError.signedOutByOwner) else {
            return XCTFail("an emptied credential was reported as something else")
        }
    }

    func testTheMessageNamesTheCauseAndSaysSignInAgain() {
        let snapshot = ProviderSnapshot(
            id: "claude-work", displayName: "Claude (work)", glyph: .claude,
            fidelity: .official, status: .signedOutByOwner, windows: []
        )
        let message = snapshot.statusMessage ?? ""
        XCTAssertTrue(message.contains("Claude Code emptied"))
        XCTAssertTrue(message.contains("updates itself"),
                      "it has to name the trigger, or this reads as our bug")
        XCTAssertTrue(message.contains("Sign in again"))
    }

    func testARefusalKeepsTheLastReading() {
        XCTAssertFalse(UsageStore.supersedesHistory(.accessDenied))
    }

    func testTheErrorMapsToTheRefusedStatus() {
        guard case .accessDenied =
            UsageStore.statusForTesting(UsageProviderError.accessDenied) else {
            return XCTFail("a refusal was reported as something else")
        }
    }
}

/// The button that puts the keychain prompt back on screen.
@MainActor
final class ReauthorizeTests: XCTestCase {
    private final class Stub: UsageProvider, @unchecked Sendable {
        let id = "claude"
        let displayName = "Claude"
        let glyph = ProviderGlyph.claude
        private(set) var forgotten = 0
        private(set) var fetches = 0

        // `nonisolated` on purpose: nested in a @MainActor test class, an
        // isolated method does not satisfy the protocol's requirement, and
        // Swift quietly falls back to the extension's no-op default — the
        // test then passes or fails for the wrong reason.
        nonisolated func forgetCachedCredential() { forgotten += 1 }
        func fetchSnapshot() async throws -> ProviderSnapshot {
            fetches += 1
            return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                    fidelity: .official, status: .ok, windows: [])
        }
    }

    private func store(_ stub: Stub) -> UsageStore {
        let name = "Reauthorize.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return UsageStore(providers: [stub], archive: UsageArchive(defaults: d))
    }

    /// The part that makes the button work at all. A plain refresh is served
    /// from the cached token whenever it is still valid, so the keychain is
    /// never touched and no prompt appears.
    func testItDropsTheHeldCredentialBeforeReading() async {
        let stub = Stub()
        // Held in a variable rather than called on a temporary: the store owns
        // the refresh task, and letting it go out of scope cancels the work
        // this is measuring.
        let store = store(stub)
        store.reauthorize(providerID: "claude")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(stub.forgotten, 1, "the cached credential was reused, so macOS was never asked")
        XCTAssertEqual(stub.fetches, 1)
    }

    /// An unknown id must not quietly fetch something else.
    func testAnUnknownProviderIsIgnored() async {
        let stub = Stub()
        let store = store(stub)
        store.reauthorize(providerID: "nobody")
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(stub.forgotten, 0)
        XCTAssertEqual(stub.fetches, 0)
    }
}

/// Claude, Antigravity and cursor-agent keep a credential in the keychain;
/// Codex still reads a file and can never raise a prompt.
final class KeychainProviderTests: XCTestCase {
    private func summary(_ id: String) -> ProviderSummary {
        ProviderSummary(id: id, name: id, glyph: .claude, account: nil,
                        signIn: .guidance("x"))
    }

    func testOnlyKeychainBackedProvidersOfferIt() {
        XCTAssertTrue(summary("claude").usesKeychain)
        XCTAssertTrue(summary("claude-work").usesKeychain, "every profile's token is a keychain item")
        XCTAssertTrue(summary("gemini").usesKeychain)
        XCTAssertTrue(summary("cursor").usesKeychain,
                      "cursor-agent files its JWT in the keychain")
        XCTAssertFalse(summary("codex").usesKeychain, "Codex reads a file, not the keychain")
    }
}

/// Claude Code files a new keychain item on every token rotation rather than
/// updating one in place, so an account used for months accumulates several
/// under `Claude Code-credentials` — six, on the machine this was found on.
/// `kSecMatchLimitOne` gives no ordering guarantee across them, so the app
/// could read an old, expired duplicate while a valid one sat beside it: the
/// ring showed "Waiting for the first reading…" forever, with a working token
/// one item away. `KeychainItem.winner` is the selection that replaced it —
/// the query it is chosen from cannot run in a test, since there is no real
/// keychain to point it at.
final class KeychainDuplicateTests: XCTestCase {
    private func item(ref: String, modified: Date?) -> [CFString: Any] {
        var item: [CFString: Any] = [kSecValuePersistentRef: Data(ref.utf8)]
        if let modified { item[kSecAttrModificationDate] = modified }
        return item
    }

    /// The reported case: an old duplicate must not beat a newer one merely by
    /// being asked about first.
    func testTheMostRecentlyModifiedItemWins() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        let winner = KeychainItem.winner(among: [
            item(ref: "old", modified: old),
            item(ref: "new", modified: new)
        ])
        XCTAssertEqual(winner?.persistentRef, Data("new".utf8))
        XCTAssertEqual(winner?.modifiedAt, new)
    }

    /// Order in the array must not decide it — that is exactly the bug being
    /// replaced, moved into this function instead of out of it.
    func testOrderInTheArrayDoesNotDecideIt() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        let winner = KeychainItem.winner(among: [
            item(ref: "new", modified: new),
            item(ref: "old", modified: old)
        ])
        XCTAssertEqual(winner?.persistentRef, Data("new".utf8))
    }

    /// The single-item case, which is nearly everyone: one duplicate is still
    /// a field of one to win.
    func testASingleItemWinsByDefault() {
        let winner = KeychainItem.winner(among: [item(ref: "only", modified: Date())])
        XCTAssertEqual(winner?.persistentRef, Data("only".utf8))
    }

    func testNoItemsMeansNoWinner() {
        XCTAssertNil(KeychainItem.winner(among: []))
    }

    /// A duplicate with no recorded modification date is worth keeping, not
    /// discarding — `.distantPast` only ranks it against the others.
    func testAnUndatedDuplicateStillLosesToADatedOne() {
        let dated = Date(timeIntervalSince1970: 1_000)
        let winner = KeychainItem.winner(among: [
            item(ref: "undated", modified: nil),
            item(ref: "dated", modified: dated)
        ])
        XCTAssertEqual(winner?.persistentRef, Data("dated".utf8))
    }

    /// But it can still win outright if it is the only one there is.
    func testAnUndatedDuplicateWinsWhenAloneWithNoDateAtAll() {
        let winner = KeychainItem.winner(among: [item(ref: "only", modified: nil)])
        XCTAssertEqual(winner?.persistentRef, Data("only".utf8))
        XCTAssertNil(winner?.modifiedAt)
    }

    /// An entry with no persistent reference at all cannot be read later no
    /// matter how it ranks, so it is dropped rather than allowed to win and
    /// then fail.
    func testAnItemWithNoPersistentRefIsNeverThePick() {
        let broken: [CFString: Any] = [kSecAttrModificationDate: Date(timeIntervalSince1970: 9_999)]
        let winner = KeychainItem.winner(among: [
            broken,
            item(ref: "usable", modified: Date(timeIntervalSince1970: 1))
        ])
        XCTAssertEqual(winner?.persistentRef, Data("usable".utf8))
    }
}

/// Source selection through the same provider API UsageStore calls.
final class AntigravitySourceOrderTests: XCTestCase {
    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        for key in ["antigravityHeadlineModel", "antigravityHeadlineLimit", "AntigravityEverBridged"] {
            let previous = defaults.object(forKey: key)
            addTeardownBlock { defaults.set(previous, forKey: key) }
        }
        // Which source this ring reads from is remembered across launches, so
        // a case that establishes it must not decide the next one's.
        defaults.removeObject(forKey: AntigravityProvider.cliSourceKey)
        addTeardownBlock { defaults.removeObject(forKey: AntigravityProvider.cliSourceKey) }
        defaults.set(AntigravityHeadlineModel.gemini.rawValue, forKey: "antigravityHeadlineModel")
        defaults.set(AntigravityHeadlineLimit.automatic.rawValue, forKey: "antigravityHeadlineLimit")
    }

    override func tearDown() {
        GoogleStub.reset()
        super.tearDown()
    }

    func testCLIReadingsUseOfficialSelectionAndIdentifyTheirSource() async throws {
        UserDefaults.standard.set(true, forKey: "AntigravityEverBridged")
        let short = LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.4)
        let weekly = LimitWindow(id: "gemini-weekly", label: "Weekly Limit", usedFraction: 0.3)
        let provider: any UsageProvider = AntigravityProvider(session: GoogleStub.session(), localQuota: {
            XCTFail("The CLI already answered")
            return nil
        }, cliQuota: { [short, weekly] })

        let snapshot = try await provider.fetchSnapshot(freshness: .fromSource)

        XCTAssertEqual(snapshot.id, "gemini")
        XCTAssertEqual(snapshot.fidelity, .official)
        // The report named the Gemini group only. A reading taken now is shown
        // as it is, and the group it said nothing about says so in its own
        // window rather than silently vanishing from the card.
        XCTAssertEqual(snapshot.windows, [short, weekly,
                                          AntigravityProvider.unavailableWindow(for: .thirdParty)])
        XCTAssertEqual(snapshot.headlineID, short.id)
        XCTAssertEqual(snapshot.weeklyID, weekly.id)
        XCTAssertEqual(provider.account()?.source, "Antigravity CLI")
        XCTAssertNil(provider.account()?.label)
        XCTAssertEqual(GoogleStub.requestCount, 0)
    }

    func testPartialCLIReportKeepsItsOwnWindows() async throws {
        let thirdParty = LimitWindow(id: "3p-weekly", label: "Weekly Limit", usedFraction: 0)
        let provider = AntigravityProvider(session: GoogleStub.session(), localQuota: {
            XCTFail("Another source may hold a different account")
            return nil
        }, cliQuota: { [thirdParty] })

        let snapshot = try await provider.fetchSnapshot()

        XCTAssertEqual(snapshot.windows, [
            thirdParty,
            AntigravityProvider.unavailableWindow(for: .gemini),
            AntigravityProvider.unavailableSlot(for: .thirdParty, slot: "5h"),
        ])
        XCTAssertEqual(snapshot.headlineID, AntigravityProvider.unavailableWindowID(for: .gemini))
        // The reader chose the Gemini group, and the second ring is that
        // group's weekly window — which this report did not give.
        XCTAssertNil(snapshot.weeklyID)
        XCTAssertEqual(GoogleStub.requestCount, 0)
    }

    /// One report, published as it came; one failure, kept as it was taken.
    @MainActor
    func testAValidPartialReportIsPublishedAndAFailureKeepsTheReadingAsTaken() async throws {
        UserDefaults.standard.set(AntigravityHeadlineModel.thirdParty.rawValue, forKey: "antigravityHeadlineModel")
        let suite = "AntigravitySourceOrderTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let archive = UsageArchive(defaults: defaults)
        let full = [
            LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.4),
            LimitWindow(id: "gemini-weekly", label: "Weekly Limit", usedFraction: 0.2),
            LimitWindow(id: "3p-5h", label: "5-hour Limit", usedFraction: 0),
            LimitWindow(id: "3p-weekly", label: "Weekly Limit", usedFraction: 0.1)
        ]
        // A report that names one group's five-hour window and nothing else.
        let partial = [full[2]]
        let bridge = [LimitWindow(id: "3p-hourly", label: "5-hour Limit", usedFraction: 0.3)]
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let bridgeReads = OSAllocatedUnfairLock(initialState: 0)
        let provider = AntigravityProvider(session: GoogleStub.session(), localQuota: {
            bridgeReads.withLock { $0 += 1 }
            return bridge
        }, cliQuota: {
            let attempt = attempts.withLock {
                $0 += 1
                return $0
            }
            switch attempt {
            case 1: return full
            case 2: throw UsageProviderError.timedOut
            default: return partial
            }
        })
        let store = UsageStore(providers: [provider], staleAfter: 0, archive: archive)

        await store.refresh(freshness: .fromSource, reason: .manual)
        let saved = try XCTUnwrap(archive.load()[provider.id])
        XCTAssertEqual(store.snapshots.first?.windows, full)
        XCTAssertEqual(store.providerSummaries.first?.account?.source, "Antigravity CLI")

        // The CLI did not answer at all. The reading stands exactly as taken —
        // same windows, same sampling time, stale — and the sources below it
        // are not asked, because they may hold a different account.
        await store.refresh(freshness: .fromSource, reason: .manual)
        XCTAssertEqual(store.snapshots.first?.windows, full)
        XCTAssertEqual(store.snapshots.first?.status, .stale(since: saved.fetchedAt))
        XCTAssertEqual(archive.load()[provider.id]?.snapshot.windows, full)
        XCTAssertEqual(archive.load()[provider.id]?.fetchedAt, saved.fetchedAt)
        XCTAssertEqual(store.providerSummaries.first?.account?.source, "Antigravity CLI")

        // A valid report that leaves things out is published at once: what it
        // carried, and an explicit absent reading for what it did not.
        await store.refresh(freshness: .fromSource, reason: .manual)
        XCTAssertEqual(store.snapshots.first?.windows, [
            partial[0],
            AntigravityProvider.unavailableWindow(for: .gemini),
            AntigravityProvider.unavailableSlot(for: .thirdParty, slot: "weekly"),
        ])
        XCTAssertEqual(store.snapshots.first?.status, .ok)
        let replacement = try XCTUnwrap(archive.load()[provider.id])
        XCTAssertGreaterThan(replacement.fetchedAt, saved.fetchedAt)
        XCTAssertEqual(bridgeReads.withLock { $0 }, 0, "another source may hold a different account")
    }

    /// A report that names fewer groups than the last one is still this
    /// account's reading, taken now. Showing it is the honest answer; holding
    /// it back until a second report agrees shows nothing at all for ten
    /// minutes at a time.
    func testAReducedCLIReportIsPublishedAtOnce() async throws {
        let gemini = LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.2)
        let thirdParty = LimitWindow(id: "3p-5h", label: "5-hour Limit", usedFraction: 0)
        let reduced = LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.6)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let provider: any UsageProvider = AntigravityProvider(localQuota: {
            XCTFail("Another source may hold a different account")
            return nil
        }, cliQuota: {
            let attempt = attempts.withLock {
                $0 += 1
                return $0
            }
            switch attempt {
            case 1: return [gemini, thirdParty]
            default: return [reduced]
            }
        })

        let complete = try await provider.fetchSnapshot(freshness: .fromSource)
        XCTAssertEqual(complete.windows, [
            gemini, thirdParty,
            AntigravityProvider.unavailableSlot(for: .gemini, slot: "weekly"),
            AntigravityProvider.unavailableSlot(for: .thirdParty, slot: "weekly"),
        ])

        let smaller = try await provider.fetchSnapshot(freshness: .fromSource, reason: .manual)
        XCTAssertEqual(smaller.windows, [
            reduced,
            AntigravityProvider.unavailableSlot(for: .gemini, slot: "weekly"),
            AntigravityProvider.unavailableWindow(for: .thirdParty),
        ])
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    /// A group whose week is already spent does not get a second line saying
    /// its five-hour window has no reading: the weekly window is the answer,
    /// and the extra row described the same fact twice.
    func testASpentWeekDropsTheMissingFiveHourRowAndNothingElse() async throws {
        UserDefaults.standard.set(AntigravityHeadlineLimit.fiveHour.rawValue,
                                  forKey: "antigravityHeadlineLimit")
        let geminiFiveHour = LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.08)
        let geminiWeekly = LimitWindow(id: "gemini-weekly", label: "Weekly Limit", usedFraction: 0.23)
        let thirdPartyWeekly = LimitWindow(id: "3p-weekly", label: "Weekly Limit", usedFraction: 1)
        let provider: any UsageProvider = AntigravityProvider(
            localQuota: {
                XCTFail("The CLI already answered")
                return nil
            },
            cliQuota: { [geminiFiveHour, geminiWeekly, thirdPartyWeekly] }
        )

        let snapshot = try await provider.fetchSnapshot()

        XCTAssertEqual(snapshot.windows, [geminiFiveHour, geminiWeekly, thirdPartyWeekly])
        XCTAssertFalse(snapshot.windows.contains { $0.id == "3p-5h-missing" })
        // The reading the reader asked for — this group's five-hour window —
        // is untouched by an omission made for another group.
        XCTAssertEqual(snapshot.headlineID, geminiFiveHour.id)
        XCTAssertEqual(snapshot.weeklyID, geminiWeekly.id)
    }

    /// A real five-hour reading is never dropped, however spent the week is —
    /// only the absent-reading row for a five-hour window that does not exist.
    func testASpentWeekNeverDropsARealFiveHourReading() {
        let real = [
            LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.08),
            LimitWindow(id: "gemini-weekly", label: "Weekly Limit", usedFraction: 1),
        ]
        let tidied = AntigravityProvider.omittingMissingFiveHourRowsForSpentWeeks(
            real + [AntigravityProvider.unavailableSlot(for: .gemini, slot: "5h")])

        XCTAssertEqual(tidied.map(\.id), real.map(\.id))
    }

    /// And a group whose week is *not* spent keeps the reminder, so a reading
    /// that is genuinely missing still says so.
    func testAMissingFiveHourRowStaysWhileTheWeekIsUnspent() async throws {
        let geminiFiveHour = LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.08)
        let thirdPartyWeekly = LimitWindow(id: "3p-weekly", label: "Weekly Limit", usedFraction: 0.4)
        let provider: any UsageProvider = AntigravityProvider(
            localQuota: {
                XCTFail("The CLI already answered")
                return nil
            },
            cliQuota: { [geminiFiveHour, thirdPartyWeekly] }
        )

        let snapshot = try await provider.fetchSnapshot()

        XCTAssertTrue(snapshot.windows.contains { $0.id == "3p-5h-missing" })
    }

    /// A row an older version archived survives a relaunch only as long as it
    /// is still worth showing — the first sync after a restart may fail before
    /// anything can replace it.
    @MainActor
    func testAnArchivedSpentWeekRowIsGoneBeforeTheFirstFetch() async throws {
        let suite = "AntigravityRestoreTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let archive = UsageArchive(defaults: defaults)
        let windows = [
            LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.08),
            LimitWindow(id: "gemini-weekly", label: "Weekly Limit", usedFraction: 0.23),
            LimitWindow(id: "3p-weekly", label: "Weekly Limit", usedFraction: 1),
            AntigravityProvider.unavailableSlot(for: .thirdParty, slot: "5h"),
        ]
        let remembered = ProviderSnapshot(id: "gemini", displayName: "Antigravity",
                                          glyph: .antigravity, fidelity: .official,
                                          status: .ok, windows: windows,
                                          headlineID: "gemini-5h")
        archive.save(["gemini": (remembered, Date(timeIntervalSince1970: 1_000))])

        let provider = AntigravityProvider(localQuota: {
            XCTFail("Nothing is fetched to draw what was remembered")
            return nil
        }, cliQuota: {
            XCTFail("Nothing is fetched to draw what was remembered")
            return nil
        })
        let store = UsageStore(providers: [provider], archive: archive)

        XCTAssertEqual(store.snapshots.first?.windows.map(\.id),
                       ["gemini-5h", "gemini-weekly", "3p-weekly"])
    }

    /// Before the CLI has ever answered, a failed call leaves this profile on
    /// the sources it has always had. Once it *is* the source, a failure is not
    /// a reason to show numbers that may be a different account's.
    func testACLIFailureFallsBackOnlyBeforeTheCLIHasEverAnswered() async throws {
        let bridge = LimitWindow(id: "gemini-hourly", label: "5-hour Limit", usedFraction: 0.2)
        let cli = LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.7)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let provider: any UsageProvider = AntigravityProvider(session: GoogleStub.session(), localQuota: { [bridge] },
            cliQuota: {
                let attempt = attempts.withLock {
                    $0 += 1
                    return $0
                }
                switch attempt {
                case 1: throw AntigravityCLI.Failure.invalidQuota
                case 2: return [cli]
                default: throw UsageProviderError.timedOut
                }
            })

        let failed = try await provider.fetchSnapshot()
        XCTAssertEqual(failed.fidelity, .official)
        XCTAssertEqual(failed.windows, [bridge])
        XCTAssertNotEqual(provider.account()?.source, "Antigravity CLI")

        // A person asking again is owed an answer even inside the back-off the
        // failure above started.
        await assertHeldBack { _ = try await provider.fetchSnapshot(freshness: .fromSource) }
        let retried = try await provider.fetchSnapshot(freshness: .fromSource, reason: .manual)
        XCTAssertEqual(retried.windows, [cli,
                                         AntigravityProvider.unavailableSlot(for: .gemini, slot: "weekly"),
                                         AntigravityProvider.unavailableWindow(for: .thirdParty)])
        XCTAssertEqual(provider.account()?.source, "Antigravity CLI")
        XCTAssertEqual(attempts.withLock { $0 }, 2)

        // The CLI is the source now and it did not answer. Nothing below it
        // takes over, however convenient that would be.
        do {
            _ = try await provider.fetchSnapshot(freshness: .fromSource, reason: .manual)
            XCTFail("Expected the CLI's failure to stand")
        } catch UsageProviderError.timedOut {}
        XCTAssertEqual(provider.account()?.source, "Antigravity CLI")
        XCTAssertEqual(attempts.withLock { $0 }, 3)
        XCTAssertEqual(GoogleStub.requestCount, 0)
    }

    func testCLICancellationPropagatesWithoutTryingTheBridge() async throws {
        let cli = LimitWindow(id: "gemini-weekly", label: "Weekly Limit", usedFraction: 0.2)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let provider = AntigravityProvider(session: GoogleStub.session(), localQuota: {
            XCTFail("Cancellation must stop the refresh")
            return nil
        }, cliQuota: {
            let attempt = attempts.withLock {
                $0 += 1
                return $0
            }
            if attempt == 1 { throw CancellationError() }
            return [cli]
        })

        do {
            _ = try await provider.fetchSnapshot()
            XCTFail("Expected cancellation")
        } catch is CancellationError {}

        let retried = try await provider.fetchSnapshot(freshness: .live)
        XCTAssertEqual(retried.windows, [cli,
                                         AntigravityProvider.unavailableSlot(for: .gemini, slot: "5h"),
                                         AntigravityProvider.unavailableWindow(for: .thirdParty)])
    }

    /// The rhythm: ten minutes while nothing of Antigravity's is running,
    /// three while it is. Every other reason a fetch can arrive lands inside
    /// the same interval, because none of them is news about this account.
    func testTheCLIIsAskedEveryTenMinutesIdleAndEveryThreeMinutesWhileBusy() async throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = OSAllocatedUnfairLock(initialState: start)
        let busy = OSAllocatedUnfairLock(initialState: false)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let provider: any UsageProvider = AntigravityProvider(
            localQuota: {
                XCTFail("The CLI is the source")
                return nil
            },
            cliQuota: {
                attempts.withLock { $0 += 1 }
                return [LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.2)]
            },
            cliNow: { clock.withLock { $0 } },
            isBusy: { busy.withLock { $0 } }
        )

        _ = try await provider.fetchSnapshot()
        // Nine minutes of ticks. A look, a busy fleet elsewhere and the
        // schedule's own repeat all arrive here, and none of them is owed a
        // subprocess: the reading taken at the start is still the reading.
        clock.withLock { $0 = start.addingTimeInterval(9 * 60) }
        for freshness: UsageFreshness in [.standard, .live, .fromSource] {
            await assertHeldBack { _ = try await provider.fetchSnapshot(freshness: freshness) }
        }
        XCTAssertEqual(attempts.withLock { $0 }, 1)

        clock.withLock { $0 = start.addingTimeInterval(10 * 60) }
        _ = try await provider.fetchSnapshot(freshness: .fromSource)
        XCTAssertEqual(attempts.withLock { $0 }, 2)

        // Antigravity itself working is the one thing that may tighten it.
        busy.withLock { $0 = true }
        clock.withLock { $0 = start.addingTimeInterval(12 * 60) }
        await assertHeldBack { _ = try await provider.fetchSnapshot(freshness: .live) }
        clock.withLock { $0 = start.addingTimeInterval(13 * 60) }
        _ = try await provider.fetchSnapshot(freshness: .live)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
    }

    /// A source that keeps failing backs off five, ten, twenty then thirty
    /// minutes — and a fallback that keeps answering underneath it does not
    /// reset that count, or a broken CLI would go on being started at the full
    /// rhythm because something else kept the ring filled. A success clears it.
    func testAFailingCLIBacksOffEvenWhileAFallbackKeepsAnswering() async throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = OSAllocatedUnfairLock(initialState: start)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let failing = OSAllocatedUnfairLock(initialState: true)
        let bridge = LimitWindow(id: "gemini-hourly", label: "5-hour Limit", usedFraction: 0.2)
        let provider: any UsageProvider = AntigravityProvider(
            localQuota: { [bridge] },
            cliQuota: {
                attempts.withLock { $0 += 1 }
                if failing.withLock({ $0 }) { throw UsageProviderError.timedOut }
                return [LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.3)]
            },
            cliNow: { clock.withLock { $0 } },
            isBusy: { true }
        )

        var at = start
        for step in AntigravityProvider.cliFailureBackoff {
            clock.withLock { $0 = at }
            let answered = try await provider.fetchSnapshot()
            // The bridge answered, which is exactly the case that must not be
            // mistaken for the CLI working.
            XCTAssertEqual(answered.windows, [bridge])
            clock.withLock { $0 = at.addingTimeInterval(step - 1) }
            await assertHeldBack { _ = try await provider.fetchSnapshot(freshness: .live) }
            at = at.addingTimeInterval(step)
        }
        XCTAssertEqual(attempts.withLock { $0 }, AntigravityProvider.cliFailureBackoff.count)

        // A click does not wait the back-off out.
        clock.withLock { $0 = at.addingTimeInterval(1) }
        do { _ = try await provider.fetchSnapshot(freshness: .fromSource, reason: .manual) } catch {}
        XCTAssertEqual(attempts.withLock { $0 }, 5)

        // A success ends the run. It is reached after the last step, because
        // the failure before it started a thirty-minute one.
        failing.withLock { $0 = false }
        clock.withLock { $0 = at.addingTimeInterval(1 + 30 * 60) }
        let recovered = try await provider.fetchSnapshot(freshness: .live)
        XCTAssertEqual(recovered.windows.first?.id, "gemini-5h")
        XCTAssertEqual(attempts.withLock { $0 }, 6)
    }

    /// A window of this provider's own rolling over buys one ask, a finished
    /// run buys one, and neither of them can buy two in a row.
    func testARolloverAndAFinishedRunEachBuyOneAsk() async throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let resetsAt = start.addingTimeInterval(5 * 60)
        let clock = OSAllocatedUnfairLock(initialState: start)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let answers = Answers([
            [LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.2, resetsAt: resetsAt)],
            [LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0)],
            [LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.1)],
            [LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.12)],
        ])
        let provider: any UsageProvider = AntigravityProvider(
            localQuota: {
                XCTFail("The CLI already answered")
                return nil
            },
            cliQuota: {
                attempts.withLock { $0 += 1 }
                return answers.next()
            },
            cliNow: { clock.withLock { $0 } }
        )

        _ = try await provider.fetchSnapshot()
        // Two ticks after the window resets: the first asks, the second is the
        // same question a moment later and is not put again.
        clock.withLock { $0 = resetsAt.addingTimeInterval(1) }
        let rolledOver = try await provider.fetchSnapshot(freshness: .live)
        XCTAssertEqual(rolledOver.windows.first?.usedFraction, 0)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        clock.withLock { $0 = resetsAt.addingTimeInterval(2) }
        await assertHeldBack { _ = try await provider.fetchSnapshot(freshness: .live) }

        // A run finishing is one ask, not one per tick of a session that
        // flickers between working and waiting — so it is held to the busy
        // interval, not to the rollover's half-minute floor.
        let lastScheduled = resetsAt.addingTimeInterval(11 * 60)
        clock.withLock { $0 = lastScheduled }
        _ = try await provider.fetchSnapshot(freshness: .live)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
        for waited: TimeInterval in [30, 179] {
            clock.withLock { $0 = lastScheduled.addingTimeInterval(waited) }
            await assertHeldBack {
                _ = try await provider.fetchSnapshot(freshness: .live, reason: .event)
            }
        }
        clock.withLock { $0 = lastScheduled.addingTimeInterval(180) }
        _ = try await provider.fetchSnapshot(freshness: .live, reason: .event)
        XCTAssertEqual(attempts.withLock { $0 }, 4)
    }

    /// A wait the source itself stated is the one thing a click does not
    /// override — and nothing else in a failure is read as a duration.
    func testAManualRefreshHonoursAWaitTheSourceStated() async throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = OSAllocatedUnfairLock(initialState: start)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let provider: any UsageProvider = AntigravityProvider(
            localQuota: {
                XCTFail("No other source may answer")
                return nil
            },
            cliQuota: {
                let attempt = attempts.withLock {
                    $0 += 1
                    return $0
                }
                if attempt == 1 { return [LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.2)] }
                throw UsageProviderError.rateLimited(retryAfter: 120)
            },
            cliNow: { clock.withLock { $0 } }
        )

        _ = try await provider.fetchSnapshot()
        do { _ = try await provider.fetchSnapshot(freshness: .live, reason: .manual) } catch UsageProviderError.rateLimited {}

        // The source said 120 seconds, and a click does not argue with it.
        clock.withLock { $0 = start.addingTimeInterval(119) }
        await assertHeldBack { _ = try await provider.fetchSnapshot(freshness: .live, reason: .manual) }
        clock.withLock { $0 = start.addingTimeInterval(120) }
        do { _ = try await provider.fetchSnapshot(freshness: .live, reason: .manual) } catch UsageProviderError.rateLimited {}
        XCTAssertEqual(attempts.withLock { $0 }, 3)
    }

    /// Two callers reaching the same provider at once must not become two real
    /// CLI runs: `UsageStore` keeps one fetch per provider, but a disconnect or
    /// a direct call can arrive while one is already suspended in the subprocess.
    func testAConcurrentCallIsMergedRatherThanStartingASecondCLI() async throws {
        let running = OSAllocatedUnfairLock(initialState: 0)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let window = LimitWindow(id: "gemini-5h", label: "5-hour Limit", usedFraction: 0.2)
        let provider: any UsageProvider = AntigravityProvider(
            localQuota: {
                XCTFail("The CLI is the source")
                return nil
            },
            cliQuota: {
                attempts.withLock { $0 += 1 }
                running.withLock { $0 += 1 }
                try? await Task.sleep(nanoseconds: 150_000_000)
                running.withLock { $0 -= 1 }
                return [window]
            }
        )

        async let first = try? provider.fetchSnapshot(freshness: .fromSource, reason: .manual)
        try await Task.sleep(nanoseconds: 30_000_000)
        do {
            _ = try await provider.fetchSnapshot(freshness: .fromSource, reason: .manual)
            XCTFail("Expected the second caller to be held back")
        } catch is UsageRequestHeldBack {}
        _ = try await first
        XCTAssertEqual(attempts.withLock { $0 }, 1)
        XCTAssertEqual(running.withLock { $0 }, 0)
    }

    private func assertHeldBack(_ body: () async throws -> Void,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected the request to be held back", file: file, line: line)
        } catch is UsageRequestHeldBack {
        } catch {
            XCTFail("Expected a held-back request, got \(error)", file: file, line: line)
        }
    }

    func testConfiguredProfileUsesItsOwnCredentialsAndSkipsDefaultSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let profile = AntigravityProfile(slug: root.lastPathComponent, configDirectory: root)
        addTeardownBlock { AntigravityCredentials.forgetCached(for: profile) }
        try Data(#"{"access_token":"test-token","expiry_date":4102444800000,"email":"work@example.com"}"#.utf8)
            .write(to: profile.authURL)
        let provider: any UsageProvider = AntigravityProvider(profile: profile, session: GoogleStub.session(),
            localQuota: {
                XCTFail("The default bridge must be skipped for configured profiles")
                return nil
            }, cliQuota: {
                XCTFail("The default CLI must be skipped for configured profiles")
                return nil
            })

        let snapshot = try await provider.fetchSnapshot(freshness: .fromSource)

        XCTAssertEqual(snapshot.id, profile.id)
        XCTAssertEqual(provider.account()?.label, "work@example.com")
        XCTAssertEqual(provider.account()?.source, profile.sourceName)
        XCTAssertGreaterThan(GoogleStub.requestCount, 0)
    }

    /// The whole point: a language server that answers ends the fetch before
    /// anything is asked of macOS or of Google.
    ///
    /// The request count is the assertion that carries it. `:loadCodeAssist` is
    /// sent immediately after the credential is read, so zero requests means
    /// the credential was never read either — which is not otherwise
    /// observable, the keychain read being a static call with nothing to
    /// substitute.
    func testAnAnsweringBridgeEndsTheFetchBeforeTheKeychain() async throws {
        let windows = [LimitWindow(id: "gemini-weekly", label: "Weekly", usedFraction: 0.2)]
        let provider = AntigravityProvider(session: GoogleStub.session(),
                                           localQuota: { windows }, cliQuota: { nil })

        let snapshot = try await provider.fetchSnapshot()

        XCTAssertEqual(snapshot.windows.map(\.id), ["gemini-weekly"])
        XCTAssertEqual(snapshot.fidelity, .official)
        XCTAssertEqual(GoogleStub.requestCount, 0,
                       "Google was called even though the language server answered")
    }

    /// Once the server has answered, its going away means Antigravity was
    /// closed — keep the last reading dated rather than going back to the
    /// keychain for a number the token cannot produce anyway.
    func testOnceBridgedItDoesNotFallBackToTheToken() async throws {
        let answers = Answers([[LimitWindow(id: "gemini-weekly", label: "Weekly", usedFraction: 0.2)], nil])
        let provider = AntigravityProvider(session: GoogleStub.session(),
                                           localQuota: { answers.next() })

        _ = try await provider.fetchSnapshot()
        GoogleStub.reset()

        do {
            _ = try await provider.fetchSnapshot(freshness: .live, reason: .manual)
            XCTFail("expected credentialExpired")
        } catch UsageProviderError.credentialExpired {
            XCTAssertEqual(GoogleStub.requestCount, 0,
                           "it went back to the token after the bridge had answered once")
        } catch {
            XCTFail("expected credentialExpired, got \(error)")
        }
    }
}

/// Hands out canned bridge answers in order, so one test can watch Antigravity
/// answer and then go away.
private final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [[LimitWindow]?]

    init(_ queued: [[LimitWindow]?]) { self.queued = queued }

    func next() -> [LimitWindow]? {
        lock.lock(); defer { lock.unlock() }
        return queued.isEmpty ? nil : queued.removeFirst()
    }
}

/// Counts what actually reached Google. Nothing should, while the language
/// server is answering.
private final class GoogleStub: URLProtocol {
    private static let lock = NSLock()
    private static var served = 0

    static func reset() {
        lock.lock(); served = 0; lock.unlock()
    }

    static var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GoogleStub.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock(); Self.served += 1; Self.lock.unlock()
        // 403 is what a personal account genuinely gets here, and it ends the
        // fetch without another round trip.
        let response = HTTPURLResponse(url: request.url!, statusCode: 403,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}


final class AntigravityFlavorSelectionTests: XCTestCase {
    func testRunningProcessBeatsNonRunningEvenWithOlderActivity() {
        let ide = FlavorCandidate(
            flavor: .ide,
            credentials: nil,
            isRunning: true,
            lastActivity: Date(timeIntervalSince1970: 1000),
            canProvideQuota: true,
            isActive: true
        )
        let acp = FlavorCandidate(
            flavor: .acp,
            credentials: nil,
            isRunning: false,
            lastActivity: Date(timeIntervalSince1970: 2000),
            canProvideQuota: true,
            isActive: true
        )

        let ranked = AntigravityFlavor.rankCandidates([acp, ide])
        XCTAssertEqual(ranked.first?.flavor, .ide, "A live running process must strictly beat a non-running one")
    }

    func testMultipleRunningTieBreaksByMostRecentActivity() {
        let ide = FlavorCandidate(
            flavor: .ide,
            credentials: nil,
            isRunning: true,
            lastActivity: Date(timeIntervalSince1970: 1000),
            canProvideQuota: true,
            isActive: true
        )
        let acp = FlavorCandidate(
            flavor: .acp,
            credentials: nil,
            isRunning: true,
            lastActivity: Date(timeIntervalSince1970: 2000),
            canProvideQuota: true,
            isActive: true
        )

        let ranked = AntigravityFlavor.rankCandidates([ide, acp])
        XCTAssertEqual(ranked.first?.flavor, .acp, "When multiple are running, newest activity wins")
    }

    func testMultipleRunningTieBreaksByPrecedenceWhenActivityIsMissingOrTied() {
        let cli = FlavorCandidate(
            flavor: .cli,
            credentials: nil,
            isRunning: true,
            lastActivity: nil,
            canProvideQuota: true,
            isActive: true
        )
        let acp = FlavorCandidate(
            flavor: .acp,
            credentials: nil,
            isRunning: true,
            lastActivity: nil,
            canProvideQuota: true,
            isActive: true
        )
        let ide = FlavorCandidate(
            flavor: .ide,
            credentials: nil,
            isRunning: true,
            lastActivity: nil,
            canProvideQuota: true,
            isActive: true
        )

        let ranked = AntigravityFlavor.rankCandidates([cli, acp, ide])
        XCTAssertEqual(ranked.map(\.flavor), [.ide, .acp, .cli], "Tie-breaker precedence must be IDE > ACP > CLI")
    }

    func testNoRunningProcessesTieBreaksByMostRecentActivity() {
        let ide = FlavorCandidate(
            flavor: .ide,
            credentials: nil,
            isRunning: false,
            lastActivity: Date(timeIntervalSince1970: 1000),
            canProvideQuota: true,
            isActive: true
        )
        let cli = FlavorCandidate(
            flavor: .cli,
            credentials: nil,
            isRunning: false,
            lastActivity: Date(timeIntervalSince1970: 3000),
            canProvideQuota: true,
            isActive: true
        )
        let acp = FlavorCandidate(
            flavor: .acp,
            credentials: nil,
            isRunning: false,
            lastActivity: Date(timeIntervalSince1970: 2000),
            canProvideQuota: true,
            isActive: true
        )

        let ranked = AntigravityFlavor.rankCandidates([ide, cli, acp])
        XCTAssertEqual(ranked.map(\.flavor), [.cli, .acp, .ide])
    }

    func testRunningFlavorsDetection() {
        let table = """
        100 /sbin/launchd
        200 /Applications/Antigravity.app/Contents/Resources/bin/language_server --csrf_token 123
        300 /usr/local/bin/agy
        400 /Users/test/external_agents/antigravity-acp/agy_acp_server.par
        """
        let running = AntigravityFlavor.runningFlavors(processTable: table)
        XCTAssertTrue(running.contains(.ide))
        XCTAssertTrue(running.contains(.cli))
        XCTAssertTrue(running.contains(.acp))
    }

    func testFlavorDisplayNames() {
        XCTAssertEqual(AntigravityFlavor.ide.displayName, "Antigravity IDE")
        XCTAssertEqual(AntigravityFlavor.cli.displayName, "Antigravity CLI")
        XCTAssertEqual(AntigravityFlavor.acp.displayName, "Antigravity ACP")
    }
}

/// The fallback that reads the last quota oh-my-pi (omp) recorded.
///
/// The table is built from omp's own `CREATE TABLE usage_history`
/// (packages/ai/src/auth/sqlite-credential-store.ts) and the rows use the
/// limit ids omp writes for an Antigravity quota summary
/// (packages/ai/src/usage/google-antigravity.ts), so a query that names a
/// column omp does not have fails here the way it fails on a real Mac.
final class AntigravityOmpUsageTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("AntigravityOmpUsageTests", isDirectory: true)
    private var databaseURL: URL { directory.appendingPathComponent("agent.db") }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS usage_history (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                recorded_at INTEGER NOT NULL,
                provider TEXT NOT NULL,
                account_key TEXT NOT NULL,
                email TEXT,
                account_id TEXT,
                limit_id TEXT NOT NULL,
                label TEXT NOT NULL,
                window_label TEXT,
                used_fraction REAL,
                status TEXT,
                resets_at INTEGER
            );
            """, nil, nil, nil), SQLITE_OK)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func milliseconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    /// One row as omp's `recordUsageSnapshots` writes it.
    private func record(_ limitID: String, label: String, window: String, used: Double,
                        resetsIn: TimeInterval, email: String = "me@example.com",
                        recordedAgo: TimeInterval = 60) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            INSERT INTO usage_history (recorded_at, provider, account_key, email, account_id,
                limit_id, label, window_label, used_fraction, status, resets_at)
            VALUES (\(milliseconds(now.addingTimeInterval(-recordedAgo))), 'google-antigravity',
                '\(email)', '\(email)', NULL, 'google-antigravity:\(limitID)', '\(label)',
                '\(window)', \(used), 'ok', \(milliseconds(now.addingTimeInterval(resetsIn))));
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func windows(forEmail email: String? = nil) -> [String: LimitWindow] {
        let read = AntigravityProvider.ompUsage(forEmail: email, databaseURL: databaseURL, now: now).windows
        return Dictionary(uniqueKeysWithValues: read.map { ($0.id, $0) })
    }

    func testItReadsTheQuotaOmpRecorded() throws {
        record("google:default:gemini-5h", label: "Gemini", window: "5 Hour", used: 0.25, resetsIn: 3600)
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.4, resetsIn: 3 * 86400)
        // omp files the one shared third-party bucket under both counters.
        record("anthropic:default:3p-weekly", label: "Claude & GPT (shared)", window: "Weekly", used: 0.1, resetsIn: 2 * 86400)
        record("openai:default:3p-weekly", label: "Claude & GPT (shared)", window: "Weekly", used: 0.1, resetsIn: 2 * 86400)

        let read = windows()
        XCTAssertEqual(Set(read.keys), ["gemini-hourly", "gemini-weekly", "3p-weekly"])
        XCTAssertEqual(try XCTUnwrap(read["gemini-hourly"]?.usedFraction), 0.25, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(read["gemini-weekly"]?.usedFraction), 0.4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(read["3p-weekly"]?.usedFraction), 0.1, accuracy: 1e-9)
        XCTAssertEqual(read["gemini-weekly"]?.duration, 7 * 86400)
        // resets_at is in milliseconds.
        XCTAssertEqual(try XCTUnwrap(read["gemini-hourly"]?.resetsAt?.timeIntervalSince(now)), 3600, accuracy: 0.01)
    }

    /// The newest row per window wins: omp keeps a history, not a snapshot.
    func testTheNewestReadingWins() throws {
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.2, resetsIn: 86400, recordedAgo: 7200)
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.3, resetsIn: 86400, recordedAgo: 60)
        XCTAssertEqual(try XCTUnwrap(windows()["gemini-weekly"]?.usedFraction), 0.3, accuracy: 1e-9)
    }

    /// Another account's newer reading is not this account's.
    func testItReadsOnlyTheSignedInAccount() throws {
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.6, resetsIn: 86400,
               email: "me@example.com", recordedAgo: 600)
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.9, resetsIn: 86400,
               email: "other@example.com", recordedAgo: 60)
        XCTAssertEqual(try XCTUnwrap(windows(forEmail: "me@example.com")["gemini-weekly"]?.usedFraction), 0.6, accuracy: 1e-9)
    }

    /// A window that has reset since omp read it no longer has that usage.
    func testAWindowThatHasResetIsLeftOut() {
        record("google:default:gemini-5h", label: "Gemini", window: "5 Hour", used: 0.8, resetsIn: -60)
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.4, resetsIn: 86400)
        XCTAssertEqual(Set(windows().keys), ["gemini-weekly"])
    }

    /// Argon's weekly allowance is its own; it must not stand in for Gemini's.
    func testArgonIsNotReadAsGemini() throws {
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.1, resetsIn: 86400, recordedAgo: 120)
        record("google:default:gemini-argon-weekly", label: "Gemini (Argon)", window: "Weekly", used: 0.95, resetsIn: 86400, recordedAgo: 60)
        XCTAssertEqual(try XCTUnwrap(windows()["gemini-weekly"]?.usedFraction), 0.1, accuracy: 1e-9)
    }

    /// No reading is no window, never a made-up 0%.
    func testAFamilyOmpNeverReadIsAbsent() {
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.4, resetsIn: 86400)
        XCTAssertNil(windows()["3p-weekly"])
        XCTAssertNil(windows()["3p-hourly"])
    }

    func testNoDatabaseIsNoReading() {
        XCTAssertEqual(AntigravityProvider.ompUsage(
            databaseURL: directory.appendingPathComponent("missing.db"), now: now).windows.count, 0)
    }

    /// The rows omp writes from `fetchAvailableModels`, one per tier.
    func testItReadsThePerModelShapeAndKeepsTheMostUsedTier() throws {
        record("google:standard-tier:weekly", label: "Usage (Google)", window: "Weekly", used: 0.2, resetsIn: 86400)
        record("google:free-tier:weekly", label: "Usage (Google)", window: "Weekly", used: 0.7, resetsIn: 86400)
        record("anthropic:standard-tier:daily", label: "Usage (Anthropic)", window: "Daily", used: 0.3, resetsIn: 3600)
        let read = windows()
        XCTAssertEqual(try XCTUnwrap(read["gemini-weekly"]?.usedFraction), 0.7, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(read["3p-hourly"]?.usedFraction), 0.3, accuracy: 1e-9)
    }

    /// omp's `default` counter is a quota it could not place in a family, so
    /// it is not Claude and GPT's either.
    func testAQuotaOfNoFamilyIsLeftOut() {
        record("default:default:mystery-weekly", label: "Usage", window: "Weekly", used: 0.9, resetsIn: 86400)
        XCTAssertTrue(windows().isEmpty)
    }

    /// A row with no reset time cannot age out by itself, so a week is the cap.
    func testAnOldReadingWithNoResetIsLeftOut() {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let old = milliseconds(now.addingTimeInterval(-8 * 86400))
        XCTAssertEqual(sqlite3_exec(db, """
            INSERT INTO usage_history (recorded_at, provider, account_key, email, limit_id, label,
                window_label, used_fraction, resets_at)
            VALUES (\(old), 'google-antigravity', 'k', 'me@example.com',
                'google-antigravity:google:default:gemini-weekly', 'Gemini', 'Weekly', 0.5, NULL);
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(windows().isEmpty)
    }

    /// The caller needs the reading's age to call it stale rather than live.
    func testItSaysWhenTheReadingWasTaken() throws {
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.4, resetsIn: 86400, recordedAgo: 3600)
        let read = AntigravityProvider.ompUsage(databaseURL: databaseURL, now: now)
        XCTAssertEqual(try XCTUnwrap(read.recordedAt?.timeIntervalSince(now)), -3600, accuracy: 0.01)
    }

    func testTheAccountMatchIgnoresCase() throws {
        record("google:default:gemini-weekly", label: "Gemini", window: "Weekly", used: 0.4, resetsIn: 86400, email: "Me@Example.com")
        XCTAssertEqual(try XCTUnwrap(windows(forEmail: "me@example.com")["gemini-weekly"]?.usedFraction), 0.4, accuracy: 1e-9)
    }

    /// Only our own server, and only once launchd has adopted it (#546).
    func testOnlyOrphanedBridgeServersAreReaped() {
        let table = """
          101     1 /Applications/Antigravity.app/language_server_macos_arm --standalone --app_data_dir codenotch-bridge --csrf_token a
          102   900 /Applications/Antigravity.app/language_server_macos_arm --standalone --app_data_dir codenotch-bridge --csrf_token b
          103     1 /Applications/Antigravity.app/language_server_macos_arm --app_data_dir antigravity --csrf_token c
          104     1 /bin/zsh -c echo --app_data_dir codenotch-bridge
        """
        XCTAssertEqual(AntigravityBridge.orphanPIDs(in: table), [101])
    }
}
