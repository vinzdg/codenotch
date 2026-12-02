import AppKit
import XCTest
@testable import Codenotch

/// The layout is a scaled copy of `docs/design/frame-124-hover-tooltip.png`.
/// These pin the ratios the frame fixes, so a change to `Design.scale` resizes
/// everything without silently reshaping it.
final class NotchLayoutTests: XCTestCase {
    func testRingIsTheSpecAnchor() {
        XCTAssertEqual(NotchLayout.ringDiameter, 44, accuracy: 0.001)
    }

    func testProportionsMatchTheFrame() {
        // 186px body against a 117px ring.
        XCTAssertEqual(NotchLayout.bodyDepth(for: .right) / NotchLayout.ringDiameter, 186.0 / 117.0, accuracy: 0.001)
        // Cell centre to cell centre is 275px in the frame. Looser, because
        // the pitch includes a real font's line box rather than a measured
        // cap height, and SF's metrics are not the frame's to the pixel.
        XCTAssertEqual(NotchLayout.cellPitch(for: .right) / NotchLayout.ringDiameter, 275.0 / 117.0, accuracy: 0.05)
        // The card is 600px wide.
        XCTAssertEqual(NotchLayout.cardWidth / NotchLayout.ringDiameter, 600.0 / 117.0, accuracy: 0.001)
    }

    func testShapeGrowsOneCellAtATime() {
        let cell = NotchLayout.cellExtent
        let one = NotchLayout.shapeLength(cellCount: 1)
        let two = NotchLayout.shapeLength(cellCount: 2)
        XCTAssertEqual(two - one, cell + NotchLayout.cellSpacing, accuracy: 0.001)
    }

    func testRingCentresAreEvenlySpacedInsideTheBody() {
        let first = NotchLayout.ringCenter(index: 0)
        XCTAssertEqual(
            first,
            NotchLayout.curlRadius + NotchLayout.padTop + NotchLayout.ringDiameter / 2,
            accuracy: 0.001
        )
        XCTAssertEqual(
            NotchLayout.ringCenter(index: 2) - NotchLayout.ringCenter(index: 1),
            NotchLayout.cellPitch(for: .right),
            accuracy: 0.001
        )
    }

    /// The session list is extra card, so the hover region has to grow with it
    /// or the pointer falls out of the bottom of a card it is still over.
    func testCardGrowsWhenAPlanSitsUnderTheTitle() {
        let bare = NotchLayout.cardHeight(windowCount: 2)
        let named = NotchLayout.cardHeight(windowCount: 2, hasPlan: true)
        XCTAssertEqual(named - bare, NotchLayout.cardBodyLineHeight, accuracy: 0.001)
    }

    func testCardGrowsWithTheSessionList() {
        let bare = NotchLayout.cardHeight(windowCount: 2)
        let one = NotchLayout.cardHeight(windowCount: 2, sessionCount: 1)
        let two = NotchLayout.cardHeight(windowCount: 2, sessionCount: 2)
        XCTAssertGreaterThan(one, bare)
        XCTAssertEqual(
            two - one,
            2 * NotchLayout.cardBodyLineHeight + NotchLayout.sessionRowGap + NotchLayout.blockSpacing,
            accuracy: 0.001
        )
    }

    /// The activity indicator lives in the gap between the glyph and the inside
    /// edge of the track, and must not touch either.
    func testActivityRingClearsTheGlyphAndTheTrack() {
        let outerEdge = NotchLayout.activityDiameter / 2 + NotchLayout.activityStroke / 2
        let innerEdge = NotchLayout.activityDiameter / 2 - NotchLayout.activityStroke / 2
        let trackInnerEdge = NotchLayout.ringDiameter / 2 - NotchLayout.trackStroke
        XCTAssertLessThan(outerEdge, trackInnerEdge)
        XCTAssertGreaterThan(innerEdge, NotchLayout.glyphSize / 2)
    }

    /// The weekly ring is placed against what is already inside the circle
    /// rather than quoted from the design frame, which draws one ring — so the
    /// clearances are what the test states, not the numbers.
    func testTheInsideWeeklyRingClearsTheGlyphAndTheWorkingIndicator() {
        let outer = NotchLayout.weeklyInsideRadius + NotchLayout.weeklyRingStroke / 2
        let inner = NotchLayout.weeklyInsideRadius - NotchLayout.weeklyRingStroke / 2
        XCTAssertGreaterThan(inner, NotchLayout.glyphSize / 2,
                             "the weekly ring is drawn over the glyph")
        XCTAssertLessThan(outer,
                          NotchLayout.activityDiameter / 2 - NotchLayout.activityStroke / 2,
                          "the weekly ring collides with the working indicator")
    }

    /// The weekly ring's pace tick, edge and all, keeps to the room the ring
    /// itself keeps: no wider than the ring, clear of the glyph inside the main
    /// ring, and clear of the main ring's track outside it.
    func testTheWeeklyPaceTickStaysWithinTheWeeklyRingsClearances() {
        let reach = RingPaceMarker.weeklyLength / 2 + RingPaceMarker.edge
        // As drawn, in whole device pixels (see `PaceTick`), on the Retina
        // scales. At 1x no width under a pixel can be drawn at all.
        for scale: CGFloat in [2, 3] {
            XCTAssertLessThanOrEqual(Design.devicePixels(RingPaceMarker.weeklyWidth, scale: scale)
                                         + 2 * RingPaceMarker.edge,
                                     NotchLayout.weeklyRingStroke,
                                     "at \(scale)x, the weekly pace tick is wider than the weekly ring")
        }
        XCTAssertGreaterThan(NotchLayout.weeklyInsideRadius - reach, NotchLayout.glyphSize / 2,
                             "inside, the weekly pace tick reaches into the glyph")
        XCTAssertGreaterThan(NotchLayout.weeklyOutsideRadius - reach, NotchLayout.ringDiameter / 2,
                             "outside, the weekly pace tick reaches into the main ring's track")
    }

