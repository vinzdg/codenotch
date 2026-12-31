import AppKit
import XCTest
@testable import Codenotch

@MainActor
final class NotchContextMenuTests: XCTestCase {
    func testContextMenuStructureAndConsolidation() {
        let controller = NotchWindowController()
        let menu = controller.contextMenu()

        let nonSeparators = menu.items.filter { !$0.isSeparatorItem }
        let titles = nonSeparators.map(\.title)

        XCTAssertEqual(titles, [
            L10n.t("Keep open when active"),
            L10n.t("Refresh now"),
            L10n.t("Settings…"),
            L10n.t("Quit Codenotch")
        ])

        let refreshItem = menu.items.first { $0.title == L10n.t("Refresh now") }
        XCTAssertEqual(refreshItem?.keyEquivalent, "r")

        let settingsItem = menu.items.first { $0.title == L10n.t("Settings…") }
        XCTAssertEqual(settingsItem?.keyEquivalent, ",")

        let quitItem = menu.items.first { $0.title == L10n.t("Quit Codenotch") }
        XCTAssertEqual(quitItem?.keyEquivalent, "q")

        for item in menu.items {
            XCTAssertFalse(item.title.contains("Sign in to"), "Found provider sign-in item in menu: \(item.title)")
        }
    }

    private func defaults() -> UserDefaults {
        let suite = "NotchContextMenuTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testAppearanceDrivesMenuAndPinForEveryCombination() throws {
        let preferences = Preferences(defaults: defaults())
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        defer { fleet.stop() }
        fleet.bindVisibility(to: preferences)
        fleet.reconcileForTesting(screens: [SyntheticNSScreen(number: 921)])
        let controller = try XCTUnwrap(fleet.controllersForTesting.first)

        let parent = L10n.t("Keep open when active")
        let child = L10n.t("Always keep open")
        for enabled in [false, true] {
            preferences.keepOpenWhileSessionActive = enabled
            for always in [false, true] {
                preferences.alwaysKeepOpen = always
                // Return from each other mode with the same saved choices.
                for visibility in [NotchVisibility.alwaysShow, .onHover, .hidden, .onHover] {
                    preferences.notchVisibility = visibility
                    let hover = visibility == .onHover
                    let menu = controller.contextMenu()
                    let titles = menu.items.prefix { !$0.isSeparatorItem }.map(\.title)
                    let pinned = hover && enabled && always
                    XCTAssertEqual(controller.model.isPinned, pinned)
                    XCTAssertEqual(controller.model.isExpanded, visibility == .alwaysShow || pinned)
                    if hover {
                        XCTAssertEqual(titles, enabled ? [parent, child] : [parent])
                        let item = try XCTUnwrap(menu.item(withTitle: parent))
                        XCTAssertEqual(item.state, enabled ? .on : .off)
                        XCTAssertTrue(item.isEnabled)
                        XCTAssertEqual(item.keyEquivalent, "")
                        if enabled {
                            let nested = try XCTUnwrap(menu.item(withTitle: child))
                            XCTAssertEqual(nested.indentationLevel, item.indentationLevel + 1)
                            XCTAssertEqual(nested.state, always ? .on : .off)
                            XCTAssertTrue(nested.isEnabled)
                            XCTAssertEqual(nested.keyEquivalent, "")
                        }
                    } else {
                        XCTAssertEqual(titles.first, L10n.t("Refresh now"))
                        XCTAssertNil(menu.item(withTitle: parent))
                        XCTAssertNil(menu.item(withTitle: child))
                    }
                }
            }
        }
    }

    func testBindingAfterPanelCreationWiresBothMenuActions() throws {
        let preferences = Preferences(defaults: defaults())
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        defer { fleet.stop() }
        fleet.reconcileForTesting(screens: [SyntheticNSScreen(number: 929)])
        let controller = try XCTUnwrap(fleet.controllersForTesting.first)
        let menu = controller.contextMenu()
        fleet.bindVisibility(to: preferences)
        menu.performActionForItem(at: 0)
        XCTAssertTrue(preferences.keepOpenWhileSessionActive)
        let updated = controller.contextMenu()
        XCTAssertEqual(updated.item(at: 1)?.title, L10n.t("Always keep open"))
        updated.performActionForItem(at: 1)
        XCTAssertTrue(preferences.alwaysKeepOpen)
        XCTAssertTrue(controller.model.isPinned)
        XCTAssertTrue(controller.model.isExpanded)
    }

    func testMenuEnablesAnExistingSessionAndThePinOverridesFullScreen() throws {
        let preferences = Preferences(defaults: defaults())
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        defer { fleet.stop() }
        fleet.bindVisibility(to: preferences)
        let screen = SyntheticNSScreen(number: 924)
        fleet.reconcileForTesting(screens: [screen])
        let controller = try XCTUnwrap(fleet.controllersForTesting.first)
        // Stop the cursor poll so only the menu action can schedule the fold.
        controller.stop()
        controller.relocate(on: screen)
        controller.isFullScreenActive = { false }
        let waiting = AgentSession(id: "test", name: "Test", detail: "", state: .waiting,
                                   waitingFor: "Input", since: Date())
        fleet.setSessions(providerID: "test", sessions: [waiting])
        XCTAssertFalse(controller.model.isExpanded)
        controller.contextMenu().performActionForItem(at: 0)
        XCTAssertTrue(controller.model.isExpanded)
        XCTAssertFalse(controller.model.isPinned)

        controller.isFullScreenActive = { true }
        controller.handleActiveSpaceOrAppChange()
        XCTAssertFalse(controller.model.isExpanded)
        controller.contextMenu().performActionForItem(at: 1)
        XCTAssertTrue(controller.model.isExpanded)
        XCTAssertTrue(controller.model.isPinned)
        controller.handleActiveSpaceOrAppChange()
        XCTAssertTrue(controller.model.isExpanded)
        controller.contextMenu().performActionForItem(at: 1)
        XCTAssertFalse(controller.model.isPinned)
        XCTAssertTrue(controller.model.handlesTuckedAway)
        XCTAssertTrue(controller.model.isExpanded, "Releasing the pin must allow the usual hover grace.")
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        XCTAssertFalse(controller.model.isExpanded)
        controller.isFullScreenActive = { false }
        controller.handleActiveSpaceOrAppChange()
        XCTAssertTrue(controller.model.isExpanded)
    }

