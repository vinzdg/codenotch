import Foundation

/// The Venice ring: the account's prepaid balance, read with an API key from
/// `VENICE_API_KEY` or pasted in Settings. See `VeniceUsage` for the shape.
///
/// The numbers are Venice's own, so this is `.official`. A refused key is
/// `needsAuth`, a throttled one backs off, and every other failure degrades to
/// a status the UI can render rather than a number it has to guess.
actor VeniceProvider: UsageProvider {
    nonisolated let id = "venice"
    nonisolated let displayName = "Venice"
    nonisolated let glyph = ProviderGlyph.venice

    private let session: URLSession
    private let loadAPIKey: @Sendable () -> String?

    init(session: URLSession = .shared,
         loadAPIKey: @escaping @Sendable () -> String? = { VeniceCredentials.loadAPIKey() }) {
        self.session = session
        self.loadAPIKey = loadAPIKey
    }

    nonisolated var signInRoute: SignInRoute {
        .guidance(L10n.t("Paste a Venice API key in Settings, or export VENICE_API_KEY"))
    }

    nonisolated func account() -> ProviderAccount? {
        guard VeniceCredentials.isAPIKeyPresent() else { return nil }
        return ProviderAccount(label: nil, plan: nil, source: L10n.t("Venice API key"),
                               manageURL: URL(string: "https://venice.ai/settings/api"))
    }

    /// Only the key Codenotch holds. One exported in the environment is the
    /// shell's to end.
    nonisolated func signOut() async { VeniceCredentials.deleteAPIKey() }

    nonisolated func forgetCachedCredential() { VeniceCredentials.forgetCached() }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        guard let key = loadAPIKey() else { throw UsageProviderError.needsAuth }

        var request = URLRequest(url: VeniceUsage.endpoint)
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
            throw UsageProviderError.apiError(L10n.t("Couldn't reach Venice. Check your connection."))
        }

        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        switch status {
        case 200..<300: break
        // A revoked or mistyped key: signed out, so the old balance is dropped.
        case 401, 403: throw UsageProviderError.needsAuth
        case 429:
            let hint = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60
            throw UsageProviderError.rateLimited(retryAfter: max(60, hint))
        default: throw UsageProviderError.badResponse(status: status)
        }

        let windows = try VeniceUsage.windows(from: data)
        return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                fidelity: .official, status: .ok, windows: windows,
                                headlineID: VeniceUsage.headlineID,
                                plan: VeniceUsage.tier(from: data))
    }
}