    /// Whole device pixels, nearest first, never none — and the scale's
    /// own pixel when the width already is one.
    func testDevicePixelsRoundToWholePixelsAndNeverToNone() {
        XCTAssertEqual(Design.devicePixels(0.75, scale: 2), 1)
        XCTAssertEqual(Design.devicePixels(0.5, scale: 2), 0.5)
        XCTAssertEqual(Design.devicePixels(0.2, scale: 2), 0.5)
        XCTAssertEqual(Design.devicePixels(0.75, scale: 1), 1)
        XCTAssertEqual(Design.devicePixels(0.75, scale: 3), 2.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(Design.devicePixels(1, scale: 3), 1)
    }

    /// The two pace ticks, edges and all, when both windows stand at the same
    /// point of their cycles: the main ring's must end before the outside
    /// weekly ring's begins, or the two read as one mark.
    func testAlignedPaceTicksStayApartWithTheOutsideWeeklyRing() {
        let headlineRadius = (NotchLayout.ringDiameter - NotchLayout.trackStroke) / 2
        let headlineOuter = headlineRadius + RingPaceMarker.headlineLength / 2 + RingPaceMarker.edge
        let weeklyInner = NotchLayout.weeklyOutsideRadius - RingPaceMarker.weeklyLength / 2 - RingPaceMarker.edge
        XCTAssertLessThan(headlineOuter, weeklyInner,
                          "aligned, the main ring's pace tick runs into the weekly ring's")
        XCTAssertLessThan(headlineOuter, NotchLayout.weeklyOutsideRadius - NotchLayout.weeklyRingStroke / 2,
                          "the main ring's pace tick reaches the outside weekly ring")
    }

    /// Outside, the two things it must not touch are the track it sits beyond
    /// and the bezel the notch keeps clear of.
    func testTheOutsideWeeklyRingClearsTheTrackAndTheBezel() {
        let inner = NotchLayout.weeklyOutsideRadius - NotchLayout.weeklyRingStroke / 2
        let outer = NotchLayout.weeklyOutsideRadius + NotchLayout.weeklyRingStroke / 2
        XCTAssertGreaterThan(inner, NotchLayout.ringDiameter / 2,
                             "the weekly ring overlaps the track it is meant to sit outside")
        XCTAssertLessThan(outer, NotchLayout.ringDiameter / 2 + NotchLayout.ringMargin(for: .right),
                          "the weekly ring reaches past the bezel")
    }

    /// Thinner than the headline arc: same kind of fact, lesser claim on the eye.
    func testTheWeeklyRingIsThinnerThanTheHeadline() {
        XCTAssertLessThan(NotchLayout.weeklyRingStroke, NotchLayout.progressStroke)
    }

    /// A tiny real fraction still has to draw as an arc, not collapse into a
    /// dot that reads as a status light. `nil` (no reading) keeps the full ring.
    func testASmallContextStillReadsAsAnArc() {
        XCTAssertEqual(ProviderRing.localSweep(for: 0.01), NotchLayout.localArcMinimumSweep, accuracy: 0.0001)
        XCTAssertEqual(ProviderRing.localSweep(for: 0), NotchLayout.localArcMinimumSweep, accuracy: 0.0001)
        XCTAssertEqual(ProviderRing.localSweep(for: 0.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ProviderRing.localSweep(for: 1.7), 1, accuracy: 0.0001)
        XCTAssertEqual(ProviderRing.localSweep(for: nil), 1, accuracy: 0.0001, "no reading still draws the whole ring")
    }

    /// The floor has to actually clear the two round caps drawn at the ends of
    /// the arc, or the "minimum arc" is still just a dot; and it has to stay
    /// small enough that it never reads as a genuine reading.
    func testTheMinimumArcIsLongerThanItsCaps() {
        let arcBody = NotchLayout.localArcMinimumSweep * .pi
            * (NotchLayout.ringDiameter - NotchLayout.progressStroke)
        XCTAssertGreaterThan(arcBody, 2 * NotchLayout.progressStroke)
        XCTAssertLessThan(NotchLayout.localArcMinimumSweep, 0.1)
    }

    /// Every cell's tooltip has to fit inside the panel, or the card would be
    /// clipped for the first and last providers.
    func testTooltipFitsThePanelForEveryCell() {
        let cells = 3
        let cardHalf = NotchLayout.cardHeight(windowCount: 2) / 2
        let panelHeight = NotchLayout.shapeLength(cellCount: cells)
            + 2 * NotchLayout.slack(for: .right)
        for index in 0..<cells {
            let centre = NotchLayout.slack(for: .right) + NotchLayout.ringCenter(index: index)
            XCTAssertGreaterThanOrEqual(centre - cardHalf, 0)
            XCTAssertLessThanOrEqual(centre + cardHalf, panelHeight)
        }
    }

    /// A solid bar has its top and bottom snapped to the pixel grid one by
    /// one, so a fractional height drew two bars of one height a pixel apart
    /// depending on where each sat. Whole points snap the same everywhere.
    func testBarsAreWholePointsSoEveryOneDrawsTheSameThickness() {
        for height in [NotchLayout.barHeight, NotchLayout.moneyBarHeight] {
            XCTAssertEqual(height, height.rounded(), "\(height)pt lands on a different number of pixels by position")
        }
    }
}

/// The panel has to be sized for the provider list that caused the change, not
/// the one the model still holds.
///
/// `@Published` notifies subscribers in `willSet`, so a sink that reacts to
/// `snapshots` changing and then reads `model.snapshots` back sees the *previous*
/// array. That is how the panel ended up sized for zero cells while one was on
/// screen — and a panel too short for its shape clips the bottom flare, which is
/// visible as the notch looking cut off instead of curving into the bezel.
@MainActor
final class PanelSizingTests: XCTestCase {
    func testPanelGrowsWithTheProviderCount() {
        let model = NotchViewModel()
        let empty = model.panelSize(cellCount: 0).height
        let one = model.panelSize(cellCount: 1).height
        let two = model.panelSize(cellCount: 2).height
        XCTAssertGreaterThan(one, empty)
        XCTAssertGreaterThan(two, one)
    }

    /// Sizing must not depend on what `snapshots` happens to hold right now.
    func testSizingIgnoresTheModelsCurrentList() {
        let model = NotchViewModel()
        XCTAssertTrue(model.snapshots.isEmpty)
        XCTAssertEqual(
            model.panelSize(cellCount: 1).height,
            model.shapeLength(cellCount: 1) + 2 * NotchLayout.slack(for: .right),
            accuracy: 0.001
        )
    }

    /// Whatever the count, the panel always has room for the whole shape —
    /// flares included — or the ends get cut off.
    func testThePanelAlwaysFitsTheWholeShape() {
        let model = NotchViewModel()
        for count in 0...5 {
            let panel = model.panelSize(cellCount: count).height
            let shape = model.shapeLength(cellCount: count)
            XCTAssertGreaterThanOrEqual(panel, shape, "\(count) cells: panel \(panel) < shape \(shape)")
        }
    }
}

/// The notch folds away to a pill so it stops being in the way, and unfolds on
/// contact. These pin the geometry that makes that bearable to live with.
@MainActor
final class FoldedNotchTests: XCTestCase {
    private func model(cells: Int) -> NotchViewModel {
        let model = NotchViewModel()
        model.snapshots = (0..<cells).map {
            ProviderSnapshot(id: "p\($0)", displayName: "P", glyph: .claude,
                             fidelity: .official, status: .ok, windows: [])
        }
        return model
    }

    func testFoldedIsFarSmallerThanOpen() {
        let m = model(cells: 3)
        m.isExpanded = false
        let folded = m.notchSize
        m.isExpanded = true
        let open = m.notchSize
        XCTAssertLessThan(folded.width, open.width / 2)
        XCTAssertLessThan(folded.height, open.height / 2)
    }

    /// Both states share a centre line, so folding does not slide the notch up
    /// the screen as it shrinks — it contracts in place.
    func testFoldingKeepsTheCentreLine() {
        let m = model(cells: 3)
        m.isExpanded = true
        let openCentre = m.notchAlongLead + m.notchSize.height * m.sizeScale / 2
        m.isExpanded = false
        let foldedCentre = m.notchAlongLead + m.notchSize.height * m.sizeScale / 2
        XCTAssertEqual(openCentre, foldedCentre, accuracy: 0.001)
    }

    /// The panel never resizes for the fold: animating a window frame is jerky,
    /// and the reserved space is transparent anyway.
    func testThePanelIsTheSameSizeEitherWay() {
        let m = model(cells: 3)
        m.isExpanded = true
        let open = m.panelSize
        m.isExpanded = false
        XCTAssertEqual(open, m.panelSize)
    }

    /// A 10pt target on a screen edge is fiddly, so the region that wakes it is
    /// deliberately bigger than the pill it surrounds.
    func testTheWakeRegionIsLargerThanThePill() {
        XCTAssertGreaterThan(NotchLayout.pillHotZone, NotchLayout.pillWidth)
    }
}

/// Motion is a vocabulary, not a pile of magic numbers.
final class NotchMotionTests: XCTestCase {
    func testTheStaggerIsBounded() {
        XCTAssertEqual(NotchMotion.stagger(index: 0), NotchMotion.contents.delay(0))
        XCTAssertEqual(NotchMotion.stagger(index: 99), NotchMotion.contents.delay(0.18))
    }

    /// Reduce Motion means no animation at all, not a faster one.
    func testReduceMotionRemovesTheAnimation() {
        XCTAssertNil(NotchMotion.respectingReduceMotion(NotchMotion.unfold, true))
        XCTAssertNotNil(NotchMotion.respectingReduceMotion(NotchMotion.unfold, false))
    }

    /// The stagger is capped, so a long provider list never feels sluggish.
}

/// The shape has to stay a notch at every size it is drawn at — including the
/// pill, which is narrower than the flare radius it was designed around.
final class SideNotchShapeTests: XCTestCase {
    private func bounds(width: CGFloat, height: CGFloat) -> CGRect {
        SideNotchShape().path(in: CGRect(x: 0, y: 0, width: width, height: height)).boundingRect
    }

    /// The bug: clamping the corner by `width - curl` collapsed it to zero as
    /// soon as the flare was as wide as the body, so the folded pill came out
    /// with square corners.
    func testTheFoldedPillKeepsItsCorners() {
        let width = NotchLayout.pillWidth
        let path = SideNotchShape().path(
            in: CGRect(x: 0, y: 0, width: width, height: NotchLayout.pillHeight)
        )
        // A square-cornered pill touches its own top-left corner; a rounded one
        // never does.
        XCTAssertFalse(path.contains(CGPoint(x: 0.5, y: 0.5)),
                       "the pill's top-left corner is square")
        XCTAssertFalse(path.contains(CGPoint(x: 0.5, y: NotchLayout.pillHeight - 0.5)),
                       "the pill's bottom-left corner is square")
    }

    /// Fixing the pill must not reshape the notch the design frame was measured
    /// from: at full width the flare is wider than half the body and must stay so.
    func testTheOpenNotchIsUnchanged() {
        let width = NotchLayout.bodyDepth(for: .right)
        let path = SideNotchShape().path(in: CGRect(x: 0, y: 0, width: width, height: 400))
        XCTAssertEqual(path.boundingRect.width, width, accuracy: 0.5)
        XCTAssertEqual(path.boundingRect.height, 400, accuracy: 0.5)

        // The flare: near the top the shape is a sliver hugging the edge, and by
        // mid-height it is the full body. Sampled rather than probed at a single
        // point — a point 1pt down sits in a flare only hundredths of a point
        // wide, which is a fact about arcs, not about the shape being wrong.
        func filled(atY y: CGFloat) -> CGFloat {
            let hits = stride(from: CGFloat(0.25), to: width, by: 0.25)
                .filter { path.contains(CGPoint(x: $0, y: y)) }
            return hits.isEmpty ? 0 : width - hits.min()!
        }
        XCTAssertLessThan(filled(atY: 4), width / 3, "no flare at the top")
        XCTAssertEqual(filled(atY: 200), width, accuracy: 1, "not full width in the body")
        XCTAssertLessThan(filled(atY: 396), width / 3, "no flare at the bottom")
    }

    /// It is drawn at every size in between while folding, so none of them may
    /// produce a degenerate path.
    func testEveryIntermediateSizeIsDrawable() {
        for step in 0...20 {
            let t = CGFloat(step) / 20
            let w = NotchLayout.pillWidth + (NotchLayout.bodyDepth(for: .right) - NotchLayout.pillWidth) * t
            let h = NotchLayout.pillHeight + (400 - NotchLayout.pillHeight) * t
            let box = bounds(width: w, height: h)
            XCTAssertFalse(box.isEmpty, "degenerate path at \(w) x \(h)")
            XCTAssertEqual(box.width, w, accuracy: 1)
        }
    }
}

/// The tooltip resizes when you move between providers, because they do not all
/// report the same number of windows. Its height is computed rather than left to
/// SwiftUI so the hover region matches — and these pin that it really does vary.
final class TooltipResizeTests: XCTestCase {
    func testHeightVariesWithTheNumberOfWindows() {
        let one = NotchLayout.cardHeight(windowCount: 1)
        let two = NotchLayout.cardHeight(windowCount: 2)
        XCTAssertGreaterThan(two, one)
    }

    /// Claude has two windows plus a session list; Codex has one and none. That
    /// difference is the exact case where unclipped contents used to hang
    /// outside a shorter background while the height was still animating.
    func testTheExtremesDifferEnoughToBeVisible() {
        let smallest = NotchLayout.cardHeight(windowCount: 1)
        let largest = NotchLayout.cardHeight(windowCount: 2, sessionCount: 2)
        XCTAssertGreaterThan(largest - smallest, 40,
                             "the resize is big enough that overflow would show")
    }

    func testAWindowlessCardStillHasARealHeight() {
        XCTAssertGreaterThan(NotchLayout.cardHeight(windowCount: 0), NotchLayout.cardPadding * 2)
    }
}

/// The tooltip is one object: a card with a tail welded to its side. What breaks
/// that illusion is the two halves moving on different schedules.
@MainActor
final class TooltipCohesionTests: XCTestCase {
    private func snapshot(windows: Int) -> ProviderSnapshot {
        ProviderSnapshot(
            id: "p", displayName: "P", glyph: .claude, fidelity: .official, status: .ok,
            windows: (0..<windows).map {
                LimitWindow(id: "w\($0)", label: "W", usedFraction: 0.5, resetsAt: Date())
            }
        )
    }

    /// The card's drawn height and its hover region come from the same call, so
    /// what you can see and what you can reach cannot drift apart.
    func testDrawnHeightMatchesTheHoverRegion() {
        for windows in 0...3 {
            let s = snapshot(windows: windows)
            XCTAssertEqual(
                NotchLayout.cardHeight(windowCount: s.windows.count),
                NotchLayout.cardHeight(windowCount: windows),
                accuracy: 0.001
            )
        }
    }

    /// The tail is centred on the card's height, so a height that jumps takes
    /// the tail with it. Every step between two providers has to be a real
    /// number for that travel to be smooth.
    func testHeightIsContinuousAcrossProviderShapes() {
        let heights = (0...3).map { NotchLayout.cardHeight(windowCount: $0) }
        for height in heights {
            XCTAssertTrue(height.isFinite && height > 0)
        }
        XCTAssertEqual(Set(heights).count, heights.count, "each shape has its own height")
    }

    /// The tail never changes size, whatever the card is doing — it is a fixed
    /// piece of the silhouette, not something that scales with the contents.
    func testTheTailIsAFixedSize() {
        XCTAssertGreaterThan(NotchLayout.tailHeight, 0)
        XCTAssertGreaterThan(NotchLayout.tailLength, 0)
        XCTAssertLessThan(NotchLayout.tailHeight, NotchLayout.cardHeight(windowCount: 1),
                          "the tail must fit inside the shortest card it can point from")
    }
}

/// The rings are buttons — clicking one refetches that provider — so the cursor
/// should say so, and only there.
@MainActor
final class PointerStateTests: XCTestCase {
    func testACellShowsThePointingHand() {
        XCTAssertTrue(NotchWindowController.wantsPointingHand(isExpanded: true, cellIndex: 0))
        XCTAssertTrue(NotchWindowController.wantsPointingHand(isExpanded: true, cellIndex: 2))
    }

    /// The gap around the cells is not a button.
    func testTheRestOfTheNotchDoesNot() {
        XCTAssertFalse(NotchWindowController.wantsPointingHand(isExpanded: true, cellIndex: nil))
    }

    /// Folded, the pill is a handle you hover rather than a button you aim at,
    /// and a pointer that flashes on the way past is noise.
    func testTheFoldedPillDoesNot() {
        XCTAssertFalse(NotchWindowController.wantsPointingHand(isExpanded: false, cellIndex: 0))
        XCTAssertFalse(NotchWindowController.wantsPointingHand(isExpanded: false, cellIndex: nil))
    }
}

/// The settings orb sits in the corner the notch's bottom flare makes, and its
/// resting arc follows that curve rather than merely sitting near it.
@MainActor
final class SettingsOrbTests: XCTestCase {
    private func centre(_ count: Int) -> CGFloat {
        NotchLayout.orbCenterAlong(cellCount: count)
    }

    private func shapeBottom(_ count: Int) -> CGFloat {
        NotchLayout.shapeLength(cellCount: count)
    }

    /// The whole point: the orb shares the flare's centre of curvature, so the
    /// two arcs are concentric and the resting stroke parallels the edge. Centre
    /// it anywhere else — on the body's axis, say — and it stops following the
    /// contour, which is exactly what went wrong first time.
    func testItSharesTheFlaresCentreOfCurvature() {
        XCTAssertEqual(NotchLayout.orbInsetFromEdge, NotchLayout.curlRadius, accuracy: 0.001)
        for count in 1...4 {
            XCTAssertEqual(centre(count), shapeBottom(count), accuracy: 0.001,
                           "\(count): the orb's centre must be the flare's centre")
        }
    }

    /// Inside the flare, with a real gap — touching it would read as a smudge on
    /// the notch rather than as a separate control.
    func testTheArcSitsInsideTheFlareWithAGap() {
        XCTAssertLessThan(NotchLayout.orbArcRadius, NotchLayout.curlRadius)
        let gap = NotchLayout.curlRadius - NotchLayout.orbArcRadius
        XCTAssertGreaterThan(gap, NotchLayout.orbStroke / 2,
                             "the stroke would touch the flare")
    }

    /// The filled disc goes inside the arc, so hovering does not push past it.
    func testTheDiscFitsWithinTheArc() {
        XCTAssertLessThan(NotchLayout.orbDiameter / 2, NotchLayout.orbArcRadius)
    }

    /// The notch itself must not grow for it — the orb is not part of the shape.
    func testTheNotchDoesNotGrowForIt() {
        let cells = NotchLayout.cellExtent
        let body = NotchLayout.bodyLength(cellCount: 2)
        let bare = NotchLayout.padTop + 2 * cells + NotchLayout.cellSpacing + NotchLayout.padBottom
        XCTAssertEqual(body, bare, accuracy: 0.001)
    }

    /// The panel has to reserve room below the shape or the orb is clipped away.
    func testThePanelHasRoomBelowTheNotch() {
        let overhang = NotchLayout.orbArcRadius + NotchLayout.orbStroke
        XCTAssertLessThanOrEqual(overhang, NotchLayout.slack(for: .right))
    }

    /// Like the pill's, the region you can hit is larger than what is drawn.
    func testTheHitRegionIsLargerThanTheOrb() {
        XCTAssertGreaterThan(NotchLayout.orbHotZone, NotchLayout.orbDiameter)
    }

    /// The glass arc is masked by this path inside the view's bounds, so a band
    /// running along the frame's edge would lose the outer half of its stroke.
    func testTheArcBandStaysInsideItsFrame() {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let path = ArcBand(trim: 0...0.25, lineWidth: NotchLayout.orbStroke).path(in: frame)
        XCTAssertFalse(path.isEmpty)
        XCTAssertTrue(frame.insetBy(dx: -0.5, dy: -0.5).contains(path.boundingRect),
                      "\(path.boundingRect) escapes the band's frame")
    }
}

/// Hiding a provider is stored as the hidden set, so one added in a later
/// version shows up by default rather than silently staying dark.
@MainActor
final class PreferencesTests: XCTestCase {
    private func preferences() -> Preferences {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return Preferences(defaults: defaults)
    }

    /// The defaults themselves, for the cases that need two `Preferences` over
    /// the same store to stand in for a relaunch.
    private func scratchDefaults() -> UserDefaults {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testTheFirstLaunchIsAnnouncedExactlyOnce() {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        XCTAssertTrue(Preferences(defaults: defaults).isFirstLaunch)
        XCTAssertFalse(Preferences(defaults: defaults).isFirstLaunch,
                       "a returning user would be introduced to the app again")
    }

    func testEverythingIsConnectedByDefault() {
        let p = preferences()
        XCTAssertTrue(p.isConnected("claude"))
        XCTAssertTrue(p.isConnected("codex"))
        XCTAssertFalse(p.isConnected("a-provider-that-does-not-exist-yet"))
    }

    func testConnectingAndDisconnectingRoundTrips() {
        let p = preferences()
        p.setConnected(false, for: "cursor")
        XCTAssertFalse(p.isConnected("cursor"))
        XCTAssertTrue(p.isConnected("claude"))
        p.setConnected(true, for: "cursor")
        XCTAssertTrue(p.isConnected("cursor"))
    }

    func testChoicesSurviveARestart() {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        Preferences(defaults: defaults).setConnected(false, for: "codex")
        XCTAssertFalse(Preferences(defaults: defaults).isConnected("codex"))
    }

    func testDisplayChoiceSurvivesARestart() {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        Preferences(defaults: defaults).displayPreference = .display("monitor-uuid")

        XCTAssertEqual(Preferences(defaults: defaults).displayPreference,
                       .display("monitor-uuid"))
    }

    func testDisplayDefaultsToFollowingTheActiveWindow() {
        XCTAssertEqual(preferences().displayPreference, .followActiveWindow)
    }

    func testAccentColorFollowsTheDeviceByDefault() {
        XCTAssertEqual(preferences().accentColor, .system)
    }

    func testAccentColorChoiceSurvivesARestart() {
        let name = "PreferencesAccentTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        Preferences(defaults: defaults).accentColor = .pink
        XCTAssertEqual(Preferences(defaults: defaults).accentColor, .pink)
    }

    func testUnknownAccentColorFallsBackToTheDevice() {
        let name = "PreferencesAccentFallbackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set("ultraviolet", forKey: "accentColor")

        XCTAssertEqual(Preferences(defaults: defaults).accentColor, .system)
    }

    func testSurfaceStyleDefaultsToLiquidGlass() {
        XCTAssertEqual(preferences().notchSurfaceStyle, .glass)
    }

    func testSurfaceStyleSurvivesARestart() {
        let name = "PreferencesSurfaceStyleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        Preferences(defaults: defaults).notchSurfaceStyle = .solid
        XCTAssertEqual(Preferences(defaults: defaults).notchSurfaceStyle, .solid)
    }

    func testDarkGlassSurvivesARestart() {
        let name = "PreferencesDarkGlassTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }

        Preferences(defaults: defaults).notchSurfaceStyle = .darkGlass
        XCTAssertEqual(Preferences(defaults: defaults).notchSurfaceStyle, .darkGlass)
    }

    func testTheDockStyleSurvivesARestart() {
        let name = "PreferencesDockTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }

        Preferences(defaults: defaults).notchSurfaceStyle = .dock
        XCTAssertEqual(Preferences(defaults: defaults).notchSurfaceStyle, .dock)
    }

    func testAnUnknownSurfaceStyleFallsBackToLiquidGlass() {
        let name = "PreferencesSurfaceStyleFallbackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set("frosted", forKey: "notchSurfaceStyle")

        XCTAssertEqual(Preferences(defaults: defaults).notchSurfaceStyle, .glass)
    }

    /// The key is deliberately unchanged across the rename, so choices made
    /// before it survive.
    func testItReadsChoicesStoredUnderTheOldName() {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(["cursor"], forKey: "hiddenProviders")

        XCTAssertFalse(Preferences(defaults: defaults).isConnected("cursor"))
    }

    // MARK: - Order

    func testNoStoredOrderMeansNeverChosen() {
        XCTAssertTrue(Preferences(defaults: scratchDefaults()).providerOrder.isEmpty)
    }

    func testTheOrderSurvivesARelaunch() {
        let defaults = scratchDefaults()

        Preferences(defaults: defaults).setProviderOrder(["codex", "claude", "cursor"])

        XCTAssertEqual(Preferences(defaults: defaults).providerOrder,
                       ["codex", "claude", "cursor"])
    }

    func testAnAbsentProfileKeepsItsPlaceAcrossAMove() {
        let preferences = Preferences(defaults: scratchDefaults())
        preferences.setProviderOrder(["claude", "claude-work", "cursor"])

        // Settings can only show what was discovered at launch, and
        // `~/.claude-work` is not on this Mac today.
        preferences.setProviderOrder(["cursor", "claude"])

        XCTAssertEqual(preferences.providerOrder, ["cursor", "claude", "claude-work"])
    }

    /// No ceiling is the honest default: an API key is billed per token and
    /// publishes no limit, so the ring stays unfilled until the user names one.
    func testTheGeminiTokenBudgetStartsUnset() {
        XCTAssertNil(preferences().geminiAPIMonthlyTokenBudget)
    }

    func testTheGeminiTokenBudgetSurvivesARestart() {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        Preferences(defaults: defaults).geminiAPIMonthlyTokenBudget = 2_000_000

        XCTAssertEqual(Preferences(defaults: defaults).geminiAPIMonthlyTokenBudget, 2_000_000)
        // The provider is an actor and reads the store directly, off the main
        // actor — so that path has to see the same value.
        XCTAssertEqual(Preferences.storedGeminiAPIMonthlyTokenBudget(defaults: defaults),
                       2_000_000)
    }

    /// Clearing the field has to remove the key, not leave the old ceiling
    /// behind for the next launch to read back.
    func testClearingTheGeminiTokenBudgetForgetsIt() {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        let p = Preferences(defaults: defaults)
        p.geminiAPIMonthlyTokenBudget = 2_000_000
        p.geminiAPIMonthlyTokenBudget = nil

        XCTAssertNil(defaults.object(forKey: "geminiAPIMonthlyTokenBudget"))
        XCTAssertNil(Preferences(defaults: defaults).geminiAPIMonthlyTokenBudget)
    }

    /// A budget of zero would divide the ring by nothing, so it reads as no
    /// budget at all rather than as a ceiling already blown.
    func testAZeroGeminiTokenBudgetReadsAsNone() {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)

        Preferences(defaults: defaults).geminiAPIMonthlyTokenBudget = 0

        XCTAssertNil(Preferences(defaults: defaults).geminiAPIMonthlyTokenBudget)
        XCTAssertNil(Preferences.storedGeminiAPIMonthlyTokenBudget(defaults: defaults))
    }
}

/// The glass styles differ in the `Glass` variant they ask for (`.regular`
/// for `glass`, `.clear` for `darkGlass`) and the wash drawn beneath it
/// (`glassDim`: nil for `glass`, `Palette.darkGlassDim` for `darkGlass`).
/// Both are pinned on the enum so the views cannot drift apart. `dock` follows
/// `darkGlass` everywhere but its slab, and is Dark glass on the top edge.
final class NotchSurfaceStyleTests: XCTestCase {
    func testTheStylesAreOfferedGlassFirst() {
        XCTAssertEqual(NotchSurfaceStyle.allCases, [.glass, .darkGlass, .solid, .dock])
    }

    func testDarkGlassAndDockCarryADimBeneathTheGlass() {
        XCTAssertNil(NotchSurfaceStyle.glass.glassDim)
        XCTAssertNil(NotchSurfaceStyle.solid.glassDim)
        guard NotchSurfaceStyle.glassAvailable else {
            XCTAssertNil(NotchSurfaceStyle.dock.glassDim)
            return
        }
        XCTAssertNotNil(NotchSurfaceStyle.darkGlass.glassDim)
        XCTAssertEqual(NotchSurfaceStyle.dock.glassDim, Palette.darkGlassDim,
                       "the dock keeps the Dark glass dim; only its cards' glass differs")
    }

    /// A black `tint` on adaptive `.regular` glass rendered lighter, not
    /// darker, so `darkGlass` asks for the clear variant and does its own
    /// darkening underneath. `glass` must keep asking for plain `.regular`,
    /// and so must `dock`, whose cards would otherwise be truly clear under
    /// the floating panel's active appearance.
    func testDarkGlassAsksForClearGlassAndGlassForRegular() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Glass does not exist before macOS 26")
        }
        XCTAssertEqual(NotchSurfaceStyle.darkGlass.glass, .clear)
        XCTAssertEqual(NotchSurfaceStyle.dock.glass, .regular,
                       "the dock's cards are frosted; only its slab is clear")
        XCTAssertEqual(NotchSurfaceStyle.glass.glass, .regular)
    }

