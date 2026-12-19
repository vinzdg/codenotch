import AppKit
import SwiftUI
import XCTest
@testable import Codenotch

@MainActor
final class CursorGeometryTests: XCTestCase {
    private struct Screen: ScreenDescribing {
        var frameValue = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
        var visibleFrameValue: CGRect { frameValue }
        var hardwareNotch: HardwareNotch?
        var displayIdentifier: String? { "same-display" }
    }

    private func model(edge: NotchEdge = .right, expanded: Bool = true) -> NotchViewModel {
        let model = NotchViewModel()
        model.edge = edge
        model.snapshots = (0..<3).map {
            ProviderSnapshot(id: "p\($0)", displayName: "Provider", glyph: .claude,
                             fidelity: .official, status: .ok, windows: [])
        }
        model.adopt(screen: Screen())
        model.isExpanded = expanded
        return model
    }

    private func geometry(_ model: NotchViewModel, size: CGSize? = nil) -> CursorGeometry {
        CursorGeometry(model: model,
                       placement: NotchPlacement(edge: model.edge, panelSize: size ?? model.panelSize))
    }

    // The previous uncached regions are the reference, including AppKit's
    // actual (rounded) panel size rather than the model's requested size.
    private func originalNotch(_ m: NotchViewModel, _ p: NotchPlacement) -> CGRect {
        p.rect(along: m.notchAlongLead, across: 0,
               length: m.drawnAlongExtent, depth: m.notchDepth * m.sizeScale)
    }

    private func originalPill(_ m: NotchViewModel, _ p: NotchPlacement) -> CGRect {
        // Joined, the hole and whatever is drawn either side of it — folded,
        // nothing is, and the hole is the whole target.
        if m.mergesWithCutout, let cutout = m.cutout {
            let middle = (m.cutoutSpan(cellCount: m.snapshots.count) + 2 * m.slack) / 2
            var lead = middle - cutout.width / 2, end = middle + cutout.width / 2
            for wing in m.wings where wing.length > 0 {
                lead = min(lead, wing.lead)
                end = max(end, wing.lead + wing.length)
            }
            return p.rect(along: lead, across: 0, length: end - lead, depth: m.wakeDepth)
        }
        let lead = m.restingAlongLead + (m.restingLength * m.sizeScale - m.wakeLength) / 2
        return p.rect(along: lead, across: 0, length: m.wakeLength, depth: m.wakeDepth)
    }

    private func originalHandle(_ m: NotchViewModel, _ p: NotchPlacement, grip: Bool) -> CGRect {
        let side = m.orbHotZone
        let points = m.orbHandlePoints + (grip ? [m.gripPoint] : [])
        let boxes = points.map { point -> CGRect in
            let centre = p.point(along: m.handleWing.lead + point.x * m.sizeScale,
                                 across: point.y * m.sizeScale)
            return CGRect(x: centre.x - side / 2, y: centre.y - side / 2,
                          width: side, height: side)
        }
        return boxes.dropFirst().reduce(boxes.first ?? .zero) { $0.union($1) }
    }

    func testRegionsMatchOnEveryEdgeFoldScaleAndCutoutState() {
        for edge in NotchEdge.allCases {
            for expanded in [false, true] {
                for scale in [CGFloat(0.6), 1.4] {
                    for cutout in [nil,
                                   CutoutProximity(depth: 38, overlap: 12, width: 220),
                                   CutoutProximity(depth: 38, overlap: 20, atTrailingEnd: true, width: 220),
                                   CutoutProximity(depth: 38, overlap: -5, width: 220, joined: false)] as [CutoutProximity?] {
                        let m = model(edge: edge, expanded: expanded)
                        m.requestedScale = scale
                        m.cutout = edge == .top ? cutout : nil
                        let requested = m.panelSize
                        let size = CGSize(width: requested.width.rounded(.up) + 1,
                                          height: requested.height.rounded(.up) + 1)
                        let g = geometry(m, size: size)
                        XCTAssertEqual(g.notchRect, originalNotch(m, g.placement))
                        XCTAssertEqual(g.pillRect, originalPill(m, g.placement))
                        for grip in [false, true] {
                            let handle = originalHandle(m, g.placement, grip: grip)
                            XCTAssertEqual(g.handleRect(gripRevealed: grip), handle)
                            XCTAssertEqual(g.liveRect(gripRevealed: grip), expanded
                                           ? originalNotch(m, g.placement).union(handle)
                                           : originalPill(m, g.placement))
                        }
                    }
                }
            }
        }
    }

