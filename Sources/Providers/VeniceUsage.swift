import Foundation

/// Parses `GET https://api.venice.ai/api/v1/api_keys/rate_limits`, the one
/// documented endpoint that reports what an API key can spend:
///
/// ```json
/// { "data": { "accessPermitted": true,
///             "apiTier": { "id": "paid", "isCharged": true },
///             "balances": { "USD": 50.23, "DIEM": 100.023, "BUNDLED_CREDITS": 25 },
///             "nextEpochBegins": "2025-05-07T00:00:00.000Z", … } }
/// ```
///
/// Venice is prepaid, so there is no ceiling to measure against and no
/// percentage: the ring carries the balance as text, and fills only when
/// every balance is gone. USD leads; DIEM and bundled credits ride in the
/// detail line, and take the headline only when USD is empty and they are not.
enum VeniceUsage {
    static let endpoint = URL(string: "https://api.venice.ai/api/v1/api_keys/rate_limits")!
    static let headlineID = "balance"

    static func windows(from data: Data) throws -> [LimitWindow] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let balances = payload["balances"] as? [String: Any]
        else { throw UsageProviderError.badResponse(status: 0) }

        let usd = amount(balances["USD"])
        let diem = amount(balances["DIEM"])
        let credits = amount(balances["BUNDLED_CREDITS"])
        // A response that names none of the three is the shape changing under
        // us, not an empty account.
        guard usd != nil || diem != nil || credits != nil else {
            throw UsageProviderError.badResponse(status: 0)
        }

        let exhausted = (usd ?? 0) <= 0 && (diem ?? 0) <= 0 && (credits ?? 0) <= 0
        let label: String
        let text: String
        if (usd ?? 0) > 0 || exhausted {
            label = L10n.t("Account balance (USD)")
            text = money(usd ?? 0)
        } else if (diem ?? 0) > 0 {
            label = L10n.t("Account balance (DIEM)")
            text = number(diem ?? 0) + " DIEM"
        } else {
            label = L10n.t("Account balance (credits)")
            text = number(credits ?? 0)
        }

        var parts: [String] = []
        if let usd { parts.append(money(usd)) }
        if let diem { parts.append(number(diem) + " DIEM") }
        if let credits { parts.append(L10n.t("\(number(credits)) bundled credits")) }

        return [LimitWindow(
            id: headlineID,
            label: label,
            // Nothing to measure against, except an account with nothing left,
            // which is worth a full ring.
            usedFraction: exhausted ? 1 : nil,
            used: 0,
            usedText: text,
            detail: parts.joined(separator: " · "),
            resetsAt: date(payload["nextEpochBegins"]),
            prefersUsedText: true
        )]
    }

    /// The plan, as Venice names its tier (`paid`, `free`), for the settings row.
    static func tier(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let id = (payload["apiTier"] as? [String: Any])?["id"] as? String,
              !id.isEmpty
        else { return nil }
        return id.capitalized
    }

    /// A negative or non-finite balance is not a balance.
    private static func amount(_ any: Any?) -> Double? {
        guard let value = (any as? NSNumber)?.doubleValue, value.isFinite, value >= 0 else { return nil }
        return value
    }

    static func money(_ value: Double) -> String {
        "$" + String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    static func number(_ value: Double) -> String {
        String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func date(_ any: Any?) -> Date? {
        guard let text = any as? String else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}