    func testTheDockIsGlassWhereThereIsGlass() {
        guard NotchSurfaceStyle.glassAvailable else {
            XCTAssertEqual(NotchSurfaceStyle.dock.effective, .solid)
            XCTAssertFalse(NotchSurfaceStyle.dock.isGlass)
            XCTAssertFalse(NotchSurfaceStyle.dock.isDock)
            return
        }
        XCTAssertEqual(NotchSurfaceStyle.dock.effective, .dock)
        XCTAssertTrue(NotchSurfaceStyle.dock.isGlass)
        XCTAssertTrue(NotchSurfaceStyle.dock.isDock)
    }

    func testOnlyTheDockStyleIsADock() {
        XCTAssertFalse(NotchSurfaceStyle.glass.isDock)
        XCTAssertFalse(NotchSurfaceStyle.darkGlass.isDock)
        XCTAssertFalse(NotchSurfaceStyle.solid.isDock)
    }

    /// On the top edge the notch has to stay welded to the bezel, so the dock
    /// style draws there as Dark glass; everywhere else, and for every other
    /// style, resolving on an edge changes nothing.
    func testTheDockStyleIsDarkGlassOnTheTopEdgeOnly() {
        XCTAssertEqual(NotchSurfaceStyle.dock.resolved(on: .top), .darkGlass)
        for edge in [NotchEdge.right, .left, .bottom] {
            XCTAssertEqual(NotchSurfaceStyle.dock.resolved(on: edge), .dock, "\(edge)")
        }
        for style in [NotchSurfaceStyle.glass, .darkGlass, .solid] {
            for edge in NotchEdge.allCases {
                XCTAssertEqual(style.resolved(on: edge), style, "\(style) on \(edge)")
            }
        }
    }

