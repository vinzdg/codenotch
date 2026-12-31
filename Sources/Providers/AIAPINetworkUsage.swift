import Foundation

/// Parses `GET https://api.aiapi.network/v1/credits`, the account endpoint that
/// reports the prepaid balance and what was spent this calendar month (UTC):
///
/// ```json
/// { "balance_usd": 158.53, "spent_this_month_usd": 787.53, "auto_topup": true }
/// ```
///
/// AI API is prepaid, so there is no ceiling to measure against and no
/// percentage: the ring carries the balance as text and fills only when nothing
/// is left. The month's spend is a count-only row.
enum AIAPINetworkUsage {
    static let endpoint = URL(string: "https://api.aiapi.network/v1/credits")!
    static let headlineID = "balance"
    static let spendID = "spend-month"

    private struct Credits: Decodable {
        let balance_usd: Double
        let spent_this_month_usd: Double?
        let auto_topup: Bool?
    }

    private struct Refusal: Decodable {
        struct Reason: Decodable { let code: String }
        let error: Reason
    }

    static func windows(from data: Data) throws -> [LimitWindow] {
        guard let credits = try? JSONDecoder().decode(Credits.self, from: data)
        else { throw UsageProviderError.badResponse(status: 0) }

        let text = money(credits.balance_usd)
        var result = [LimitWindow(
            id: headlineID,
            label: L10n.t("Account balance (USD)"),
            // Nothing to measure against, except an account with nothing left,
            // which is worth a full ring.
            usedFraction: credits.balance_usd <= 0 ? 1 : nil,
            used: 0,
            usedText: text,
            detail: credits.auto_topup == true ? "\(text) · \(L10n.t("auto top-up on"))" : text,
            prefersUsedText: true
        )]

        // Count-only (no `usedFraction`) so `FullestHeadline` never promotes
        // the spend over the prepaid balance ring.
        if let spent = credits.spent_this_month_usd {
            result.append(LimitWindow(
                id: spendID,
                label: L10n.t("This month"),
                usedFraction: nil,
                used: 0,
                usedText: money(spent),
                detail: money(spent),
                prefersUsedText: true
            ))
        }
        return result
    }

    /// A sub-key works for models but is refused here, because the balance
    /// belongs to the account above it. Pasting it again would not help.
    static func isSubKeyRefusal(_ data: Data) -> Bool {
        (try? JSONDecoder().decode(Refusal.self, from: data))?.error.code == "subkeys_not_allowed"
    }

    static func money(_ value: Double) -> String {
        (value < 0 ? "-$" : "$")
            + String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), abs(value))
    }
}
