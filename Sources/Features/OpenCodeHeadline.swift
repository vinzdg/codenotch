import Foundation

/// Pins OpenCode Go's main ring to a chosen period (`rolling`, `weekly`, or
/// `monthly`) instead of the default five-hour window or global ring-lead
/// preference.
///
/// Laid over snapshots on the way out in `AppDelegate.drawn`, like
/// `WeeklyHeadline` and `FullestHeadline`: the store, menu bar, and alert/reset
/// watchers keep the vendor's own windows unchanged.
///
/// - `.default` leaves the snapshot untouched so the default reading and global
///   ring-lead preferences (`weeklyHeadline`, `fullestLimitHeadline`) continue
///   to apply.
/// - Any explicit period applies only to OpenCode (`id == "opencode"`). If the
///   chosen window is temporarily absent from the snapshot, the snapshot is
///   returned untouched, falling back to the default reading.
/// - When `"weekly"` leads, the thin second ring takes `"rolling"` (when
///   present); when `"rolling"` or `"monthly"` leads, the thin ring stays on
///   `"weekly"` (when present).
enum OpenCodeHeadline {
    static let providerID = "opencode"

    static func apply(to snapshot: ProviderSnapshot, period: OpenCodeRingPeriod) -> ProviderSnapshot {
        guard snapshot.providerID == providerID,
              let targetID = period.windowID,
              snapshot.windows.contains(where: { $0.id == targetID && $0.usedFraction != nil })
        else { return snapshot }

        var led = snapshot
        led.headlineID = targetID
        switch period {
        case .default:
            return snapshot
        case .week:
            led.weeklyID = snapshot.windows.contains(where: { $0.id == "rolling" }) ? "rolling" : nil
        case .fiveHour, .month:
            led.weeklyID = snapshot.windows.contains(where: { $0.id == "weekly" }) ? "weekly" : nil
        }
        return led
    }

    static func apply(to snapshots: [ProviderSnapshot], period: OpenCodeRingPeriod) -> [ProviderSnapshot] {
        guard period != .default else { return snapshots }
        return snapshots.map { apply(to: $0, period: period) }
    }
}
