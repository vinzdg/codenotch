import AppKit

/// One evaluation of hit geometry, discarded when the cursor callback ends.
/// Opening can synchronously refresh content through `onLook`, so the controller
/// starts a new evaluation after that boundary and after changing the hovered
/// cell. Nothing survives the next event or the stationary-pointer poll; no
/// model/screen invalidation list is needed.
@MainActor
final class CursorGeometry {
    private let model: NotchViewModel
    let placement: NotchPlacement
    private lazy var looseLayout = model.looseLayoutMetrics
    private let expanded: Bool
    private lazy var wings = model.wings(looseLayout: looseLayout, expanded: expanded)
    private(set) lazy var cellWing = model.cellWing(in: wings)
    var readingWing: NotchViewModel.Wing? { wings.first { !$0.carriesCells } }
    private lazy var cellSpacing = model.cellSpacing
    private lazy var sessionCap = model.sessionCap(cellCount: model.snapshots.count, looseLayout: looseLayout)
    private lazy var orbHandlePoints = model.orbHandlePoints
    private lazy var gripPoint = model.gripPoint
    private var tooltipRects: [Int: CGRect] = [:]

    init(model: NotchViewModel, placement: NotchPlacement, expanded: Bool? = nil) {
        self.expanded = expanded ?? model.isExpanded
        self.model = model
        self.placement = placement
    }

    private func ringAlong(index: Int) -> CGFloat {
        model.ringAlong(index: index, in: model.cellWing(index: index, in: wings), spacing: cellSpacing)
    }

    func cellIndex(at point: CGPoint) -> Int? {
        cellIndex(along: placement.along(of: point), point: point)
    }

    func cellIndex(along: CGFloat) -> Int? {
        cellIndex(along: along, point: nil)
    }

    private func cellIndex(along: CGFloat, point: CGPoint?) -> Int? {
        // The housing wakes the notch, but neither a half-pitch band nor a
        // frame still in flight across the housing owns any of its interior.
        if let cutout = model.cutout, cutout.joined,
           abs(along - placement.panelLength / 2) < cutout.width / 2 { return nil }
        if let point {
            if model.hoverSize == nil, let drawn = model.snapshots.firstIndex(where: {
                model.renderedCellFrames[$0.id]?.contains(point) == true
            }) {
                return drawn
            }
            guard notchRect.contains(point) else { return nil }
        }
        let pitch = (NotchLayout.cellAlong(for: model.edge) + cellSpacing) * model.sizeScale
        for index in model.snapshots.indices {
            let wing = model.cellWing(index: index, in: wings)
            if model.alongWithin(along, of: wing) != nil,
               abs(along - model.ringAlong(index: index, in: wing, spacing: cellSpacing)) <= pitch / 2 {
                return index
            }
        }
        return nil
    }

    /// The notch itself, in panel coordinates with a top-left origin. From the
    /// screen's edge even when the dock style floats it clear: the strip in
    /// between still belongs to the notch, so throwing the pointer at the edge
    /// keeps working.
    private(set) lazy var notchRect: CGRect = placement.rect(
            along: wings.first?.lead ?? model.slack,
            across: 0,
            length: model.drawnAlongExtent(in: wings),
            depth: (expanded && !model.mergesWithCutout ? looseLayout.expandedDepth
                    : model.notchDepth(looseLayout: looseLayout)) * model.sizeScale + model.edgeGap
        )

    /// What wakes the folded notch. Larger than the pill it surrounds, and
    /// exactly the hardware notch when it is joined to one — see
    /// `NotchViewModel.wakeLength` for both halves of that.
    private(set) lazy var pillRect: CGRect = {
        // Joined, that is the hardware's own notch, and both copies either side
        // of it while they are drawn: the hole is part of the target, which is
        // the whole point of the notch being drawn as part of it — and folded,
        // the hole is all there is to see.
        if model.mergesWithCutout {
            let span = model.joinedWakeAlong(in: wings)
            return placement.rect(along: span.lead, across: 0, length: span.length,
                                  depth: model.wakeDepth(looseLayout: looseLayout))
        }
        // Grown out of the hole, the folded bar is the hole exactly and so is
        // what wakes it — see `NotchViewModel.restingLength`.
        let lead = model.restingAlongLead(in: wings, looseLayout: looseLayout)
            + (model.restingLength * model.sizeScale - model.wakeLength) / 2
        return placement.rect(along: lead, across: 0, length: model.wakeLength,
                              depth: model.wakeDepth(looseLayout: looseLayout))
    }()

