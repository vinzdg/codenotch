import Foundation

/// How this Mac draws its rings, so a phone can draw the same ones. Enum
/// values travel as their persisted raw values, which are stable keys.
struct PhoneLinkRingSettings: Codable, Hashable {
    var showsRemaining = false
    var showsReading = true
    var showsWeeklyReading = false
    var weeklyRing = "off"
    var weeklyRingDashed = false
    var shutRingsWhenSpent = true
    var watchLimit = 0.50
    var criticalLimit = 0.70
    var colorTransitionStyle = "hardStep"
    /// `0xRRGGBB`, with the system accent already resolved, because the phone
    /// has no way to ask this Mac what its accent colour is.
    var accentColor: UInt32? = nil
    var busyIndicatorStyle: String? = nil
    var surfaceStyle: String? = nil
    var resetTimeFormat: String? = nil
}
