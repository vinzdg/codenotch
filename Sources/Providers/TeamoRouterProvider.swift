import Foundation

/// The TeamoRouter ring: the account's prepaid balance and 30-day spend, read
/// with an API key from `TEAMOROUTER_API_KEY`, pasted in Settings, or borrowed
/// from Claude Code / OpenCode. See `TeamoRouterUsage` for the response shapes.
///
/// The numbers come from TeamoRouter's own `/v1/billing/balance` and
/// `/v1/billing/costs` endpoints, so this is `.official`. A refused key is
/// `needsAuth`, a throttled one backs off, and every other failure degrades to
/// a status the UI can render rather than a number it has to guess.
actor TeamoRouterProvider: UsageProvider {
    nonisolated let id = "teamorouter"
    nonisolated let displayName = "TeamoRouter"
    nonisolated let glyph = ProviderGlyph.teamorouter

    private let session: URLSession
    nonisolated private let sources: TeamoRouterCredentialSources
    private let now: @Sendable () -> Date

    init(session: URLSession = .shared,
         sources: TeamoRouterCredentialSources = TeamoRouterCredentialSources(),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.sources = sources
        self.now = now
    }

    nonisolated var signInRoute: SignInRoute {
        .guidance(L10n.t("Paste a TeamoRouter API key in Settings, or export TEAMOROUTER_API_KEY"))
    }

    nonisolated func account() -> ProviderAccount? {
        TeamoRouterCredentials.account(sources)
    }

    /// Only the key Codenotch holds. Keys exported in the environment or owned
    /// by another tool stay untouched.
    nonisolated func signOut() async {
        sources.deleteSettingsKey()
    }

    nonisolated func forgetCachedCredential() {
        sources.forgetCached()
    }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        guard let credential = TeamoRouterCredentials.load(sources) else {
            throw UsageProviderError.needsAuth
        }

        let balanceData = try await fetchJSON(from: TeamoRouterUsage.balanceEndpoint, key: credential.key)
        // Best-effort secondary summary: if the costs endpoint fails or is
        // throttled, the official balance reading still stands on its own.
        let costsData = try? await fetchJSON(
            from: TeamoRouterUsage.costsEndpoint(endingAt: now()),
            key: credential.key
        )

        let windows = try TeamoRouterUsage.windows(fromBalance: balanceData, costs: costsData)
        return ProviderSnapshot(
            id: id,
            displayName: displayName,
            glyph: glyph,
            fidelity: .official,
            status: .ok,
            windows: windows,
            headlineID: TeamoRouterUsage.headlineID
        )
    }

    private func fetchJSON(from url: URL, key: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw UsageProviderError.timedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw UsageProviderError.apiError(L10n.t("Couldn't reach TeamoRouter. Check your connection."))
        }

        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        switch status {
        case 200..<300:
            return data
        // A revoked or mistyped key: signed out, so the old balance is dropped.
        case 401, 403:
            sources.forgetCached()
            throw UsageProviderError.needsAuth
        case 429:
            let hint = Self.retryAfter(from: http, now: now()) ?? 60
            throw UsageProviderError.rateLimited(retryAfter: max(60, hint))
        default:
            throw UsageProviderError.badResponse(status: status)
        }
    }

    private static func retryAfter(from response: HTTPURLResponse?, now: Date) -> TimeInterval? {
        guard let header = response?.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespaces),
              !header.isEmpty
        else { return nil }

        if let seconds = Double(header), seconds.isFinite {
            return max(0, seconds)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: header) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}