    func testMenuWritesBothSettingsAcrossDisplays() throws {
        let store = defaults()
        let preferences = Preferences(defaults: store)
        XCTAssertFalse(preferences.alwaysKeepOpen)
        let first = SyntheticNSScreen(number: 922)
        let second = SyntheticNSScreen(number: 923)
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        defer { fleet.stop() }
        fleet.bindVisibility(to: preferences)
        fleet.reconcileForTesting(screens: [first])
        let a = try XCTUnwrap(fleet.controllersForTesting.first)
        a.contextMenu().performActionForItem(at: 0)
        XCTAssertTrue(preferences.keepOpenWhileSessionActive)
        XCTAssertFalse(a.model.isExpanded)
        a.contextMenu().performActionForItem(at: 1)
        XCTAssertTrue(preferences.alwaysKeepOpen)
        XCTAssertTrue(a.model.isPinned)
        XCTAssertTrue(a.model.isExpanded)

        fleet.reconcileForTesting(screens: [first, second])
        let b = try XCTUnwrap(fleet.controllersByDisplayKeyForTesting[NotchFleet.key(for: second)])
        XCTAssertTrue(b.model.isExpanded)
        XCTAssertTrue(b.model.isPinned)
        XCTAssertEqual(b.contextMenu().item(at: 1)?.state, .on)
        b.contextMenu().performActionForItem(at: 0)
        XCTAssertFalse(preferences.keepOpenWhileSessionActive)
        XCTAssertTrue(Preferences(defaults: store).alwaysKeepOpen)
        XCTAssertFalse(a.model.isPinned)
        XCTAssertFalse(b.model.isPinned)
        XCTAssertEqual(a.contextMenu().item(at: 0)?.state, .off)

        preferences.keepOpenWhileSessionActive = true
        XCTAssertTrue(a.model.isPinned && b.model.isPinned)
        b.contextMenu().performActionForItem(at: 1)
        XCTAssertFalse(preferences.alwaysKeepOpen)
        XCTAssertEqual(a.contextMenu().item(at: 1)?.state, .off)
        preferences.alwaysKeepOpen = true
        preferences.notchVisibility = .hidden
        XCTAssertFalse(a.model.isExpanded || b.model.isExpanded)
        XCTAssertTrue(Preferences(defaults: store).alwaysKeepOpen)
        XCTAssertTrue(Preferences(defaults: store).keepOpenWhileSessionActive)
    }

    func testRelaunchRespectsVisibilityAndRestoresThePinOnHover() throws {
        let store = defaults()
        let preferences = Preferences(defaults: store)
        preferences.keepOpenWhileSessionActive = true
        preferences.alwaysKeepOpen = true
        for visibility in NotchVisibility.allCases {
            preferences.notchVisibility = visibility
            let restored = Preferences(defaults: store)
            let fleet = NotchFleet(scope: .allDisplays, edge: .right)
            defer { fleet.stop() }
            fleet.bindVisibility(to: restored)
            fleet.reconcileForTesting(screens: [SyntheticNSScreen(number: 930)])
            let panel = try XCTUnwrap(fleet.controllersForTesting.first)
            XCTAssertEqual(panel.model.isPinned, visibility == .onHover)
            XCTAssertEqual(panel.model.isExpanded, visibility != .hidden)
            XCTAssertEqual(panel.model.isAlwaysOn, visibility == .alwaysShow)

            restored.notchVisibility = .onHover
            XCTAssertTrue(panel.model.isPinned)
            XCTAssertTrue(panel.model.isExpanded)
            XCTAssertFalse(panel.model.isAlwaysOn)
        }
    }

    func testNewDisplayStartsOpenDuringABusySession() throws {
        let preferences = Preferences(defaults: defaults())
        preferences.keepOpenWhileSessionActive = true
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        defer { fleet.stop() }
        fleet.apply(autoHideMode: .never)
        fleet.bindVisibility(to: preferences)
        let first = SyntheticNSScreen(number: 931)
        let second = SyntheticNSScreen(number: 932)
        fleet.reconcileForTesting(screens: [first])
        let busy = AgentSession(id: "test", name: "Test", detail: "", state: .busy,
                                waitingFor: nil, since: Date())
        fleet.setSessions(providerID: "test", sessions: [busy])
        fleet.reconcileForTesting(screens: [first, second])

        let panel = try XCTUnwrap(fleet.controllersByDisplayKeyForTesting[NotchFleet.key(for: second)])
        XCTAssertTrue(panel.model.isExpanded)
        XCTAssertFalse(panel.model.isPinned)
        XCTAssertEqual(panel.contextMenu().item(at: 0)?.state, .on)
        XCTAssertEqual(panel.contextMenu().item(at: 1)?.state, .off)
    }
}