    func testCellsAndRoundHandlesMatchTheModelOnEveryEdge() {
        for edge in NotchEdge.allCases {
            let m = model(edge: edge)
            m.requestedScale = 0.7
            if edge == .top {
                m.cutout = CutoutProximity(depth: 38, overlap: 20, atTrailingEnd: true, width: 220)
            }
            let g = geometry(m)
            for index in m.snapshots.indices {
                let along = m.ringAlong(index: index, in: m.cellWing)
                XCTAssertEqual(g.cellIndex(along: along), index)
            }
            XCTAssertNil(g.cellIndex(along: m.cellWing.lead - 100))
            for point in m.orbHandlePoints {
                let local = g.placement.point(along: m.handleWing.lead + point.x * m.sizeScale,
                                              across: point.y * m.sizeScale)
                XCTAssertTrue(g.isOverHandle(local))
            }
            let grip = g.placement.point(along: m.handleWing.lead + m.gripPoint.x * m.sizeScale,
                                         across: m.gripPoint.y * m.sizeScale)
            XCTAssertTrue(g.isOverGrip(grip))
            let outside = g.placement.point(along: m.handleWing.lead - 1000, across: 1000)
            XCTAssertFalse(g.isOverHandle(outside))
            XCTAssertFalse(g.isOverGrip(outside))
        }
    }

    func testRenderedSecondCellWinsWhenTheLayoutAndHitBandsDisagree() {
        let m = model(edge: .top)
        let g = geometry(m)
        let first = g.placement.point(along: m.ringAlong(index: 0, in: m.cellWing), across: 12)
        XCTAssertEqual(g.cellIndex(at: first), 0)
        m.renderedCellFrames[m.snapshots[1].id] =
            CGRect(x: first.x - 5, y: first.y - 5, width: 10, height: 10)
        XCTAssertEqual(g.cellIndex(at: first), 1)
        XCTAssertNil(g.cellIndex(at: CGPoint(x: -1000, y: -1000)))
        XCTAssertEqual(g.cellIndex(at: first), 1)
    }

    /// When the top notch sits near a hardware cutout without merging into it,
    /// the zero-length placeholder wing on the far side of the cutout must not
    /// pull `notchRect` off the carrying wing — otherwise the second ring
    /// (e.g. OpenCode Go beside Codex) falls outside `notchRect` and its live
    /// interactive region.
    func testUnjoinedTopNotchNearCutoutCoversEveryRingInNotchAndLiveRects() {
        let now = Date()
        let m = NotchViewModel()
        m.edge = .top
        m.requestedScale = NotchSize.large.scale
        m.snapshots = [
            ProviderSnapshot(
                id: "codex", displayName: "Codex", glyph: .openai,
                fidelity: .official, status: .ok,
                windows: [
                    LimitWindow(id: "5h", label: "5-hour", usedFraction: 0.25, resetsAt: now.addingTimeInterval(3600)),
                    LimitWindow(id: "7d", label: "Weekly", usedFraction: 0.40, resetsAt: now.addingTimeInterval(86400)),
                ]
            ),
            ProviderSnapshot(
                id: "opencode", displayName: "OpenCode", glyph: .opencode,
                fidelity: .official, status: .ok,
                windows: [
                    LimitWindow(id: "rolling", label: "5-hour", usedFraction: 0.15, resetsAt: now.addingTimeInterval(3600)),
                    LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.30, resetsAt: now.addingTimeInterval(86400)),
                    LimitWindow(id: "monthly", label: "Monthly", usedFraction: 0.55, resetsAt: now.addingTimeInterval(86400 * 10)),
                ],
                headlineID: "rolling", weeklyID: "weekly", plan: "Go"
            ),
        ]
        m.adopt(screen: Screen(hardwareNotch: HardwareNotch(width: 220, height: 38)))
        m.cutout = CutoutProximity(depth: 38, overlap: -5, width: 220, joined: false)
        m.isExpanded = true

