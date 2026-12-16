import SwiftUI
import Combine

@MainActor
final class NotchViewModel: ObservableObject {
    @Published var snapshots: [ProviderSnapshot] = [] {
        didSet {
            // Hover asks for ring centres repeatedly. Resolve the weekly windows
            // only when their data or reading order changes.
            hasWeeklyRing = snapshots.map { $0.hasReading && $0.weeklyFraction != nil }
        }
    }
    private var hasWeeklyRing: [Bool] = []
    /// Per runtime, so Ollama's relay switching off clears its own readings
    /// and nobody else's.
    private var performances: [String: [String: LocalModelPerformance]] = [:]
    /// Per runtime for the same reason: each runtime's metrics replace their
    /// own ledger wholesale, so a single slot let the last one to report
    /// erase the others' tooltips.
    private var ledgers: [String: LocalTokenLedger] = [:]
    private var localMetricsEnabled = false

    /// The Ollama relay's own id; its readings are keyed by model name.
    static let ollamaSource = "ollama-local"

    func setLocalMetricsEnabled(_ enabled: Bool) {
        localMetricsEnabled = enabled
        if !enabled { performances[Self.ollamaSource] = nil; thinkingModels = [:] }
        snapshots = snapshots.map(decorated)
    }

    func updateSnapshots(_ providerSnapshots: [ProviderSnapshot]) {
        let hoveredID = hoveredSnapshot?.id
        let next = ProviderOrder.cells(from: providerSnapshots, keeping: snapshots).map(decorated).map(Costs.decorate)
        let nextHoveredIndex = hoveredID.flatMap { id in next.firstIndex { $0.id == id } }
        if hoveredIndex != nextHoveredIndex { hoveredIndex = nextHoveredIndex }
        snapshots = next
    }

    func updatePerformances(_ measurements: [String: LocalModelPerformance],
                            source: String = NotchViewModel.ollamaSource) {
        performances[source] = measurements
        snapshots = snapshots.map(decorated)
    }

    /// Logged tokens per cell, read against `now` as it is drawn so "today"
    /// rolls over at midnight without a new line being written.
    func updateLedger(_ ledger: LocalTokenLedger, source: String = LMStudioMetrics.providerID) {
        ledgers[source] = ledger
        snapshots = snapshots.map(decorated)
    }

    private func decorated(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        guard let model = snapshot.localModel else { return snapshot }
        var snapshot = snapshot
        let shows = localMetricsEnabled || snapshot.localRuntimeMeasuresSpeed
        snapshot.showsLocalPerformance = shows
        snapshot.localPerformance = shows
            ? performances[snapshot.providerID]?[Self.performanceKey(for: snapshot, model: model)] : nil
        snapshot.localLedger = ledgers[snapshot.providerID]?.summary(for: snapshot.id, now: now)
        snapshot.localContextFraction = snapshot.localLedger?.contextFraction(contextLength: model.contextLength)
        return snapshot
    }

    /// Ollama's relay knows a model by the name a client used, with Ollama's
    /// implicit `:latest`; everything else reports by notch cell id.
    static func performanceKey(for snapshot: ProviderSnapshot, model: LocalRuntimeReading.Model) -> String {
        snapshot.providerID == ollamaSource ? OllamaThinkingStream.modelKey(model.name) : snapshot.id
    }

    @Published var thinkingModels: [String: Date] = [:]
    /// What each local model instance is doing, keyed by cell id. Ollama's
    /// thinking relay reports through `thinkingModels`; every other runtime's
    /// state poll reports here, phase and queue included. The fleet hands over
    /// the union of all runtimes' maps; cell ids are namespaced per provider,
    /// so they never collide.
    @Published var localActivities: [String: LocalModelActivity] = [:]

    /// Live agent sessions, keyed by the provider they belong to. They surface
    /// inside that provider's own ring rather than as a cell of their own — one
    /// ring per provider, so nothing in the notch looks like a ring without
    /// being one.
    @Published var sessions: [String: [AgentSession]] = [:]

    /// Which cell the cursor is over, if any. Driven from the window controller
    /// rather than SwiftUI's `.onHover`: the panel ignores mouse events until
    /// the cursor is over it, so SwiftUI cannot see the crossing that turns
    /// event handling on in the first place.
    @Published var hoveredIndex: Int?
    /// Frames reported by the rendered cells, in the panel's coordinates.
    var renderedCellFrames: [String: CGRect] = [:]
    /// Ticked on refresh so the "Resets in N min" copy stays honest.
    @Published var now: Date = Date()
    @Published var resetTimeFormat: ResetTimeFormat = .automatic

    /// Active usage reset notification event to present beside the notch.
    @Published var activeResetAlert: UsageResetEvent?

    func resetAlertIndex(for event: UsageResetEvent) -> Int? {
        snapshots.firstIndex { $0.id == event.providerID }
    }

    /// Whether the notch is open or folded away to its pill.
    @Published var isExpanded = false
    /// “Always keep open” overrides auto-hide only in hover mode with
    /// “Keep open when active” enabled. Both choices survive a mode change.
    @Published var isPinned = false

    /// “Always show” still honours auto-hide, so it needs its own flag.
    @Published var isAlwaysOn = false

    /// Providers with a fetch in flight, driven by the store.
    @Published var refreshing: Set<String> = []
    /// Bumped each time the settings orb is clicked, by either route.
    ///
    /// A count rather than a flag: the gear turns to `spins * 360`, so a
    /// second click while the first turn is still running carries on round
    /// instead of restarting from wherever it had got to.
    @Published var settingsSpins = 0

    @Published private(set) var refreshingCells: Set<String> = []

    func isRefreshing(_ snapshot: ProviderSnapshot) -> Bool {
        snapshot.localModel == nil
            ? refreshing.contains(snapshot.providerID)
            : refreshingCells.contains(snapshot.id)
    }

    func refresh(_ snapshot: ProviderSnapshot, using refreshProvider: (String) async -> Void) async {
        guard snapshot.localModel != nil else {
            await refreshProvider(snapshot.providerID)
            return
        }
        guard refreshingCells.insert(snapshot.id).inserted else { return }
        defer { refreshingCells.remove(snapshot.id) }
        // A shared inventory fetch is not activity in every loaded model.
        // Only the clicked cell presses in, even when it joins an existing poll.
        async let feedback: Void = Task.sleep(nanoseconds: 380_000_000)
        await refreshProvider(snapshot.providerID)
        _ = try? await feedback
    }
    /// The settings handle is under the cursor.
    @Published var isHoveringSettings = false
    /// The six-dot grip beside the settings button is under the cursor.
    @Published var isHoveringMove = false
    /// The notch being carried — by its dots or ⌥-drag — and set down: what
    /// its settings handle's end shows meanwhile. See `CarriedHandle`.
    @Published var carry: Carry?

    /// **The handles' arcs going home while the notch is still open** — in
    /// the moment between the pointer leaving and the notch folding, so they
    /// go back into it as goo while there is still a notch to go into. See
    /// `NotchRootView.arcSeparation`.
    @Published var handlesTuckedAway = false
    /// A move finished on `edge`. The controller owns persisting it, for the
    /// same reason it owns `onReposition`: this type knows the geometry, not
    /// where preferences live.
    var onMove: ((NotchEdge) -> Void)?
    /// A direct SwiftUI tap on the settings orb, independent of the panel's
    /// own AppKit-level click routing (`NotchPanel.mouseDown` →
    /// `NotchWindowController.handleClick`). That path relies on the panel's
    /// `ignoresMouseEvents` toggle and a custom `hitTest` staying in exact
    /// agreement with this model's own geometry on every click; this gives
    /// the one action people actually get stuck without a second, ordinary
    /// route that only needs SwiftUI's own gesture recognition to work.
    var onOpenSettings: (() -> Void)?
    /// An update offered in the notch, and how far along taking it is — see
    /// `UpdateCard`.
    @Published var updatePrompt: UpdatePrompt?
    /// The notch's answer to it.
    var onUpdateChoice: ((UpdateChoice) -> Void)?
    /// A newer version waiting, put off — the red dot on the settings button.
    @Published var updatePending = false
    /// A tap on a session row in the tooltip: jump to the terminal tab the
    /// session runs in. Takes the session's pid; wired to `SessionFocus`.
    var onFocusSession: ((pid_t) -> Void)?
    /// Which screen edge the notch is welded to. Everything geometric reads
    /// this through `placement` rather than assuming an axis.
    @Published var edge: NotchEdge = .right
    /// A user-chosen nudge along that edge, in screen points from the centred
    /// default — set live while ⌥-dragging the pill, and by
    /// `NotchGeometry.panelFrame` from there. Reset to whatever was stored for
    /// the new edge whenever `edge` changes; this type does not own that
    /// persistence, only the live value.
    @Published var alongOffset: CGFloat = 0
    /// What every measured distance is multiplied by before it reaches the
    /// screen — the Appearance size choice, as a number.
    ///
    /// Everything in this type stays in **unscaled** points, the size the
    /// design frame is drawn at, and so does `NotchLayout`. Scaling at the
    /// source would mean threading a factor through forty constants and
    /// leaving each one no longer comparable to the frame it is quoted from.
    /// The multiplication happens once, at the two places that touch the
    /// screen: the panel's frame and the drawn content.
    /// The size the user asked for. Read `sizeScale` to draw with — merged into
    /// the display's own notch, the hardware answers instead.
    var requestedScale: CGFloat = 1 {
        willSet {
            // A slider can send dozens of values while the hardware owns the
            // scale. Save them without invalidating the entire drawn notch.
            if !baseMergesWithCutout && newValue != requestedScale { objectWillChange.send() }
        }
    }

    // Only the render modifier observes this counter. Shaking must not
    // invalidate the panel, its hover bands or the provider cells.
    final class SizeShakeCounter: ObservableObject {
        @Published var count = 0
        #if DEBUG
        var onRenderForTesting: ((SizeShake) -> Void)?
        #endif
    }
    let sizeShake = SizeShakeCounter()

    /// **The scale the notch is drawn at**, which is the setting everywhere
    /// except against the hardware's own notch — see `mergedScale`.
    ///
    /// Computed rather than assigned, and every measurement in this file goes
    /// through it. Keeping the override in a second property and remembering to
    /// use it at each of thirty call sites is the same mistake as `notchShape`
    /// documents: one that is missed draws a shape at one scale with its
    /// contents laid out at another.
    var sizeScale: CGFloat {
        get { mergedScale ?? barScale }
        set { requestedScale = newValue }
    }
    /// Mirrors the persisted Appearance choice so the separate notch window
    /// redraws immediately when Settings changes it.
    @Published var accentColor: AccentColorChoice = .system
    /// Whether a provider's weekly limit gets a ring of its own, and where.
    /// Mirrored here for the same reason `accentColor` is: the notch is a
    /// separate window, and it has to redraw the moment Settings changes this.
    @Published var weeklyRing: WeeklyRing = .off
    @Published var weeklyRingDashed: Bool = false
    @Published var weeklyReading: Bool = false
    @Published var watchLimit: Double = 0.50
    @Published var criticalLimit: Double = 0.70
    /// Mirrored from Settings like `surfaceStyle`, just below.
    @Published var colorTransitionStyle: ColorTransitionStyle = .hardStep
    @Published var busyIndicatorStyle: BusyIndicatorStyle = .arc
    @Published var typographyScale: CGFloat = 1.0
    /// Mirrors the persisted Appearance choice so the separate notch window
    /// redraws immediately when Settings changes it.
    @Published var surfaceStyle: NotchSurfaceStyle = .glass
    /// The Mac's Reduce Transparency, mirrored by the controller. The model has
    /// to know because under it the dock style does not float, and that
    /// changes geometry, not only paint.
    @Published var reduceTransparency = false

    /// The style actually drawn here: the chosen one resolved for this edge,
    /// after the fallbacks for an older Mac and for Reduce Transparency.
    var drawnSurfaceStyle: NotchSurfaceStyle {
        reduceTransparency ? .solid : surfaceStyle.resolved(on: edge).effective
    }

    /// The style the tooltip and cards are drawn with: the chosen one, not
    /// resolved for this edge, so with the dock style they look the same on
    /// the top edge as on the others. For every other style `resolved(on:)`
    /// is the identity, so this equals `drawnSurfaceStyle` there.
    var cardSurfaceStyle: NotchSurfaceStyle {
        reduceTransparency ? .solid : surfaceStyle.effective
    }