    func testSolidIsNotGlass() {
        XCTAssertFalse(NotchSurfaceStyle.solid.isGlass)
    }

    /// Dark glass is glass, so it still draws a `glassEffect`; it is the panel
    /// appearance, not the material, that keeps it dark.
    func testDarkGlassIsGlassWhereThereIsGlass() {
        guard NotchSurfaceStyle.glassAvailable else {
            XCTAssertFalse(NotchSurfaceStyle.darkGlass.isGlass)
            return
        }
        XCTAssertTrue(NotchSurfaceStyle.darkGlass.isGlass)
        XCTAssertEqual(NotchSurfaceStyle.darkGlass.effective, .darkGlass)
    }

    func testDarkGlassPinsTheDarkAppearanceAndGlassDoesNot() {
        XCTAssertEqual(
            NotchSurfaceStyle.darkGlass.panelAppearance(reduceTransparency: false)?.name, .darkAqua,
            "dark glass has to keep Palette's frame hexes whatever the Mac's appearance"
        )
        XCTAssertEqual(
            NotchSurfaceStyle.dock.panelAppearance(reduceTransparency: false)?.name, .darkAqua,
            "the dock style is always dark"
        )
        guard NotchSurfaceStyle.glassAvailable else { return }
        XCTAssertNil(NotchSurfaceStyle.glass.panelAppearance(reduceTransparency: false))
    }
}

