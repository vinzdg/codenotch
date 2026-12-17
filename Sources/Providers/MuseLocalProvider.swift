import Foundation

/// Reads Muse Code's subscription quota: the 5-hour and weekly percentages.
///
/// Meta publishes those percentages in exactly one place — a
/// `response.subscription_usage` frame inside a `/v1/responses` SSE stream —
/// so each refresh sends one minimal streaming request (a one-word prompt,
/// the smallest accepted output) on the CLI's own minted API key, borrowed
/// from the login keychain. The token activity underneath comes from the
/// CLI's session logs instead, which cost nothing to read.
///
/// Each quota poll spends one minimal metered request (~30 tokens), accepted
/// so the ring stays realtime on the idle timer.
///
/// An account on the free weekly allowance has no subscription, and the
/// quota request itself is refused (402) — there is no frame to read. For
/// that case an outside writer leaves the weekly percentage in
/// `~/.codenotch/muse-usage.json`, and a fresh copy stands in for the quota,
/// marked `.derived` because the vendor never published it to us.
actor MuseLocalProvider: UsageProvider {
    nonisolated let id = "muse"
    nonisolated let displayName = "Muse"
    nonisolated let glyph = ProviderGlyph.meta

    nonisolated private let sessionsURL: URL
    nonisolated private let authURL: URL
    nonisolated private let fallbackUsageURL: URL
    nonisolated private let calendar: Calendar
    nonisolated private let keychain: MuseKeychain
    private let session: URLSession
    private var log = MuseUsageLog()

    init(sessionsURL: URL = MuseCredentials.sessionsURL,
         authURL: URL = MuseCredentials.authURL,
         fallbackUsageURL: URL = FileManager.default.homeDirectoryForCurrentUser
             .appendingPathComponent(".codenotch/muse-usage.json"),
         calendar: Calendar = .current,
         session: URLSession = .shared,
         keychain: MuseKeychain = MuseKeychain()) {
        self.sessionsURL = sessionsURL
        self.authURL = authURL
        self.fallbackUsageURL = fallbackUsageURL
        self.calendar = calendar
        self.session = session
        self.keychain = keychain
    }

    nonisolated var isVisibleWhenAbsent: Bool {
        MuseCredentials.anySourceExists(sessions: sessionsURL, auth: authURL)
    }

    nonisolated var signInRoute: SignInRoute {
        .guidance(L10n.t("Run `muse login` in Terminal — it signs in through your browser, and the notch reads its login and its logs."))
    }

    nonisolated func account() -> ProviderAccount? {
        MuseCredentials.account(from: authURL)
    }

    nonisolated func forgetCachedCredential() { keychain.askAgain() }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        // A Deny is honoured before anything else is touched.
        if keychain.isRefused { throw UsageProviderError.accessDenied }
        let fetched = try await fetchQuota(apiKey: keychain.load())
        let rawQuota = fetched.windows
        // A quota that is effectively exhausted (about 1% left or less) is,
        // in practice, already empty: the final percent never reaches 100%
        // in the meter, and the account rejects new calls at that point.
        // Reflect 0% left rather than a stuck 1%.
        let quota = rawQuota.map { window in
            guard let used = window.usedFraction, used >= 0.99 else { return window }
            return LimitWindow(id: window.id, group: window.group, label: window.label,
                               usedFraction: 1, remaining: window.remaining, used: window.used,
                               usedText: window.usedText, detail: window.detail, money: window.money,
                               resetsAt: window.resetsAt, duration: window.duration,
                               bandOverride: window.bandOverride, prefersUsedText: window.prefersUsedText)
        }
        let now = Date()
        let samples = log.scan(at: sessionsURL, now: now)
        // The fallback carries only the weekly window, so the ring means
        // that one; leaving the headline on the absent 5-hour window would
        // blank the cell instead of showing the reading we have.
        return ProviderSnapshot(
            id: id, displayName: displayName, glyph: glyph,
            fidelity: fetched.isFallback ? .derived : .official,
            status: .ok, windows: quota,
            headlineID: fetched.isFallback ? "weekly" : "window", weeklyID: "weekly",
            tokenUsage: CodexTokenUsage(
                summary: MuseUsage.summary(from: samples, now: now, calendar: calendar),
                dailyUsageBuckets: MuseUsage.dailyBuckets(from: samples, now: now, calendar: calendar))
        )
    }

    /// One minimal streaming request, kept only for its quota frame.
    /// `isFallback` marks the local-file reading a 402 fell back to, so the
    /// snapshot can label it `.derived` and headline the weekly window.
    private func fetchQuota(apiKey: String) async throws
        -> (windows: [LimitWindow], isFallback: Bool) {
        var request = URLRequest(
            url: URL(string: "https://api.meta.ai/v1/responses")!,
            cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15
        )
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "muse-spark-1.3",
            "input": [["type": "message", "role": "user", "content": "ok"]],
            "max_output_tokens": 16,
            "stream": true,
            "reasoning": ["effort": "minimal"],
        ])
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 401 {
            // The key rotated under us; the CLI re-mints on next use, and the
            // copy in hand is wrong until it does.
            keychain.forgetCached()
            throw UsageProviderError.credentialExpired
        }
        if status == 429 {
            let hint = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60
            throw UsageProviderError.rateLimited(retryAfter: hint.isFinite ? max(60, hint) : 60)
        }
        if status == 402 {
            // No subscription to meter: the request is refused before any
            // usage frame exists. A fresh local copy of the weekly figure
            // stands in; without one the refusal is the honest status.
            if let data = try? Data(contentsOf: fallbackUsageURL),
               let window = MuseUsage.fallbackWeeklyWindow(from: data, now: Date()) {
                return ([window], true)
            }
            throw UsageProviderError.badResponse(status: status)
        }
        guard (200..<300).contains(status) else { throw UsageProviderError.badResponse(status: status) }
        guard let text = String(data: data, encoding: .utf8),
              let payload = MuseUsage.subscriptionPayload(fromSSE: text),
              let windows = try? MuseUsage.quotaWindows(from: payload) else {
            throw UsageProviderError.apiError("unrecognized subscription payload")
        }
        return (windows, false)
    }
}
