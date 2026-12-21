import Foundation

/// Which OpenCode Go limit leads the main ring.
///
/// `default` keeps the provider's five-hour lead and lets the global
/// weekly-ring and fullest-limit preferences apply as usual. Any explicit
/// period pins OpenCode's main ring to that window alone, falling back to the
/// default reading if the account did not report it.
enum OpenCodeRingPeriod: String, CaseIterable, Identifiable {
    case `default` = "default"
    case fiveHour = "rolling"
    case week = "weekly"
    case month = "monthly"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .default: return L10n.t("Default")
        case .fiveHour: return L10n.t("5 hours")
        case .week: return L10n.t("Week")
        case .month: return L10n.t("Month")
        }
    }

    /// The OpenCode `LimitWindow.id` this choice pins to the main ring, or nil
    /// for `default`.
    var windowID: String? {
        switch self {
        case .default: return nil
        case .fiveHour: return "rolling"
        case .week: return "weekly"
        case .month: return "monthly"
        }
    }

    /// Periods to offer in Settings → Accounts for the windows the account
    /// reports. Always keeps `default` and the current selection so the picker
    /// never loses a saved choice when a window is temporarily absent; when no
    /// windows have been reported yet, offers all periods.
    static func available(for reportedWindowIDs: [String],
                          selecting current: OpenCodeRingPeriod) -> [OpenCodeRingPeriod] {
        guard !reportedWindowIDs.isEmpty else { return allCases }
        let reported = Set(reportedWindowIDs)
        return allCases.filter { period in
            period == .default
                || period == current
                || (period.windowID.map { reported.contains($0) } ?? false)
        }
    }
}
