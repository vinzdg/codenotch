import Foundation

/// Reads Factory Droid's Standard usage — the 5-hour, weekly and monthly
/// limits — from the same endpoint the CLI checks before warning about one.
///
/// The credential is the CLI's own login under `~/.factory`, decrypted with
/// the key it keeps in the keychain (see `DroidCredentials`). Codenotch never
/// renews or writes it: an expired token is the CLI's to renew the next time
/// it runs, and the last reading stands in the meantime.
actor DroidProvider: UsageProvider {
    nonisolated let id = "droid"
    nonisolated let displayName = "Droid"
    nonisolated let glyph = ProviderGlyph.droid

    nonisolated private let directory: URL
    nonisolated private let keychain: DroidKeychain
    nonisolated private let identity = DroidIdentity()
    private let session: URLSession
    private let now: @Sendable () -> Date
    private var retryNoEarlierThan: Date?

    init(directory: URL = DroidCredentials.directory,
         session: URLSession = URLSession(configuration: .ephemeral),
         keychain: DroidKeychain = DroidKeychain(),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.session = session
        self.keychain = keychain
        self.now = now
    }

    nonisolated var isVisibleWhenAbsent: Bool { DroidCredentials.anySourceExists(in: directory) }

    nonisolated var signInRoute: SignInRoute {
        .guidance(L10n.t("Run `droid` in Terminal and sign in — the notch reads that login."))
    }

    /// Judged from the file alone, so the settings row never raises a prompt;
    /// the address is the one the last successful read decrypted.
    nonisolated func account() -> ProviderAccount? {
        guard DroidCredentials.anySourceExists(in: directory) else { return nil }
        return ProviderAccount(label: identity.email, plan: nil, source: "Droid",
                               manageURL: URL(string: "https://app.factory.ai/settings/usage"))
    }

    nonisolated func forgetCachedCredential() { keychain.askAgain() }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        if keychain.isRefused { throw UsageProviderError.accessDenied }
        if let retryNoEarlierThan, retryNoEarlierThan > now() {
            throw UsageProviderError.rateLimited(retryAfter: retryNoEarlierThan.timeIntervalSince(now()))
        }

        let login: DroidCredentials.Login
        do {
            login = try DroidCredentials.load(from: directory) { try keychain.key(for: $0) }
        } catch UsageProviderError.needsAuth where DroidCredentials.anySourceExists(in: directory) {
            // A ciphertext that will not open under the held key: the CLI may
            // have made a new one. Ask the keychain again next time.
            keychain.forgetCached()
            throw UsageProviderError.needsAuth
        }
        identity.email = login.email
        if login.isExpired(at: now()) { throw UsageProviderError.credentialExpired }

        var request = URLRequest(url: login.apiBaseURL.appendingPathComponent("api/billing/limits"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(login.accessToken)", forHTTPHeaderField: "Authorization")
        if let organization = login.organizationID {
            request.setValue(organization, forHTTPHeaderField: "X-Factory-Org-Id")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw UsageProviderError.timedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw UsageProviderError.apiError(L10n.t("Couldn't reach Factory. Check your connection."))
        }

        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        // The token is still inside its lifetime by its own clock, so a refusal
        // means the session was ended elsewhere; only a new login fixes that.
        if status == 401 { throw UsageProviderError.needsAuth }
        if status == 403 {
            throw UsageProviderError.apiError(L10n.t("This Factory login cannot read usage limits"))
        }
        if status == 429 {
            let hint = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 60
            let delay = hint.isFinite ? max(60, hint) : 60
            retryNoEarlierThan = now().addingTimeInterval(delay)
            throw UsageProviderError.rateLimited(retryAfter: delay)
        }
        guard (200..<300).contains(status) else { throw UsageProviderError.badResponse(status: status) }

        let reading = try DroidUsage.reading(from: data, now: now())
        retryNoEarlierThan = nil
        return ProviderSnapshot(
            id: id, displayName: displayName, glyph: glyph,
            fidelity: .official, status: .ok, windows: reading.windows,
            headlineID: DroidUsage.headlineID, weeklyID: DroidUsage.weeklyID,
            block: reading.block
        )
    }
}

/// The signed-in address, kept from the last read so the settings row can name
/// the account without decrypting anything itself.
final class DroidIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    var email: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
