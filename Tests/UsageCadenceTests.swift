import SwiftUI
import XCTest
@testable import Codenotch

final class UsageCadenceTests: XCTestCase {
    private let fiveHours: TimeInterval = 5 * 3600
    private let oneWeek: TimeInterval = 7 * 86_400
    private let oneMonth: TimeInterval = 30 * 86_400

    func testMapsStandardDurationsToCadences() {
        XCTAssertEqual(UsageCadence(duration: fiveHours), .fiveHour)
        XCTAssertEqual(UsageCadence(duration: fiveHours + 30), .fiveHour)
        XCTAssertEqual(UsageCadence(duration: fiveHours - 30), .fiveHour)

        XCTAssertEqual(UsageCadence(duration: oneWeek), .week)
        XCTAssertEqual(UsageCadence(duration: oneWeek + 3600), .week)
        XCTAssertEqual(UsageCadence(duration: oneWeek - 3600), .week)

        for days in [28.0, 29.0, 30.0, 31.0] {
            XCTAssertEqual(UsageCadence(duration: days * 86_400), .month)
        }
    }

    func testRejectsMissingOrUnsupportedDurations() {
        let unsupported: [TimeInterval?] = [
            nil, 0, -3600, .infinity, .nan,
            3600,          // 1 hour
            86_400,        // 1 day (e.g. Claude daily pace ring)
            14 * 86_400,   // 2 weeks
            365 * 86_400,  // 1 year
        ]
        for duration in unsupported {
            XCTAssertNil(UsageCadence(duration: duration))
        }
    }

    func testDisplayedCadenceRequiresMultipleDistinctCadences() {
        let session = LimitWindow(id: "session", label: "Session", usedFraction: 0.42, duration: fiveHours)
        let weekly = LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.65, duration: oneWeek)
        let monthly = LimitWindow(id: "monthly", label: "Monthly", usedFraction: 0.20, duration: oneMonth)

        let claudeSession = ProviderSnapshot(
            id: "claude", displayName: "Claude", glyph: .claude,
            fidelity: .official, status: .ok,
            windows: [session, weekly], headlineID: "session", weeklyID: "weekly"
        )
        XCTAssertEqual(claudeSession.displayedCadence, .fiveHour)

        let claudeWeekly = ProviderSnapshot(
            id: "claude", displayName: "Claude", glyph: .claude,
            fidelity: .official, status: .ok,
            windows: [session, weekly], headlineID: "weekly", weeklyID: "session"
        )
        XCTAssertEqual(claudeWeekly.displayedCadence, .week)

        let opencodeMonthly = ProviderSnapshot(
            id: "opencode", displayName: "OpenCode", glyph: .opencode,
            fidelity: .official, status: .ok,
            windows: [session, weekly, monthly], headlineID: "monthly", weeklyID: "weekly"
        )
        XCTAssertEqual(opencodeMonthly.displayedCadence, .month)

        // Single-cadence providers stay clean — even if they have two windows of the same cadence.
        let mistralOnlyMonth = ProviderSnapshot(
            id: "mistral", displayName: "Mistral", glyph: .mistral,
            fidelity: .official, status: .ok,
            windows: [monthly], headlineID: "monthly"
        )
        XCTAssertNil(mistralOnlyMonth.displayedCadence)