    /// Whether the notch is a slab floating clear of the screen edge — the one
    /// question every dock branch asks, so the edge, the macOS version and
    /// Reduce Transparency are each weighed in exactly one place.
    var floats: Bool { drawnSurfaceStyle.isDock }

    /// The clear strip between the screen edge and a floating slab, in screen
    /// points; zero for a notch welded to the bezel.
    var edgeGap: CGFloat { floats ? NotchLayout.dockGap : 0 }

    /// The settings orb and the move grip hang off a flare, and a floating
    /// slab has none, so it goes without them: Settings stays in the context
    /// menu and moving stays on ⌥-drag.
    var showsHandles: Bool { !floats }

    /// How much of each end the slab gives back, in design points. Open, the
    /// slab is the body alone — the length the two flares took is not slab;
    /// folded, the capsule is the whole resting pill.
    var slabTrim: CGFloat { floats && isExpanded ? flare : 0 }

    /// The slab's corner, in design points. The view clamps it to half the
    /// shorter side, which is what turns the folded slab into a capsule.
    var slabCornerRadius: CGFloat { NotchLayout.dockCornerRadius }

    /// Whether DeepSeek's billing phase rows are visible in its usage card.
    @Published var deepSeekPricingEnabled = true
    /// The rule used by the DeepSeek card, mirrored from Preferences so a
    /// settings change is reflected in every notch immediately.
    @Published var deepSeekPricingSchedule = DeepSeekPricing.Schedule.current
    /// Whether each ring carries its percentage beside the hardware notch.
    /// Mirrors the Appearance setting; see `showsCellReading`.
    @Published var showsNotchReadings = false
    /// Whether the notch reads what is left rather than what is spent.
    /// Mirrors the Appearance setting; the figure and the arcs' sweep follow
    /// it, the bands still judge by what is spent.
    @Published var showsRemainingInNotch = false
    /// Whether a spent window shuts the rings beside it. Mirrors the
    /// Appearance setting.
    @Published var shutRingsWhenSpent = true

    /// How much screen there is to spend on the panel.
    ///
    /// The tooltip's budget comes out of this: how many sessions a card can
    /// list before the panel holding it would run off the display. Zero until
    /// the controller says otherwise, which reads as "no screen known yet".
    @Published var screenSize: CGSize = .zero

    /// Visible slice of the panel along its edge, in local stack coordinates.
    @Published var visibleAlongRange: ClosedRange<CGFloat>?

    /// **Whether the notch is in the hand**: being ⌥-dragged, or on its way to
    /// where it was let go. Held, it is never joined to the hole — a joined
    /// notch is attached and cannot follow the pointer — and it is measured the
    /// plain way, its leading tip point for point with the pointer. See
    /// `NotchGeometry.cutoutFreelyNear`.
    @Published var holdsOffTheCutout = false

    /// The notch's length as a lone bar at the size that was asked for — what
    /// it is while it is in the hand, joined or not a moment before.
    var plainBarLength: CGFloat {
        NotchLayout.shapeLength(cellCount: snapshots.count, edge: edge, flare: flare,
                                spacing: cellSpacing(cellCount: snapshots.count))
            * barScale
    }

    /// How close the display's own hole is, or nil when there is none in reach.
    /// Set by `adopt(screen:)` and read by everything that has to know the
    /// notch is joined to something at its leading end.
    @Published private var baseCutout: CutoutProximity?
    var cutout: CutoutProximity? {
        get { hoveringOverHousing ? nil : baseCutout }
        set {
            baseCutout = newValue
            if !baseMergesWithCutout { reservedCutoutScale = nil }
        }
    }

    var baseMergesWithCutout: Bool { baseCutout?.joined == true }
    @Published var hoverSize: NotchSize?
    @Published var isHoverSized = false
    @Published var readingsBeforeMerge = false
    var dragScale: CGFloat?
    var dragShowsReading: Bool?

    // Measuring either endpoint must not publish a temporary change to SwiftUI.
    private var measuringHover: Bool?
    private var presentingHover: Bool { measuringHover ?? isHoverSized }
    private var hoveringOverHousing: Bool { presentingHover && baseMergesWithCutout }
    var morphsFromHousing: Bool { hoverSize != nil && baseMergesWithCutout }

    private var barScale: CGFloat {
        if let dragScale { return dragScale }
        guard presentingHover, let hoverSize else { return requestedScale }
        return max(hoverSize.scale, hardwareScale ?? requestedScale)
    }

    /// **Whether the top edge's notch takes the display's own hole at all** —
    /// the Appearance choice, mirrored here like `surfaceStyle` so the notch
    /// window redraws the moment Settings changes it.
    ///
    /// On, the notch is drawn as one shape with the camera housing, at the
    /// hole's own depth, either side of it — everything `cutout` describes.
    /// Off, the hole is left alone and the notch grows *out* of it instead: the
    /// same bar every other edge draws, at the chosen size, centred on the
    /// hole with its readings in the band below it. That was the top edge's
    /// layout before the join, and the one some people want back (#370): a
    /// bar that is the cutout's depth cannot be made bigger, and a pair either
    /// side of the hole puts every reading on one flank of it.
    @Published var joinsCutout = true
    @Published var cutoutOddSide: NotchCutoutOddSide = .right

    /// A lone ring keeps its existing wing and its reading across the hole.
    var splitsCellsAcrossCutout: Bool { mergesWithCutout && snapshots.count > 1 }

    /// The display's own hole while the notch is drawn *out of* it rather than
    /// joined to it, including the temporary bar on hover. Its depth is the
    /// band the contents must clear to stay on screen.
    @Published private var baseLooseHole: HardwareNotch?
    private var hoverHole: HardwareNotch?
    var looseHole: HardwareNotch? { presentingHover ? hoverHole : baseLooseHole }

    // A joined offset measures burial in a wall. The loose bar starts at the
    // centre, just as it would after turning off Merge into Notch.
    var presentationOffset: CGFloat { hoveringOverHousing ? 0 : alongOffset }

    /// Where a ring's centre falls along the panel, on a given copy of the bar.
    func ringAlong(index: Int, in wing: Wing, spacing: CGFloat? = nil) -> CGFloat {
        wing.lead + ringCenter(index: index, in: wing, spacing: spacing) * sizeScale
    }

    /// And how far along a copy a point in the panel is, in the notch's own
    /// measurements — nil when the point is not on that copy at all.
    func alongWithin(_ along: CGFloat, of wing: Wing) -> CGFloat? {
        guard along >= wing.lead - 0.001, along <= wing.lead + wing.length + 0.001
        else { return nil }
        return (along - wing.lead) / max(sizeScale, 0.0001)
    }

    func tooltipAlong(index: Int, length: CGFloat, in wings: [Wing]? = nil) -> CGFloat {
        cardAlong(centredOn: ringAlong(index: index, in: cellWing(index: index, in: wings)), length: length)
    }

    /// The notch's middle, along the panel — what the update card hangs from.
    var notchMiddleAlong: CGFloat { notchMiddleAlong(in: wings) }

    func notchMiddleAlong(in wings: [Wing]) -> CGFloat {
        if splitsCellsAcrossCutout {
            return ((wings.first?.lead ?? slack) + (wings.last.map { $0.lead + $0.length } ?? slack)) / 2
        }
        let primary = cellWing(in: wings)
        return primary.lead + primary.length / 2
    }

    /// A card `length` long centred on `centre`, kept on the screen.
    func cardAlong(centredOn centre: CGFloat, length: CGFloat) -> CGFloat {
        guard let range = visibleAlongRange else { return centre }
        let lower = range.lowerBound + length / 2
        let upper = range.upperBound - length / 2
        guard lower <= upper else { return (range.lowerBound + range.upperBound) / 2 }
        return min(max(centre, lower), upper)
    }

    private var cancellables = Set<AnyCancellable>()

