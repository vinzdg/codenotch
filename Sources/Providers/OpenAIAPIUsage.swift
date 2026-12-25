import Foundation

enum OpenAIAPIUsage {
    static let endpoint = URL(string: "https://api.openai.com/v1/organization/usage/completions")!

    struct Page: Decodable {
        struct Bucket: Decodable {
            struct Result: Decodable {
                let numModelRequests: Int
                let inputTokens: Int
                let inputCachedTokens: Int?
                let outputTokens: Int
            }
            let startTime: Int
            let endTime: Int
            let results: [Result]
        }
        let data: [Bucket]
        let hasMore: Bool
        let nextPage: String?
    }

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    static func metrics(key: String, now: Date, session: URLSession = .shared) async throws -> CodexTokenUsage {
        let start = utc.date(byAdding: .day, value: -29, to: utc.startOfDay(for: now))!
        return try await metrics(start: Int(start.timeIntervalSince1970)) { cursor in
            try await OpenAIAPIReporting.page(from: endpoint, key: key, start: start, end: now,
                                         cursor: cursor, session: session)
        }
    }

    static func metrics(start: Int, fetch: (String?) async throws -> Page) async throws -> CodexTokenUsage {
        var cursor: String?
        var seen = Set<String>()
        var previous = start
        var requests = 0
        var input = 0
        var cached = 0
        var hasCacheMetric = true
        var output = 0
        var days = [CodexTokenUsage.DailyBucket]()
        func add(_ lhs: Int, _ rhs: Int) throws -> Int {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            guard rhs >= 0, !overflow else { throw UsageProviderError.badResponse(status: 200) }
            return sum
        }
        for _ in 0..<4 {
            let page = try await fetch(cursor)
            for bucket in page.data {
                guard bucket.startTime >= previous, bucket.endTime > bucket.startTime else {
                    throw UsageProviderError.badResponse(status: 200)
                }
                previous = bucket.endTime
                var tokens = 0
                for row in bucket.results {
                    requests = try add(requests, row.numModelRequests)
                    input = try add(input, row.inputTokens)
                    output = try add(output, row.outputTokens)
                    if let n = row.inputCachedTokens {
                        cached = try add(cached, n)
                    } else {
                        hasCacheMetric = false
                    }
                    tokens = try add(tokens, add(row.inputTokens, row.outputTokens))
                }
                let day = utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(bucket.startTime)))
                let stamp = String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
                days.append(.init(startDate: stamp, tokens: tokens))
            }
            if !page.hasMore {
                return CodexTokenUsage(dailyUsageBuckets: days, apiMetrics: .init(
                    requests: requests, input: input, cachedInput: hasCacheMetric ? cached : nil, output: output))
            }
            guard let next = page.nextPage, !next.isEmpty, seen.insert(next).inserted else { break }
            cursor = next
        }
        throw UsageProviderError.badResponse(status: 200)
    }

    struct ProvisionalCosts: Sendable {
        var daily: [Int: Decimal] = [:]
        var incomplete = false
    }

    struct CostPage: Decodable {
        struct Bucket: Decodable {
            struct Result: Decodable {
                let model: String?
                let serviceTier: String?
                let batch: Bool?
                let completionWindow: String?
                let inputTokens: Int
                let inputCachedTokens: Int?
                let inputUncachedTokens: Int?
                let inputCacheWriteTokens: Int?
                let inputCacheWrite30MTokens: Int?
                let inputCacheWrite12HTokens: Int?
                let inputAudioTokens: Int?
                let inputImageTokens: Int?
                let inputCachedAudioTokens: Int?
                let inputCachedImageTokens: Int?
                let outputTokens: Int
                let outputTextTokens: Int?
                let outputAudioTokens: Int?
                let outputImageTokens: Int?
            }
            let startTime: Int
            let endTime: Int
            let results: [Result]
        }
        let data: [Bucket]
        let hasMore: Bool
        let nextPage: String?
    }

    // Standard short-context text prices, USD/million: https://developers.openai.com/api/docs/pricing
    // Longer contexts and other billable capabilities are not observable in usage aggregates.
    private static let textPrices: [String: [Decimal]] = [
        "gpt-6.3-astra": [8, 0.4, 10, 20, 40],
        "gpt-6.2-sol": [2, 0.1, 2.5, 5, 10],
        "gpt-6.1-terra": [1, 0.05, 1.25, 2.5, 5],
        "gpt-6-luna": [0.1, 0.01, 0.125, 0.25, 0.5]
    ]

    static func textCost(_ row: CostPage.Bucket.Result) -> Decimal? {
        if row.serviceTier == "incentivized-tier" { return 0 } // Complimentary data-sharing usage
        guard let model = row.model, let prices = textPrices[model],
              row.serviceTier == "default", row.batch == false,
              row.completionWindow == nil || row.completionWindow == "unlabeled",
              let cached = row.inputCachedTokens, let uncached = row.inputUncachedTokens,
              let allWrites = row.inputCacheWriteTokens, let shortWrites = row.inputCacheWrite30MTokens,
              let longWrites = row.inputCacheWrite12HTokens,
              row.inputAudioTokens == 0, row.inputImageTokens == 0,
              row.inputCachedAudioTokens == 0, row.inputCachedImageTokens == 0,
              row.outputAudioTokens == 0, row.outputImageTokens == 0,
              row.outputTextTokens == row.outputTokens else { return nil }
        let counts = [uncached, cached, shortWrites, longWrites, row.outputTokens]
        guard counts.allSatisfy({ $0 >= 0 }), row.inputTokens >= 0, allWrites >= 0,
              Decimal(shortWrites) + Decimal(longWrites) == Decimal(allWrites),
              Decimal(uncached) + Decimal(cached) + Decimal(allWrites) == Decimal(row.inputTokens) else { return nil }
        return zip(counts, prices).reduce(Decimal.zero) { $0 + Decimal($1.0) * $1.1 } / 1_000_000
    }

    static func unpostedTextCosts(key: String, start: Date, end: Date,
                                  session: URLSession = .shared) async throws -> ProvisionalCosts {
        try await unpostedTextCosts(start: Int(start.timeIntervalSince1970)) { cursor in
            try await OpenAIAPIReporting.page(from: endpoint, key: key, start: start, end: end,
                cursor: cursor, session: session, groupBy: ["model", "service_tier", "batch", "completion_window"])
        }
    }

    static func unpostedTextCosts(start: Int, fetch: (String?) async throws -> CostPage) async throws -> ProvisionalCosts {
        var result = ProvisionalCosts()
        var previous = start
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<10 {
            let page = try await fetch(cursor)
            for bucket in page.data {
                guard bucket.startTime >= previous, bucket.endTime > bucket.startTime else {
                    throw UsageProviderError.badResponse(status: 200)
                }
                previous = bucket.endTime
                var total: Decimal = 0
                for row in bucket.results {
                    if let cost = textCost(row) { total += cost }
                    else { result.incomplete = true }
                }
                result.daily[bucket.startTime] = total
            }
            if !page.hasMore { return result }
            guard let next = page.nextPage, !next.isEmpty, seen.insert(next).inserted else { break }
            cursor = next
        }
        throw UsageProviderError.badResponse(status: 200)
    }

}
