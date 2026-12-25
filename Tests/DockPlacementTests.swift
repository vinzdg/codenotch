import XCTest
@testable import Codenotch

/// Issue #652: when the macOS Dock auto-hides and is wide on a smaller display,
/// Codedock must neither overflow the display's right edge nor sit on top of
/// the visible Dock — it falls back cleanly above the Dock inside the screen.
@MainActor
final class DockPlacementTests: XCTestCase {
    private let airScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    /// Auto-hidden Dock leaves `visibleFrame.minY == frame.minY` even while shown.
    private let autoHideVisible = CGRect(x: 0, y: 0, width: 1440, height: 875)

    /// Wide Dock on a 1440pt MacBook Air: neither left nor right has 350pt of
    /// room. With `preferredLeft == true`, falling back to `right` previously
    /// skipped the right-edge check and pushed the pill past `screen.maxX`.
    func testWideDockWithLeftPreferenceDoesNotOverflowRightEdge() throws {
        let wideDock = CGRect(x: 160, y: 10, width: 1120, height: 62)
        let result = try XCTUnwrap(DockChatController.placement(
            dockRow: wideDock,
            screens: [(airScreen, autoHideVisible)],
            mainScreenFrame: airScreen,
            preferredLeft: true
        ))

        XCTAssertGreaterThanOrEqual(result.frame.minX, airScreen.minX + 6)
        XCTAssertLessThanOrEqual(result.frame.maxX, airScreen.maxX - 6,
                                 "pill overflowed right edge: maxX=\(result.frame.maxX) > \(airScreen.maxX - 6)")
        XCTAssertGreaterThanOrEqual(result.frame.minY, wideDock.maxY,
                                    "pill overlapped visible auto-hidden Dock: minY=\(result.frame.minY) < dock.maxY=\(wideDock.maxY)")
    }

    /// With `preferredLeft == false` and an auto-hidden wide Dock shown at the
    /// bottom, `visibleFrame.minY` is still 0, so the fallback must clear
    /// `dockRow.maxY` rather than parking at `screen.minY + 14` on top of the Dock.
    func testWideAutoHiddenDockPlacesPillAboveDockWhenNeitherSideFits() throws {
        let wideDock = CGRect(x: 160, y: 10, width: 1120, height: 62)
        let result = try XCTUnwrap(DockChatController.placement(
            dockRow: wideDock,
            screens: [(airScreen, autoHideVisible)],
            mainScreenFrame: airScreen,
            preferredLeft: false
        ))

        XCTAssertGreaterThanOrEqual(result.frame.minX, airScreen.minX + 6)
        XCTAssertLessThanOrEqual(result.frame.maxX, airScreen.maxX - 6)
        XCTAssertGreaterThanOrEqual(result.frame.minY, wideDock.maxY + 8,
                                    "pill overlapped visible auto-hidden Dock: minY=\(result.frame.minY)")
    }

    /// When the Dock slides down off-screen while auto-hiding, the pill stays
    /// above the display's bottom edge rather than dipping below `screen.minY`.
    func testSlidingAutoHideDockDoesNotDragPillBelowBottomEdge() throws {
        let slidingDock = CGRect(x: 420, y: -25, width: 600, height: 62)
        let result = try XCTUnwrap(DockChatController.placement(
            dockRow: slidingDock,
            screens: [(airScreen, autoHideVisible)],
            mainScreenFrame: airScreen,
            preferredLeft: false
        ))

        XCTAssertGreaterThanOrEqual(result.frame.minY, airScreen.minY + 6)
    }

    /// Normal case: enough room beside the Dock keeps the pill beside it at
    /// the Dock's scale.
    func testNarrowDockStillPlacesPillBesidePreferredSide() throws {
        let narrowDock = CGRect(x: 470, y: 10, width: 500, height: 62)
        let result = try XCTUnwrap(DockChatController.placement(
            dockRow: narrowDock,
            screens: [(airScreen, autoHideVisible)],
            mainScreenFrame: airScreen,
            preferredLeft: false
        ))

        XCTAssertEqual(result.frame.minX, narrowDock.maxX + 14, accuracy: 0.5)
        XCTAssertLessThanOrEqual(result.frame.maxX, airScreen.maxX - 6)
    }
}
