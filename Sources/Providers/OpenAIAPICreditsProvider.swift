import Foundation

struct OpenAIAPICreditGrant: Codable, Equatable, Sendable {
    let issued: String
    let expires: String
    let granted: Decimal
    let available: Decimal
    let recordedAt: Date?
    var costsBaseline: Decimal? = nil

    static func midnight(_ value: String, timeZone: TimeZone) -> Date? {
        let chunks = value.split(separator: "-")
        guard chunks.count == 3, chunks.map(\.count) == [4, 2, 2],
              let year = Int(chunks[0]), let month = Int(chunks[1]), let day = Int(chunks[2]) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let actual = calendar.dateComponents([.year, .month, .day], from: date)
        guard actual.year == year, actual.month == month, actual.day == day else { return nil }
        return date
    }

    static func validated(issued: String, expires: String, granted: String, available: String,
                          now: Date = Date()) -> Self? {
        let utc = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_US_POSIX")
        guard let start = midnight(issued, timeZone: utc), start <= now,
              let end = midnight(expires, timeZone: .current), end > now,
              granted.range(of: #"^[0-9]{1,12}(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              available.range(of: #"^[0-9]{1,12}(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let granted = Decimal(string: granted, locale: locale),
              let available = Decimal(string: available, locale: locale),
              granted > 0, available >= 0, available <= granted else { return nil }
        return Self(issued: issued, expires: expires, granted: granted, available: available, recordedAt: now)
    }

    func windows(cost: Decimal? = nil, costDetail: String? = nil) -> [LimitWindow] {
        let estimate = cost.flatMap { total in costsBaseline.map { max(0, available - max(0, total - $0)) } }
        let fraction = NSDecimalNumber(decimal: (granted - (estimate ?? available)) / granted).doubleValue
        return [
            LimitWindow(id: "credit-grant", label: estimate == nil ? L10n.t("Saved credit balance") : L10n.t("Estimated credit usage"),
                        usedFraction: fraction, detail: costDetail, resetDateLabel: expires)
        ]
    }
}

enum OpenAIAPIReporting {
    final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func page<T: Decodable>(from endpoint: URL, key: String, start: Date, end: Date,
                                    cursor: String?, session: URLSession, groupBy: [String] = []) async throws -> T {
        var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "start_time", value: String(Int(start.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(max(Int(end.timeIntervalSince1970), Int(start.timeIntervalSince1970) + 1))),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31")
        ]
        url.queryItems?.append(contentsOf: groupBy.map { URLQueryItem(name: "group_by", value: $0) })
        if let cursor { url.queryItems?.append(URLQueryItem(name: "page", value: cursor)) }
        var request = URLRequest(url: url.url!, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw UsageProviderError.needsAuth }
        if status == 403 { throw UsageProviderError.apiError(L10n.t("This key cannot read organization usage.")) }
        if status == 429 { throw UsageProviderError.rateLimited(retryAfter: 300) }
        guard (200..<300).contains(status), data.count <= 2_000_000 else {
            throw UsageProviderError.badResponse(status: status)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

}

enum OpenAIAPICosts {
    static let endpoint = URL(string: "https://api.openai.com/v1/organization/costs")!

    struct Page: Decodable {
        struct Bucket: Decodable {
            struct Result: Decodable {
                struct Amount: Decodable {
                    let value: Decimal
                    let currency: String
                }
                let amount: Amount
            }
            let startTime: Int
            let endTime: Int
            let results: [Result]
        }
        let data: [Bucket]
        let hasMore: Bool
        let nextPage: String?
    }

    struct Report: Sendable {
        var daily: [Int: Decimal] = [:]
        var total: Decimal { daily.values.reduce(0, +) }
    }

    struct Estimate: Sendable {
        let total: Decimal
        let detail: String
        let canCalibrate: Bool
    }

    static func estimate(key: String, start: Date, end: Date, session: URLSession = .shared) async throws -> Estimate {
        let report = try await report(start: Int(start.timeIntervalSince1970)) { cursor in
            try await OpenAIAPIReporting.page(from: endpoint, key: key, start: start, end: end, cursor: cursor, session: session)
        }
        let today = Int(OpenAIAPIUsage.utc.startOfDay(for: end).timeIntervalSince1970)
        let firstMissing = max(Int(start.timeIntervalSince1970),
            min(today - 86400, report.daily.keys.max().map { $0 + 86400 } ?? Int(start.timeIntervalSince1970)))
        do {
            let usage = try await OpenAIAPIUsage.unpostedTextCosts(
                key: key, start: Date(timeIntervalSince1970: Double(firstMissing)), end: end, session: session)
            return reconciled(report: report, usage: usage, today: today)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return Estimate(total: report.total,
                detail: L10n.t("Reported costs only; recent usage may be missing. Verify Credit Grants."),
                canCalibrate: false)
        }
    }

    static func reconciled(report: Report, usage: OpenAIAPIUsage.ProvisionalCosts, today: Int) -> Estimate {
        var total = report.total
        var provisional = false
        for (day, cost) in usage.daily {
            let posted = report.daily[day] ?? 0
            if report.daily[day] == nil || day >= today - 86400 {
                if cost > posted { total += cost - posted; provisional = true }
            }
        }
        let detail = usage.incomplete
            ? L10n.t("Partial estimate; some recent usage could not be priced. Verify Credit Grants.")
            : provisional
                ? L10n.t("Includes unposted text usage at short-context rates; actual charges may differ. Verify Credit Grants.")
                : L10n.t("Reported costs may lag. Verify Credit Grants for the exact balance.")
        return Estimate(total: total, detail: detail, canCalibrate: !usage.incomplete)
    }

    static func total(start: Int, fetch: (String?) async throws -> Page) async throws -> Decimal {
        try await report(start: start, fetch: fetch).total
    }

    static func report(start: Int, fetch: (String?) async throws -> Page) async throws -> Report {
        var result = Report()
        var previous = start
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<10 {
            let page = try await fetch(cursor)
            for bucket in page.data {
                guard bucket.startTime >= previous, bucket.endTime > bucket.startTime else {
                    throw UsageProviderError.apiError(L10n.t("OpenAI returned overlapping cost buckets."))
                }
                previous = bucket.endTime
                var sum: Decimal = 0
                for row in bucket.results {
                    guard row.amount.currency.lowercased() == "usd", !row.amount.value.isNaN else {
                        throw UsageProviderError.apiError(L10n.t("OpenAI returned an invalid amount or currency."))
                    }
                    sum += row.amount.value
                }
                if !bucket.results.isEmpty { result.daily[bucket.startTime] = sum }
            }
            if !page.hasMore { return result }
            guard let next = page.nextPage, !next.isEmpty, seen.insert(next).inserted else { break }
            cursor = next
        }
        throw UsageProviderError.apiError(L10n.t("OpenAI returned an incomplete cost period."))
    }
}

actor OpenAIAPICreditsProvider: UsageProvider {
    nonisolated static let providerID = "openai-api-credits"
    nonisolated static let keychainService = "openai-api-credits-admin-key"
    nonisolated static let keychainAccount = "codenotch"
    nonisolated static let preference = "openAIAPICreditGrant"
    nonisolated static let grantsURL = URL(string: "https://platform.openai.com/settings/organization/billing/credit-grants")!
    nonisolated let id = OpenAIAPICreditsProvider.providerID
    nonisolated let displayName = "ChatGPT API"
    nonisolated let glyph: ProviderGlyph = .openaiAPI

    private nonisolated static let credentials = CredentialCache<String> { _ in true }
    private var retryUntil: Date?

    nonisolated var signInRoute: SignInRoute {
        .guidance(L10n.t("Enter a read-only OpenAI organization Admin key and the current grant below."))
    }

    nonisolated func account() -> ProviderAccount? {
        guard Self.configuredGrant() != nil else { return nil }
        return ProviderAccount(label: nil, plan: nil, source: "OpenAI API", manageURL: Self.grantsURL)
    }

    nonisolated static func configuredGrant() -> OpenAIAPICreditGrant? {
        guard let data = UserDefaults.standard.data(forKey: preference) else { return nil }
        return try? JSONDecoder().decode(OpenAIAPICreditGrant.self, from: data)
    }

    nonisolated static func configure(_ grant: OpenAIAPICreditGrant, key supplied: String) async throws {
        let key = supplied.isEmpty
            ? (KeychainItem.read(service: keychainService, account: keychainAccount) ?? "")
            : supplied
        guard key.hasPrefix("sk-admin-") else { throw UsageProviderError.needsAuth }
        _ = try await OpenAIAPIUsage.metrics(key: key, now: Date())
        let data = try JSONEncoder().encode(grant)
        if !supplied.isEmpty {
            guard KeychainItem.store(service: keychainService, account: keychainAccount, value: key) else {
                throw UsageProviderError.apiError(L10n.t("Could not save the Admin key to Keychain."))
            }
        }
        credentials.forget()
        UserDefaults.standard.set(data, forKey: preference)
    }

    nonisolated func signOut() async {
        _ = KeychainItem.delete(service: Self.keychainService, account: Self.keychainAccount)
        Self.credentials.forget()
        UserDefaults.standard.removeObject(forKey: Self.preference)
    }

    nonisolated func forgetCachedCredential() {
        Self.credentials.forget()
    }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        guard let grant = Self.configuredGrant() else { throw UsageProviderError.needsAuth }
        let service = Self.keychainService
        let account = Self.keychainAccount
        let key = try Self.credentials.value(itemModifiedAt: {
            KeychainItem.modifiedAt(service: service, account: account)
        }, reload: {
            guard let key = KeychainItem.read(service: service, account: account) else {
                throw UsageProviderError.needsAuth
            }
            return key
        })
        return try await fetchSnapshot(grant: grant, now: Date(), readEstimate: { start, end in
            try await OpenAIAPICosts.estimate(key: key, start: start, end: end)
        }, persistCalibration: { updated in
            guard Self.configuredGrant() == grant, let data = try? JSONEncoder().encode(updated) else { return }
            UserDefaults.standard.set(data, forKey: Self.preference)
        }) { now in
            try await OpenAIAPIUsage.metrics(key: key, now: now)
        }
    }

    func fetchSnapshot(grant: OpenAIAPICreditGrant, now: Date,
                       readCost: ((Date, Date) async throws -> Decimal)? = nil,
                       readEstimate: ((Date, Date) async throws -> OpenAIAPICosts.Estimate)? = nil,
                       persistCalibration: ((OpenAIAPICreditGrant) -> Void)? = nil,
                       read: (Date) async throws -> CodexTokenUsage) async throws -> ProviderSnapshot {
        guard let expiry = OpenAIAPICreditGrant.midnight(grant.expires, timeZone: .current) else {
            throw UsageProviderError.needsAuth
        }
        if let retryUntil, retryUntil > now {
            throw UsageProviderError.rateLimited(retryAfter: retryUntil.timeIntervalSince(now))
        }

        let metrics: CodexTokenUsage
        do {
            metrics = try await read(now)
        } catch let UsageProviderError.rateLimited(retryAfter) {
            retryUntil = now.addingTimeInterval(max(60, retryAfter))
            throw UsageProviderError.rateLimited(retryAfter: retryAfter)
        }

        var calibrated = grant
        var cost: Decimal?
        var costDetail: String?
        if now < expiry, readCost != nil || readEstimate != nil,
           let start = OpenAIAPICreditGrant.midnight(grant.issued, timeZone: TimeZone(secondsFromGMT: 0)!) {
            do {
                let estimate: OpenAIAPICosts.Estimate
                if let readEstimate {
                    estimate = try await readEstimate(start, now)
                } else if let readCost {
                    estimate = OpenAIAPICosts.Estimate(total: try await readCost(start, now), detail: "", canCalibrate: true)
                } else { throw UsageProviderError.needsAuth }
                if calibrated.costsBaseline == nil, estimate.canCalibrate {
                    calibrated.costsBaseline = estimate.total
                    persistCalibration?(calibrated)
                }
                if calibrated.costsBaseline != nil { cost = estimate.total }
                costDetail = estimate.detail.isEmpty ? nil : estimate.detail
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        let windows = now >= expiry
            ? [LimitWindow(id: "credit-expiry", label: L10n.t("Resets"), usedText: grant.expires,
                           detail: L10n.t("Check Credit Grants for expiration or renewal."), prefersUsedText: true)]
            : calibrated.windows(cost: cost, costDetail: costDetail)
        return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                fidelity: cost == nil ? .manual : .derived, status: .ok, windows: windows,
                                headlineID: windows.first?.id, tokenUsage: metrics)
    }
}
