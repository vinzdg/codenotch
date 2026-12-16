import SwiftUI
import XCTest
@testable import Codenotch

@MainActor
final class SettingsMergeTests: XCTestCase {
    private typealias Row = SettingsView.NotchSizeSettings.Row

    private struct Measurement: Equatable {
        let frame: CGRect
        let row: Row?
        let merged: Bool
    }

    private struct Frames: PreferenceKey {
        static let defaultValue: [Int: Measurement] = [:]

        static func reduce(value: inout [Int: Measurement], nextValue: () -> [Int: Measurement]) {
            value.merge(nextValue()) { _, new in new }
        }
    }

    private struct MeasuredForm: View {
        @ObservedObject var preferences: Preferences
        let topEdgeHasACutout: Bool
        let record: ([Int: Measurement]) -> Void

        @ViewBuilder private var rows: some View {
            let hardwareSized = topEdgeHasACutout && preferences.notchJoinsCutout
            SettingsView.readingRows(isOn: $preferences.showsNotchReadings,
                                     topEdgeHasACutout: topEdgeHasACutout, hardwareSized: hardwareSized)
            SettingsView.NotchSizeSettings(preferences: preferences, topEdgeHasACutout: topEdgeHasACutout,
                                           hardwareSized: hardwareSized, resetPosition: {})
        }