/// Settings shows whose account each reading comes from. Not decoration: the app
/// borrows credentials it does not own, so the account it reads can quietly be a
/// different one from the account you are using — which is exactly what happened
/// with Cursor during development.
final class ProviderAccountTests: XCTestCase {
    func testSummaryReadsAsASentence() {
        let account = ProviderAccount(
            label: "someone@example.com", plan: "free", source: "Cursor", manageURL: nil
        )
        XCTAssertEqual(account.summary, "someone@example.com · Free · via Cursor")
    }

    /// Claude's credential carries no address, so the row still has to say
    /// something useful rather than collapsing to an empty line.
    func testSummarySurvivesAMissingLabel() {
        let account = ProviderAccount(label: nil, plan: "pro", source: "Claude Code", manageURL: nil)
        XCTAssertEqual(account.summary, "Pro · via Claude Code")
    }

    func testSummarySurvivesAMissingPlan() {
        let account = ProviderAccount(label: "a@b.c", plan: nil, source: "Codex", manageURL: nil)
        XCTAssertEqual(account.summary, "a@b.c · via Codex")
    }

    /// The identity lives in the id token's claims. Decoding is base64url with
    /// the padding stripped, which plain base64 refuses.
    func testCodexClaimsDecodeFromABase64URLPayload() throws {
        let payload = #"{"email":"a@b.c","x":"-_"}"#
        let encoded = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let claims = try XCTUnwrap(CodexCredentials.claims(inJWT: "header.\(encoded).signature"))
        XCTAssertEqual(claims["email"] as? String, "a@b.c")
    }

    func testMalformedTokensAreRefusedRatherThanCrashing() {
        XCTAssertNil(CodexCredentials.claims(inJWT: "nonsense"))
        XCTAssertNil(CodexCredentials.claims(inJWT: "only.two"))
        XCTAssertNil(CodexCredentials.claims(inJWT: "a.!!!!.c"))
    }

    func testAMissingAuthFileIsNotAnAccount() {
        let missing = URL(fileURLWithPath: "/tmp/nope-\(UUID().uuidString).json")
        XCTAssertNil(CodexCredentials.account(from: missing))
    }
}

/// `account()` is a protocol *requirement*, not just an extension default.
///
/// A method that exists only in a protocol extension is dispatched statically,
/// so calling it through `any UsageProvider` lands on the default and never on
/// the implementation. It fails silently — every account simply reports as
/// absent — which is what shipped for one build.
final class ProviderAccountDispatchTests: XCTestCase {
    private struct Silent: UsageProvider {
        let id = "silent"
        let displayName = "Silent"
        let glyph = ProviderGlyph.claude
        func fetchSnapshot() async throws -> ProviderSnapshot {
            throw UsageProviderError.needsAuth
        }
    }

    private struct Speaking: UsageProvider {
        let id = "speaking"
        let displayName = "Speaking"
        let glyph = ProviderGlyph.claude
        func fetchSnapshot() async throws -> ProviderSnapshot {
            throw UsageProviderError.needsAuth
        }
        func account() -> ProviderAccount? {
            ProviderAccount(label: "a@b.c", plan: "pro", source: "Test", manageURL: nil)
        }
    }

    /// Through the existential — the way the store actually calls it.
    func testAnImplementationIsFoundThroughTheProtocol() {
        let providers: [any UsageProvider] = [Silent(), Speaking()]
        XCTAssertNil(providers[0].account())
        XCTAssertEqual(providers[1].account()?.label, "a@b.c",
                       "the concrete implementation was skipped — static dispatch")
    }

    func testTheDefaultStillAppliesToProvidersWithoutOne() {
        XCTAssertNil((Silent() as any UsageProvider).account())
    }
}

/// Antigravity's mark is flattened from its own SVG, so what is asserted is
/// that it survived flattening: one closed loop, inside the unit box, filling
/// it. The Gemini spark it replaced was generated, and its geometry could be
/// checked exactly; this one comes from artwork and can only be checked for
/// sanity.
final class ProviderGlyphTests: XCTestCase {
    private var loop: [CGPoint] { GlyphOutline.antigravity[0] }

    func testItIsOneClosedLoopInTheUnitBox() {
        XCTAssertEqual(GlyphOutline.antigravity.count, 1)
        XCTAssertGreaterThan(loop.count, 50, "the curves were not flattened into enough points")
        for p in loop {
            XCTAssertTrue((0...1).contains(p.x), "x outside the unit box: \(p.x)")
            XCTAssertTrue((0...1).contains(p.y), "y outside the unit box: \(p.y)")
        }
    }

    /// Normalisation should fill the box on its longer axis, or the mark would
    /// render smaller than every other glyph for no reason.
    func testItFillsTheBox() {
        let xs = loop.map(\.x), ys = loop.map(\.y)
        let span = max(xs.max()! - xs.min()!, ys.max()! - ys.min()!)
        XCTAssertEqual(span, 1, accuracy: 0.01)
    }

    func testEveryGlyphResolvesAnOutline() {
        for glyph in [ProviderGlyph.claude, .openai, .third, .cursor, .antigravity] {
            XCTAssertFalse(glyph.outline.isEmpty, "\(glyph) draws nothing")
        }
    }

    /// The raw value is what archived readings were written under.
    func testTheRawValueSurvivesTheRename() {
        XCTAssertEqual(ProviderGlyph.antigravity.rawValue, "gemini")
    }

    /// `gemini` was taken by the arch before the sparkle needed a name, and it
    /// is an archive key, so the sparkle got a second one rather than the two
    /// marks trading meanings under stored readings.
    func testTheSparkHasItsOwnRawValue() {
        XCTAssertEqual(ProviderGlyph.geminiSpark.rawValue, "gemini-spark")
    }

    /// The dispatch is one line and pointing it at the arch would be silent —
    /// both marks fill the box and both are one closed loop. What separates
    /// them is where the ink reaches the edge: the spark has a point at each of
    /// the four edge midpoints, while the arch touches the top at its apex and
    /// is open along the bottom.
    func testTheSparkResolvesToTheSparkleAndNotTheArch() throws {
        let spark = ProviderGlyph.geminiSpark.outline
        XCTAssertEqual(spark.count, 1)
        let points = try XCTUnwrap(spark.first)

        let left = try XCTUnwrap(points.min { $0.x < $1.x })
        XCTAssertEqual(left.x, 0, accuracy: 0.01)
        XCTAssertEqual(left.y, 0.5, accuracy: 0.01)

        let right = try XCTUnwrap(points.max { $0.x < $1.x })
        XCTAssertEqual(right.x, 1, accuracy: 0.01)
        XCTAssertEqual(right.y, 0.5, accuracy: 0.01)

        let top = try XCTUnwrap(points.min { $0.y < $1.y })
        XCTAssertEqual(top.y, 0, accuracy: 0.01)
        XCTAssertEqual(top.x, 0.5, accuracy: 0.01)

        let bottom = try XCTUnwrap(points.max { $0.y < $1.y })
        XCTAssertEqual(bottom.y, 1, accuracy: 0.01)
        XCTAssertEqual(bottom.x, 0.5, accuracy: 0.01)
    }
}