    /// The folded notch as drawn, from the screen's edge. Contact here opens
    /// it at once. The band `pillRect` adds around it only opens it once the
    /// pointer has rested there, see `NotchWindowController.bandDwell`.
    /// Joined to the hardware notch there is no band, so the two are the same.
    private(set) lazy var restingRect: CGRect = {
        guard !model.mergesWithCutout else { return pillRect }
        return placement.rect(
            along: model.restingAlongLead(in: wings, looseLayout: looseLayout),
            across: 0,
            length: model.restingLength * model.sizeScale,
            depth: model.restingDepth(looseLayout: looseLayout) * model.sizeScale + model.edgeGap
        )
    }()

    private lazy var orbHandleRect = handleRect(points: orbHandlePoints)
    private lazy var gripRect = handleRect(points: [gripPoint])

    private func handleRect(points: [CGPoint]) -> CGRect {
        let side = model.orbHotZone
        let boxes = points.map { point -> CGRect in
            let centre = placement.point(along: cellWing.lead + point.x * model.sizeScale,
                                         across: point.y * model.sizeScale)
            return CGRect(x: centre.x - side / 2, y: centre.y - side / 2,
                          width: side, height: side)
        }
        // `.null`, not `.zero`, with no handle: a union with `.zero` would
        // stretch the live region out to the panel's corner.
        return boxes.dropFirst().reduce(boxes.first ?? .null) { $0.union($1) }
    }

    /// The grip only once it is out: an invisible spot beside the settings
    /// button that still takes the mouse would be worse than none. Never in
    /// the dock style, which draws neither handle.
    func handleRect(gripRevealed: Bool) -> CGRect {
        gripRevealed && model.showsHandles ? orbHandleRect.union(gripRect) : orbHandleRect
    }

    /// Whether the pointer is on the handle itself rather than merely inside
    /// the box that contains it.
    func isOverHandle(_ local: CGPoint) -> Bool {
        // Back into the notch's own measurements, which is what `isOnOrbHandle`
        // is written in — the orb scales with the notch, so its hit test has to
        // be asked in the same space the shape was drawn in.
        model.isOnOrbHandle(
            along: (placement.along(of: local) - cellWing.lead) / model.sizeScale,
            across: placement.across(of: local) / model.sizeScale,
            points: orbHandlePoints
        )
    }

    /// Whether the pointer is on the grip, asked in the same notch-own
    /// measurements `isOverHandle` uses.
    func isOverGrip(_ local: CGPoint) -> Bool {
        model.isOnGrip(
            along: (placement.along(of: local) - cellWing.lead) / model.sizeScale,
            across: placement.across(of: local) / model.sizeScale,
            point: gripPoint
        )
    }

    /// The only region that takes the mouse. Everything else in the panel is a
    /// hole — which matters far more folded than open, since the point of
    /// folding away is to stop being in the way.
    func liveRect(gripRevealed: Bool) -> CGRect {
        guard expanded else { return pillRect }
        // The orb hangs below the shape, so the live region is both together.
        return notchRect.union(handleRect(gripRevealed: gripRevealed))
    }

    /// What takes clicks. Folded, only the notch as drawn: the band around it
    /// is for hovering, and a click inside the band belongs to whatever window
    /// is under it, such as a close button on a window tiled against the edge.
    func clickRect(gripRevealed: Bool) -> CGRect {
        model.isExpanded ? liveRect(gripRevealed: gripRevealed) : restingRect
    }