        var body: some View {
            let merged = preferences.notchJoinsCutout
            Form {
                Section {
                    Group(subviews: rows) { children in
                        ForEach(children.indices, id: \.self) { i in
                            let row = children[i].containerValues.tag(for: Row.self)
                            children[i].background {
                                GeometryReader { proxy in
                                    Color.clear.preference(key: Frames.self, value: [
                                        i: Measurement(frame: proxy.frame(in: .global), row: row, merged: merged)
                                    ])
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .transaction(value: merged) { $0.animation = nil }
            .onPreferenceChange(Frames.self, perform: record)
        }
    }

    func testMergePreservesEveryGroupedFormRow() {
        let name = "SettingsMergeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.notchEdge = .top
        preferences.notchJoinsCutout = false
        preferences.showsNotchReadings = true

        func check(width: CGFloat, type: DynamicTypeSize, custom: Bool, cutout: Bool) {
            preferences.usesCustomNotchScale = custom
            var measured = [Int: Measurement]()
            let view = MeasuredForm(preferences: preferences, topEdgeHasACutout: cutout) { measured = $0 }
                .dynamicTypeSize(type)
                .defaultAppStorage(defaults)
                .frame(width: width, height: 850)
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView?.addSubview(host)
            defer { window.contentView = nil }

            // The merge flag proves that the preference came from the new
            // layout pass, even when all the frames are exactly the same.
            func frames(merged: Bool) -> [Int: CGRect] {
                host.layoutSubtreeIfNeeded()
                let deadline = Date().addingTimeInterval(1)
                let count = cutout ? 11 : 7
                repeat {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                } while (measured.count != count || measured.values.contains { $0.merged != merged }) && Date() < deadline
                XCTAssertEqual(measured.count, count)
                XCTAssertTrue(measured.values.allSatisfy { $0.merged == merged && !$0.frame.isEmpty })
                let order = measured.values.sorted { $0.frame.minY < $1.frame.minY }.compactMap(\.row)
                XCTAssertEqual(order, cutout ? [.size, .merge, .fontSize] : [.size, .fontSize])
                return measured.mapValues(\.frame)
            }

            let before = frames(merged: false)
            preferences.setNotchJoinsCutoutFromSettings(true)
            XCTAssertEqual(frames(merged: true), before, "\(width), \(type), custom \(custom), cutout \(cutout)")
            preferences.setNotchJoinsCutoutFromSettings(false)
            XCTAssertEqual(frames(merged: false), before)
        }

        for width: CGFloat in [380, 640, 792] {
            for type: DynamicTypeSize in [.large, .accessibility3] {
                for custom in [false, true] {
                    check(width: width, type: type, custom: custom, cutout: true)
                }
            }
            check(width: width, type: .large, custom: false, cutout: false)
        }
    }

    private struct Screen: ScreenDescribing {
        let displayIdentifier: String?
        let hardwareNotch: HardwareNotch?
        let frameValue = CGRect.zero
        let visibleFrameValue = CGRect.zero
    }

    func testHardwareSizeFollowsTheDisplaysChosenByTheFleet() {
        let name = "SettingsMergeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        let laptop = Screen(displayIdentifier: "built-in", hardwareNotch: HardwareNotch(width: 200, height: 32))
        let external = Screen(displayIdentifier: "desk", hardwareNotch: nil)
        func hardwareSized(_ screens: [Screen], active: Screen?) -> Bool {
            SettingsView.sizeIsDecidedByTheHardware(preferences: preferences, screens: screens, activeScreen: active)
        }

        preferences.notchEdge = .top
        preferences.notchJoinsCutout = true
        preferences.notchScope = .mainDisplay
        preferences.displayPreference = .followActiveWindow
        XCTAssertTrue(hardwareSized([external, laptop], active: laptop))
        XCTAssertFalse(hardwareSized([laptop, external], active: external))
        preferences.displayPreference = .display("desk")
        XCTAssertFalse(hardwareSized([external, laptop], active: laptop))
        preferences.displayPreference = .display("built-in")
        XCTAssertTrue(hardwareSized([external, laptop], active: external))
        XCTAssertFalse(hardwareSized([external], active: nil))

        preferences.notchScope = .allDisplays
        XCTAssertFalse(hardwareSized([laptop, external], active: laptop))
        XCTAssertFalse(hardwareSized([], active: nil))
        XCTAssertTrue(hardwareSized([laptop], active: laptop))
        preferences.notchJoinsCutout = false
        XCTAssertFalse(hardwareSized([laptop], active: laptop))
        preferences.notchJoinsCutout = true
        preferences.notchEdge = .left
        XCTAssertFalse(hardwareSized([laptop], active: laptop))
    }

    func testSizeFeedbackAndSavedChoices() {
        let name = "SettingsMergeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.notchSize = .medium
        preferences.customNotchScale = 1.25
        var feedback = SettingsView.SizeFeedback()
        var last = preferences.notchScale
        func check(_ expected: Int, merged: Bool = true, reduce: Bool = false, line: UInt = #line) {
            let scale = feedback.settledScale(preferences.notchScale)
            feedback.sizeChanged(from: last, to: scale, hardwareSized: merged, reduceMotion: reduce)
            last = scale
            XCTAssertEqual(feedback.trigger, expected, line: line)
        }

        preferences.notchSize = .small
        check(0, merged: false)
        preferences.notchSize = .medium
        check(0, reduce: true)
        preferences.notchSize = .large
        check(1)
        preferences.usesCustomNotchScale = true
        check(1) // Both choices are 125%.

        // Keyboard and VoiceOver adjustments have no editing callbacks.
        preferences.customNotchScale = 0.8
        check(2)
        feedback.dragStart = preferences.notchScale
        for tick in [0.9, 1.0, 1.1] {
            preferences.customNotchScale = tick
            check(2)
        }
        feedback.dragStart = nil
        check(3)
        feedback.dragStart = preferences.notchScale
        preferences.customNotchScale = 1.2
        check(3)
        preferences.customNotchScale = 1.1
        feedback.dragStart = nil
        check(3)

        preferences.usesCustomNotchScale = false
        check(4)
        preferences.usesCustomNotchScale = true
        check(5)
        let saved = Preferences(defaults: defaults)
        XCTAssertEqual(saved.notchSize, .large)
        XCTAssertTrue(saved.usesCustomNotchScale)
        XCTAssertEqual(saved.customNotchScale, 1.1)
    }
}