/// The notch's own visibility. Its default matters more than the other two
/// settings here: get it wrong and a fresh install shows nothing at all, which
/// is indistinguishable from the app failing to start.
final class NotchVisibilityTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "NotchVisibilityTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @MainActor
    func testItDefaultsToHoverRatherThanHidden() {
        XCTAssertEqual(Preferences(defaults: defaults()).notchVisibility, .onHover)
    }

    @MainActor
    func testTheChoiceSurvivesARestart() {
        let defaults = defaults()
        Preferences(defaults: defaults).notchVisibility = .alwaysShow
        XCTAssertEqual(Preferences(defaults: defaults).notchVisibility, .alwaysShow)
    }

    /// A value written by a future version, or corrupted, must not hide the
    /// notch — it falls back to the visible default.
    @MainActor
    func testAnUnknownStoredValueFallsBackToVisible() {
        let defaults = defaults()
        defaults.set("teleport", forKey: "notchVisibility")
        XCTAssertEqual(Preferences(defaults: defaults).notchVisibility, .onHover)
    }

    /// Hiding removes every other way back into the app, so the option itself
    /// has to say where the door is.
    func testHidingExplainsHowToGetBack() {
        XCTAssertTrue(NotchVisibility.hidden.explanation.contains("Applications"))
    }

    @MainActor
    func testKeepOpenWhileSessionActiveIsOffByDefaultAndSurvivesARestart() {
        let defaults = defaults()
        XCTAssertFalse(Preferences(defaults: defaults).keepOpenWhileSessionActive)
        Preferences(defaults: defaults).keepOpenWhileSessionActive = true
        XCTAssertTrue(Preferences(defaults: defaults).keepOpenWhileSessionActive)
    }

    func testEveryModeIsOfferedAndNamed() {
        XCTAssertEqual(NotchVisibility.allCases.count, 3)
        for mode in NotchVisibility.allCases {
            XCTAssertFalse(mode.title.isEmpty)
            XCTAssertFalse(mode.explanation.isEmpty)
        }
    }
}

/// Which displays get a notch. Its default matters: get it wrong and a fresh
/// install with two displays either shows a notch where none was expected or
/// hides the one that was always there.
final class NotchScreenScopeTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "NotchScreenScopeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @MainActor
    func testItDefaultsToMainDisplayOnly() {
        XCTAssertEqual(Preferences(defaults: defaults()).notchScope, .mainDisplay)
    }

    @MainActor
    func testTheChoiceSurvivesARestart() {
        let defaults = defaults()
        Preferences(defaults: defaults).notchScope = .allDisplays
        XCTAssertEqual(Preferences(defaults: defaults).notchScope, .allDisplays)
    }

    /// A value written by a future version must not leave every display bare —
    /// it falls back to the main one.
    @MainActor
    func testAnUnknownStoredValueFallsBackToMainDisplay() {
        let defaults = defaults()
        defaults.set("projector", forKey: "notchScope")
        XCTAssertEqual(Preferences(defaults: defaults).notchScope, .mainDisplay)
    }

    func testEveryScopeIsOfferedAndNamed() {
        XCTAssertEqual(NotchScreenScope.allCases.count, 2)
        for scope in NotchScreenScope.allCases {
            XCTAssertFalse(scope.title.isEmpty)
            XCTAssertFalse(scope.explanation.isEmpty)
        }
    }
}

/// The fleet's add/remove maths, without any displays: which controllers to
/// retire and which to create when the screen list changes.
final class NotchFleetReconcileTests: XCTestCase {
    private func key(_ n: Int) -> NSNumber { NSNumber(value: n) }

    func testAnEmptyFleetAddsEveryDesiredScreen() {
        let plan = NotchFleet.planReconciliation(current: [], desired: [key(1), key(2)])
        XCTAssertTrue(plan.remove.isEmpty)
        XCTAssertEqual(plan.add, [key(1), key(2)])
    }

    func testAnUnchangedListPlansNothing() {
        let plan = NotchFleet.planReconciliation(
            current: [key(1), key(2)], desired: [key(2), key(1)])
        XCTAssertTrue(plan.remove.isEmpty)
        XCTAssertTrue(plan.add.isEmpty)
    }

    func testAGoneScreenIsRetiredAndANewOneAdded() {
        let plan = NotchFleet.planReconciliation(
            current: [key(1), key(2)], desired: [key(2), key(3)])
        XCTAssertEqual(plan.remove, [key(1)])
        XCTAssertEqual(plan.add, [key(3)])
    }

    func testDisconnectingEverythingRetiresEverything() {
        let plan = NotchFleet.planReconciliation(current: [key(1)], desired: [])
        XCTAssertEqual(plan.remove, [key(1)])
        XCTAssertTrue(plan.add.isEmpty)
    }

    /// Screen keys identify notches one-to-one, so real displays must never
    /// share one — otherwise two panels would be keyed as a single controller.
    func testRealScreensHaveDistinctKeys() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let keys = screens.map(NotchFleet.key)
        XCTAssertEqual(Set(keys).count, keys.count)
    }
}

/// The fleet against the real screen list: main-only keeps a single notch,
/// all-displays one per screen. On a one-display Mac both are one — the point
/// is the count follows the scope, not a fixed number.
@MainActor
final class NotchFleetScopeTests: XCTestCase {
    func testMainDisplayKeepsASingleNotch() {
        let fleet = NotchFleet(scope: .mainDisplay, edge: .right)
        fleet.show()
        defer { fleet.stop() }
        XCTAssertEqual(fleet.controllersForTesting.count, min(1, NSScreen.screens.count))
    }

    func testAllDisplaysKeepsOneNotchPerScreen() {
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        fleet.show()
        defer { fleet.stop() }
        XCTAssertEqual(fleet.controllersForTesting.count, NSScreen.screens.count)
    }

    /// A controller created late — a display plugged in at noon — starts with
    /// today's readings rather than empty rings.
    func testLateControllersStartWithCurrentReadings() {
        let fleet = NotchFleet(scope: .mainDisplay, edge: .right)
        fleet.show()
        defer { fleet.stop() }
        let reading = ProviderSnapshot(
            id: "codex", displayName: "Codex", glyph: .openai,
            fidelity: .official, status: .ok,
            windows: [LimitWindow(id: "primary", label: "5h limit", usedFraction: 0.27)],
            headlineID: "primary")
        fleet.setSnapshots([reading])
        for controller in fleet.controllersForTesting {
            XCTAssertEqual(controller.model.snapshots, [reading])
        }
    }
}

@MainActor
private final class SyntheticNSScreen: NSScreen {
    private let number: Int

    init(number: Int) {
        self.number = number
        super.init()
    }

    override var frame: CGRect {
        CGRect(x: CGFloat(number) * 1600, y: 0, width: 1440, height: 900)
    }

    override var visibleFrame: CGRect { frame }

    override var deviceDescription: [NSDeviceDescriptionKey: Any] {
        [NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: number)]
    }
}

@MainActor
final class NotchFleetRebindingTests: XCTestCase {
    private func screen(_ number: Int) -> SyntheticNSScreen {
        SyntheticNSScreen(number: number)
    }

    func testRetainedControllerRebindsToReplacementScreenWithSameKey() {
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        defer { fleet.stop() }

        let originalScreen = screen(901)
        let key = NotchFleet.key(for: originalScreen)
        fleet.reconcileForTesting(screens: [originalScreen])
        let controller = try! XCTUnwrap(fleet.controllersByDisplayKeyForTesting[key])
        controller.model.edge = .bottom
        controller.model.alongOffset = 37

        let replacementScreen = screen(901)
        fleet.reconcileForTesting(screens: [replacementScreen])

        XCTAssertTrue(fleet.controllersByDisplayKeyForTesting[key] === controller)
        XCTAssertTrue(controller.assignedScreen === replacementScreen)
        XCTAssertTrue(controller.currentScreen(in: [replacementScreen]) === replacementScreen)
        XCTAssertEqual(controller.model.edge, .bottom)
        XCTAssertEqual(controller.model.alongOffset, 37)
        XCTAssertEqual(controller.panelFrameForTesting?.minY ?? -1,
                       replacementScreen.frame.minY, accuracy: 1)
    }

    func testShrinkingAndRestoringTopologyLeavesOneCorrectControllerPerScreenAndIsIdempotent() {
        let fleet = NotchFleet(scope: .allDisplays, edge: .right)
        defer { fleet.stop() }
        fleet.apply(.alwaysShow)

        let original = [screen(911), screen(912), screen(913)]
        fleet.reconcileForTesting(screens: original)
        let originalControllers = fleet.controllersByDisplayKeyForTesting
        let removedKey = NotchFleet.key(for: original[1])
        for controller in originalControllers.values {
            XCTAssertTrue(controller.model.isAlwaysOn)
            XCTAssertTrue(controller.model.isExpanded)
        }

        let shrunken = [screen(911), screen(913)]
        fleet.reconcileForTesting(screens: shrunken)

        XCTAssertEqual(Set(fleet.controllersByDisplayKeyForTesting.keys), Set(shrunken.map(NotchFleet.key)))
        XCTAssertNil(fleet.controllersByDisplayKeyForTesting[removedKey])
        XCTAssertTrue(fleet.controllersByDisplayKeyForTesting[NotchFleet.key(for: shrunken[0])] === originalControllers[NotchFleet.key(for: original[0])])
        XCTAssertTrue(fleet.controllersByDisplayKeyForTesting[NotchFleet.key(for: shrunken[1])] === originalControllers[NotchFleet.key(for: original[2])])
        XCTAssertTrue(fleet.controllersByDisplayKeyForTesting[NotchFleet.key(for: shrunken[0])]?.model.isAlwaysOn == true)
        XCTAssertTrue(fleet.controllersByDisplayKeyForTesting[NotchFleet.key(for: shrunken[1])]?.model.isAlwaysOn == true)

        let restored = [screen(911), screen(912), screen(913)]
        fleet.reconcileForTesting(screens: restored)
        let finalControllers = fleet.controllersByDisplayKeyForTesting

        XCTAssertEqual(finalControllers.count, restored.count)
        XCTAssertEqual(Set(finalControllers.keys), Set(restored.map(NotchFleet.key)))
        for currentScreen in restored {
            let controller = try! XCTUnwrap(finalControllers[NotchFleet.key(for: currentScreen)])
            XCTAssertTrue(controller.assignedScreen === currentScreen)
            XCTAssertTrue(controller.currentScreen(in: restored) === currentScreen)
            XCTAssertTrue(controller.model.isAlwaysOn)
            XCTAssertTrue(controller.model.isExpanded)
        }
        XCTAssertFalse(finalControllers[removedKey] === originalControllers[removedKey])

        fleet.reconcileForTesting(screens: restored)

        XCTAssertEqual(fleet.controllersByDisplayKeyForTesting.count, restored.count)
        for currentScreen in restored {
            let key = NotchFleet.key(for: currentScreen)
            XCTAssertTrue(fleet.controllersByDisplayKeyForTesting[key] === finalControllers[key])
            XCTAssertTrue(fleet.controllersByDisplayKeyForTesting[key]?.assignedScreen === currentScreen)
        }
    }
}