    init() {
        // Language change leaves snapshots untouched; tick `now` so copy
        // already on screen is redrawn against the new catalog.
        NotificationCenter.default.publisher(for: L10n.didChange)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.now = Date() }
            }
            .store(in: &cancellables)
    }

    /// Take the notch geometry of whichever screen the panel is on.
    ///
    /// The display's own cutout arrives as two numbers and no more — see
    /// `CutoutProximity`. There is no second layout here: the notch is one
    /// shape on all four edges, and what the hole gets a say in is where the
    /// top edge's panel starts (`NotchGeometry.panelFrame`) and how the leading
    /// end of that one shape joins it. A top edge that laid itself out around
    /// the hardware was a second design to keep working, and every measurement
    /// in it had to be kept in step with a shape it did not share.
    func adopt(screen: ScreenDescribing) {
        // `frame`, not `visibleFrame`: the panel is centred on the full screen
        // and may sit under the menu bar, so the menu bar is not room lost.
        // Whether anything of this has been on screen yet.
        let settled = screenSize != .zero
        let size = screen.frameValue.size
        if screenSize != size { screenSize = size }
        let near = NotchGeometry.cutoutProximity(
            for: screen, edge: edge, alongOffset: alongOffset,
            heldBar: holdsOffTheCutout ? plainBarLength : nil,
            joinsCutout: joinsCutout)
        let side = joinsCutout && edge == .top && screen.hardwareNotch != nil
            && NotchGeometry.cutoutStanding(alongOffset: alongOffset).atTrailingEnd
        if leavesTheCutoutAtItsTrailingEnd != side { leavesTheCutoutAtItsTrailingEnd = side }
        // Asked only for a loose top edge: the other edges never consult the
        // hardware, and a screen stood in for by a test may not answer.
        let hole = !joinsCutout && edge == .top ? screen.hardwareNotch : nil
        func overlap(at scale: CGFloat) -> HardwareNotch? {
            guard let hole else { return nil }
            let length = NotchLayout.shapeLength(cellCount: snapshots.count, edge: edge, flare: flare,
                                                 spacing: cellSpacing)
            return abs(alongOffset) < (hole.width + length * scale) / 2 ? hole : nil
        }
        let loose = overlap(at: dragScale ?? requestedScale)
        if baseLooseHole != loose { baseLooseHole = loose }
        if let hoverSize {
            // A carried bar already has a dip. Adding the loose layout's
            // housing band as well puts its rings outside that outline.
            if let near, near.joined {
                hoverHole = HardwareNotch(width: near.width, height: near.depth)
            } else {
                hoverHole = overlap(at: dragScale ?? max(requestedScale, hoverSize.scale))
            }
        }
        guard baseCutout != near else { return }

        // **The one change worth animating is taking the hole or letting go of
        // it**, and nothing else here is that.
        //
        // This runs on every tick of an ⌥-drag, because how deep the notch is
        // buried changes with every delta of the pointer. Animated, each of
        // those tiny changes started a 0.62s spring, so the bar chased the
        // cursor on a long spring for the whole drag instead of tracking it —
        // which is most of what "still glitchy" was.
        //
        // And only while the window is standing still. It holds its size and
        // place across the join, but not across the notch drifting out of
        // reach of the hole entirely — and a frame is set in one step, so
        // easing anything while it moves is easing across the distance it
        // moved. Between two states the window is the same in, the depth, the
        // size and both ends ease together, which is the movement this is for.
        let joins = (baseCutout?.joined ?? false) != (near?.joined ?? false)
        let stillWindow = baseCutout != nil && near != nil && reservedCutoutScale == nil
        guard settled, joins, stillWindow, !isHoverSized else {
            cutout = near
            return
        }
        withAnimation(NotchMotion.unfold) { cutout = near }
    }

    /// **Whether the notch is drawn as one shape with the display's own hole.**
    ///
    /// Not the same as having one nearby: `cutout` is reported for a way either
    /// side of the join, because the window is sized and placed the same on both
    /// sides of that answer and only what is drawn inside it changes.
    var mergesWithCutout: Bool { cutout?.joined == true }

    /// Which side of the hole the notch is on, whether or not it is joined to
    /// it right now.
    ///
    /// Joined, the pair is symmetric and there is no side; this is for the lone
    /// bar that comes out of the hole and goes back into it, which has to flow
    /// out of the wall it is actually leaving. Popping out to the right while
    /// drawing itself from the left is the one thing that reads as a flip.
    @Published var leavesTheCutoutAtItsTrailingEnd = false

    /// **What the contents need across the bar**, in the design's measurements.
    ///
    /// The open depth whether or not the notch is open: folding must not reflow
    /// the stack on its way out, and the shape is what conceals it.
    ///
    /// Merged into the display's own notch this is what the *cells* need rather
    /// than what the frame budgets, because the frame's figure reserves room for
    /// a reading whether or not one is drawn — and here every point of depth is
    /// spent at a scale the hardware fixes, so reserving depth for something
    /// that is switched off comes straight off the ring.
    var contentDepth: CGFloat {
        guard mergesWithCutout else { return NotchLayout.bodyDepth(for: edge) }
        return mergedContentDepth
    }

    private var mergedContentDepth: CGFloat {
        2 * NotchLayout.ringMargin(for: edge)
            + (showsNotchReadings && snapshots.count != 1 ? NotchLayout.cellExtent : NotchLayout.ringDiameter)
    }

    /// **The scale at which the notch is exactly the Mac's own notch.**
    ///
    /// Merged, the hardware sets the size and the setting does not come into it.
    /// The depth has to be the cutout's — one shape cannot be two thicknesses —
    /// and a notch whose depth is fixed while everything else follows the slider
    /// is not smaller or bigger, it is *distorted*: rings capped at the depth
    /// but spaced by the setting, padding for a bar three times as deep. So the
    /// whole shape is drawn at the one scale that lands its depth on the hole's,
    /// and every proportion in it is the design's.
    ///
    /// The bezel bleed is in it because the shape is pushed that far past the top
    /// of the screen: the row that has to land on the hole's bottom edge is that
    /// much further down the shape.
    var mergedScale: CGFloat? { mergesWithCutout ? hardwareScale : nil }

    private var hardwareScale: CGFloat? {
        guard let baseCutout, baseCutout.joined else { return nil }
        return (baseCutout.depth + NotchRootView.bezelBleed) / mergedContentDepth
    }

    /// How much of the shape's leading end is buried in the hole, in the
    /// shape's own space.
    ///
    /// Length spent in there is length nobody sees, so the bar is drawn that
    /// much longer and everything measured along it starts that much further
    /// in — which is why this is the one number `shapeLength`, `ringCenter` and
    /// `cellsLeadIn` all add. Nothing when the two have been nudged apart: the
    /// bridge reaches back for the hole then, and the tip it reaches from is
    /// the visible start of the bar.
    var cutoutBleed: CGFloat {
        guard mergesWithCutout else { return 0 }
        return max(0, cutout?.overlap ?? 0) / max(sizeScale, 0.0001)
    }

    /// **The band the hole takes out of the top of the bar**, in the design's
    /// measurements, while the notch grows out of the hole rather than joining
    /// it. The hardware stays the same size on screen while the body follows
    /// the size setting. Zero everywhere else, so every other edge and the
    /// joined top edge are exactly as they were.
    var looseBand: CGFloat {
        guard let looseHole else { return 0 }
        return looseHole.height / max(sizeScale, 0.0001)
    }

    /// The outside weekly stroke draws beyond the ring's frame without making
    /// the cell larger. Reserve that envelope only when a cell actually draws
    /// it; the whole row stays aligned even where another cell has no week.
    private static let weeklyOverhang = max(0, NotchLayout.weeklyOutsideRadius
        + NotchLayout.weeklyRingStroke / 2 - NotchLayout.ringDiameter / 2)

    var ringOverhang: CGFloat {
        weeklyRing == .outside && hasWeeklyRing.contains(true) ? Self.weeklyOverhang : 0
    }

    /// Only the cell against this wall can push its wing outwards.
    func ringOverhang(at index: Int) -> CGFloat {
        weeklyRing == .outside && hasWeeklyRing.indices.contains(index) && hasWeeklyRing[index]
            ? Self.weeklyOverhang : 0
    }

    /// The housing replaces the cell's upper margin, so the outermost ring
    /// stroke hangs from its bottom edge. A cell without readings centres the
    /// ring in a taller frame; removing that spare space keeps its rim on the
    /// same edge. Negative insets are useful at larger sizes, where clamping
    /// would leave a visible gap. The body and its bottom move together to
    /// preserve the reading's lower margin, and the bezel bleed is paid back
    /// because the hole's bottom, unlike the bezel, is a visible boundary.
    var looseBodyInset: CGFloat { looseLayoutMetrics.bodyInset }

    /// An immutable reading for one view, cursor callback or panel sizing pass.
    /// Pass it through nested geometry helpers so outside-ring availability is
    /// scanned once. Nothing is retained on the model between evaluations.
    struct LooseLayoutMetrics {
        let band: CGFloat
        let bodyInset: CGFloat
        let expandedDepth: CGFloat
    }

    var looseLayoutMetrics: LooseLayoutMetrics {
        #if DEBUG
        looseLayoutEvaluationCount += 1
        #endif
        let body = NotchLayout.bodyDepth(for: edge)
        guard looseHole != nil else {
            return LooseLayoutMetrics(band: 0, bodyInset: 0, expandedDepth: body)
        }
        let band = looseBand
        let q = (NotchLayout.cellExtent - NotchLayout.ringDiameter) / 2
        let inset = band - NotchLayout.ringMargin(for: edge)
            + ringOverhang - (showsCellReading ? 0 : q)
            + NotchRootView.bezelBleed / max(sizeScale, 0.0001)
        return LooseLayoutMetrics(band: band, bodyInset: inset, expandedDepth: inset + body)
    }

    /// The open depth shared by the shape, the panel and the card's budget.
    /// The cell and its lower margin move together when the housing replaces
    /// the upper margin, even while the shape folds over them.
    var expandedDepth: CGFloat { looseLayoutMetrics.expandedDepth }

    /// **What each end of the bar spends on its own ending**, before the body
    /// with the rings in it begins.
    ///
    /// A flare at both ends, as every edge has always had — plus, at the end
    /// that meets the hole, whatever of the bar is buried inside it, which is
    /// length nobody can see and so length the rings must not be measured from.
    var leadAllowance: CGFloat { flare + (carriedOnTheLeft ? 0 : cutoutBleed) }

    var endAllowance: CGFloat { flare + (carriedOnTheLeft ? cutoutBleed : 0) }

    /// **One drawn copy of the notch**, and where along the panel it starts.
    struct Wing: Identifiable, Equatable {
        /// Identity 0 survives pickup and landing while identity 1 emerges
        /// from the opposite wall. SwiftUI must see a copy move, never turn
        /// into another, or it replaces the shape instead of easing its path.
        /// Cells keep their own identities in the panel's shared layer.
        var id: Int
        /// Panel points, from the panel's own leading edge.
        var lead: CGFloat
        /// Whether this copy is on the left of the hole, which is the copy whose
        /// joined end is its trailing one. Drawn by `SideNotchShape` as its own
        /// shape, reflected in the path — never flipped by the view.
        var onTheLeft: Bool
        /// Global indices, always increasing from left to right across the hole.
        var cellIndices: Range<Int> = 0..<0
        var carriesCells: Bool { !cellIndices.isEmpty }
        /// **How long this copy is drawn**, in panel points — and for the copy
        /// that carries nothing, how far the notch has widened.
        ///
        /// A length rather than a scale, which is what makes it the notch
        /// getting wider instead of a copy being stretched. Scaled, the copy was
        /// a squashed picture of itself; lengthened, it is drawn at every size it
        /// passes through, its corner the corner it will have, growing out of
        /// the wall it is welded to. And a number rather than a transition, so
        /// it changes with everything else about the notch and eases on the same
        /// spring from the same moment.
        var length: CGFloat
        /// How deep it is drawn, in the notch's own design measurements.
        var depth: CGFloat
    }

    private static let cutoutMargin = NotchLayout.slack(for: .top, maxCardHeight: 0)

    /// The panel keeps its previous reservation through a visible fold.
    var reservedCutoutScale: CGFloat?

    /// **The room the panel keeps along the edge, beside the display's hole.**
    ///
    /// Deliberately the same whether the notch is joined to the hole or not, and
    /// that is the whole of why it is written from the *unjoined* bar at the
    /// size that was asked for: neither of those changes when the notch takes
    /// the hole. A joined bar is a little longer, for what is buried, and drawn
    /// a little smaller, because the hardware sets the size — the headroom
    /// covers the difference, and the window never has to move.
    ///
    /// A Size change while open and joined takes effect only after the fold has
    /// finished or the bar has let go. Until then the old reservation keeps
    /// the centre of every drawn and interactive region fixed.
    ///
    /// A window frame is set in one step and cannot be animated. Anything
    /// inside it that eases while it moves is easing across the distance it
    /// moved, and joining moved it a third of the screen.
    func cutoutSpan(cellCount: Int) -> CGFloat {
        guard let cutout else { return shapeLength(cellCount: cellCount) * sizeScale }
        let plain = NotchLayout.shapeLength(cellCount: cellCount, edge: edge, flare: flare,
                                            spacing: cellSpacing(cellCount: cellCount))
        let reach = plain * (presentingHover || dragScale != nil ? barScale : reservedCutoutScale ?? requestedScale)
            + 2 * NotchGeometry.cutoutDeepest - NotchGeometry.cutoutOverlap
        // AppKit rounds the frame to whole points. Round the origin first so
        // the panel centre stays on the housing, even on a narrow display.
        let margin = Self.cutoutMargin
        let half = cutout.width / 2 + reach + margin
        let origin = (screenSize.width / 2 - half).rounded()
        return screenSize.width - 2 * origin - 2 * margin
    }

    /// **Every drawn copy of the notch.**
    ///
    /// One free bar, or two wings welded to the hole. The row is partitioned
    /// in reading order, and each wing is as long as its own cells need. A
    /// lone ring retains the widened opposite wing and reading across it.
    #if DEBUG
    // Counts make repeated layout evaluation testable without timing assertions.
    // They are absent from Release builds and never cache model values.
    var layerForTesting: ((String, Wing, SideNotchShape, CGFloat) -> Void)?
    var glassSampleForTesting: Color?
    var bodyEvaluatedForTesting: (() -> Void)?
    var cellAppearedForTesting: ((String) -> Void)?
    private(set) var wingEvaluationCount = 0
    private(set) var cardHeightEvaluationCount = 0
    private(set) var looseLayoutEvaluationCount = 0
    #endif

    var wings: [Wing] { wings(looseLayout: looseLayoutMetrics) }

    func wings(looseLayout: LooseLayoutMetrics, expanded: Bool? = nil) -> [Wing] {
        #if DEBUG
        wingEvaluationCount += 1
        #endif
        let open = expanded ?? isExpanded
        let drawn = (open ? shapeLength : restingLength) * sizeScale
        let slack = slack(cellCount: snapshots.count, looseLayout: looseLayout)
        let depth = notchDepth(looseLayout: looseLayout)
        guard let cutout else {
            let centre = slack + shapeLength * sizeScale / 2
            let restingCentre = centre - (looseHole == nil ? 0 : presentationOffset)
            return [Wing(id: 0, lead: (open ? centre : restingCentre) - drawn / 2,
                         onTheLeft: false, cellIndices: snapshots.indices,
                         length: drawn, depth: depth)]
        }
        // Measured out from the hole's own centre, which is the panel's centre
        // too — see `NotchGeometry.panelFrame`. Each copy is welded to a wall
        // of the hole and draws back toward it as it shortens, so a copy on the
        // right starts at its wall and one on the left ends at its own.
        let middle = (cutoutSpan(cellCount: snapshots.count) + 2 * slack) / 2
        let half = cutout.width / 2
        func lead(onTheLeft: Bool, overlap: CGFloat, length: CGFloat) -> CGFloat {
            onTheLeft ? overlap - half - length + middle : half - overlap + middle
        }

        // The copy that carries the readings. Held, it is measured from the
        // right-hand wall point for point with the pointer, whichever side of
        // the hole it has been dragged to.
        let carryingLeft = mergesWithCutout ? cutout.atTrailingEnd
                                            : (holdsOffTheCutout ? false : cutout.atTrailingEnd)
        let leftCount = leftCellCount(of: snapshots.count)
        let leftIndices = 0..<leftCount
        let rightIndices = leftCount..<snapshots.count
        let carryingIndices = splitsCellsAcrossCutout
            ? (carryingLeft ? leftIndices : rightIndices) : snapshots.indices
        let carrying = Wing(id: 0,
                            lead: lead(onTheLeft: carryingLeft, overlap: cutout.overlap,
                                       length: drawn),
                            onTheLeft: carryingLeft, cellIndices: carryingIndices,
                            length: drawn, depth: depth)

        // **And the notch widening on the other side** — always exactly the
        // hole's depth, ending in the same curve as the side with the readings,
        // and only as long as the join says: nothing at all until the notch is
        // let go against the hole. It stays on the side opposite the one the carrying copy is
        // *on*, which keeps it from ever having to cross the hole to get there.
        let otherLeft = !carryingSide
        let otherOverlap = mergesWithCutout ? cutout.overlap : NotchGeometry.cutoutOverlap
        // Carrying only the one ring's percentage, no longer than it needs to
        // be for it — see `readingAcrossRun`.
        let otherIndices = splitsCellsAcrossCutout
            ? (otherLeft ? leftIndices : rightIndices) : 0..<0
        let widened: CGFloat
        if splitsCellsAcrossCutout && open {
            widened = mergedWingLength(otherIndices, onTheLeft: otherLeft) * sizeScale
        } else {
            widened = mergesWithCutout || revealsTheOtherCopy
                ? (readsAcrossTheCutout && open ? readingAcrossLength * sizeScale : drawn) : 0
        }
        let other = Wing(id: 1,
                         lead: lead(onTheLeft: otherLeft, overlap: otherOverlap, length: widened),
                         onTheLeft: otherLeft, cellIndices: otherIndices,
                         length: widened,
                         depth: (cutout.depth + NotchRootView.bezelBleed) / max(sizeScale, 0.0001))
        return otherLeft ? [other, carrying] : [carrying, other]
    }

    /// Which side of the hole the copy that carries the readings is *on* —
    /// joined, the side it was put down on; in the hand, the side most of it is
    /// over, which is the side it will be put down on.
    private var carryingSide: Bool {
        guard let cutout else { return false }
        if mergesWithCutout || !holdsOffTheCutout { return cutout.atTrailingEnd }
        // Held: its leading tip is `overlap` inside the right wall, so its
        // middle is half a bar on from there.
        let bar = shapeLength * sizeScale
        return cutout.width / 2 - cutout.overlap + bar / 2 < 0
    }

    /// **The one curve goo takes between the hole and a dragged notch.**
    ///
    /// Flat along the hole's foot to the wall, then easing down to the bar's
    /// own foot on the smoother step — flat at both ends, so there is no crease
    /// against the hole and none against the bar — over the distance from the
    /// wall to a flare-and-a-corner past the bar's near end. Everything that
    /// shapes the notch near the hole while it is in the hand follows this: the
    /// bar's own dip where it reaches into the hole, and the strand across a
    /// gap. There used to be a mask cutting the bar as well, and wherever its
    /// cut crossed the bar's own curved end it left a point.
    var gooReach: CGFloat { (flare + drawnCornerRadius) * sizeScale }

    /// Whether each end of the bar in the hand is inside the hole's width.
    private var carryingEndsInTheHole: (near: Bool, far: Bool)? {
        guard let cutout else { return nil }
        let bar = cellWing
        let middle = (cutoutSpan(cellCount: snapshots.count) + 2 * slack) / 2
        let left = middle - cutout.width / 2, right = middle + cutout.width / 2
        let near = bar.lead, far = bar.lead + bar.length
        // An end *at* a wall is not in yet: the glide stops there with its end
        // still curved, and it closes up square only as the join takes it in
        // past the wall — closing up outside, its corner shrank to a point in
        // plain view. (Its dip, on the other hand, is already under way.)
        let e: CGFloat = -0.5
        return (near > left - e && near < right + e, far > left - e && far < right + e)
    }

    /// **Where the bar dips to pass through the hole** — see
    /// `SideNotchShape.Dip`. In the bar's own measure, from its leading tip,
    /// eased out past a wall only where the bar reaches across that wall.
    ///
    /// There whenever the bar is beside the hole, in the hand or joined, and
    /// only its `amount` says whether any of the bar is over the hole — so that
    /// letting go, gliding onto the wall and taking the hole are one animation
    /// of the same numbers, rather than a dip that appears or vanishes in a
    /// frame. Joined, the bar is exactly as deep as the hole and the dip
    /// changes nothing.
    var carryingDip: SideNotchShape.Dip? {
        guard let cutout else { return nil }
        let bar = cellWing
        let middle = (cutoutSpan(cellCount: snapshots.count) + 2 * slack) / 2
        let half = cutout.width / 2
        let left = middle - half, right = middle + half
        let near = bar.lead, far = bar.lead + bar.length
        // An end *at* a wall counts as over the hole and across that wall, so
        // the glide onto the wall lifts its foot toward the hole's under the
        // strand, and the join is left only the bar going in.
        let e: CGFloat = 0.5
        let over = far > left - e && near < right + e
        // Clear of the hole, eased on the side it will come in from.
        var before = near < left - e && far > left - e || !over && far <= left
        var after = near < right + e && far > right + e || !over && near >= right
        // **Joined, it is across the wall it is welded to however short it is
        // drawn** — and folded it is drawn as short as nothing, back into the
        // hole. Asked of where its ends are, a bar shorter than what is buried
        // no longer reached the wall, so its welded end opened back up into a
        // flare longer than the bar and the shape turned inside out across the
        // Mac's corner. And these are not numbers SwiftUI eases: they are the
        // folded state's from the first frame of the fold, while the bar is
        // still its open length. Held at what they are open, the end that goes
        // in puts the hole's outline on as it passes the wall — the same way the
        // other copy does — and the fold is the bar drawing itself back in.
        if mergesWithCutout {
            before = carriedOnTheLeft
            after = !carriedOnTheLeft
        }
        let from = left - near, to = right - near
        let scale = max(sizeScale, 0.0001)
        return SideNotchShape.Dip(from: from / scale,
                                  to: to / scale,
                                  depth: (cutout.depth + NotchRootView.bezelBleed) / scale,
                                  reach: gooReach / scale,
                                  easesBefore: before,
                                  easesAfter: after,
                                  // Measured: a circular arc of 31.2px on a 90px-deep cutout.
                                  corner: cutout.depth * 31.2 / 90 / scale,
                                  // Folded, the bar is the notch at rest and
                                  // nothing of it squeezes anywhere — unless it
                                  // is joined, and folds into the hole: then its
                                  // end has to take the hole's outline on its
                                  // way in. Joined, the bar is the hole's depth,
                                  // so that is all the dip does.
                                  amount: over && (isExpanded || mergesWithCutout) ? 1 : 0,
                                  closes: NotchGeometry.cutoutOverlap / scale)
    }

    /// **The strand of black between a dragged notch and the hole.**
    ///
    /// Goo pulled off a surface does not part from it: it stretches, thins in
    /// the middle, and lets go, and at no moment does it meet either surface at
    /// an angle. So the strand's underside always leaves the hole *along the
    /// hole's own outline* — its foot, then its rounded corner, then its wall —
    /// and arrives on the bar along the bar's own outline — its foot, its
    /// corner, its side, its flare — each time heading the way that outline is
    /// heading, so where one stops and the other starts there is nothing to
    /// see. Pulled away, the two points it leaves from climb those outlines, its
    /// middle thins up into the bezel, and each half draws back into the thing
    /// it came from until nothing is left.
    ///
    /// It used to be one curve scaled toward the bezel as it went. Scaled, its
    /// end at the hole was shallower than the hole's foot: it cut across the
    /// Mac's rounded corner, or met the hole's wall square, and it ran into the
    /// bar's side the same way — the points, and the corner that looked like
    /// it had lost its radius. Worked out from where the bar is, so it follows
    /// the hand with nothing to catch up on.
    struct Neck: Equatable {
        /// Along the panel: the hole's wall nearest the bar, and the bar's end
        /// facing it. `side` is 1 when the bar is right of the wall, −1 left.
        var wall: CGFloat
        var tip: CGFloat
        var side: CGFloat
        /// Down from the top of the screen: the hole's foot, and the radius of
        /// its corner.
        var holeDepth: CGFloat
        var holeCorner: CGFloat
        /// The bar's foot, and its end: the flare's reach and the corner's.
        var barDepth: CGFloat
        var barFlare: CGFloat
        var barCorner: CGFloat
        /// How far it has been pulled apart, 0 where the two touch to 1 where
        /// it lets go.
        var apart: CGFloat
        /// How far the bar's end facing the hole has closed up square, and how
        /// much of the bar's dip there is — the same two numbers the bar is
        /// drawn with, easing on the same animation, so the strand always
        /// meets the bar's end as it actually is. Meeting the end it would
        /// have had, it left the bar's bottom corner poking out beneath it
        /// while the bar went in.
        var barJoin: CGFloat = 0
        var dipAmount: CGFloat = 0
    }

    var neck: Neck? {
        // Joined as well as in the hand: joined, it lies flat along the joined
        // bar's own foot where nothing of it shows — but it is *there*, so
        // taking the hole eases it flat rather than dropping it in a frame.
        guard holdsOffTheCutout || mergesWithCutout, isExpanded, let cutout else { return nil }
        let carrying = cellWing
        let middle = (cutoutSpan(cellCount: snapshots.count) + 2 * slack) / 2
        let half = cutout.width / 2
        // The wall nearest the bar, the bar's end that faces it, and its other.
        let onTheRight = carrying.lead + carrying.length / 2 >= middle
        let wall = onTheRight ? middle + half : middle - half
        let tip = onTheRight ? carrying.lead : carrying.lead + carrying.length
        let far = onTheRight ? carrying.lead + carrying.length : carrying.lead
        // A bar gone all the way into the hole has nothing out on this side.
        guard onTheRight ? far > wall : far < wall else { return nil }
        let gap = onTheRight ? tip - wall : wall - tip
        let stretch = NotchGeometry.cutoutStretch
        guard gap < stretch else { return nil }
        // The bar's end as `SideNotchShape` draws it, with no more room than
        // the bar has for it.
        let depth = max(cutout.depth, carrying.depth * sizeScale - NotchRootView.bezelBleed)
        let flare = min(self.flare * sizeScale, depth)
        let corner = max(0, min(drawnCornerRadius * sizeScale, depth - flare,
                                (carrying.length - 2 * flare) / 2))
        let shape = notchShape(for: carrying)
        return Neck(wall: wall, tip: tip, side: onTheRight ? 1 : -1,
                    holeDepth: cutout.depth,
                    // Measured: a circular arc of 31.2px on a 90px-deep cutout.
                    holeCorner: cutout.depth * 31.2 / 90,
                    barDepth: depth, barFlare: flare, barCorner: corner,
                    apart: max(0, gap) / stretch,
                    barJoin: onTheRight ? shape.leadingJoin : shape.trailingJoin,
                    dipAmount: shape.dip?.amount ?? 0)
    }

    /// **Whether the other copy is coming out of the hole ahead of the join.**
    ///
    /// Set the moment a dragged notch is let go near the hole, so the other copy
    /// starts flowing out of its wall *while* the carrying copy glides to its
    /// own, rather than after it has arrived. The join then finds it already on
    /// its way and simply carries on.
    @Published var revealsTheOtherCopy = false

    /// Where the first drawn copy starts along the panel.
    var notchAlongLead: CGFloat { wings.first?.lead ?? slack }

    /// The primary wing, which becomes the lone bar in the hand. Geometry
    /// for the drag and its handles uses this identity, so SwiftUI sees the
    /// same copy move through pickup rather than turn into the other wing.
    /// Provider cells have a shared parent and keep their provider identities.
    var cellWing: Wing { cellWing(in: wings) }

    func cellWing(in wings: [Wing]) -> Wing {
        wings.first { $0.id == 0 }
            ?? Wing(id: 0, lead: slack, onTheLeft: false, cellIndices: snapshots.indices,
                    length: notchLength * sizeScale, depth: notchDepth)
    }

    func cellWing(index: Int, in wings: [Wing]? = nil) -> Wing {
        let pair = wings ?? self.wings
        return pair.first { $0.cellIndices.contains(index) } ?? cellWing(in: pair)
    }

    /// The copy the settings handle and the move handle hang off — one set of
    /// handles, not two, however many copies of the bar there are.
    var handleWing: Wing { cellWing }

    /// Whether the copy that carries everything is the one on the left of the
    /// hole, which turns its ends round: its joined end is its trailing one.
    ///
    /// Read from the cutout, which is where `wings` reads it too — and never
    /// from `wings`, which needs the bar's length to place the copies, whose
    /// length needs this. Asked the other way round it is a loop with no floor.
    var carriedOnTheLeft: Bool { mergesWithCutout && cutout?.atTrailingEnd == true }

    /// Where the folded notch starts along the panel, whatever state it is in
    /// right now — the hit region that wakes it has to know where it will be.
    var restingAlongLead: CGFloat { restingAlongLead(in: cutout == nil ? [] : wings) }

    func restingAlongLead(in wings: [Wing], looseLayout: LooseLayoutMetrics? = nil) -> CGFloat {
        guard cutout == nil else {
            return wings.first { $0.length > 0 }?.lead
                ?? slack(cellCount: snapshots.count, looseLayout: looseLayout)
        }
        return slack(cellCount: snapshots.count, looseLayout: looseLayout)
            + (shapeLength - restingLength) * sizeScale / 2
            - (looseHole == nil ? 0 : presentationOffset)
    }

    /// How far the drawn notch reaches along the panel, from the first copy's
    /// start to the last one's end. The pair and the hole between them.
    var drawnAlongExtent: CGFloat { drawnAlongExtent(in: wings) }

    func drawnAlongExtent(in wings: [Wing]) -> CGFloat {
        let shown = wings.filter { $0.length > 0 }
        guard let first = shown.first, let last = shown.last else {
            return notchLength * sizeScale
        }
        return last.lead + last.length - first.lead
    }

    /// **The joined notch as one shape**: from the outer end of one copy to
    /// the outer end of the other, across the display's hole.
    ///
    /// Joined, the notch is two copies, each reaching a little into the hole,
    /// with square ends there that only the housing makes right. On the display
    /// that reads as one notch. A screenshot or a recording has no housing, so
    /// it showed two black pieces with wallpaper between them — and landing,
    /// the carried bar's square tip and the other copy cut off at the far wall.
    ///
    /// So joined, the black is this one span, drawn as the plain notch shape
    /// with its flare at either end, and the copies only carry what is printed
    /// on them. In the hand it is the carried bar's own span and is not shown;
    /// let go onto the hole, it is shown from there and its ends ease out to
    /// the copies' — the notch stretching across the hole, one shape the whole
    /// way. Folded, it eases back into the hole and fades with it.
    var mergedSpan: (lead: CGFloat, length: CGFloat, depth: CGFloat)? {
        guard cutout != nil else { return nil }
        return mergedSpan(in: wings)
    }

    private func mergedSpan(in wings: [Wing]) -> (lead: CGFloat, length: CGFloat, depth: CGFloat)? {
        guard edge == .top, !floats, let cutout, cutout.width > 0 else { return nil }
        let bar = cellWing(in: wings)
        let drawn = wings.filter { $0.length > 0 }
        guard mergesWithCutout, !holdsOffTheCutout else {
            // Unseen until it joins — but already over everything that is
            // drawn, so taking the hole grows it from there. From the bar
            // alone, the other copy, already out of the hole on its far side,
            // blinked out as the copies left their fill to it and grew back.
            guard let first = drawn.min(by: { $0.lead < $1.lead }),
                  let last = drawn.max(by: { $0.lead + $0.length < $1.lead + $1.length })
            else { return (bar.lead, bar.length, bar.depth) }
            return (first.lead, last.lead + last.length - first.lead, bar.depth)
        }
        guard isExpanded, let first = drawn.min(by: { $0.lead < $1.lead }),
              let last = drawn.max(by: { $0.lead + $0.length < $1.lead + $1.length })
        else {
            // Folded into the hole: the span closes to the hole itself.
            let middle = (cutoutSpan(cellCount: snapshots.count) + 2 * slack) / 2
            return (middle - cutout.width / 2, cutout.width, bar.depth)
        }
        return (first.lead, last.lead + last.length - first.lead, bar.depth)
    }

    // The surface and the shared mask must keep one identity through the
    // entire morph. Cell assignment still uses the actual wings.
    func surfaces(in wings: [Wing]) -> [Wing] {
        guard morphsFromHousing else { return wings }
        if let span = mergedSpan(in: wings) {
            return [Wing(id: 0, lead: span.lead, onTheLeft: false, cellIndices: snapshots.indices,
                         length: span.length, depth: span.depth)]
        }
        var bar = cellWing(in: wings)
        bar.depth *= sizeScale / surfaceScale
        return [bar]
    }

    // Keeping the transform fixed at the hardware scale preserves the original
    // pixel rounding. Only the outline dimensions interpolate, so their product
    // with a growing scale cannot bulge wider than either endpoint.
    var surfaceScale: CGFloat { morphsFromHousing ? hardwareScale ?? sizeScale : sizeScale }

    var morphShape: SideNotchShape? {
        guard morphsFromHousing else { return nil }
        var shape = mergedShape
        let ratio = sizeScale / surfaceScale
        shape.cornerRadius *= ratio
        shape.filletRadius = flare * ratio
        shape.bezelHidden = NotchRootView.bezelBleed / surfaceScale
        return shape
    }

    // Equal and opposite offsets inside and outside the scale cancel at rest.
    // Between endpoints their product describes a quadratic arc, so the rings
    // drop before crossing the housing. SwiftUI interpolates both transforms
    // on the same spring, including when it reverses. No display link is needed.
    func hoverArc(index: Int) -> CGSize {
        guard hoveringOverHousing, let cutout = baseCutout, let base = hardwareScale else { return .zero }
        let growth = max(0.2, sizeScale - base)
        let padding = NotchLayout.padStart(for: edge)
        let left = snapshots.count == 1 ? cutout.atTrailingEnd : index < leftCellCount(of: snapshots.count)
        let outer = left ? 0 : snapshots.count - 1
        // The bend peaks at a quarter of the sweep. Spend at most half the
        // outer rim's clearance at the smaller scale so a reversal has room.
        let overhang = ringOverhang(at: outer)
        let room = max(0, padding - overhang)
        // The inner ring needs a wider turn past the camera, but can only
        // borrow three quarters of the gap between the two painted rims.
        let gap = index == outer ? 0 : max(0, NotchLayout.cellSpacing - overhang - ringOverhang(at: index))
        let sweep = min(cutout.width / 2, (2 * room + 3 * gap) * base)
        return CGSize(width: (left ? sweep : -sweep) / growth,
                      height: -cutout.depth * 0.65 / growth)
    }

    /// The outline `mergedSpan` is drawn with: the notch's plain shape, the one
    /// it has on any edge with no hole — a flare and a corner at either end,
    /// and nothing of the join, because joined there is nothing to hide.
    var mergedShape: SideNotchShape {
        var shape = SideNotchShape(edge: edge)
        shape.cornerRadius = drawnCornerRadius
        shape.bezelHidden = NotchRootView.bezelBleed / max(sizeScale, 0.0001)
        return shape
    }

    /// Whether `mergedSpan` is the black that shows: joined, open, and not in
    /// the hand. The copies leave their own fill to it then.
    var drawsMergedNotch: Bool {
        mergedSpan != nil && mergesWithCutout && !holdsOffTheCutout && isExpanded
    }

    /// **What wakes a notch joined to the display's own hole**, along the panel:
    /// the hole, and whatever of the notch is drawn either side of it.
    ///
    /// Folded, nothing of it is drawn outside the hole — see `restingLength` —
    /// so the drawn copies alone are no target at all, and the Mac's own notch
    /// is the whole of it. Which is the right one anyway: it is where the app
    /// is, and the one place on that edge with nothing else to click.
    func joinedWakeAlong(in wings: [Wing]) -> (lead: CGFloat, length: CGFloat) {
        let width = cutout?.width ?? 0
        let middle = (cutoutSpan(cellCount: snapshots.count) + 2 * slack) / 2
        var lead = middle - width / 2, end = middle + width / 2
        for wing in wings where wing.length > 0 {
            lead = min(lead, wing.lead)
            end = max(end, wing.lead + wing.length)
        }
        return (lead, end - lead)
    }

    /// How much of the hardware's own height a ring may use depends on
    /// whether it carries its percentage.
    ///
    /// The strips either side are the menu bar's height — 38pt on the current
    /// hardware — where a design ring is 44pt and a whole cell, with its
    /// percentage below it, is about 67pt. So the ring shrinks to fit between
    /// the bezel and the hole's bottom edge, with room for the second line
    /// only when requested.
    ///
    /// Where the first cell starts inside the shape.
    ///
    /// The one source for it. `ringCenter` and the view's own leading padding
    /// used to compute this separately, and in the split layout they disagreed
    /// by 14.5pt — so the shape was positioned by one number and the rings
    /// drawn at another, which put them back under the cutout however carefully
    /// the shape was placed.
    var cellsLeadIn: CGFloat { cellsLeadIn(in: cellWing) }

    func cellsLeadIn(in wing: Wing) -> CGFloat {
        guard mergesWithCutout, let first = wing.cellIndices.first else {
            return leadAllowance + NotchLayout.padStart(for: edge)
        }
        // The far end keeps its flare and padding. The join stays buried,
        // with the innermost painted rim against the visible wall.
        return wing.onTheLeft ? flare + NotchLayout.padStart(for: edge)
            : cutoutBleed + ringOverhang(at: first)
    }

    /// Partition in reading order, with the spare cell on the chosen side.
    /// Sharing this decision keeps wing lengths and their index ranges in step.
    func leftCellCount(of count: Int) -> Int {
        count / 2 + (count.isMultiple(of: 2) || cutoutOddSide == .right ? 0 : 1)
    }

    /// Keep the far flare and padding. At the join only the outside stroke
    /// of the innermost ring needs room beyond the cell's frame.
    private func mergedWingLength(_ indices: Range<Int>, onTheLeft: Bool) -> CGFloat {
        let inner = onTheLeft ? indices.upperBound - 1 : indices.lowerBound
        return NotchLayout.bodyLength(cellCount: indices.count, edge: edge, spacing: cellSpacing)
            + flare + cutoutBleed + ringOverhang(at: inner) - NotchLayout.padStart(for: edge)
    }

    /// **The notch's shape, configured.** Build it here and nowhere else.
    ///
    /// Five separate bugs in this redesign were the same bug: something worked
    /// out its own version of what the shape should be, and the tests agreed
    /// with it because they built their own too — so a green suite described a
    /// shape that was never on screen. A `SideNotchShape()` with four
    /// properties left at their defaults is a different object from the one
    /// the view draws, and there is no way to see that at the call site.
    var notchShape: SideNotchShape { notchShape(for: cellWing) }

    /// The shape one copy is drawn as.
    ///
    /// **The join is drawn only while the notch is joined.** It was drawn
    /// whenever the hole was merely *near*, and the joined end is a square tip
    /// and a flat run at the hole's own depth — invisible inside the hole, the
    /// only reason it may be square, and a hard cut edge hanging on the
    /// wallpaper anywhere else. Near but not joined, the notch is a notch.
    func notchShape(for wing: Wing) -> SideNotchShape {
        var shape = SideNotchShape(edge: edge)
        shape.cornerRadius = drawnCornerRadius
        // Every edge, not only the hardware one. `bezelBleed` pushes the shape
        // past the screen's edge on all four — see `NotchRootView` — so on all
        // four the flare used to begin off-screen and arrive already part way
        // through its turn, cut off by the border rather than meeting it. It
        // showed up first beside the cutout because that sweep is shallow, but
        // a 33pt flare spends a third of its length in those two points.
        shape.bezelHidden = NotchRootView.bezelBleed / max(sizeScale, 0.0001)
        guard let cutout else { return shape }
        shape.reflected = wing.onTheLeft

        // **The copy that carries the readings eases into the join.** Its end
        // at the hole closes up from flare to square as a number, on the same
        // spring as its depth and its size, rather than being swapped for the
        // joined end in one frame — see `SideNotchShape.leadingJoin`. Square at
        // the hole's own depth, with the tip inside the hole, *is* the joined
        // end, so there is nothing else to draw.
        // **Both sides end with the notch's own curve** — the flare into the
        // bezel and the corner below it, the end this shape has everywhere.
        // Joined, the side with the readings keeps it, and the other side has
        // exactly the same one, so the pair balances about the hole.
        if wing.id == 0 {
            // Never reflected: in the hand it is not, and a reflection is not a
            // number SwiftUI can ease — taking the hole on the left turned the
            // bar end for end in the first frame of the landing, with its dip
            // and its ends still easing from the other way round. Joined on the
            // left, its trailing end is the joined one instead.
            // The end at the wall closes up square by how far in past the wall
            // it is — see `SideNotchShape.Dip.closes` — joined or in the hand.
            shape.reflected = false
            shape.dip = carryingDip
            // In the hand, an end that has gone into the hole closes square at
            // the hole's depth, like a joined end does. Left curved, it covered
            // only the top of the hole's rounded corner and a wedge of wallpaper
            // showed in the rest, sliding with the pointer. It changes over
            // inside the hole, where neither shape of it can be seen.
            // With the whole of it in the hole there is no wall it reaches
            // across, and both ends are simply square.
            if holdsOffTheCutout, let (nearIn, farIn) = carryingEndsInTheHole, nearIn && farIn {
                shape.leadingJoin = 1
                shape.trailingJoin = 1
            }
            return shape
        }

        // The other side: joined at its wall, and at its far end the same curve
        // as the side with the readings — put on as it comes out of the hole.
        shape.leadingJoin = 1
        let scale = max(sizeScale, 0.0001)
        shape.emergesFrom = .init(
            buried: (mergesWithCutout ? cutout.overlap : NotchGeometry.cutoutOverlap) / scale,
            // Measured: a circular arc of 31.2px on a 90px-deep cutout.
            corner: cutout.depth * 31.2 / 90 / scale,
            holeDepth: cutout.depth / scale)
        return shape
    }

    /// **Whether each ring carries its percentage in the strip.**
    ///
    /// At the cutout's own depth one ring fills the bar, and a second line
    /// would be drawn into the bezel — so beside the hardware there is none,
    /// and the reading is a hover away in the card. Raise the size setting far
    /// enough and the bar deepens with it; once the reading would come out at
    /// a legible height it is drawn.
    ///
    /// Measured against what the reading *would* be, not against the ring, so
    /// **Whether a cell carries its percentage**, on any edge.
    ///
    /// One setting, everywhere. Beside the hardware it costs something: a ring
    /// and its reading need 79pt of depth between them where the cutout gives
    /// 38, so the reading is paid for out of the ring — which drops from 44pt
    /// to around 30 at the top of the size range, and smaller below it. That
    /// is a trade to offer rather than to make, and there is no floor under it:
    /// asked for, it is drawn, however small the strip leaves it.
    var showsCellReading: Bool {
        if let dragShowsReading { return dragShowsReading }
        return (showsNotchReadings || (hoveringOverHousing && readingsBeforeMerge)) && !readsAcrossTheCutout
    }

    /// **Whether the one ring's percentage is on the other side of the Mac's
    /// notch.**
    ///
    /// Merged, with a single ring, only one side has a ring to carry. So the percentage
    /// goes on the other, level with the ring and in the middle of that side's
    /// open run: the ring keeps the whole of the depth, and the pair reads as
    /// one thing across the Mac's notch. With more rings each keeps its
    /// percentage under it, since there is only one other side.
    var readsAcrossTheCutout: Bool {
        showsNotchReadings && mergesWithCutout && snapshots.count == 1
    }

    /// **Where the percentage across the Mac's notch is drawn**, in design
    /// points out from its side's wall end: the ring's own margin out from the
    /// Mac's notch — the gap the ring keeps from the bar's edges — and as wide
    /// as the number. The shorter ring wing does not constrain the other side.
    ///
    /// Held against the Mac's notch so it reads as belonging to it. Centred in
    /// a side as long as the ring's, a short one like "9%" floated half a side
    /// from the notch with as much again beyond it.
    var readingAcrossRun: ClosedRange<CGFloat> {
        let scale = max(surfaceScale, 0.0001)
        let wall = (baseCutout?.overlap ?? NotchGeometry.cutoutOverlap) / scale
        let from = wall + NotchLayout.ringMargin(for: edge)
        return from...(from + readingAcrossTextWidth)
    }

    /// The width of the percentage across the Mac's notch, in design points,
    /// at the font size it is drawn at.
    var readingAcrossTextWidth: CGFloat {
        guard let snapshot = snapshots.first else { return 0 }
        return ProviderReading(snapshot: snapshot, weeklyRing: weeklyRing,
                               showsWeeklyReading: weeklyReading,
                               showsRemaining: showsRemainingInNotch)
            .acrossWidth(scale: typographyScale)
    }

    /// **How long the side carrying it needs to be**, in design points: out of
    /// the Mac's notch, the margin, the number, the same margin again, and the
    /// side's own flare — so the gap beyond the number, level with it, is the
    /// gap before it. As long as the ring's side, it left a short number with
    /// most of a side of black after it.
    var readingAcrossLength: CGFloat {
        let scale = max(sizeScale, 0.0001)
        let wall = (cutout?.overlap ?? NotchGeometry.cutoutOverlap) / scale
        return wall + 2 * NotchLayout.ringMargin(for: edge) + readingAcrossTextWidth + flare
    }

    /// How much of each end of the bar the flare is laid out to take.
    var flare: CGFloat { NotchLayout.curlRadius }

    /// **The flare as it is drawn**, in design points: the layout's, except
    /// merged into the Mac's notch, where the bar is only as deep as the hole
    /// and the corner and the band hidden past the bezel leave the flare a
    /// little less — `SideNotchShape` draws it that much smaller, see its
    /// `bandDepth`. What traces the flare — the settings arc beside it, the
    /// strand landing on it — follows this one, not the layout's.
    var drawnFlare: CGFloat {
        guard mergesWithCutout else { return flare }
        let depth = notchDepth
        let corner = min(drawnCornerRadius, depth / 2)
        let band = NotchRootView.bezelBleed / max(sizeScale, 0.0001)
        return max(0, min(flare, depth - corner - band))
    }

    /// The corner the shape actually draws at its far end.
    ///
    /// Not always `cornerRadius`: a bar drawn as the hardware notch caps it at
    /// the hardware's own rounding, so that the shape is the same at rest as it
    /// is open. Everything the orb does hangs off this rather than off the
    /// nominal figure — the orb traces the corner that is drawn, not the one
    /// that was asked for.
    var drawnCornerRadius: CGFloat {
        NotchLayout.cornerRadius
    }

    /// What the orb scales to as it folds away. Nestled in a flare it grows
    /// outward along the normal and is swallowed by the notch's black; hanging
    /// off a corner there is nothing to be swallowed by, so it draws in on
    /// itself and leaves by the fade.
    var orbMergeScale: CGFloat {
        orbHugsCorner ? 0.6 : NotchLayout.orbMergeScale
    }

    /// The circle the resting arc follows.
    var orbArcRadius: CGFloat {
        orbHugsCorner
            ? NotchLayout.orbConvexArcRadius(corner: drawnCornerRadius, scale: orbScale)
            : drawnFlare - NotchLayout.orbGap
    }

    /// Where the settings orb sits.
    ///
    /// Ordinarily it is concentric with the far flare, one radius in from the
    /// bezel and level with the end of the shape. A flush bar has no flare, so
    /// it hugs the bar's own bottom-end corner from outside instead — same
    /// idea, turned inside out. Left where it was it becomes a dot on the
    /// bar's flat edge.
    var orbHugsCorner: Bool { false }

    /// How much of its drawn size the settings orb — and the move handle that
    /// mirrors it — keeps.
    ///
    /// Full size everywhere except beside the hardware. There the disc is very
    /// nearly as wide as the bar is deep, because every one of its numbers was
    /// chosen against a stack some 30pt deeper: hung off a 38pt strip at that
    /// size it reads as an arc floating in the wallpaper with nothing to hug,
    /// which is what it was doing. Shrinking the whole orb by the ratio of the
    /// two depths keeps the relationship — clear of the corner by `orbGap`,
    /// taken diagonally — and changes only how big it is.
    ///
    /// The corner it hangs off is deliberately not scaled by this. That one
    /// belongs to the hardware.
    /// Drawn a ring's size, because it sits in the same strip the rings do —
    /// the gear is their sibling there, not a fixture of a taller stack.
    var orbScale: CGFloat { 1 }

    var orbAlong: CGFloat {
        // Never into the hole: on the left of it, the settings handle hangs
        // off the copy's *leading* tip, which is its outer one there.
        guard orbHugsCorner else { return carriedOnTheLeft ? 0 : shapeLength }
        return cornerCentreAlong
            + NotchLayout.orbCornerOffset(corner: drawnCornerRadius, scale: orbScale)
    }

    /// Reserve the full hit area even while only the resting arc is visible,
    /// so revealing the settings button cannot put it beyond the screen.
    var trailingExtent: CGFloat {
        guard showsHandles else { return 0 }
        return (max(0, orbAlong - shapeLength + orbHotZone / 2,
             gripAlong - shapeLength + NotchLayout.gripHotZone / 2) * sizeScale).rounded(.up)
    }

    /// The room the settings button and its grip need past the notch's end,
    /// wherever the notch is clear of the Mac's notch — which is where an
    /// ⌥-drag lets go of it.
    var freeTrailingExtent: CGFloat {
        (max(orbHotZone / 2, gripReach + NotchLayout.gripHotZone / 2) * sizeScale).rounded(.up)
    }

    /// The handle's reach, which has to follow the handle's size: a hot zone
    /// wider than the bar is deep sits over the rings and eats their clicks.
    var orbHotZone: CGFloat { NotchLayout.orbHotZone * orbScale }

    /// Where the six-dot grip sits: beside the settings button, on the side
    /// away from the notch — further along past the end it hangs off.
    var gripAlong: CGFloat {
        let away: CGFloat = orbAlong <= 0 ? -1 : 1
        return orbAlong + away * gripReach
    }

    /// From the settings button's middle to the grip's.
    var gripReach: CGFloat {
        (NotchLayout.orbDiameter / 2 + NotchLayout.gripGap) * orbScale
            + NotchLayout.gripWidth / 2
    }

    /// The mirror of `trailingExtent` at the near end — only ever needed
    /// beside the Mac's notch, where the settings button and its grip hang
    /// off the notch's leading tip.
    var leadingExtent: CGFloat {
        guard showsHandles else { return 0 }
        return (max(0, -orbAlong + orbHotZone / 2,
             -gripAlong + NotchLayout.gripHotZone / 2) * sizeScale).rounded(.up)
    }

    /// Where the bar's far corner actually turns, along the stack.
    ///
    /// Inset from the bar's end by the *flare* as well as by the corner's own
    /// radius — the shape's body starts a flare in from each end, and the
    /// corner is rounded off that body, not off the shape's outer bound.
    /// Leaving the flare out slid the arc a whole fillet down the bar, and the
    /// gap it is supposed to hold opened from 9pt at one end to 19pt at the
    /// other.
    var cornerCentreAlong: CGFloat {
        shapeLength - flare - drawnCornerRadius
    }

    /// One flare in from the bezel, level with the flare's own centre — the
    /// flare as drawn, see `flare`.
    ///
    /// Grown out of the hole the bar is usually wider than it, and then the
    /// flare the handle hangs off is in the clear beside the camera housing,
    /// where it is on any other edge. Only a bar short enough to end inside
    /// the hole has to carry the handle down below it.
    var orbInset: CGFloat {
        if mergesWithCutout { return drawnFlare }
        return (orbEndsInsideTheHole ? looseBand : 0) + NotchLayout.orbInsetFromEdge
    }

    /// Whether the bar's end, and so the handle's pocket, lies in the hole's
    /// band where nothing can be seen.
    private var orbEndsInsideTheHole: Bool {
        guard let looseHole else { return false }
        return shapeLength * sizeScale < looseHole.width + 2 * flare * sizeScale
    }

    /// The arc's radius and offset **as the orb's own view needs them**.
    ///
    /// That view is drawn inside `.scaleEffect(sizeScale * orbScale)`, so it
    /// scales everything handed to it. These two must not be scaled by
    /// `orbScale`: the arc is concentric with the bar's corner and one gap
    /// outside it, and that corner belongs to the hardware, not to the orb.
    /// Passed raw they were shrunk a second time and the arc drifted off the
    /// corner — which is what "the arc line is way too far" was.
    var orbArcRadiusInOrbSpace: CGFloat { orbArcRadius / max(orbScale, 0.0001) }
    var orbArcOffsetInOrbSpace: CGSize { divided(orbArcOffset) }

    private func divided(_ size: CGSize) -> CGSize {
        let by = max(orbScale, 0.0001)
        return CGSize(width: size.width / by, height: size.height / by)
    }

    var orbArcOffset: CGSize {
        guard orbHugsCorner else { return .zero }
        let inward = CGPoint(x: -edge.outward.x, y: -edge.outward.y)
        let back = -NotchLayout.orbCornerOffset(corner: drawnCornerRadius, scale: orbScale)
        return CGSize(width: back * (edge.alongDirection.x + inward.x),
                      height: back * (edge.alongDirection.y + inward.y))
    }

    /// The whole row hangs from its widest stroke. The surface keeps the
    /// hardware scale through a hover, so the percentage on the opposite
    /// wall stays put as it fades. The bleed is already in screen points.
    var mergedRingAcross: CGFloat {
        NotchLayout.ringDiameter / 2 + ringOverhang + NotchRootView.bezelBleed / max(surfaceScale, 0.0001)
    }

    private var readingLift: CGFloat {
        !edge.isVertical && showsCellReading ? (NotchLayout.cellExtent - NotchLayout.ringDiameter) / 2 : 0
    }

    /// Keep the merged adjustment out of the layout measured on every
    /// pointer event. Only the cells move within the fixed outline.
    func cellAcross(looseLayout: LooseLayoutMetrics) -> CGFloat {
        guard mergesWithCutout else { return looseLayout.bodyInset + contentDepth / 2 }
        return mergedRingAcross + readingLift
    }

    /// The centre of a ring measured across the notch, in stack space.
    ///
    /// On a horizontal edge the reading is below the ring, so the ring's
    /// centre is half the reading's share above the cell's.
    /// Above the cell is toward the bezel on top, away from it on the bottom.
    var ringAcross: CGFloat { ringAcross(looseLayout: looseLayoutMetrics) }

    func ringAcross(looseLayout: LooseLayoutMetrics) -> CGFloat {
        cellAcross(looseLayout: looseLayout) + (edge == .bottom ? readingLift : -readingLift)
    }

    /// The points the settings handle answers around: the button you are
    /// reaching for, and — where it has parted company with it — the arc you
    /// can actually see.
    var orbHandlePoints: [CGPoint] {
        guard showsHandles else { return [] }
        let button = CGPoint(x: orbAlong, y: orbInset)
        guard orbHugsCorner else { return [button] }

        let arcCentre = CGPoint(x: orbAlong + orbArcOffset.width,
                                y: orbInset + orbArcOffset.height)
        let reach = hypot(button.x - arcCentre.x, button.y - arcCentre.y)
        guard reach > 0 else { return [button] }
        // The middle of the quadrant, which is out from its centre in the same
        // direction the button went.
        let arcMid = CGPoint(
            x: arcCentre.x + orbArcRadius * (button.x - arcCentre.x) / reach,
            y: arcCentre.y + orbArcRadius * (button.y - arcCentre.y) / reach
        )
        return [arcMid, button]
    }

    /// Whether a point in stack space is on the settings handle.
    ///
    /// A circle around each of those points, rather than one box around the
    /// pair. The handle is a round thing in two places, and the bounding box of
    /// the two takes in a great deal of ground that is near neither — which is
    /// why the button used to appear well before the pointer reached the arc.
    func isOnOrbHandle(along: CGFloat, across: CGFloat, points: [CGPoint]? = nil) -> Bool {
        let radius = orbHotZone / 2
        return (points ?? orbHandlePoints).contains {
            hypot(along - $0.x, across - $0.y) <= radius
        }
    }

    /// Where the grip is, in stack space.
    var gripPoint: CGPoint { CGPoint(x: gripAlong, y: orbInset) }

    /// Whether a point in stack space is on the grip — a capsule's worth of
    /// ground round it, generous as the settings button's.
    func isOnGrip(along: CGFloat, across: CGFloat, point: CGPoint? = nil) -> Bool {
        guard showsHandles else { return false }
        let point = point ?? gripPoint
        return hypot(along - point.x, across - point.y) <= NotchLayout.gripHotZone / 2
    }


    /// Where the tooltip's tail tip sits, measured in from the bezel: just off
    /// the inner face of a shape that the extension has made deeper. A
    /// floating slab's inner face is the gap further in.
    var tooltipInset: CGFloat { tooltipInset(looseLayout: looseLayoutMetrics) }

    func tooltipInset(looseLayout: LooseLayoutMetrics) -> CGFloat {
        notchDrawnDepth(looseLayout: looseLayout) + edgeGap + NotchLayout.tailGap
    }

    /// How deep the notch body reaches on screen — the design-frame depth at
    /// the size it is actually drawn.
    ///
    /// Where the notch ends is where the tooltip begins, and the tooltip is not
    /// drawn at that size, so this is the seam between the two spaces rather
    /// than a measurement either of them owns.
    var notchDrawnDepth: CGFloat { notchDrawnDepth(looseLayout: looseLayoutMetrics) }

    func notchDrawnDepth(looseLayout: LooseLayoutMetrics) -> CGFloat {
        looseLayout.expandedDepth * sizeScale
    }

    /// The straight part of the shape, flares excluded.
    var bodyLength: CGFloat {
        NotchLayout.bodyLength(
            cellCount: snapshots.count, edge: edge, spacing: cellSpacing
        )
    }

    /// Distance along the stack to cell `index`'s ring centre, widening
    /// included so the readings stay in the middle of the bar.
    func ringCenter(index: Int, in wing: Wing? = nil, spacing: CGFloat? = nil) -> CGFloat {
        let wing = wing ?? cellWing(index: index)
        return cellsLeadIn(in: wing) + NotchLayout.ringDiameter / 2
            + CGFloat(index - wing.cellIndices.lowerBound)
                * (NotchLayout.cellAlong(for: edge) + (spacing ?? cellSpacing))
    }

    var cellSpacing: CGFloat { cellSpacing(cellCount: snapshots.count) }
    /// Centre-to-centre distance between cells, which is also the width of the
    /// band `cellIndex(along:)` treats as belonging to one.
    var cellPitch: CGFloat {
        NotchLayout.cellAlong(for: edge) + cellSpacing
    }

    private func cellSpacing(cellCount: Int, on edge: NotchEdge? = nil) -> CGFloat {
        let edge = edge ?? self.edge
        guard edge.isVertical, screenSize.height > 0, cellCount > 1 else {
            return NotchLayout.cellSpacing
        }
        // Extra model cells spend the gaps first. Reserve the cards actually
        // present; assuming four quota windows for every local model overflows laptops.
        let slack = NotchLayout.slack(for: edge,
            maxCardHeight: snapshots.isEmpty ? NotchLayout.maxCardHeight(sessionCap: 0)
                : contentCardHeight(sessionCap: 0),
            notchScale: sizeScale)
        let packed = NotchLayout.shapeLength(cellCount: cellCount, edge: edge,
                                             flare: flare, spacing: 0)
        return min(NotchLayout.cellSpacing,
                   max(0, ((screenSize.height - 2 * slack) / sizeScale - packed) / CGFloat(cellCount - 1)))
    }

    /// A provider with no activity source gets none, rather than borrowing
    /// somebody else's.
    func activity(for snapshot: ProviderSnapshot) -> ActivitySummary? {
        guard let model = snapshot.localModel else { return activity(for: snapshot.providerID) }
        if let local = localActivities[snapshot.id] {
            return ActivitySummary(sessions: [AgentSession(id: snapshot.id, name: local.label,
                detail: snapshot.displayName, state: .busy, waitingFor: nil, since: local.since)],
                queued: local.queued, note: local.note)
        }
        guard let since = thinkingModels[OllamaThinkingStream.modelKey(model.name)] else { return nil }
        return ActivitySummary(sessions: [AgentSession(id: snapshot.id, name: L10n.t("Thinking"),
            detail: snapshot.displayName, state: .busy, waitingFor: nil, since: since)])
    }

    func activity(for providerID: String) -> ActivitySummary? {
        ActivitySummary(sessions: sessions[providerID] ?? [])
    }

    var hoveredSnapshot: ProviderSnapshot? {
        guard let hoveredIndex, snapshots.indices.contains(hoveredIndex) else { return nil }
        return snapshots[hoveredIndex]
    }

    var shapeLength: CGFloat { shapeLength(cellCount: snapshots.count) }

    /// **The notch in the hand, as it would be on `edge`**, in screen points:
    /// how long and how deep, where along it each ring's centre is from its
    /// leading end, and how far in from the bezel. What it is drawn at as it
    /// goes round the screen's border in an ⌥-drag, on edges it is not on yet
    /// — side edges carry it longer and shallower than the top and bottom —
    /// so going round a corner it can turn from the one to the other.
    struct TravelSize {
        var length: CGFloat
        var depth: CGFloat
        var ringCenters: [CGFloat]
        var ringAcross: CGFloat
        /// How far down the stack a cell's middle is from its ring's: on a
        /// side edge its reading is under the ring *along* the stack.
        var cellShift: CGFloat
    }

    func travelSize(on edge: NotchEdge) -> TravelSize {
        let scale = barScale
        let count = snapshots.count
        let spacing = cellSpacing(cellCount: count, on: edge)
        let inset = edge == .top && looseHole != nil ? looseBodyInset : 0
        let depth = NotchLayout.bodyDepth(for: edge)
        return TravelSize(
            length: (NotchLayout.bodyLength(cellCount: count, edge: edge, spacing: spacing)
                     + 2 * flare) * scale,
            depth: (depth + inset) * scale,
            ringCenters: (0..<count).map {
                NotchLayout.ringCenter(index: $0, edge: edge, flare: flare, spacing: spacing) * scale
            },
            ringAcross: (inset + depth / 2) * scale,
            cellShift: edge.isVertical && showsCellReading
                ? (NotchLayout.cellExtent - NotchLayout.ringDiameter) / 2 * scale : 0)
    }

    // A single fixed window contains both independently clamped frames. Only
    // their origins along the bezel need translating into the common space.
    private struct HoverReservation {
        let size: CGSize
        let baseSlack: CGFloat
        let hoverSlack: CGFloat
        let wakeRect: CGRect
        let baseRect: CGRect
        let costRows: [Int]
        let readingWing: Wing?
    }
    private var reservation: HoverReservation?
    var readingWing: Wing? { reservation?.readingWing }
    var foldedWakeRect: CGRect? { reservation?.wakeRect }
    var baseHoverRect: CGRect? { isHoverSized ? reservation?.baseRect : nil }

    func reservedCostRows(at index: Int) -> Int {
        guard let rows = reservation?.costRows, rows.indices.contains(index) else { return 0 }
        return rows[index]
    }

    func reservePanel(on screen: ScreenDescribing, cellCount: Int?, dragging: Bool) -> CGRect {
        reservation = nil
        func measure() -> (frame: CGRect, slack: CGFloat) {
            let layout = looseLayoutMetrics
            let size = panelSize(cellCount: cellCount ?? snapshots.count, looseLayout: layout)
            let margin = slack(cellCount: snapshots.count, looseLayout: layout)
            let frame = NotchGeometry.panelFrame(
                for: screen, panelSize: size, edge: edge, alongOffset: presentationOffset,
                slack: margin,
                // The carried bar has to reach the corner before it turns.
                trailingExtent: dragging ? 0 : trailingExtent,
                leadingExtent: dragging ? 0 : leadingExtent,
                heldBar: holdsOffTheCutout ? plainBarLength : nil,
                joinsCutout: joinsCutout && !hoveringOverHousing)
            return (frame, margin)
        }
        guard hoverSize != nil, !dragging else { return measure().frame }
        defer { measuringHover = nil }
        measuringHover = true
        let hover = measure()
        measuringHover = false
        let base = measure()
        let frame = base.frame.union(hover.frame)
        func inset(_ rect: CGRect) -> CGFloat {
            edge.isVertical ? frame.maxY - rect.maxY : rect.minX - frame.minX
        }
        func local(_ rect: CGRect, in endpoint: CGRect) -> CGRect {
            rect.offsetBy(dx: endpoint.minX - frame.minX, dy: frame.maxY - endpoint.maxY)
        }
        let placement = NotchPlacement(edge: edge, panelSize: base.frame.size)
        let open = CursorGeometry(model: self, placement: placement, expanded: true)
        let wake = CursorGeometry(model: self, placement: placement, expanded: false).pillRect
        // The opposite percentage is attached to a physical wall even while
        // the surface moves. Reserve its original host in panel coordinates.
        var reading: Wing?
        if readsAcrossTheCutout {
            reading = open.readingWing
            reading?.lead += inset(base.frame)
        }
        reservation = HoverReservation(size: frame.size,
                                       baseSlack: base.slack + inset(base.frame),
                                       hoverSlack: hover.slack + inset(hover.frame),
                                       wakeRect: local(wake, in: base.frame),
                                       baseRect: local(open.liveRect(gripRevealed: false), in: base.frame),
                                       costRows: snapshots.map(costRows(for:)), readingWing: reading)
        return frame
    }

    var panelSize: CGSize { panelSize(cellCount: snapshots.count) }

    /// How stack space maps onto the panel right now.
    var placement: NotchPlacement { NotchPlacement(edge: edge, panelSize: panelSize) }

    /// Extra room for the loose bar and its physical folding target. The
    /// window stays centred on the expanded bar, so its padding must reach
    /// back to the hole even when a nudge separates their centres. Reserving
    /// this in both states lets the shape fold without a window-frame jump.
    private var looseTargetSlack: CGFloat {
        guard cutout == nil, let looseHole else { return 0 }
        return abs(presentationOffset) + max(0, (looseHole.width - plainBarLength) / 2)
    }

    /// Room at each end of the stack, for this edge.
    var slack: CGFloat { slack(cellCount: snapshots.count) }

    func slack(cellCount: Int, looseLayout: LooseLayoutMetrics? = nil) -> CGFloat {
        if let reservation { return presentingHover ? reservation.hoverSlack : reservation.baseSlack }
        return NotchLayout.slack(for: edge,
                          maxCardHeight: maxCardHeight(cellCount: cellCount, looseLayout: looseLayout),
                          notchScale: sizeScale) + looseTargetSlack
    }

    /// How many sessions a tooltip may list here before it has to summarise
    /// the rest — as many as this screen has room for.
    var sessionCap: Int { sessionCap(cellCount: snapshots.count) }

    private var hasTokenUsage: Bool {
        snapshots.contains { $0.tokenUsage != nil }
    }

    private var hasPlan: Bool {
        snapshots.contains { $0.plan != nil }
    }

    private var hasResetCredits: Bool {
        snapshots.contains(where: \.hasAvailableResetCredits)
    }

    func sessionCap(cellCount: Int, looseLayout: LooseLayoutMetrics? = nil) -> Int {
        guard screenSize != .zero else { return NotchLayout.defaultSessionCap }
        return NotchLayout.sessionsFitting(cardBudget: cardBudget(cellCount: cellCount,
                                                               looseLayout: looseLayout ?? looseLayoutMetrics),
                                           windowCount: NotchLayout.maxWindowCount,
                                           hasTokenUsage: hasTokenUsage,
                                           hasPlan: hasPlan,
                                           hasResetCredits: hasResetCredits)
    }

    /// Project rows a card may list: the ones the cost model has, capped at
    /// what the section draws.
    func costRows(for snapshot: ProviderSnapshot) -> Int {
        CostSection.rowCount(for: snapshot)
    }

    private func contentCardHeight(sessionCap: Int) -> CGFloat {
        #if DEBUG
        cardHeightEvaluationCount += 1
        #endif
        return snapshots.map { snapshot in
            if snapshot.id == TasksProvider.providerID { return TasksCard.height() }
            return NotchLayout.cardHeight(windowCount: snapshot.windows.count,
                groupCount: Set(snapshot.windows.compactMap(\.group)).count,
                moneyWindowCount: snapshot.windows.filter { $0.money != nil }.count,
                moneyResetCount: snapshot.windows.filter { $0.money != nil && $0.resetsAt != nil }.count,
                moneyProjectionCount: snapshot.windows.filter { $0.money != nil && $0.usageProjection(now: now) != nil }.count,
                usageDetailGroupCount: snapshot.usageDetail?.visibleGroups.count ?? 0,
                sessionCount: snapshot.localModel == nil ? sessionCap + 1 : 0,
                sessionCap: sessionCap,
                statusMessage: snapshot.statusMessage,
                blockMessage: snapshot.block?.summary(now: now),
                hasTokenUsage: snapshot.tokenUsage != nil,
                hasPlan: snapshot.plan != nil,
                hasResetCredits: snapshot.hasAvailableResetCredits,
                localModelName: snapshot.localModel?.name,
                showsLocalPerformance: snapshot.showsLocalPerformance,
                localLedgerRows: snapshot.localLedgerRowCount,
                compactRowCount: snapshot.compactRowCount,
                showsDeepSeekPricing: deepSeekPricingEnabled,
                costRows: costRows(for: snapshot))
        }.max() ?? 0
    }

    func maxCardHeight(cellCount: Int, looseLayout: LooseLayoutMetrics? = nil) -> CGFloat {
        let cap = sessionCap(cellCount: cellCount, looseLayout: looseLayout)
        return snapshots.isEmpty
            ? NotchLayout.maxCardHeight(sessionCap: cap, hasTokenUsage: hasTokenUsage, hasPlan: hasPlan,
                                        hasResetCredits: hasResetCredits)
            : contentCardHeight(sessionCap: cap)
    }

    /// How tall the tallest card may be before the panel runs off the screen.
    ///
    /// Which way it runs out differs by orientation, because the card's height
    /// is spent on a different axis: along a side edge it is spent *along* the
    /// stack, half of it past each end, so the stack itself takes its share
    /// first. Along a horizontal edge the card hangs *inward* instead, and what
    /// it competes with is the depth already spent on the notch body and tail.
    /// The screen is measured in real points, and everything it is compared
    /// against here is unscaled. Dividing brings the screen into the same space
    /// rather than scaling the four constants below it: at `large` a card sized
    /// against the raw height would be drawn a quarter taller than it was
    /// budgeted for, and run off the bottom of a small display.
    private func cardBudget(cellCount: Int, looseLayout: LooseLayoutMetrics) -> CGFloat {
        if edge.isVertical {
            return screenSize.height / sizeScale
                - shapeLength(cellCount: cellCount)
                - 2 * NotchLayout.cardCorner
        }
        return screenSize.height / sizeScale
            - looseLayout.expandedDepth
            - edgeGap / sizeScale
            - NotchLayout.tailLength
            - NotchLayout.tailGap
    }

    /// The drawn extent of the notch body right now, along the stack.
    var notchLength: CGFloat {
        if isExpanded { return shapeLength }
        return restingLength
    }

    /// And across it. Merged into the hole this is the hole's own depth in both
    /// states — see `mergedScale`.
    ///
    /// Growing out of the hole, open, it is the band the hole takes plus the
    /// body below it, sharing the band's top margin; folded it is the hole itself.
    var notchDepth: CGFloat { notchDepth(looseLayout: looseLayoutMetrics) }

    func notchDepth(looseLayout: LooseLayoutMetrics) -> CGFloat {
        if mergesWithCutout { return contentDepth }
        return isExpanded ? looseLayout.expandedDepth : restingDepth(looseLayout: looseLayout)
    }

    /// What the notch folds away to, whether or not it is open right now —
    /// the hit region has to know that while the notch is still open.
    ///
    /// The same pill on every edge — except at the display's own hole, where
    /// it is **the hole itself**, whether or not the notch merges into it.
    ///
    /// Merged, both copies draw themselves all the way back into the hole they
    /// came out of and nothing is drawn beside it. It used to keep a pill's
    /// length out either side, as a ledge to say the app was there. Folded,
    /// that is the one thing it must not say: it read as a notch wider than the
    /// machine's, there all day for nothing, and the hole is already the target
    /// that wakes it — see `joinedWakeAlong`.
    ///
    /// Growing out of the hole instead, the bar folds back up into it and
    /// stops at exactly the hole's outline: a pill of its own would hang below
    /// the hardware as a separate tab, which is the seam the top edge exists to
    /// avoid. So the two settings differ only in what unfolds — copies either
    /// side of the hole, or one bar below it — and folded, both are the Mac's
    /// own notch at exactly its own size.
    var restingLength: CGFloat {
        if mergesWithCutout { return 0 }
        if let looseHole { return looseHole.width / max(sizeScale, 0.0001) }
        return NotchLayout.pillHeight
    }
    var restingDepth: CGFloat { restingDepth(looseLayout: looseLayoutMetrics) }

    func restingDepth(looseLayout: LooseLayoutMetrics) -> CGFloat {
        if mergesWithCutout { return contentDepth }
        return looseHole == nil ? NotchLayout.pillWidth : looseLayout.band
    }

    /// What wakes the folded notch, in panel points: the resting shape and a
    /// band around it, or the resting shape alone.
    ///
    /// The band is for the pill. A 10pt sliver on a screen edge is a fiddly
    /// target, and the only cost of surrounding it is that it opens a little
    /// eagerly. Joined to the hardware notch the band is a different matter:
    /// the notch is already a generous target, and a band around it reached
    /// 34pt *below* the menu bar — across the title bar of a window tiled
    /// against the centre of the screen, whose close, minimise and zoom
    /// buttons then opened the notch on approach and disappeared under it.
    var wakeLength: CGFloat { max(restingLength * sizeScale, wakeBand) }
    var wakeDepth: CGFloat { wakeDepth(looseLayout: looseLayoutMetrics) }

    func wakeDepth(looseLayout: LooseLayoutMetrics) -> CGFloat {
        restingDepth(looseLayout: looseLayout) * sizeScale + edgeGap + (mergesWithCutout || looseHole != nil ? 0 : wakeBand)
    }
    private var wakeBand: CGFloat { NotchLayout.pillHotZone }

    /// The drawn size of the notch body, in panel axes.
    var notchSize: CGSize {
        NotchPlacement.panelSize(edge: edge, length: notchLength, depth: notchDepth)
    }

    /// Sized from an explicit count rather than from `snapshots`.
    ///
    /// `@Published` notifies its subscribers in `willSet`, so a sink reacting to
    /// a change in the provider list still sees the *old* array if it reads the
    /// model back. Taking the count as an argument is the only way to be sure
    /// the panel is sized for the list that caused the change.
    func shapeLength(cellCount: Int) -> CGFloat {
        if mergesWithCutout && cellCount > 0 {
            let leftCount = leftCellCount(of: cellCount)
            let indices = cellCount == 1 ? 0..<1 : (carriedOnTheLeft ? 0..<leftCount : leftCount..<cellCount)
            return mergedWingLength(indices, onTheLeft: carriedOnTheLeft)
        }
        return NotchLayout.bodyLength(cellCount: cellCount, edge: edge,
                               spacing: cellSpacing(cellCount: cellCount))
            + leadAllowance + endAllowance
    }

    /// The panel as it lands on screen, size choice included.
    ///
    /// Two spaces, added rather than multiplied together: the notch is drawn at
    /// `sizeScale`, and the tooltip is drawn at one size whatever the notch is
    /// set to — its text has a legible size of its own, and shrinking the
    /// reading you opened the notch to read is the opposite of the point.
    ///
    /// So the notch's share scales and the card's share does not. Scaling the
    /// whole panel instead left the card cropped at the small end, where the
    /// panel had shrunk around a card that had not.
    func panelSize(cellCount: Int, looseLayout: LooseLayoutMetrics? = nil) -> CGSize {
        if let reservation { return reservation.size }
        let looseLayout = looseLayout ?? looseLayoutMetrics
        let card = maxCardHeight(cellCount: cellCount, looseLayout: looseLayout)
        return NotchPlacement.panelSize(
            edge: edge,
            length: cutoutSpan(cellCount: cellCount)
                + 2 * (NotchLayout.slack(for: edge, maxCardHeight: card, notchScale: sizeScale)
                       + looseTargetSlack),
            depth: notchDrawnDepth(looseLayout: looseLayout) + edgeGap
                + NotchLayout.tooltipDepth(for: edge, maxCardHeight: card)
        )
    }
}