    /// The card, its tail, and the gap between the tail and the notch — so
    /// sliding the pointer off the notch and onto the card never leaves it.
    func tooltipRect(index: Int) -> CGRect? {
        if let cached = tooltipRects[index] { return cached }
        guard model.snapshots.indices.contains(index) else { return nil }
        let snapshot = model.snapshots[index]
        let cardHeight = snapshot.id == TasksProvider.providerID ? TasksCard.height() : NotchLayout.cardHeight(
            windowCount: snapshot.windows.count,
            groupCount: snapshot.windowGroupCount,
            moneyWindowCount: snapshot.windows.filter { $0.money != nil }.count,
            moneyResetCount: snapshot.windows.filter { $0.money != nil && $0.resetsAt != nil }.count,
            moneyProjectionCount: snapshot.windows.filter { $0.money != nil && $0.usageProjection(now: model.now) != nil }.count,
            usageDetailGroupCount: snapshot.usageDetail?.visibleGroups.count ?? 0,
            sessionCount: snapshot.localModel == nil ? (model.activity(for: snapshot.id)?.sessions.count ?? 0) : 0,
            sessionCap: sessionCap,
            statusMessage: snapshot.statusMessage,
            blockMessage: snapshot.block?.summary(now: model.now),
            hasTokenUsage: snapshot.tokenUsage != nil,
            hasPlan: snapshot.plan != nil,
            hasResetCredits: snapshot.hasAvailableResetCredits,
            localModelName: snapshot.localModel?.name,
            showsLocalPerformance: snapshot.showsLocalPerformance,
            localLedgerRows: snapshot.localLedgerRowCount,
            compactRowCount: snapshot.compactRowCount,
            showsDeepSeekPricing: model.deepSeekPricingEnabled,
            costRows: model.reservedCostRows(at: index)
        )
        // Across the stack the region is the card, its tail, and the gap the
        // pointer has to cross. Along it, the card's own extent.
        let cardAcross = model.edge.isVertical ? NotchLayout.cardWidth : cardHeight
        let cardAlong = model.edge.isVertical ? cardHeight : NotchLayout.cardWidth
        let centre = model.cardAlong(centredOn: ringAlong(index: index), length: cardAlong)
        let rect = placement.rect(
            along: centre - cardAlong / 2,
            // The card's own extent does not scale, and it begins where the
            // drawn notch ends — past the dock style's gap when it floats.
            across: model.notchDrawnDepth(looseLayout: looseLayout) + model.edgeGap,
            length: cardAlong,
            depth: NotchLayout.tailGap + NotchLayout.tailLength + cardAcross
        )
        tooltipRects[index] = rect
        return rect
    }

    private(set) lazy var visibleCardRect: CGRect? = {
        guard model.isExpanded else { return nil }
        if model.updatePrompt != nil { return updateCardRect }
        if let index = model.hoveredIndex { return tooltipRect(index: index) }
        return model.activeResetAlert.flatMap(resetCardRect(event:))
    }()

    // Keep the crossing to a card live for hover without intercepting clicks
    // on the desktop between the bar and the card.
    func cardClickRect(_ rect: CGRect) -> CGRect {
        guard model.hoverSize != nil else { return rect }
        let edge: CGRectEdge
        switch model.edge {
        case .top: edge = .minYEdge
        case .bottom: edge = .maxYEdge
        case .left: edge = .minXEdge
        case .right: edge = .maxXEdge
        }
        return rect.divided(atDistance: NotchLayout.tailGap + NotchLayout.tailLength, from: edge).remainder
    }

    func resetCardRect(event: UsageResetEvent) -> CGRect? {
        let index = model.resetAlertIndex(for: event) ?? 0
        let cardAcross = model.edge.isVertical ? NotchLayout.cardWidth : UsageResetCard.cardHeight
        let cardAlong = model.edge.isVertical ? UsageResetCard.cardHeight : NotchLayout.cardWidth
        let centre = model.cardAlong(centredOn: ringAlong(index: index), length: cardAlong)
        return placement.rect(
            along: centre - cardAlong / 2,
            across: model.notchDrawnDepth(looseLayout: looseLayout) + model.edgeGap,
            length: cardAlong,
            depth: NotchLayout.tailGap + NotchLayout.tailLength + cardAcross
        )
    }

    /// Where the update card is, on the notch's middle — see `UpdateCard`.
    private(set) lazy var updateCardRect: CGRect? = {
        guard model.isExpanded, model.updatePrompt != nil else { return nil }
        let size = UpdateCard.size(for: model.edge.tooltipDirection)
        let across = model.edge.isVertical ? size.width : size.height
        let along = model.edge.isVertical ? size.height : size.width
        let centre = model.cardAlong(centredOn: model.notchMiddleAlong(in: wings), length: along)
        return placement.rect(
            along: centre - along / 2,
            across: model.notchDrawnDepth(looseLayout: looseLayout) + model.edgeGap,
            length: along,
            depth: NotchLayout.tailGap + NotchLayout.tailLength + across
        )
    }()
}
