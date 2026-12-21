import Foundation

/// Parses `GET https://api.bf16.ai/v1/me`, the account endpoint that reports
/// prepaid USD balance, rate-limit tier, and active concurrency:
///
/// ```json
/// { "object": "account",
///   "balance": { "available_usd": 12.5, "reserved_usd": 0.25 },
///   "tier": { "id": "L1", "name": "Tier 1", "max_concurrent_requests": 10,
///             "max_input_tokens": null, "requests_per_minute": 60 },
///   "concurrency": { "limit": 10, "in_use": 2 },
///   "next_tier": { "id": "L2", "name": "Tier 2",
///                  "max_concurrent_requests": 30, "top_up_needed_usd": 90.0 } }
/// ```
///
/// bf16.ai is prepaid, so there is no ceiling to measure against and no
/// percentage: the ring carries the available USD balance as text and fills
/// only when it reaches zero. Any reserved hold is appended to the detail line,
/// and live concurrency is added as a count-only row when present.
enum BF16Usage {
    static let endpoint = URL(string: "https://api.bf16.ai/v1/me")!
    static let headlineID = "balance"
    static let concurrencyID = "concurrency"

    static func windows(from data: Data) throws -> [LimitWindow] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let balance = root["balance"] as? [String: Any],
              let available = amount(balance["available_usd"])
        else { throw UsageProviderError.badResponse(status: 0) }

        let reserved: Double?
        if let rawReserved = balance["reserved_usd"], !(rawReserved is NSNull) {
            guard let parsed = amount(rawReserved) else {
                throw UsageProviderError.badResponse(status: 0)
            }
            reserved = parsed
        } else {
            reserved = nil
        }

        let exhausted = available <= 0
        let text = money(available)
        var parts = [text]
        if let reserved, reserved > 0 {
            parts.append(L10n.t("\(money(reserved)) reserved"))
        }

        var result = [LimitWindow(
            id: headlineID,
            label: L10n.t("Account balance (USD)"),
            // Nothing to measure against, except an account with nothing left,
            // which is worth a full ring.
            usedFraction: exhausted ? 1 : nil,
            used: 0,
            usedText: text,
            detail: parts.joined(separator: " · "),
            prefersUsedText: true
        )]

        // Count-only (no `usedFraction`) so `FullestHeadline` never promotes
        // instantaneous concurrency over the prepaid balance ring.
        if let concurrency = root["concurrency"] as? [String: Any],
           let inUse = wholeNumber(concurrency["in_use"]),
           let limit = wholeNumber(concurrency["limit"]),
           limit > 0 {
            result.append(LimitWindow(
                id: concurrencyID,
                label: L10n.t("Concurrency"),
                usedFraction: nil,
                used: inUse,
                usedText: "\(inUse)/\(limit)",
                detail: "\(inUse) / \(limit)",
                prefersUsedText: true
            ))
        }

        return result
    }

    /// The plan name from `tier.name` (e.g. `"Free"`, `"Tier 1"`), falling back
    /// to `tier.id` when only an identifier is present.
    static func tier(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tier = root["tier"] as? [String: Any]
        else { return nil }
        if let name = (tier["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if let id = (tier["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            return id
        }
        return nil
    }

    /// A negative, boolean, or non-finite value is not a balance.
    private static func amount(_ any: Any?) -> Double? {
        guard let number = any as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0 else { return nil }
        return value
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

    static func money(_ value: Double) -> String {
        "$" + String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
