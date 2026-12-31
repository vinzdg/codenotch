import Foundation

/// The AI API (aiapi.network) ring: the account's prepaid balance and this
/// month's spend, read with an API key from `AIAPI_NETWORK_API_KEY` or pasted in
/// Settings. See `AIAPINetworkUsage` for the response shape.
///
/// The numbers come from AI API's own `/v1/credits` endpoint, so this is
/// `.official`. A refused key is `needsAuth`, a sub-key says so, a throttled one
/// backs off, and every other failure degrades to a status the UI can render
/// rather than a number it has to guess.
actor AIAPINetworkProvider: UsageProvider {
    nonisolated let id = "aiapi-network"
    nonisolated let displayName = "AI API"
    nonisolated let glyph = ProviderGlyph.aiapiNetwork

    private let session: URLSession
    private let loadAPIKey: @Sendable () -> String?

    init(session: URLSession = .shared,
         loadAPIKey: @escaping @Sendable () -> String? = { AIAPINetworkCredentials.loadAPIKey() }) {
        self.session = session
        self.loadAPIKey = loadAPIKey
    }

    nonisolated var signInRoute: SignInRoute {
        .guidance(L10n.t("Paste an AI API (aiapi.network) key in Settings, or export AIAPI_NETWORK_API_KEY"))
    }

    nonisolated func account() -> ProviderAccount? {
        guard AIAPINetworkCredentials.isAPIKeyPresent() else { return nil }
        return ProviderAccount(label: nil, plan: nil, source: L10n.t("AI API (aiapi.network) key"),
                               manageURL: URL(string: "https://aiapi.network/keys"))
    }

    /// Only the key Codenotch holds. One exported in the environment is the
    /// shell's to end.
    nonisolated func signOut() async { AIAPINetworkCredentials.deleteAPIKey() }

    nonisolated func forgetCachedCredential() { AIAPINetworkCredentials.forgetCached() }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        guard let key = loadAPIKey() else { throw UsageProviderError.needsAuth }

        var request = URLRequest(url: AIAPINetworkUsage.endpoint)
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
            throw UsageProviderError.apiError(L10n.t("Couldn't reach aiapi.network. Check your connection."))
        }

        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        switch status {
        case 200..<300: break
        case 403 where AIAPINetworkUsage.isSubKeyRefusal(data):
            throw UsageProviderError.apiError(L10n.t("Sub-keys can't read the balance. Use one of the account's own keys."))
        // A revoked or mistyped key: signed out, so the old balance is dropped.
        case 401, 403: throw UsageProviderError.needsAuth
        case 429:
            let hint = http?.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                .flatMap { $0.isFinite ? $0 : nil } ?? 60
            throw UsageProviderError.rateLimited(retryAfter: max(60, hint))
        default: throw UsageProviderError.badResponse(status: status)
        }

        let windows = try AIAPINetworkUsage.windows(from: data)
        return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                fidelity: .official, status: .ok, windows: windows,
                                headlineID: AIAPINetworkUsage.headlineID)
    }
}
