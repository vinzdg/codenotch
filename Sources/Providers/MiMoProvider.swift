import Foundation
import os

/// The Xiaomi MiMo ring: reads Token Plan quotas from the platform console
/// (via `WebSessionProvider`) or account balances from the Xiaomi MiMo Open
/// Platform balance API (`/v1/platform/balance`) using official CLI credentials
/// (`~/.local/share/mimocode/auth.json`), environment variables, or Settings.
actor MiMoProvider: UsageProvider {
    nonisolated let id = "mimo"
    nonisolated let displayName = "MiMo"
    nonisolated let glyph = ProviderGlyph.mimo

    nonisolated(unsafe) private let web: (any UsageProvider)?
    private let session: URLSession
    private let loadAPIKey: @Sendable () -> String?
    private let now: @Sendable () -> Date
    private var retryNoEarlierThan: Date?
    private var lastBalance: (key: String, windows: [LimitWindow])?

    init(web: (any UsageProvider)? = nil,
         session: URLSession = .shared,
         loadAPIKey: @escaping @Sendable () -> String? = { MiMoCredentials.loadAPIKey() },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.web = web
        self.session = session
        self.loadAPIKey = loadAPIKey
        self.now = now
    }

    nonisolated var signInRoute: SignInRoute {
        if let web {
            return web.signInRoute
        }
        return .guidance(L10n.t("Sign in to MiMo or paste an API key in Settings."))
    }

    nonisolated func account() -> ProviderAccount? {
        if let webAccount = web?.account() {
            return webAccount
        }
        guard MiMoCredentials.isAPIKeyPresent() else { return nil }
        return ProviderAccount(
            label: nil,
            plan: nil,
            source: MiMoCredentials.isCLICredentialPresent() ? "MiMo Code" : L10n.t("MiMo API key"),
            manageURL: URL(string: "https://platform.xiaomimimo.com/console/plan-manage")
        )
    }

    nonisolated func forgetCachedCredential() {
        MiMoCredentials.forgetCached()
    }

    nonisolated func presentSignIn() {
        guard let web else { return }
        Task { @MainActor in web.presentSignIn() }
    }

    nonisolated func presentAccountSwitch() {
        guard let web else { return }
        Task { @MainActor in web.presentAccountSwitch() }
    }

    func signOut() async {
        MiMoCredentials.deleteAPIKey()
        if let web {
            await web.signOut()
        }
    }

    /// The Token Plan leads when the console is signed in, and the balance is
    /// added below it. Each is read on its own: trouble with one never costs
    /// the reading of the other.
    func fetchSnapshot() async throws -> ProviderSnapshot {
        var balance: [LimitWindow]?
        var balanceError: Error?
        do {
            balance = try await readBalance()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            balanceError = error
        }

        if let web {
            do {
                var snapshot = try await web.fetchSnapshot()
                snapshot.windows += balance ?? []
                return snapshot
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if balance == nil {
                    // Never signed in to the console: the key's own trouble is the news.
                    if case UsageProviderError.needsAuth = error { throw balanceError ?? error }
                    throw error
                }
            }
        }

        guard let balance else { throw balanceError ?? UsageProviderError.needsAuth }
        return ProviderSnapshot(
            id: id, displayName: displayName, glyph: glyph, fidelity: .official,
            status: .ok, windows: balance, headlineID: "balance"
        )
    }

    /// Nil without a key. While MiMo asks for a pause the last balance stands,
    /// and only this endpoint waits.
    private func readBalance() async throws -> [LimitWindow]? {
        guard let key = loadAPIKey() else {
            lastBalance = nil
            return nil
        }
        if lastBalance?.key != key {
            lastBalance = nil
            retryNoEarlierThan = nil
        }
        if let retryNoEarlierThan, retryNoEarlierThan > now() {
            if let lastBalance { return lastBalance.windows }
            throw UsageProviderError.rateLimited(retryAfter: retryNoEarlierThan.timeIntervalSince(now()))
        }
        do {
            let windows = try MiMoUsage.balanceWindows(from: await fetchBalance(key: key))
            retryNoEarlierThan = nil
            lastBalance = (key, windows)
            return windows
        } catch UsageProviderError.needsAuth {
            MiMoCredentials.forgetCached()
            lastBalance = nil
            throw UsageProviderError.needsAuth
        } catch UsageProviderError.rateLimited(let delay) {
            retryNoEarlierThan = now().addingTimeInterval(delay)
            if let lastBalance { return lastBalance.windows }
            throw UsageProviderError.rateLimited(retryAfter: delay)
        }
    }

    private func fetchBalance(key: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://api.xiaomimimo.com/v1/platform/balance")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw UsageProviderError.timedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw UsageProviderError.apiError(L10n.t("Couldn't reach MiMo. Check your connection."))
        }

        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw UsageProviderError.needsAuth
        }
        if status == 429 {
            throw UsageProviderError.rateLimited(retryAfter: 60)
        }
        guard (200..<300).contains(status) else {
            throw UsageProviderError.badResponse(status: status)
        }
        return data
    }
}
