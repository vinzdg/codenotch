import Foundation

/// The bf16.ai ring: the account's prepaid balance and live concurrency, read
/// with an API key from `BF16_API_KEY` or pasted in Settings. See `BF16Usage`
/// for the response shape.
///
/// The numbers come from bf16.ai's own `/v1/me` endpoint, so this is
/// `.official`. A refused key is `needsAuth`, a throttled one backs off, and
/// every other failure degrades to a status the UI can render rather than a
/// number it has to guess.
actor BF16Provider: UsageProvider {
    nonisolated let id = "bf16"
    nonisolated let displayName = "bf16.ai"
    nonisolated let glyph = ProviderGlyph.bf16

    private let session: URLSession
    private let loadAPIKey: @Sendable () -> String?

    init(session: URLSession = .shared,
         loadAPIKey: @escaping @Sendable () -> String? = { BF16Credentials.loadAPIKey() }) {
        self.session = session
        self.loadAPIKey = loadAPIKey
    }

    nonisolated var signInRoute: SignInRoute {
        .guidance(L10n.t("Paste a bf16.ai API key in Settings, or export BF16_API_KEY"))
    }

    nonisolated func account() -> ProviderAccount? {
        guard BF16Credentials.isAPIKeyPresent() else { return nil }
        return ProviderAccount(label: nil, plan: nil, source: L10n.t("bf16.ai API key"),
                               manageURL: URL(string: "https://bf16.ai/dashboard/keys"))
    }

    /// Only the key Codenotch holds. One exported in the environment is the
    /// shell's to end.
    nonisolated func signOut() async { BF16Credentials.deleteAPIKey() }

    nonisolated func forgetCachedCredential() { BF16Credentials.forgetCached() }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        guard let key = loadAPIKey() else { throw UsageProviderError.needsAuth }

        var request = URLRequest(url: BF16Usage.endpoint)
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
            throw UsageProviderError.apiError(L10n.t("Couldn't reach bf16.ai. Check your connection."))
        }

        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        switch status {
        case 200..<300: break
        // A revoked or mistyped key: signed out, so the old balance is dropped.
        case 401, 403: throw UsageProviderError.needsAuth
        case 429:
            let hint = http?.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                .flatMap { $0.isFinite ? $0 : nil } ?? 60
            throw UsageProviderError.rateLimited(retryAfter: max(60, hint))
        default: throw UsageProviderError.badResponse(status: status)
        }

        let windows = try BF16Usage.windows(from: data)
        return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                fidelity: .official, status: .ok, windows: windows,
                                headlineID: BF16Usage.headlineID,
                                plan: BF16Usage.tier(from: data))
    }
}