        let twoMonthlyWindows = ProviderSnapshot(
            id: "cursor", displayName: "Cursor", glyph: .cursor,
            fidelity: .official, status: .ok,
            windows: [
                monthly,
                LimitWindow(id: "extra", label: "Extra", usedFraction: 0.1, duration: oneMonth),
            ],
            headlineID: "monthly"
        )
        XCTAssertNil(twoMonthlyWindows.displayedCadence)
    }

    func testDisplayedCadenceIsNilForNonStandardOrUnmeteredHeadlines() {
        let dailyPace = LimitWindow(id: "daily", label: "Today", usedFraction: 0.5, duration: 86_400)
        let session = LimitWindow(id: "session", label: "Session", usedFraction: 0.4, duration: fiveHours)
        let weekly = LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.6, duration: oneWeek)

        let dailySnapshot = ProviderSnapshot(
            id: "claude", displayName: "Claude", glyph: .claude,
            fidelity: .official, status: .ok,
            windows: [dailyPace, session, weekly], headlineID: "daily"
        )
        XCTAssertNil(dailySnapshot.displayedCadence)

        let countOnly = ProviderSnapshot(
            id: "count", displayName: "Count", glyph: .cursor,
            fidelity: .official, status: .ok,
            windows: [
                LimitWindow(id: "c", label: "Calls", used: 12, duration: fiveHours),
                weekly,
            ],
            headlineID: "c"
        )
        XCTAssertNil(countOnly.displayedCadence)
    }

    @MainActor
    func testProviderCellRespectsShowsUsageCadenceToggle() {
        let snapshot = ProviderSnapshot(
            id: "claude", displayName: "Claude", glyph: .claude,
            fidelity: .official, status: .ok,
            windows: [
                LimitWindow(id: "session", label: "Session", usedFraction: 0.42, duration: fiveHours),
                LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.65, duration: oneWeek),
            ],
            headlineID: "session", weeklyID: "weekly"
        )

        let offCell = ProviderCell(snapshot: snapshot)
        XCTAssertNil(offCell.displayedCadence)

        let onCell = ProviderCell(snapshot: snapshot, showsUsageCadence: true)
        XCTAssertEqual(onCell.displayedCadence, .fiveHour)
    }

    func testCadencePillsClearBezelAndAdjacentCells() {
        let rowWidth = 3 * NotchLayout.cadencePillWidth + 2 * NotchLayout.cadencePillSpacing
        XCTAssertLessThan(rowWidth, NotchLayout.ringDiameter,
                          "cadence pills should stay narrower than the ring")

        let protrusion = NotchLayout.cadencePillGap + NotchLayout.cadencePillHeight
        XCTAssertLessThan(protrusion, NotchLayout.ringMargin(for: .top),
                          "cadence pills reach past the horizontal notch edge")
        XCTAssertLessThan(protrusion, NotchLayout.padBottom,
                          "cadence pills reach past the bottom of a vertical notch")

        let outsideOverhang = NotchLayout.weeklyOutsideRadius + NotchLayout.weeklyRingStroke / 2
            - NotchLayout.ringDiameter / 2
        XCTAssertLessThan(protrusion + outsideOverhang, NotchLayout.cellSpacing,
                          "cadence pills collide with the next cell's outside weekly ring")
    }
}

@MainActor
final class UsageCadencePreferenceTests: XCTestCase {
    func testDefaultsOffAndSurvivesARelaunch() throws {
        let name = "UsageCadencePreferenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertFalse(Preferences(defaults: defaults).showUsageCadence)
        Preferences(defaults: defaults).showUsageCadence = true
        XCTAssertTrue(Preferences(defaults: defaults).showUsageCadence)
    }
}

@MainActor
final class UsageCadenceRenderTests: XCTestCase {
    private func render(_ model: NotchViewModel) -> NSBitmapImageRep? {
        let size = model.panelSize
        let renderer = ImageRenderer(
            content: NotchRootView(model: model)
                .frame(width: size.width, height: size.height)
                .environment(\.codenotchHeadlessGlass, true)
                .environment(\.colorScheme, .dark)
        )
        renderer.scale = 2
        guard let image = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image)
    }

    private func colouredPixels(_ rep: NSBitmapImageRep) -> Int {
        var count = 0
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   c.alphaComponent > 0.2, c.saturationComponent > 0.3 {
                    count += 1
                }
            }
        }
        return count
    }

    private func makeModel(windows: [LimitWindow], headlineID: String, showCadence: Bool) -> NotchViewModel {
        let model = NotchViewModel()
        model.edge = .right
        model.isExpanded = true
        model.accentColor = .blue
        model.surfaceStyle = .solid
        model.showUsageCadence = showCadence
        model.snapshots = [
            ProviderSnapshot(
                id: "claude", displayName: "Claude", glyph: .claude,
                fidelity: .official, status: .ok,
                windows: windows, headlineID: headlineID
            )
        ]
        return model
    }

    func testCadencePillsPaintOnlyWhenEnabledAndMultiCadence() throws {
        let multiWindows = [
            LimitWindow(id: "session", label: "Session", usedFraction: 0.4, duration: 5 * 3600),
            LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.6, duration: 7 * 86_400),
        ]
        let multiOff = try XCTUnwrap(render(makeModel(windows: multiWindows, headlineID: "session", showCadence: false)))
        let multiOn = try XCTUnwrap(render(makeModel(windows: multiWindows, headlineID: "session", showCadence: true)))
        XCTAssertGreaterThan(colouredPixels(multiOn), colouredPixels(multiOff),
                             "multi-cadence provider should paint coloured cadence pills when enabled")

        let singleWindows = [
            LimitWindow(id: "monthly", label: "Monthly", usedFraction: 0.4, duration: 30 * 86_400),
        ]
        let singleOff = try XCTUnwrap(render(makeModel(windows: singleWindows, headlineID: "monthly", showCadence: false)))
        let singleOn = try XCTUnwrap(render(makeModel(windows: singleWindows, headlineID: "monthly", showCadence: true)))
        XCTAssertEqual(colouredPixels(singleOn), colouredPixels(singleOff),
                       "single-cadence provider should stay clean even when the toggle is enabled")
    }
}