/// Renaming the app renames its defaults domain, so every setting moves to a
/// new empty one unless it is carried across.
final class RenameMigrationTests: XCTestCase {
    private func suite() -> (UserDefaults, String) {
        let name = "RenameMigrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    /// A source domain of our own, so the tests never read the real one — the
    /// first version of this did exactly that, and copied live settings into a
    /// scratch suite.
    private func oldDomain(_ contents: [String: Any]) -> String {
        let name = "RenameMigrationTests.old.\(UUID().uuidString)"
        UserDefaults.standard.setPersistentDomain(contents, forName: name)
        return name
    }

    @MainActor
    func testItCarriesSettingsAcrossTheRename() {
        let (defaults, _) = suite()
        let old = oldDomain(["hiddenProviders": ["cursor"], "notchVisibility": "alwaysShow"])
        defer { UserDefaults.standard.removePersistentDomain(forName: old) }

        Preferences.migrateFromPreviousName(into: defaults, from: old)

        let preferences = Preferences(defaults: defaults)
        XCTAssertFalse(preferences.isConnected("cursor"))
        XCTAssertEqual(preferences.notchVisibility, .alwaysShow)
    }

    /// The guard that matters: a domain already in use is never overwritten, or
    /// a later launch would undo whatever the user changed after the rename.
    @MainActor
    func testItLeavesAnAlreadyUsedDomainAlone() {
        let (defaults, _) = suite()
        _ = Preferences(defaults: defaults)          // stamps hasLaunchedBefore
        defaults.set(["codex"], forKey: "hiddenProviders")
        let old = oldDomain(["hiddenProviders": ["cursor"]])
        defer { UserDefaults.standard.removePersistentDomain(forName: old) }

        Preferences.migrateFromPreviousName(into: defaults, from: old)

        XCTAssertEqual(defaults.stringArray(forKey: "hiddenProviders"), ["codex"])
    }

    @MainActor
    func testMigratingWithNothingToMigrateIsHarmless() {
        let (defaults, _) = suite()
        Preferences.migrateFromPreviousName(into: defaults, from: "does.not.exist")
        XCTAssertTrue(Preferences(defaults: defaults).isConnected("claude"))
    }
}

/// The card's height is budgeted, not measured, and the panel reaches inward by
/// the budget. A card taller than that is not scrolled or grown — it is
/// clipped, and the clipping takes the *title* off the top. Six sessions did
/// exactly that.
final class TooltipOverflowTests: XCTestCase {
    /// Whatever cap is in force, the card it produces has to fit the budget
    /// that same cap sized the panel from.
    func testACardNeverExceedsTheBudgetItsCapImplies() {
        for cap in 0...NotchLayout.sessionCeiling {
            let budget = NotchLayout.maxCardHeight(sessionCap: cap)
            for sessions in 0...40 {
                for windows in 0...NotchLayout.maxWindowCount {
                    let height = NotchLayout.cardHeight(windowCount: windows,
                                                        sessionCount: sessions,
                                                        sessionCap: cap)
                    XCTAssertLessThanOrEqual(
                        height, budget,
                        "cap \(cap): \(windows) windows and \(sessions) sessions overflow"
                    )
                }
            }
        }
    }

    /// Beyond the cap the height stops growing — that is what makes the bound
    /// hold however many sessions are running.
    func testHeightStopsGrowingPastTheCap() {
        let cap = NotchLayout.defaultSessionCap
        let atCap = NotchLayout.cardHeight(windowCount: 3, sessionCount: cap,
                                           sessionCap: cap)
        let overCap = NotchLayout.cardHeight(windowCount: 3, sessionCount: cap + 5,
                                             sessionCap: cap)
        let farOver = NotchLayout.cardHeight(windowCount: 3, sessionCount: 40,
                                             sessionCap: cap)
        XCTAssertEqual(overCap, farOver, "the height still grows with hidden sessions")
        XCTAssertGreaterThan(overCap, atCap, "no room was left for the 'and N more' line")
    }
}

/// Hiding sessions behind "and N more" is a cost, not a feature: the point of
/// the readout is that nothing needs opening. So the cap is solved for the
/// display rather than fixed — a laptop that cannot hold ten rows summarises,
/// a desk display that can does not.
final class SessionCapTests: XCTestCase {
    func testWhatFitsAlwaysFitsTheBudgetItWasSolvedFor() {
        for budget in stride(from: CGFloat(150), through: 1200, by: 37) {
            let n = NotchLayout.sessionsFitting(cardBudget: budget,
                                                windowCount: NotchLayout.maxWindowCount)
            guard n > 0 else { continue }
            XCTAssertLessThanOrEqual(
                NotchLayout.maxCardHeight(sessionCap: n), budget,
                "\(n) rows were admitted into \(budget)pt but do not fit"
            )
        }
    }

    /// The row after the last admitted one has to be one that genuinely does
    /// not fit, or the search stopped early and hid a session for nothing.
    func testNothingIsHiddenThatWouldHaveFitted() {
        for budget in stride(from: CGFloat(150), through: 1200, by: 37) {
            let n = NotchLayout.sessionsFitting(cardBudget: budget,
                                                windowCount: NotchLayout.maxWindowCount)
            guard n < NotchLayout.sessionCeiling else { continue }
            XCTAssertGreaterThan(
                NotchLayout.maxCardHeight(sessionCap: n + 1), budget,
                "\(n + 1) rows would have fitted in \(budget)pt and were hidden anyway"
            )
        }
    }

    func testMoreRoomNeverListsFewer() {
        var last = 0
        for budget in stride(from: CGFloat(100), through: 1400, by: 11) {
            let n = NotchLayout.sessionsFitting(cardBudget: budget,
                                                windowCount: NotchLayout.maxWindowCount)
            XCTAssertGreaterThanOrEqual(n, last, "a bigger screen listed fewer sessions")
            last = n
        }
    }

    /// Past a dozen the list has stopped being glanceable, and no amount of
    /// screen should turn the tooltip into a scrolling log.
    func testTheListStaysGlanceableOnAnyDisplay() {
        XCTAssertEqual(NotchLayout.sessionsFitting(cardBudget: 100_000,
                                                   windowCount: 0),
                       NotchLayout.sessionCeiling)
    }

    /// The reported case: six sessions, on the display it was reported from.
    /// Under the shipped cap of four, two of them were hidden on a screen with
    /// room to spare.
    @MainActor func testTheReportedCaseIsListedInFull() {
        let model = NotchViewModel()
        model.edge = .right
        model.screenSize = CGSize(width: 1800, height: 1169)
        XCTAssertGreaterThanOrEqual(model.sessionCap(cellCount: 4), 6)
    }

    @MainActor func testTheSmallestLaptopIsNoWorseOffThanTheFixedCap() {
        let model = NotchViewModel()
        model.edge = .right
        model.screenSize = CGSize(width: 1470, height: 956)   // 13-inch Air
        XCTAssertGreaterThanOrEqual(model.sessionCap(cellCount: 4), 1)
    }

    /// And the panel it implies still has to land on the screen.
    ///
    /// From 900pt up, which is the shortest display any Mac ships with. Below
    /// that the four limit windows alone are taller than the screen can hold,
    /// and no session cap — not even zero — can buy that back.
    @MainActor func testThePanelStillFitsTheScreenItWasSolvedFor() {
        for height in stride(from: CGFloat(900), through: 2000, by: 23) {
            let model = NotchViewModel()
            model.edge = .right
            model.screenSize = CGSize(width: 1512, height: height)
            XCTAssertLessThanOrEqual(
                model.panelSize(cellCount: 4).height, height,
                "the panel runs off a \(height)pt screen"
            )
        }
    }

    /// A top or bottom notch spends the card's height reaching inward instead,
    /// against the full screen, starting at the physical bezel.
    @MainActor func testAHorizontalNotchStaysWithinThePhysicalScreen() {
        for height in stride(from: CGFloat(900), through: 2000, by: 23) {
            for edge in [NotchEdge.top, .bottom] {
                let model = NotchViewModel()
                model.edge = edge
                model.screenSize = CGSize(width: 1512, height: height)
                XCTAssertLessThanOrEqual(
                    model.panelSize(cellCount: 4).height, height,
                    "\(edge): the panel runs off a \(height)pt screen"
                )
            }
        }
    }