        let g = geometry(m)
        XCTAssertEqual(g.notchRect.minX, m.cellWing.lead, accuracy: 0.001)
        XCTAssertEqual(g.notchRect.width, m.cellWing.length, accuracy: 0.001)

        let ringAcross = (NotchLayout.ringMargin(for: .top) + NotchLayout.ringDiameter / 2) * m.sizeScale
        for index in m.snapshots.indices {
            let point = g.placement.point(along: m.ringAlong(index: index, in: m.cellWing),
                                          across: ringAcross)
            XCTAssertTrue(g.notchRect.contains(point), "notchRect missed ring \(index)")
            XCTAssertTrue(g.liveRect(gripRevealed: false).contains(point), "liveRect missed ring \(index)")
            XCTAssertEqual(g.cellIndex(at: point), index, "cellIndex(at:) missed ring \(index)")
        }
    }

    func testTopNotchLargeHoverReopensOpenCodeGoCardAfterCodexAndAway() throws {
        let now = Date()
        let codex = ProviderSnapshot(
            id: "codex", displayName: "Codex", glyph: .openai,
            fidelity: .official, status: .ok,
            windows: [
                LimitWindow(id: "5h", label: "5-hour", usedFraction: 0.25, resetsAt: now.addingTimeInterval(3600)),
                LimitWindow(id: "7d", label: "Weekly", usedFraction: 0.40, resetsAt: now.addingTimeInterval(86400)),
            ]
        )
        let opencode = ProviderSnapshot(
            id: "opencode", displayName: "OpenCode", glyph: .opencode,
            fidelity: .official, status: .ok,
            windows: [
                LimitWindow(id: "rolling", label: "5-hour", usedFraction: 0.15, resetsAt: now.addingTimeInterval(3600)),
                LimitWindow(id: "weekly", label: "Weekly", usedFraction: 0.30, resetsAt: now.addingTimeInterval(86400)),
                LimitWindow(id: "monthly", label: "Monthly", usedFraction: 0.55, resetsAt: now.addingTimeInterval(86400 * 10)),
            ],
            headlineID: "rolling", weeklyID: "weekly", plan: "Go"
        )

        let controller = NotchWindowController()
        controller.model.edge = .top
        controller.model.requestedScale = NotchSize.large.scale
        controller.model.snapshots = [codex, opencode]
        controller.foldsForFullScreen = false
        controller.show()
        defer { controller.stop() }
        controller.apply(alongOffset: 0.15)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(controller.model.renderedCellFrames.isEmpty,
                      "folded notch should not retain rendered cell frames")

        let frameFolded = try XCTUnwrap(controller.panelFrameForTesting)
        let gFolded = geometry(controller.model, size: frameFolded.size)
        controller.cursorMoved(at: CGPoint(x: gFolded.restingRect.midX, y: gFolded.restingRect.midY))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let frameOpen = try XCTUnwrap(controller.panelFrameForTesting)
        let m = controller.model
        let gOpen = geometry(m, size: frameOpen.size)
        let hosting = try XCTUnwrap(controller.panelContentViewForTesting?.subviews.first
                                    as? NotchHostingView<NotchRootView>)
        let ringAcross = (NotchLayout.ringMargin(for: .top) + NotchLayout.ringDiameter / 2) * m.sizeScale + m.edgeGap
        let codexPoint = gOpen.placement.point(along: m.ringAlong(index: 0, in: m.cellWing), across: ringAcross)
        let openCodePoint = gOpen.placement.point(along: m.ringAlong(index: 1, in: m.cellWing), across: ringAcross)

        XCTAssertTrue(gOpen.notchRect.contains(codexPoint))
        XCTAssertTrue(gOpen.notchRect.contains(openCodePoint))

        // Hover Codex
        controller.cursorMoved(at: codexPoint)
        XCTAssertEqual(m.hoveredIndex, 0)
        XCTAssertEqual(m.hoveredSnapshot?.id, "codex")

        // Move to OpenCode Go
        controller.cursorMoved(at: openCodePoint)
        XCTAssertEqual(m.hoveredIndex, 1)
        XCTAssertEqual(m.hoveredSnapshot?.id, "opencode")
        XCTAssertTrue(hosting.interactiveRects.contains { $0.contains(openCodePoint) },
                      "interactiveRects must cover OpenCode Go ring")

        // Move away, wait past hoverGrace, then hover OpenCode Go again
        controller.cursorMoved(at: CGPoint(x: gOpen.notchRect.maxX + 100, y: gOpen.notchRect.maxY + 100))
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        XCTAssertNil(m.hoveredIndex)

        controller.cursorMoved(at: openCodePoint)
        XCTAssertEqual(m.hoveredIndex, 1)
        XCTAssertEqual(m.hoveredSnapshot?.id, "opencode")
    }

    func testGripCanBeRevealedAndHiddenWithinTheSameEvaluation() {
        let m = model()
        let g = geometry(m)
        let withoutGrip = g.liveRect(gripRevealed: false)
        let withGrip = g.liveRect(gripRevealed: true)
        XCTAssertNotEqual(withoutGrip, withGrip)
        XCTAssertEqual(g.liveRect(gripRevealed: false), withoutGrip)
        XCTAssertEqual(withGrip, originalNotch(m, g.placement)
                       .union(originalHandle(m, g.placement, grip: true)))
    }

    func testNextEvaluationSeesContentTimeScaleAndSameIdentityScreenChanges() throws {
        let m = model()
        let first = geometry(m)
        let original = try XCTUnwrap(first.tooltipRect(index: 0))
        let originalNotch = first.notchRect
        m.snapshots[0].status = .error("More detail that changes the tooltip height")
        m.sessions["p0"] = (0..<4).map {
            AgentSession(id: "s\($0)", name: "Session", detail: "Task", state: .busy,
                         waitingFor: nil, since: m.now)
        }
        m.now = m.now.addingTimeInterval(60)
        m.requestedScale = 1.3
        m.adopt(screen: Screen(frameValue: CGRect(x: 0, y: -200, width: 2560, height: 1440)))
        let next = geometry(m)
        XCTAssertNotEqual(next.notchRect, originalNotch)
        XCTAssertNotEqual(try XCTUnwrap(next.tooltipRect(index: 0)), original)
        XCTAssertEqual(next.cellWing, m.cellWing)
        XCTAssertEqual(next.notchRect, self.originalNotch(m, next.placement))
        XCTAssertNil(next.tooltipRect(index: -1))
        XCTAssertNil(next.tooltipRect(index: m.snapshots.count))
        m.edge = .top
        m.adopt(screen: Screen(hardwareNotch: HardwareNotch(width: 230, height: 40)))
        m.isExpanded = false
        let folded = geometry(m)
        XCTAssertEqual(folded.liveRect(gripRevealed: false), originalPill(m, folded.placement))
    }

    func testTooltipKeepsItsCardAndGapOnEveryEdge() throws {
        for edge in NotchEdge.allCases {
            let m = model(edge: edge)
            m.visibleAlongRange = 200...800
            let g = geometry(m)
            let height = NotchLayout.cardHeight(windowCount: 0, sessionCap: m.sessionCap)
            let along = edge.isVertical ? height : NotchLayout.cardWidth
            let across = edge.isVertical ? NotchLayout.cardWidth : height
            let centre = m.tooltipAlong(index: 0, length: along)
            let expected = g.placement.rect(along: centre - along / 2, across: m.notchDrawnDepth,
                                            length: along,
                                            depth: NotchLayout.tailGap + NotchLayout.tailLength + across)
            XCTAssertEqual(try XCTUnwrap(g.tooltipRect(index: 0)), expected)
            XCTAssertEqual(g.tooltipRect(index: 0), expected)
        }
    }

    func testOpeningRefreshesGeometryAfterSynchronousOnLook() throws {
        let controller = NotchWindowController()
        controller.show()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let before = geometry(controller.model, size: frame.size)
        let wake = before.restingRect
        var looks = 0
        controller.onLook = {
            looks += 1
            controller.model.requestedScale = 1.4
            controller.model.snapshots = self.model().snapshots
            controller.relocate()
        }
        controller.cursorMoved(at: CGPoint(x: wake.midX, y: wake.midY))
        XCTAssertTrue(controller.model.isExpanded)
        XCTAssertGreaterThan(looks, 0)
        try assertPublishedLiveRectIsCurrent(controller)
    }

    func testHoverRefreshesGeometryAfterSynchronousOnLook() throws {
        let controller = NotchWindowController()
        controller.model.snapshots = model().snapshots
        controller.model.isExpanded = true
        controller.foldsForFullScreen = false
        controller.show()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let m = controller.model
        let p = NotchPlacement(edge: m.edge, panelSize: frame.size)
        let local = p.point(along: m.ringAlong(index: 0, in: m.cellWing),
                            across: m.notchDepth * m.sizeScale / 2)
        var looks = 0
        controller.onLook = {
            looks += 1
            m.requestedScale = 0.6
            controller.relocate()
        }
        controller.cursorMoved(at: local)
        XCTAssertEqual(looks, 1)
        XCTAssertEqual(m.hoveredIndex, 0)
        try assertPublishedLiveRectIsCurrent(controller)
    }

    // The band around the folded pill reaches past it into other windows, so
    // passing through it on the way to a button there must not open the notch
    // on top of that button. Resting in it still does.
    private func foldedController() throws -> (NotchWindowController, CursorGeometry) {
        let controller = NotchWindowController()
        controller.model.snapshots = model().snapshots
        controller.foldsForFullScreen = false
        controller.show()
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        XCTAssertFalse(controller.model.isExpanded)
        return (controller, geometry(controller.model, size: frame.size))
    }

    private func bandPoint(_ g: CursorGeometry, _ m: NotchViewModel) -> CGPoint {
        // On the pill's middle, halfway between its far side and the far side
        // of the wake region: in the band, off the pill.
        let along = g.placement.along(of: CGPoint(x: g.restingRect.midX, y: g.restingRect.midY))
        let pillDepth = m.restingDepth * m.sizeScale + m.edgeGap
        return g.placement.point(along: along, across: (pillDepth + m.wakeDepth) / 2)
    }

    func testFoldedPillOpensOnContact() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        controller.cursorMoved(at: CGPoint(x: g.restingRect.midX, y: g.restingRect.midY))
        XCTAssertTrue(controller.model.isExpanded)
    }

    func testBandAroundFoldedPillOpensOnlyAfterTheDwell() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        let point = bandPoint(g, controller.model)
        XCTAssertTrue(g.pillRect.contains(point))
        XCTAssertFalse(g.restingRect.contains(point))

        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded, "passing through the band opened the notch")
        now += NotchWindowController.bandDwell / 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded)
        now += NotchWindowController.bandDwell
        controller.cursorMoved(at: point)
        XCTAssertTrue(controller.model.isExpanded, "resting in the band no longer opens the notch")
    }

    func testLeavingTheBandStartsTheDwellOver() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        let point = bandPoint(g, controller.model)
        controller.cursorMoved(at: point)
        controller.cursorMoved(at: CGPoint(x: -500, y: -500))
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded)
    }

    func testClickInTheBandKeepsTheNotchFoldedUntilThePointerLeaves() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        let point = bandPoint(g, controller.model)
        controller.cursorMoved(at: point)
        controller.pointerPressed()
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded, "a click in the band still opened the notch")

        controller.cursorMoved(at: CGPoint(x: -500, y: -500))
        controller.cursorMoved(at: point)
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertTrue(controller.model.isExpanded)
    }

    func testDraggingIntoTheBandKeepsTheNotchFolded() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        var now = Date(timeIntervalSinceReferenceDate: 0)
        controller.bandClock = { now }
        controller.mouseButtonHeld = { true }
        let point = bandPoint(g, controller.model)
        controller.cursorMoved(at: point)
        now += NotchWindowController.bandDwell * 2
        controller.cursorMoved(at: point)
        XCTAssertFalse(controller.model.isExpanded, "a drag into the band opened the notch over its target")
    }

    // The pill that opens at once and takes clicks is the pill as drawn, on
    // every edge, floating or not; joined to the hardware notch there is no
    // band, so the whole notch is both.
    func testRestingRectIsTheDrawnPillOnEveryEdgeAndStyle() {
        for edge in NotchEdge.allCases {
            for style in [NotchSurfaceStyle.solid, .dock] {
                for joined in [false, true] where !joined || edge == .top {
                    let m = model(edge: edge, expanded: false)
                    m.surfaceStyle = style
                    m.cutout = joined ? CutoutProximity(depth: 38, overlap: 12, width: 220) : nil
                    let g = geometry(m)
                    if m.mergesWithCutout {
                        XCTAssertEqual(g.restingRect, g.pillRect, "\(edge) \(style)")
                    } else {
                        assertSameRect(g.restingRect, g.notchRect, "\(edge) \(style)")
                        XCTAssertTrue(g.pillRect.contains(g.restingRect), "\(edge) \(style)")
                    }
                    XCTAssertEqual(g.clickRect(gripRevealed: false), g.restingRect)
                    m.isExpanded = true
                    let open = geometry(m)
                    XCTAssertEqual(open.clickRect(gripRevealed: true), open.liveRect(gripRevealed: true))
                }
            }
        }
    }

    // The two are built from the same lengths along different paths, so they
    // can differ in the last bits of a CGFloat.
    private func assertSameRect(_ a: CGRect, _ b: CGRect, _ message: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)] {
            XCTAssertEqual(x, y, accuracy: 0.001, message, file: file, line: line)
        }
    }

    func testFoldedNotchTakesClicksOnlyOnThePill() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        let hosting = try XCTUnwrap(controller.panelContentViewForTesting?.subviews.first
                                   as? NotchHostingView<NotchRootView>)
        controller.cursorMoved(at: bandPoint(g, controller.model))
        XCTAssertEqual(hosting.interactiveRects.first, g.restingRect)
        XCTAssertFalse(g.clickRect(gripRevealed: false).contains(bandPoint(g, controller.model)))
    }

    private func assertPublishedLiveRectIsCurrent(_ controller: NotchWindowController,
                                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        let hosting = try XCTUnwrap(controller.panelContentViewForTesting?.subviews.first
                                   as? NotchHostingView<NotchRootView>)
        let m = controller.model
        let p = NotchPlacement(edge: m.edge, panelSize: frame.size)
        let expected = originalNotch(m, p).union(originalHandle(m, p,
                                                grip: m.isHoveringSettings || m.isHoveringMove))
        XCTAssertEqual(hosting.interactiveRects.first, expected, file: file, line: line)
    }

    #if DEBUG
    func testOneEvaluationReusesWingsAndReducesCardBudgetTraversals() {
        let m = model()
        let p = NotchPlacement(edge: m.edge, panelSize: m.panelSize)
        let outside = CGPoint(x: -1000, y: -1000)
        let oldWings = m.wingEvaluationCount
        let oldCards = m.cardHeightEvaluationCount
        // An expanded, unhovered outside-pointer callback: live check, handle
        // check, then the same live region for AppKit's event mask.
        _ = originalNotch(m, p).union(originalHandle(m, p, grip: false))
        _ = m.isOnOrbHandle(along: (p.along(of: outside) - m.handleWing.lead) / m.sizeScale,
                           across: p.across(of: outside) / m.sizeScale)
        _ = originalNotch(m, p).union(originalHandle(m, p, grip: false))
        let legacyWings = m.wingEvaluationCount - oldWings
        let legacyCards = m.cardHeightEvaluationCount - oldCards
        let newWings = m.wingEvaluationCount
        let newCards = m.cardHeightEvaluationCount
        let g = CursorGeometry(model: m, placement: p)
        _ = g.liveRect(gripRevealed: false)
        _ = g.isOverHandle(outside)
        _ = g.liveRect(gripRevealed: false)
        let reusedWings = m.wingEvaluationCount - newWings
        let reusedCards = m.cardHeightEvaluationCount - newCards
        XCTAssertEqual(reusedWings, 1)
        XCTAssertLessThan(reusedWings, legacyWings)
        XCTAssertLessThan(reusedCards, legacyCards)
    }

    // The evaluation was thrown away and rebuilt whenever the notch had been
    // folded, so a pointer passing near a notch that stayed folded measured
    // it twice per event. Only opening calls onLook; staying folded changes
    // nothing the first evaluation read.
    func testPointerNearTheFoldedNotchMeasuresItOnce() throws {
        let (controller, g) = try foldedController()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        // Inside the panel, in its far corner: clear of everything that wakes it.
        let near = CGPoint(x: frame.width - 2, y: frame.height - 2)
        XCTAssertFalse(g.pillRect.contains(near))
        controller.cursorMoved(at: near)
        let before = controller.model.wingEvaluationCount
        controller.cursorMoved(at: near)
        XCTAssertFalse(controller.model.isExpanded)
        XCTAssertEqual(controller.model.wingEvaluationCount - before, 1)
    }

    // Out past the panel the pointer cannot reach anything the folded notch
    // wakes on, so there is nothing to measure — and with a notch on every
    // display, every mouse event is out past all of them but one.
    func testPointerAwayFromTheFoldedNotchDoesNotMeasureIt() throws {
        let (controller, _) = try foldedController()
        defer { controller.stop() }
        let frame = try XCTUnwrap(controller.panelFrameForTesting)
        controller.cursorMoved(at: CGPoint(x: frame.width + 300, y: frame.height + 300))
        let before = controller.model.wingEvaluationCount
        controller.cursorMoved(at: CGPoint(x: frame.width + 400, y: frame.height + 400))
        controller.cursorMoved(at: CGPoint(x: -400, y: -400))
        XCTAssertFalse(controller.model.isExpanded)
        XCTAssertEqual(controller.model.wingEvaluationCount - before, 0)
    }
    #endif

    // What lets an event out past the panel skip measuring a folded notch:
    // nothing the folded notch wakes on or takes clicks on reaches past it.
    func testFoldedHitRegionsStayInsideThePanel() {
        let cutouts: [CutoutProximity?] = [nil,
                                           CutoutProximity(depth: 38, overlap: 12, width: 220),
                                           CutoutProximity(depth: 38, overlap: 20, atTrailingEnd: true, width: 220),
                                           CutoutProximity(depth: 38, overlap: -5, width: 220, joined: false)]
        for edge in NotchEdge.allCases {
            for style in [NotchSurfaceStyle.solid, .dock] {
                for scale in [CGFloat(0.6), 1, 1.4] {
                    for cutout in cutouts where cutout == nil || edge == .top {
                        let m = model(edge: edge, expanded: false)
                        m.surfaceStyle = style
                        m.requestedScale = scale
                        m.cutout = cutout
                        let g = geometry(m)
                        let panel = CGRect(origin: .zero, size: m.panelSize)
                        let label = "\(edge) \(style) \(scale) \(String(describing: cutout))"
                        XCTAssertTrue(panel.contains(g.pillRect), label)
                        XCTAssertTrue(panel.contains(g.restingRect), label)
                    }
                }
            }
        }
    }
}
