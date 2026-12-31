import XCTest
@testable import Codenotch

final class OpenCodeHeadlineTests: XCTestCase {
    private func openCodeSnapshot(
        rolling: Double? = 0.0,
        weekly: Double? = 0.25,
        monthly: Double? = 0.62,
        includeRolling: Bool = true,
        includeWeekly: Bool = true,
        includeMonthly: Bool = true
    ) -> ProviderSnapshot {
        var windows: [LimitWindow] = []
        if includeRolling {
            windows.append(LimitWindow(id: "rolling", label: "5h limit", usedFraction: rolling, duration: 5 * 3600))
        }
        if includeWeekly {
            windows.append(LimitWindow(id: "weekly", label: "Weekly limit", usedFraction: weekly, duration: 7 * 86_400))
        }
        if includeMonthly {
            windows.append(LimitWindow(id: "monthly", label: "Monthly limit", usedFraction: monthly, duration: 30 * 86_400))
        }
        return ProviderSnapshot(
            id: "opencode",
            displayName: "OpenCode",
            glyph: .opencode,
            fidelity: .official,
            status: .ok,
            windows: windows,
            headlineID: "rolling",
            weeklyID: "weekly",
            plan: "Go"
        )
    }

    private func codexSnapshot(session: Double = 0.1, weekly: Double = 0.8) -> ProviderSnapshot {
        ProviderSnapshot(
            id: "codex",
            displayName: "Codex",
            glyph: .openai,
            fidelity: .official,
            status: .ok,
            windows: [
                LimitWindow(id: "primary", label: "5h", usedFraction: session, duration: 5 * 3600),
                LimitWindow(id: "secondary", label: "Weekly", usedFraction: weekly, duration: 7 * 86_400),
            ],
            headlineID: "primary",
            weeklyID: "secondary"
        )
    }

    func testMonthLeadsOpenCodeRingAndKeepsAllWindowsForCard() throws {
        let drawn = AppDelegate.drawn([openCodeSnapshot(rolling: 0.0, weekly: 0.25, monthly: 0.62)],
                                      weekly: false, paced: false, fullest: false,
                                      openCodeRingPeriod: .month)
        let snap = try XCTUnwrap(drawn.first)
        XCTAssertEqual(snap.headlineID, "monthly")
        XCTAssertEqual(snap.weeklyID, "weekly")
        XCTAssertEqual(try XCTUnwrap(snap.usedFraction), 0.62, accuracy: 1e-9)
        XCTAssertEqual(snap.headlineText, "62%")
        XCTAssertEqual(snap.windows.map(\.id), ["rolling", "weekly", "monthly"])
    }

    func testWeekLeadsOpenCodeRingAndMovesFiveHourToThinRing() throws {
        let drawn = AppDelegate.drawn([openCodeSnapshot(rolling: 0.10, weekly: 0.40, monthly: 0.70)],
                                      weekly: false, paced: false, fullest: false,
                                      openCodeRingPeriod: .week)
        let snap = try XCTUnwrap(drawn.first)
        XCTAssertEqual(snap.headlineID, "weekly")
        XCTAssertEqual(snap.weeklyID, "rolling")
        XCTAssertEqual(snap.headlineText, "40%")
    }

    func testFiveHourOverridesGlobalWeeklyAndFullestForOpenCodeOnly() throws {
        let drawn = AppDelegate.drawn(
            [openCodeSnapshot(rolling: 0.05, weekly: 0.40, monthly: 0.80),
             codexSnapshot(session: 0.10, weekly: 0.75)],
            weekly: true, paced: false, fullest: true,
            openCodeRingPeriod: .fiveHour
        )
        let openCode = try XCTUnwrap(drawn.first { $0.id == "opencode" })
        let codex = try XCTUnwrap(drawn.first { $0.id == "codex" })

        XCTAssertEqual(openCode.headlineID, "rolling")
        XCTAssertEqual(openCode.weeklyID, "weekly")
        XCTAssertEqual(openCode.headlineText, "5%")

        // Other providers remain governed by the global preferences.
        XCTAssertEqual(codex.headlineID, "secondary")
        XCTAssertEqual(codex.weeklyID, "primary")
    }