    /// Before the controller has said which screen it is on, the figure that
    /// shipped is what holds — never a panel sized for a display we have not
    /// been told about.
    @MainActor func testAnUnknownScreenKeepsTheShippedCap() {
        let model = NotchViewModel()
        XCTAssertEqual(model.sessionCap(cellCount: 4), NotchLayout.defaultSessionCap)
    }
}

/// A tooltip is centred on the cell it belongs to, so the first and last
/// providers throw half a card past the end of the stack. Both orientations
/// need room for it — a side edge was assumed exempt because the card sits
/// beside the stack, but it sits beside it *horizontally* while being centred
/// on it *vertically*, and the title was clipped off the top.
final class TooltipEndroomTests: XCTestCase {
    func testEveryEdgeLeavesRoomForHalfACard() {
        for edge in NotchEdge.allCases {
            let needed = (edge.isVertical ? NotchLayout.defaultMaxCardHeight
                                          : NotchLayout.cardWidth) / 2
            XCTAssertGreaterThanOrEqual(
                NotchLayout.slack(for: edge), needed,
                "\(edge): the first provider's tooltip is clipped by the panel"
            )
        }
    }

    /// The dimension that crosses the ends differs by orientation — height
    /// along a side edge, width along a horizontal one. Using the wrong one is
    /// what made this look sufficient.
    func testTheRelevantDimensionDiffersByOrientation() {
        XCTAssertGreaterThanOrEqual(NotchLayout.slack(for: .right),
                                    NotchLayout.defaultMaxCardHeight / 2)
        XCTAssertGreaterThanOrEqual(NotchLayout.slack(for: .top),
                                    NotchLayout.cardWidth / 2)
    }
}

/// A card with no readings shows a status message instead, and the budget used
/// to reserve one line for it whatever it said. The longest of them takes
/// three, so the card came up short and clipped the part that says what to do —
/// on the one ring a user is looking at because something is wrong.
final class StatusMessageHeightTests: XCTestCase {
    /// Every message the app can actually produce, against the budget the card
    /// is built to.
    private var everyStatusCard: [(name: String, snapshot: ProviderSnapshot)] {
        let states: [(String, ProviderStatus)] = [
            ("needsAuth", .needsAuth),
            ("accessDenied", .accessDenied),
            ("unsupported", .unsupported("The free plan has nothing for Cursor to meter yet")),
            ("error", .error("HTTP 500")),
            ("stale", .stale(since: .distantPast)),
            ("ok", .ok)
        ]
        return [("claude", "Claude"), ("claude-work", "Claude (work)"), ("cursor", "Cursor"),
                ("codex", "Codex"), ("gemini", "Antigravity")].flatMap { id, name in
            states.map { state in
                ("\(id)/\(state.0)",
                 ProviderSnapshot(id: id, displayName: name, glyph: .claude,
                                  fidelity: .official, status: state.1, windows: []))
            }
        }
    }

    func testTheBudgetHoldsEveryMessageTheAppCanShow() {
        for (name, snapshot) in everyStatusCard {
            guard let message = snapshot.statusMessage else { continue }
            let budgeted = NotchLayout.cardHeight(windowCount: 0,
                                                  statusMessage: message)
            let bare = NotchLayout.cardHeight(windowCount: 0, statusMessage: "")
            let needed = NotchLayout.bodyTextHeight(message)
            XCTAssertGreaterThanOrEqual(
                budgeted, bare - NotchLayout.cardBodyLineHeight + needed,
                "\(name): \"\(message)\" is clipped"
            )
        }
    }

    /// The message that found this: three lines where one was reserved.
    func testARefusalMessageIsGivenItsRealHeight() {
        let refused = ProviderSnapshot(id: "gemini", displayName: "Antigravity",
                                       glyph: .antigravity, fidelity: .official,
                                       status: .accessDenied, windows: [])
        let message = try! XCTUnwrap(refused.statusMessage)
        XCTAssertGreaterThan(NotchLayout.bodyTextHeight(message),
                             2 * NotchLayout.cardBodyLineHeight,
                             "the message that motivated this now fits on one line")
        XCTAssertGreaterThan(
            NotchLayout.cardHeight(windowCount: 0, statusMessage: message),
            NotchLayout.cardHeight(windowCount: 0, statusMessage: "Signed out"),
            "a message that wraps is given no more room than one that does not"
        )
    }

    /// Whole lines, so the last one never straddles the clip.
    func testHeightIsAWholeNumberOfLines() {
        for text in ["", "short", String(repeating: "a long message ", count: 12)] {
            let height = NotchLayout.bodyTextHeight(text)
            let lines = height / NotchLayout.cardBodyLineHeight
            XCTAssertEqual(lines, lines.rounded(), accuracy: 0.0001, "\(text.prefix(20))")
        }
    }

    /// A status card still has to fit the panel that was sized without knowing
    /// what it would say.
    func testAStatusCardStillFitsTheBudgetedPanel() {
        for (name, snapshot) in everyStatusCard {
            let height = NotchLayout.cardHeight(
                windowCount: 0,
                sessionCount: NotchLayout.sessionCeiling,
                sessionCap: NotchLayout.sessionCeiling,
                statusMessage: snapshot.statusMessage
            )
            XCTAssertLessThanOrEqual(
                height, NotchLayout.maxCardHeight(sessionCap: NotchLayout.sessionCeiling),
                "\(name): a status card overflows the panel"
            )
        }
    }
}

/// Choosing a size multiplies the whole surface. What matters is that it is a
/// multiplication and nothing more: the design frame stays the thing every
/// constant is quoted from, and `medium` stays that frame untouched.
@MainActor
final class NotchSizeTests: XCTestCase {
    private struct Screen: ScreenDescribing {
        var frameValue: CGRect
        var visibleFrameValue: CGRect
    }

    private func model(scale: CGFloat, edge: NotchEdge = .right,
                       height: CGFloat = 900) -> NotchViewModel {
        let model = NotchViewModel()
        model.edge = edge
        model.sizeScale = scale
        model.adopt(screen: Screen(frameValue: CGRect(x: 0, y: 0, width: 1440, height: height),
                                   visibleFrameValue: CGRect(x: 0, y: 0, width: 1440, height: height)))
        return model
    }

    /// The point of the setting, stated as the thing the eye actually judges:
    /// the notch's own body, at the size it is drawn on screen.
    ///
    /// Not the panel — most of that is transparent padding reserved for the
    /// tooltip, and it is budgeted against a screen that does not grow when the
    /// notch does, so the panel is not monotonic in the size choice even though
    /// the notch is.
    func testTheDrawnNotchGrowsWithTheSizeChoice() {
        func drawnDepth(_ size: NotchSize) -> CGFloat {
            let model = model(scale: size.scale)
            model.isExpanded = true
            return model.notchDepth * size.scale
        }

        XCTAssertGreaterThan(drawnDepth(.large), drawnDepth(.medium))
        XCTAssertGreaterThan(drawnDepth(.medium), drawnDepth(.small))
    }

    /// The other half of that coupling, pinned so it is a decision rather than
    /// a surprise: a larger notch is given a *shorter* card, because the screen
    /// it has to fit on stayed the same size.
    func testALargerNotchIsGivenAShorterCard() {
        XCTAssertLessThan(model(scale: 1.25).maxCardHeight(cellCount: 3),
                          model(scale: 0.8).maxCardHeight(cellCount: 3))
    }

    /// The trap this feature sets for itself. The tooltip is budgeted against
    /// the screen, and the screen does not grow when the notch does — so a card
    /// sized against the raw height would be drawn a quarter taller than it was
    /// budgeted for, and run off the bottom of a small display.
    func testALargerNotchGetsASmallerTooltipBudget() {
        let large = model(scale: 1.25).sessionCap(cellCount: 3)
        let medium = model(scale: 1).sessionCap(cellCount: 3)
        let small = model(scale: 0.8).sessionCap(cellCount: 3)

        XCTAssertLessThanOrEqual(large, medium)
        XCTAssertLessThanOrEqual(medium, small)
    }

    /// And the card that budget produces still fits the screen it was budgeted
    /// against — which is the property the cap exists to hold.
    func testTheCardStillFitsTheScreenAtEverySize() {
        for size in NotchSize.allCases {
            let height: CGFloat = 900
            let card = model(scale: size.scale, height: height).maxCardHeight(cellCount: 3)
            XCTAssertLessThanOrEqual(card, height,
                                     "\(size.rawValue) gives a \(card)pt card on a \(height)pt screen")
        }
    }

    /// The point of this whole split: the tooltip is drawn at one size whatever
    /// the notch is set to. Its text has a legible size of its own, and
    /// shrinking the reading you opened the notch to read is the opposite of
    /// the point.
    ///
    /// Read off the panel, because that is where a scaled card would show: the
    /// panel's depth is the drawn notch plus the card's own room, so the whole
    /// difference between two sizes has to be the notch's share alone.
    func testTheTooltipKeepsItsOwnSizeWhateverTheNotchIs() {
        let large = model(scale: 1.25)
        let medium = model(scale: 1)
        let notchShare = NotchLayout.bodyDepth(for: .right)

        XCTAssertEqual(large.panelSize(cellCount: 3).width - medium.panelSize(cellCount: 3).width,
                       notchShare * 0.25, accuracy: 0.001)
    }
}
