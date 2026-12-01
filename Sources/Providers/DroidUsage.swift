import Foundation

/// Parses `GET /api/billing/limits`, the endpoint Droid itself asks before it
/// warns about a limit.
///
/// Standard usage is metered three ways at once — a rolling five hours, a
/// week, and a month — each as a whole `usedPercent` with the `windowEnd` it
/// rolls over at. Droid Core has the same three, metered separately, and only
/// moves while someone works on Core models after Standard runs out.
///
/// A window whose `windowEnd` is null has not started, and one whose end has
/// passed has rolled over: Droid draws both as 0%, whatever `usedPercent`
/// still says, and so does this.
enum DroidUsage {
    struct Reading: Equatable {
        let windows: [LimitWindow]
        let block: UsageBlock?
    }

    static let headlineID = "fiveHour"
    static let weeklyID = "weekly"

    static var standardGroup: String { L10n.t("Standard") }
    static var coreGroup: String { L10n.t("Droid Core") }
    static var extraGroup: String { L10n.t("Extra usage") }

    private static var tiers: [(key: String, label: String, duration: TimeInterval?)] {
        [("fiveHour", L10n.t("5-hour usage"), 5 * 3600),
         ("weekly", L10n.t("Weekly usage"), 7 * 86_400),
         // Calendar months differ in length, so no fixed duration is claimed.
         ("monthly", L10n.t("Monthly usage"), nil)]
    }

    static func reading(from data: Data, now: Date = Date()) throws -> Reading {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageProviderError.badResponse(status: 0)
        }
        let limits = root["limits"] as? [String: Any]
        guard let standard = limits?["standard"] as? [String: Any] else {
            if root["hasActiveSubscription"] as? Bool == false {
                throw UsageProviderError.nothingMetered(L10n.t("No active Factory subscription"))
            }
            throw UsageProviderError.badResponse(status: 0)
        }

        let standardWindows = windows(in: standard, idPrefix: "", group: standardGroup, now: now)
        guard !standardWindows.isEmpty else { throw UsageProviderError.badResponse(status: 0) }

        var all = standardWindows
        // Core is only interesting once it is being spent; three empty rows
        // under every card would read as a second plan nobody is on.
        if let core = limits?["core"] as? [String: Any] {
            let coreWindows = windows(in: core, idPrefix: "core.", group: coreGroup, now: now)
            if coreWindows.contains(where: { $0.resetsAt != nil }) { all += coreWindows }
        }
        if let cents = number(root["extraUsageBalanceCents"]), cents > 0,
           let whole = Int(exactly: cents.rounded()) {
            let formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"),
                                   Double(whole) / 100)
            all.append(LimitWindow(id: "extra", group: extraGroup, label: L10n.t("Extra usage balance"),
                                   used: whole, usedText: L10n.t("$\(formatted)")))
        }
        return Reading(windows: all, block: block(for: standardWindows))
    }

    private static func windows(in tier: [String: Any], idPrefix: String, group: String,
                                now: Date) -> [LimitWindow] {
        tiers.compactMap { key, label, duration in
            guard let bucket = tier[key] as? [String: Any],
                  let percent = number(bucket["usedPercent"]), percent >= 0
            else { return nil }
            let end = (bucket["windowEnd"] as? String).flatMap(GrokCredentials.date)
            let live = end.map { $0 > now } ?? false
            return LimitWindow(id: idPrefix + key, group: group, label: label,
                               usedFraction: live ? percent / 100 : 0,
                               resetsAt: live ? end : nil, duration: duration)
        }
    }

    /// Any Standard window at its limit stops Standard models, whatever the
    /// others say; the soonest of those to roll over is when it lifts.
    private static func block(for windows: [LimitWindow]) -> UsageBlock? {
        let spent = windows.filter { ($0.usedFraction ?? 0) >= 1 && $0.resetsAt != nil }
        guard !spent.isEmpty else { return nil }
        return UsageBlock(reason: L10n.t("Standard usage limit reached"),
                          resetsAt: spent.compactMap(\.resetsAt).min())
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
}
