import Foundation
import os

/// Reads Kimi Code usage from the endpoint the CLI's own `/usage` asks, with
/// the OAuth token the CLI stores on sign-in — see `KimiCredentials`.
///
/// The numbers are Kimi's, so this is `.official`. The token expires every
/// fifteen minutes and the CLI renews it as it runs; an expired one is
/// `.credentialExpired`, because minting a new token here would race the CLI
/// for the file. A 404 is the endpoint's own answer for an account with no
/// Kimi Code plan — readable, but metering nothing, and not an error.
actor KimiProvider: UsageProvider {
    nonisolated let id = "kimi"
    nonisolated let displayName = "Kimi"
    nonisolated let glyph = ProviderGlyph.kimi

    private let session: URLSession
    private nonisolated let home: URL
    private var lastRenewal: Date?

    init(session: URLSession = .shared, home: URL = KimiCredentials.home) {
        self.session = session
        self.home = home
    }

    nonisolated var signInRoute: SignInRoute {
        .command("kimi", name: "Kimi", install: URL(string: "https://moonshotai.github.io/kimi-cli/en/guides/getting-started.html"))
    }

    nonisolated func account() -> ProviderAccount? {
        guard let source = try? KimiCredentials.source(in: home) else { return nil }
        return KimiCredentials.account(from: source.authURL)
    }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        let source = try KimiCredentials.source(in: home)
        var credentials = try KimiCredentials.load(from: source.authURL)
        if credentials.isExpired {
            if lastRenewal.map({ Date().timeIntervalSince($0) >= 300 }) ?? true {
                lastRenewal = Date()
                await askCLIToRenew()
            }
            guard let renewed = try? KimiCredentials.load(from: source.authURL), !renewed.isExpired,
                  (try? KimiCredentials.source(in: home)) == source
            else { throw UsageProviderError.credentialExpired }
            credentials = renewed
        }

        let body = try await fetch(token: credentials.accessToken, endpoint: source.endpoint)
        let read = try KimiUsage.read(fromJSON: body)

        let headlineID = read.windows.first(where: { $0.id == "rolling" })?.id
            ?? read.windows.first(where: { $0.isFiveHour })?.id
            ?? read.windows.first?.id
        let weeklyID = read.windows.first(where: { $0.id == "weekly" })?.id
            ?? read.windows.first(where: { $0.duration == 7 * 86400 })?.id
            ?? read.windows.dropFirst().first?.id

        return ProviderSnapshot(
            id: id,
            displayName: displayName,
            glyph: glyph,
            fidelity: .official,
            status: .ok,
            windows: read.windows,
            headlineID: headlineID,
            weeklyID: weeklyID,
            plan: read.plan
        )
    }

    /// Listing providers lets Kimi Code 2.x renew an expired session itself.
    /// No prompt, model request, or refresh token handling in Codenotch.
    private func askCLIToRenew() async {
        let binary = home.appendingPathComponent("bin/kimi")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { return }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["provider", "list"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var env = ProcessInfo.processInfo.environment
        env["KIMI_CODE_HOME"] = home.path
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in done.resume() }
            do {
                try process.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            } catch {
                done.resume()
            }
        }
    }

    private func fetch(token: String, endpoint: URL) async throws -> String {
        var request = URLRequest(url: endpoint)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
        request.setValue("Codenotch/\(version)", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        Log.usage.debug("GET \(endpoint.absoluteString, privacy: .public)")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        Log.usage.debug("kimi usages endpoint answered \(status)")

        if status == 401 || status == 403 { throw UsageProviderError.needsAuth }
        // The endpoint's answer for an account without a Kimi Code plan — the
        // CLI's own message for it is "Usage endpoint not available".
        if status == 404 {
            throw UsageProviderError.nothingMetered(L10n.t("No Kimi Code plan on this account"))
        }
        if status == 429 {
            throw UsageProviderError.rateLimited(retryAfter: 60)
        }
        guard (200..<300).contains(status),
              let text = String(data: data, encoding: .utf8)
        else { throw UsageProviderError.badResponse(status: status) }
        return text
    }
}