    func testMonthOverridesGlobalWeeklyAndKeepsWeeklyAsThinRing() throws {
        let drawn = AppDelegate.drawn(
            [openCodeSnapshot(rolling: 0.05, weekly: 0.40, monthly: 0.20)],
            weekly: true, paced: false, fullest: false,
            openCodeRingPeriod: .month
        )
        let openCode = try XCTUnwrap(drawn.first)
        XCTAssertEqual(openCode.headlineID, "monthly")
        XCTAssertEqual(openCode.weeklyID, "weekly")
        XCTAssertEqual(openCode.headlineText, "20%")
    }

    func testDefaultRetainsCurrentBehaviorIncludingGlobalWeeklyPreference() throws {
        let base = [openCodeSnapshot(rolling: 0.05, weekly: 0.40, monthly: 0.80)]

        let plain = try XCTUnwrap(AppDelegate.drawn(base, weekly: false, paced: false, fullest: false,
                                                    openCodeRingPeriod: .default).first)
        XCTAssertEqual(plain.headlineID, "rolling")
        XCTAssertEqual(plain.weeklyID, "weekly")

        let weekly = try XCTUnwrap(AppDelegate.drawn(base, weekly: true, paced: false, fullest: false,
                                                     openCodeRingPeriod: .default).first)
        XCTAssertEqual(weekly.headlineID, "weekly")
        XCTAssertEqual(weekly.weeklyID, "rolling")

        let fullest = try XCTUnwrap(AppDelegate.drawn(base, weekly: false, paced: false, fullest: true,
                                                      openCodeRingPeriod: .default).first)
        XCTAssertEqual(fullest.headlineID, "monthly")
        XCTAssertEqual(fullest.weeklyID, "weekly")
    }

    func testFallsBackToDefaultReadingWhenChosenWindowIsMissing() throws {
        let withoutMonth = [openCodeSnapshot(rolling: 0.12, weekly: 0.55, includeMonthly: false)]

        let fallbackDefault = try XCTUnwrap(
            AppDelegate.drawn(withoutMonth, weekly: false, paced: false, fullest: false,
                              openCodeRingPeriod: .month).first)
        XCTAssertEqual(fallbackDefault.headlineID, "rolling")
        XCTAssertEqual(fallbackDefault.weeklyID, "weekly")
        XCTAssertEqual(fallbackDefault.headlineText, "12%")

        let fallbackWeekly = try XCTUnwrap(
            AppDelegate.drawn(withoutMonth, weekly: true, paced: false, fullest: false,
                              openCodeRingPeriod: .month).first)
        XCTAssertEqual(fallbackWeekly.headlineID, "weekly")
        XCTAssertEqual(fallbackWeekly.weeklyID, "rolling")
    }

    func testFallsBackWhenChosenWindowHasNoReading() throws {
        let nilMonth = [openCodeSnapshot(rolling: 0.15, weekly: 0.30, monthly: nil)]
        let snap = try XCTUnwrap(
            AppDelegate.drawn(nilMonth, weekly: false, paced: false, fullest: false,
                              openCodeRingPeriod: .month).first)
        XCTAssertEqual(snap.headlineID, "rolling")
        XCTAssertEqual(snap.headlineText, "15%")
    }

    func testAvailablePeriodsMatchReportedWindowsAndPreserveSelection() {
        XCTAssertEqual(
            OpenCodeRingPeriod.available(for: [], selecting: .default),
            [.default, .fiveHour, .week, .month]
        )
        XCTAssertEqual(
            OpenCodeRingPeriod.available(for: ["rolling", "weekly"], selecting: .default),
            [.default, .fiveHour, .week]
        )
        XCTAssertEqual(
            OpenCodeRingPeriod.available(for: ["rolling", "weekly"], selecting: .month),
            [.default, .fiveHour, .week, .month]
        )
        XCTAssertEqual(
            OpenCodeRingPeriod.available(for: ["rolling", "weekly", "monthly"], selecting: .month),
            [.default, .fiveHour, .week, .month]
        )
    }

    @MainActor
    func testPreferenceDefaultsToDefaultAndPersistsAcrossRestarts() throws {
        let suiteName = "OpenCodeHeadlineTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(Preferences(defaults: defaults).openCodeRingPeriod, .default)

        let prefs = Preferences(defaults: defaults)
        prefs.openCodeRingPeriod = .month
        XCTAssertEqual(Preferences(defaults: defaults).openCodeRingPeriod, .month)

        // Unknown raw value falls back cleanly to `.default`.
        defaults.set("unknown-period", forKey: "openCodeRingPeriod")
        XCTAssertEqual(Preferences(defaults: defaults).openCodeRingPeriod, .default)
    }
}
