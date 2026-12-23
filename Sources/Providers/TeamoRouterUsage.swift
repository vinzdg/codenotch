import Foundation

/// Parses TeamoRouter's Usage and Billing API responses:
///
/// 1. `GET https://api.teamorouter.com/v1/billing/balance`:
/// ```json
/// { "balance": { "value": "85.320000", "currency": "USD" } }
/// ```
///
/// 2. `GET https://api.teamorouter.com/v1/billing/costs?start_time=…&end_time=…`:
/// ```json
/// { "start_time": 1784044800, "end_time": 1784131200,
///   "total_amount": { "value": "1.280000", "currency": "USD" },
///   "requests": 86 }
/// ```
///
/// TeamoRouter is prepaid with no subscription cap, so there is no ceiling to
/// measure against and no percentage: the ring carries the available balance
/// as text and fills only when the balance reaches zero. Recent 30-day spend
/// is appended as a count-only row when `/v1/billing/costs` answers.
enum TeamoRouterUsage {
    static let balanceEndpoint = URL(string: "https://api.teamorouter.com/v1/billing/balance")!
    static let headlineID = "balance"
    static let spendID = "spend-30d"
    /// Within the API's 90-day maximum range for `/v1/billing/costs`.
    static let spendLookback: TimeInterval = 30 * 86_400

    static func costsEndpoint(endingAt now: Date) -> URL {
        let endTime = Int(now.timeIntervalSince1970)
        let startTime = endTime - Int(spendLookback)
        var components = URLComponents(string: "https://api.teamorouter.com/v1/billing/costs")!
        components.queryItems = [
            URLQueryItem(name: "start_time", value: String(startTime)),
            URLQueryItem(name: "end_time", value: String(endTime))
        ]
        return components.url!
    }

    static func windows(fromBalance balanceData: Data, costs costsData: Data? = nil) throws -> [LimitWindow] {
        guard let root = try? JSONSerialization.jsonObject(with: balanceData) as? [String: Any],
              let balanceObj = root["balance"] as? [String: Any],
              let value = amount(balanceObj["value"])
        else { throw UsageProviderError.badResponse(status: 0) }

        let currency = normalizedCurrency(balanceObj["currency"]) ?? "USD"
        let text = formatMoney(value, currency: currency)
        let exhausted = value <= 0

        var windows = [LimitWindow(
            id: headlineID,
            label: balanceLabel(currency: currency),
            // Nothing to measure against, except an account with nothing left,
            // which is worth a full ring.
            usedFraction: exhausted ? 1 : nil,
            used: 0,
            usedText: text,
            detail: text,
            prefersUsedText: true
        )]

        if let costsData, let spend = spendWindow(from: costsData) {
            windows.append(spend)
        }

        return windows
    }

    /// Parses the optional `/v1/billing/costs` summary into a count-only row
    /// (`usedFraction == nil`) so `FullestHeadline` never promotes spend over
    /// the prepaid balance ring. Returns `nil` on any unexpected shape so a
    /// secondary endpoint change never breaks the balance reading.
    static func spendWindow(from data: Data) -> LimitWindow? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let total = root["total_amount"] as? [String: Any],
              let value = amount(total["value"])
        else { return nil }

        let currency = normalizedCurrency(total["currency"]) ?? "USD"
        let formatted = formatMoney(value, currency: currency)
        let requests = wholeNumber(root["requests"])

        let detail: String
        if let requests {
            let unit = requests == 1 ? L10n.t("request") : L10n.t("requests")
            detail = "\(formatted) · \(requests) \(unit)"
        } else {
            detail = formatted
        }

        return LimitWindow(
            id: spendID,
            label: L10n.t("Last 30 days"),
            usedFraction: nil,
            used: requests ?? 0,
            usedText: formatted,
            detail: detail,
            prefersUsedText: true
        )
    }

    private static func balanceLabel(currency: String) -> String {
        if currency == "USD" {
            return L10n.t("Account balance (USD)")
        }
        return L10n.t("Account balance (\(currency))")
    }

    /// Accepts either a decimal string (the documented wire format, e.g.
    /// `"85.320000"`) or a JSON number; rejects booleans, negatives, and
    /// non-finite values.
    private static func amount(_ any: Any?) -> Double? {
        if let text = any as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite, value >= 0 else {
                return nil
            }
            return value
        }
        if let number = any as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let value = number.doubleValue
            guard value.isFinite, value >= 0 else { return nil }
            return value
        }
        return nil
    }

    private static func wholeNumber(_ any: Any?) -> Int? {
        guard let number = any as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, value.rounded() == value,
              value <= Double(Int.max)
        else { return nil }
        return Int(value)
    }

    private static func normalizedCurrency(_ any: Any?) -> String? {
        guard let code = (any as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased(),
              !code.isEmpty
        else { return nil }
        return code
    }

    static func formatMoney(_ value: Double, currency: String = "USD") -> String {
        let formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        switch currency.uppercased() {
        case "USD": return "$\(formatted)"
        case "EUR": return "€\(formatted)"
        case "GBP": return "£\(formatted)"
        case "CNY", "JPY": return "¥\(formatted)"
        default: return "\(currency.uppercased()) \(formatted)"
        }
    }
}
