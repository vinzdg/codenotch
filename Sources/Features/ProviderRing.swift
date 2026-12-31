import AppKit
import SwiftUI

/// The ring around a provider glyph: a grey track with a coloured arc that
/// starts at 12 o'clock and sweeps clockwise by the fraction used — or by
/// what is left, when the notch is set that way.
///
/// When that provider is doing something right now, a second indicator appears
/// *inside* the ring, in the gap between the glyph and the track. While it is
/// working, the "Working indicator" setting (`BusyIndicatorStyle`) picks how:
/// a thin white arc that spins there (the default), or a filled disc in the
/// provider's brand colour breathing under the glyph (`BusyWave`). Waiting
/// (amber) and just finished (green) are always a thin pulsing ring at that
/// radius. Every one of them sits at a different radius and weight than the
/// usage arc, so it reads as a separate fact rather than as the usage number
/// moving.
struct ProviderRing: View {
    /// Nil when the provider reports what is left but never says out of what —
    /// there is no arc to draw, and inventing one would be a lie in a shape.
    let usedFraction: Double?
    let glyph: ProviderGlyph
    var providerID: String? = nil
    var customIconFilename: String? = nil
    /// Whether the arcs sweep by what is left rather than what is spent.
    /// Only the sweep flips: the bands still judge by what is spent, so a
    /// nearly empty ring still reads red — that is what almost-out means.
    var showsRemaining: Bool = false
    var isStale: Bool = false
    /// Blocked right now. Shown as spent whatever the arc says, because that is
    /// what it means for you — a ring reading 16% while the account is paused
    /// is technically true and practically a lie.
    var isBlocked: Bool = false
    /// The week is spent, shutting the headline with it. Always arrives with
    /// `isBlocked`, which still dims the glyph. Whether the rings shut for it
    /// is `showsShutRings`, not this.
    var weeklyExhausted: Bool = false
    /// Whether a spent window shuts the rings. Mirrors the Appearance
    /// setting; off, every ring keeps its own window's colour.
    var shutRingsWhenSpent: Bool = true
    var activity: ActivitySummary?
    /// A fetch this cell asked for, in flight.
    var isRefreshing: Bool = false
    var localPerformance: LocalModelPerformance?
    /// A local model's arc: how full its context was on the last request. Nil
    /// draws the whole ring, which is what a runtime that does not say gets.
    var localContextFraction: Double?
    /// The weekly limit, when the provider has one. Nil is the ordinary case
    /// for a provider with a single window, and draws nothing.
    var weeklyFraction: Double?
    /// Where the user asked for it, if at all.
    var weeklyRing: WeeklyRing = .off
    /// A colour of the provider's own for the arc, when the reading is not a
    /// share of a limit: a focus block runs violet whatever its progress.
    var tint: Color? = nil
    var bandOverride: UsageBand? = nil
    /// The expected pace marker fraction (0...1) along the progress arc,
    /// derived from elapsed time in the reset window.
    var paceMarkerFraction: Double? = nil
    var weeklyPaceMarkerFraction: Double? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.codenotchReduceTransparency) private var reduceTransparency
    @Environment(\.usageWatchLimit) private var watchLimit
    @Environment(\.usageCriticalLimit) private var criticalLimit
    @Environment(\.colorTransitionStyle) private var colorTransitionStyle
    @AppStorage(Preferences.codexLogoKey) private var codexLogo = CodexLogo.openai
    @Environment(\.codenotchAccentColor) private var accentColor
    @Environment(\.weeklyRingDashed) private var weeklyRingDashed
    @Environment(\.busyIndicatorStyle) private var busyIndicatorStyle
    @State private var spin: Double = 0

    private var band: UsageBand {
        guard !isBlocked else { return .exhausted }
        if let bandOverride { return bandOverride }
        return UsageBand.band(for: usedFraction ?? 0, watchLimit: watchLimit, criticalLimit: criticalLimit)
    }
    /// The fraction the headline arc draws. Nil stays nil — the
    /// `usedFraction != nil` gate below keeps meaning "there is a
    /// denominator", in either mode.
    private var displayFraction: Double? {
        usedFraction.map { Percent.metered($0, showingRemaining: showsRemaining) }
    }
    private var sweep: CGFloat { CGFloat(min(max(displayFraction ?? 0, 0), 1)) }
    private var localSweep: CGFloat { Self.localSweep(for: localContextFraction) }
    /// The floor is a drawing decision only — the number under the ring and in
    /// the card stays true.
    static func localSweep(for contextFraction: Double?) -> CGFloat {
        guard let contextFraction else { return 1 }
        return max(NotchLayout.localArcMinimumSweep, CGFloat(min(max(contextFraction, 0), 1)))
    }
    private var primaryColor: Color {
        if isStale { return Palette.textSecondary }
        if let tint { return tint }
        return band.color(accent: accentColor)
    }

    /// The ring's actual stroke colour: a continuous ramp when that style is chosen, falling
    /// back to the discrete `band.color(accent:)` in hard-step mode and everywhere `band` itself
    /// special-cases — blocked (no fraction is meaningful once a limit is spent) and an explicit
    /// override from the caller (a deliberate discrete choice, not a reading to interpolate).
    /// Both rings shut when either window is spent — the week's block, or a
    /// headline fraction at the limit with no block to say it. A spent 5-hour
    /// beside a healthy week shuts like the reverse: right now nothing on
    /// either arc is usable, however green one of them reads alone.
    var showsShutRings: Bool {
        shutRingsWhenSpent && (weeklyExhausted || (usedFraction ?? 0) >= 1)
    }

    /// The shutdown colour: dark grey where the meters read what is left —
    /// grey says "this tells you nothing usable" — and the red 100% earns
    /// where they read what is spent, even where the arc's own window is
    /// healthy.
    private var shutRingColor: Color {
        if showsRemaining { return Palette.textSecondary }
        guard colorTransitionStyle == .ramp else { return UsageBand.exhausted.color(accent: accentColor) }
        return UsageBand.rampColor(for: 1, watchLimit: watchLimit, accent: accentColor)
    }

    static func primaryStrokeColor(
        usedFraction: Double?,
        isBlocked: Bool,
        weeklyExhausted: Bool,
        shutRingsWhenSpent: Bool,
        showsRemaining: Bool,
        tint: Color?,
        bandOverride: UsageBand?,
        watchLimit: Double,
        criticalLimit: Double,
        colorTransitionStyle: ColorTransitionStyle,
        accentColor: Color
    ) -> Color {
        if let tint { return tint }
        let showsShut = shutRingsWhenSpent && (weeklyExhausted || (usedFraction ?? 0) >= 1)
        if showsShut {
            if showsRemaining { return Palette.textSecondary }
            guard colorTransitionStyle == .ramp else { return UsageBand.exhausted.color(accent: accentColor) }
            return UsageBand.rampColor(for: 1, watchLimit: watchLimit, accent: accentColor)
        }
        let band: UsageBand = {
            guard !isBlocked else { return .exhausted }
            if let bandOverride { return bandOverride }
            return UsageBand.band(for: usedFraction ?? 0, watchLimit: watchLimit, criticalLimit: criticalLimit)
        }()
        guard !isBlocked, bandOverride == nil, colorTransitionStyle == .ramp else {
            return band.color(accent: accentColor)
        }
        return UsageBand.rampColor(for: usedFraction ?? 0, watchLimit: watchLimit, accent: accentColor)
    }

    private var primaryRingColor: Color {
        Self.primaryStrokeColor(
            usedFraction: usedFraction,
            isBlocked: isBlocked,
            weeklyExhausted: weeklyExhausted,
            shutRingsWhenSpent: shutRingsWhenSpent,
            showsRemaining: showsRemaining,
            tint: nil,
            bandOverride: bandOverride,
            watchLimit: watchLimit,
            criticalLimit: criticalLimit,
            colorTransitionStyle: colorTransitionStyle,
            accentColor: accentColor
        )
    }

    private var weeklyBand: UsageBand {
        isBlocked ? .exhausted : UsageBand.band(for: weeklyFraction ?? 0, watchLimit: watchLimit, criticalLimit: criticalLimit)
    }
    private var displayWeeklyFraction: Double? {
        weeklyFraction.map { Percent.metered($0, showingRemaining: showsRemaining) }
    }
    private var weeklySweep: CGFloat { CGFloat(min(max(displayWeeklyFraction ?? 0, 0), 1)) }
    /// Same fallback rule as `primaryRingColor`, minus `bandOverride` — the weekly ring has none.
    private var weeklyRingColor: Color {
        if showsShutRings { return shutRingColor }
        guard !isBlocked, colorTransitionStyle == .ramp else { return weeklyBand.color(accent: accentColor) }
        return UsageBand.rampColor(for: weeklyFraction ?? 0, watchLimit: watchLimit, accent: accentColor)
    }

    /// Inside, the weekly ring and the working indicator want the same band —
    /// 1.03pt apart, one of them moving. Rather than shave both until neither
    /// is legible, the transient one wins: while a provider is working that is
    /// the more urgent fact, and the week is still a hover away. Outside there
    /// is no contest, so nothing is given up there.
    private var isWorking: Bool {
        weeklyRing == .inside && activity != nil && activity?.state != .idle
    }

    @ViewBuilder private var busyWave: some View {
        if busyIndicatorStyle == .breath, let activity, activity.state == .working {
            BusyWave(color: glyph.drawn(for: providerID, codexLogo: codexLogo).brandColor,
                     outerRadius: NotchLayout.activityDiameter / 2 + NotchLayout.activityStroke / 2,
                     animates: !reduceMotion,
                     queued: activity.queued > 0)
                .frame(width: NotchLayout.ringDiameter, height: NotchLayout.ringDiameter)
        } else {
            EmptyView()
        }
    }

    var body: some View {
        ZStack {
            // Under the group that dims a stale reading, and so under the
            // glyph too: whether an agent is working is known first-hand and
            // never stale, the same reason the spinning arc sits outside that
            // group.
            busyWave

            // Dimming applies to the usage reading only. Whether Claude is
            // working right now is known first-hand and stays at full strength
            // even when the percentage behind it has gone stale.
            ZStack {
                Circle()
                    .strokeBorder(Palette.ringTrack, lineWidth: NotchLayout.trackStroke)

                if localPerformance != nil || localContextFraction != nil {
                    // Two facts on one ring: the arc is the context filling up,
                    // the colour is the last response's speed. Inset by half the
                    // stroke so a full arc lands exactly where the solid
                    // `strokeBorder` ring used to, and a runtime with no context
                    // reading looks as it always did. Grey until a speed exists:
                    // the quota colours would say something a local model has
                    // no quota to mean.
                    Circle()
                        .inset(by: NotchLayout.progressStroke / 2)
                        .trim(from: 0, to: localSweep)
                        .stroke(
                            localPerformance?.band.color ?? Palette.textSecondary,
                            style: StrokeStyle(lineWidth: NotchLayout.progressStroke, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .animation(NotchMotion.reading, value: localSweep)
                        .animation(NotchMotion.reading, value: localPerformance?.band)
                } else if usedFraction != nil {
                    Circle()
                        .inset(by: NotchLayout.trackStroke / 2)
                        .trim(from: 0, to: sweep)
                        .stroke(
                            tint ?? primaryRingColor,
                            style: StrokeStyle(lineWidth: NotchLayout.progressStroke, lineCap: .round)
                        )
                        // Refreshing spins the reading itself rather than
                        // overlaying a separate spinner: the thing being
                        // refetched is the thing that should move, and a second
                        // arc on the same track only competes with it.
                        .rotationEffect(.degrees(-90 + spin))
                        // A ring that snaps to a new value reads as a glitch; one
                        // that sweeps reads as a measurement being taken.
                        .animation(NotchMotion.reading, value: sweep)
                        .animation(NotchMotion.reading, value: band)

                    if let marker = paceMarkerFraction, !isRefreshing {
                        RingPaceMarker(position: marker)
                    }
                }

                // The weekly limit, when there is one and it has been asked
                // for. Same start and direction as the headline arc, so the
                // two are read the same way round; thinner and at its own
                // radius, so which is which never has to be worked out.
                //
                // It carries its own band colour rather than borrowing the
                // headline's: a session at 12% beside a week at 91% is exactly
                // the case this exists for, and painting them the same colour
                // would hide it. Held slightly back in opacity so the headline
                // stays the one the eye lands on first.
                if let radius = weeklyRing.radius, weeklyFraction != nil, !isWorking {
                    let inset = NotchLayout.ringDiameter / 2 - radius

                    // A track of its own, for the same reason the headline has
                    // one: a week nobody has spent yet draws an arc of zero
                    // length, and without something behind it that is
                    // indistinguishable from the feature being broken. Codex
                    // opened its week at 0% and read as missing.
                    Circle()
                        .inset(by: inset)
                        .stroke(Palette.ringTrack,
                                style: StrokeStyle(lineWidth: NotchLayout.weeklyRingStroke,
                                                   dash: weeklyRingDashed ? [4, 2] : []))
                        .opacity(reduceTransparency ? 1 : 0.7)

                    Circle()
                        .inset(by: inset)
                        .trim(from: 0, to: weeklySweep)
                        .stroke(
                            weeklyRingColor,
                            style: StrokeStyle(lineWidth: NotchLayout.weeklyRingStroke,
                                               lineCap: weeklyRingDashed ? .butt : .round,
                                               dash: weeklyRingDashed ? [4, 2] : [])
                        )
                        .opacity(reduceTransparency ? 1 : 0.8)
                        .rotationEffect(.degrees(-90))
                        .animation(NotchMotion.reading, value: weeklySweep)
                        .animation(NotchMotion.reading, value: weeklyBand)

                    if let weeklyMarker = weeklyPaceMarkerFraction, !isRefreshing {
                        RingPaceMarker(position: weeklyMarker,
                                       radius: radius,
                                       length: RingPaceMarker.weeklyLength,
                                       width: RingPaceMarker.weeklyWidth)
                    }
                }

                ProviderGlyphView(glyph: glyph, providerID: providerID, customIconFilename: customIconFilename)
                    .foregroundStyle(Palette.textPrimary)
                    // A spent limit dims its glyph so the ring reads as "waiting".
                    // Under reduce-transparency, boost opacity so it stays legible without low alpha.
                    .opacity(band == .exhausted ? (reduceTransparency ? 0.7 : 0.35) : 1)
            }
            .opacity(isStale ? (reduceTransparency ? 0.75 : 0.45) : 1)

            if let activity, activity.state != .idle {
                ActivityArc(summary: activity)
            }
        }
        .frame(width: NotchLayout.ringDiameter, height: NotchLayout.ringDiameter)
        // Pressed in while it works, and released when the answer lands. The
        // ring is the button, so the ring is what should feel pressed.
        .scaleEffect(isRefreshing ? 0.93 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.62), value: isRefreshing)
        .onChange(of: isRefreshing) { _, refreshing in
            guard refreshing, !reduceMotion else { return }
            // Exactly one turn, and it stops by itself.
            //
            // The obvious spelling is a `repeatForever` linear spin started on
            // the way in and cancelled on the way out — but `repeatForever` does
            // not stop when you set the value back, and if the value you set is
            // the one it is already animating toward, nothing changes and it
            // simply keeps going. The ring then spins for ever after a refresh
            // that finished half a second in.
            //
            // A single finite turn has no cancellation problem at all: 360° is
            // the same angle as 0°, so it lands exactly where the reading
            // belongs. It eases out, so it settles rather than stopping dead.
            withAnimation(.timingCurve(0.32, 0, 0.14, 1, duration: 0.95)) {
                spin += 360
            }
        }
    }
}

/// The inner indicator: a short arc that spins while work is happening, and a
/// full pulsing ring when something is blocked waiting on you or has just
/// finished. With the breathing disc chosen as the working indicator, working
/// draws nothing here: `ProviderRing` draws `BusyWave` under the glyph instead,
/// and two moving things for one fact would only compete.
private struct ActivityArc: View {
    let summary: ActivitySummary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.codenotchReduceTransparency) private var reduceTransparency
    @Environment(\.busyIndicatorStyle) private var busyIndicatorStyle
    @State private var pulsing = false

    /// How much of the circle the moving arc covers.
    private let arcFraction: CGFloat = 0.25

    private var inset: CGFloat {
        (NotchLayout.ringDiameter - NotchLayout.activityDiameter) / 2
    }

    var body: some View {
        Group {
            switch summary.state {
            case .working:
                if busyIndicatorStyle == .arc { spinner } else { EmptyView() }
            case .waiting, .success: pulse
            case .idle:    EmptyView()
            }
        }
        .frame(width: NotchLayout.ringDiameter, height: NotchLayout.ringDiameter)
    }

    /// Dots are a line of things: with requests queued behind the running one
    /// the arc becomes a ring of them, still turning, so a backed-up model is
    /// told apart from a busy one at a glance.
    private var queued: Bool { summary.queued > 0 }

    /// Turned by Core Animation, not by SwiftUI.
    ///
    /// A `repeatForever` rotation re-runs the hosting view's layout on every
    /// frame, and the notch is one hosting view: while any session was working
    /// that alone kept the app near 4% of a core, which is most of the time
    /// for anyone who leaves Claude Code running. A layer animation is carried
    /// out by the render server and costs the app nothing between frames.
    private var spinner: some View {
        SpinningArc(
            color: summary.color,
            arcFraction: queued ? 1 : arcFraction,
            dashed: queued,
            inset: inset,
            turns: !reduceMotion
        )
    }

    private var pulse: some View {
        Circle()
            .inset(by: inset)
            .stroke(summary.color, lineWidth: NotchLayout.activityStroke)
            .opacity(pulsing ? (reduceTransparency ? 0.65 : 0.3) : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }
            .onDisappear { pulsing = false }
    }
}

struct ProviderCell: View {
    let snapshot: ProviderSnapshot
    var activity: ActivitySummary?
    var isRefreshing: Bool = false
    var weeklyRing: WeeklyRing = .off
    /// Whether the reading adds the weekly ring's percentage, as "30%/70%".
    var showsWeeklyReading: Bool = false
    /// Whether the percentage is drawn under the ring.
    ///
    /// Off where the cell sits in a menu-bar strip beside the hardware notch:
    /// the strip is the menu bar's height, which one ring already fills, and a
    /// second line would be drawn in the bezel. The reading is still a hover
    /// away in the card.
    var showsReading: Bool = true

    /// Whether the cell reads what is left rather than what is spent: the
    /// figure under the ring and the arcs' sweep. The bands still judge by
    /// what is spent — colour answers how bad, sweep answers how much.
    var showsRemaining: Bool = false
    /// Whether a spent window shuts the rings: both arcs say shut rather
    /// than their own window's colour. Mirrors the Appearance setting.
    var shutRingsWhenSpent: Bool = true
    /// Whether the three-pill usage window cadence indicator is shown under
    /// multi-cadence providers. Mirrors the Settings toggle (off by default).
    var showsUsageCadence: Bool = false
    var showsUsagePace: Bool? = nil
    var now: Date = Date()

    @AppStorage(Preferences.showUsagePaceKey) private var showUsagePace = false
    @Environment(\.usageWatchLimit) private var watchLimit
    @Environment(\.usageCriticalLimit) private var criticalLimit
    @Environment(\.colorTransitionStyle) private var colorTransitionStyle
    @Environment(\.codenotchAccentColor) private var accentColor

    private var effectiveShowsUsagePace: Bool { showsUsagePace ?? showUsagePace }

    var displayedCadence: UsageCadence? {
        showsUsageCadence ? snapshot.displayedCadence : nil
    }

    private var cadenceColor: Color {
        ProviderRing.primaryStrokeColor(
            usedFraction: snapshot.localModel == nil && snapshot.hasReading ? snapshot.ringFraction : nil,
            isBlocked: snapshot.block != nil,
            weeklyExhausted: isWeeklyExhausted,
            shutRingsWhenSpent: shutRingsWhenSpent,
            showsRemaining: showsRemaining,
            tint: snapshot.headlineID == "focus" ? TaskColors.violet : nil,
            bandOverride: snapshot.bandOverride,
            watchLimit: watchLimit,
            criticalLimit: criticalLimit,
            colorTransitionStyle: colorTransitionStyle,
            accentColor: accentColor
        )
    }

    var headlinePaceMarker: Double? {
        guard effectiveShowsUsagePace, snapshot.localModel == nil, snapshot.hasReading else { return nil }
        return snapshot.headline?.paceMarkerFraction(now: now, showingRemaining: showsRemaining)
    }

    var weeklyPaceMarker: Double? {
        guard effectiveShowsUsagePace, weeklyRing != .off, snapshot.hasReading else { return nil }
        return snapshot.weeklyLimitWindow?.paceMarkerFraction(now: now, showingRemaining: showsRemaining)
    }

    private var reading: ProviderReading {
        ProviderReading(snapshot: snapshot, weeklyRing: weeklyRing,
                        showsWeeklyReading: showsWeeklyReading,
                        showsRemaining: showsRemaining)
    }

    private var readingText: String { reading.text }

    /// The week is spent, shutting the headline with it even where it shows
    /// room. The ring reads this off the block the store attached — a pause
    /// the provider reported itself is not this.
    var isWeeklyExhausted: Bool {
        snapshot.block?.isWeeklyExhaustion == true
    }

    var body: some View {
        VStack(spacing: NotchLayout.ringLabelGap) {
            ProviderRing(
                usedFraction: snapshot.localModel == nil && snapshot.hasReading ? snapshot.ringFraction : nil,
                glyph: snapshot.glyph,
                providerID: snapshot.id,
                customIconFilename: snapshot.customIconFilename,
                showsRemaining: showsRemaining,
                isStale: snapshot.status.isStale || !snapshot.hasReading,
                isBlocked: snapshot.block != nil,
                weeklyExhausted: isWeeklyExhausted,
                shutRingsWhenSpent: shutRingsWhenSpent,
                activity: activity,
                isRefreshing: isRefreshing,
                localPerformance: snapshot.localPerformance,
                localContextFraction: snapshot.localContextFraction,
                weeklyFraction: snapshot.hasReading ? snapshot.weeklyFraction : nil,
                weeklyRing: weeklyRing,
                tint: snapshot.headlineID == "focus" ? TaskColors.violet : nil,
                bandOverride: snapshot.bandOverride,
                paceMarkerFraction: headlinePaceMarker,
                weeklyPaceMarkerFraction: weeklyPaceMarker
            )
            if showsReading { reading }
        }
        .overlay(alignment: .bottom) {
            if let cadence = displayedCadence {
                UsageCadencePills(
                    active: cadence,
                    color: cadenceColor,
                    isStale: snapshot.status.isStale || !snapshot.hasReading
                )
                .offset(y: NotchLayout.cadencePillGap + NotchLayout.cadencePillHeight)
            }
        }
        .frame(height: NotchLayout.cellExtent)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// Everything the cell says, as one sentence for VoiceOver and the tests.
    var accessibilityText: String {
        snapshot.localModel.map {
            "\($0.brand.map { "\($0.displayName), " } ?? "")\($0.name), \(snapshot.displayName) local, \(snapshot.showsLocalPerformance ? (snapshot.localPerformance.map { "Last generation speed \($0.speedText), \($0.band.label)" } ?? "Speed not measured") : "Loaded"), \($0.detail)\(localActivityText)\(localLedgerText)"
        } ?? "\(snapshot.displayName), \(readingText)"
    }

    /// What the model is doing, the way the tooltip's header says it.
    private var localActivityText: String {
        guard let activity, activity.state == .working else { return "" }
        let phase = activity.sessions.first?.name ?? "Working"
        return activity.queued > 0 ? ", \(phase), \(activity.queued) queued" : ", \(phase)"
    }

    private var localLedgerText: String {
        guard let ledger = snapshot.localLedger else { return "" }
        let context = snapshot.localContextFraction.map { ", Context \(Percent.text(for: $0))% full" } ?? ""
        return "\(context), Tokens today \(ledger.tokensTodayText), \(ledger.requestsTodayText) requests"
    }
}

/// Three tiny pill-shaped icons in a row — left = 5-hour window, center = week,
/// right = month. Only the active cadence is filled; the other two stay as
/// subtle outlines in the same colour as the ring.
struct UsageCadencePills: View {
    let active: UsageCadence
    let color: Color
    var isStale: Bool = false

    @Environment(\.codenotchReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: NotchLayout.cadencePillSpacing) {
            ForEach(UsageCadence.allCases, id: \.self) { cadence in
                if cadence == active {
                    Capsule()
                        .fill(color)
                        .frame(width: NotchLayout.cadencePillWidth, height: NotchLayout.cadencePillHeight)
                } else {
                    Capsule()
                        .strokeBorder(color.opacity(reduceTransparency ? 0.65 : 0.45),
                                      lineWidth: NotchLayout.cadencePillStroke)
                        .frame(width: NotchLayout.cadencePillWidth, height: NotchLayout.cadencePillHeight)
                }
            }
        }
        .opacity(isStale ? (reduceTransparency ? 0.75 : 0.45) : 1)
        .allowsHitTesting(false)
    }
}

/// Angle (in degrees) for a marker on a circular progress ring, starting at 12 o'clock and sweeping clockwise.
func ringPaceMarkerAngle(position: Double) -> Double {
    position * 360
}

/// The tick on a circular progress ring marking the share of the cycle elapsed —
/// where the arc *should* be, so a glance says whether the burn is ahead of the
/// clock (deficit) or behind it (reserve).
struct RingPaceMarker: View {
    /// 0...1 from the top (12 o'clock), sweeping clockwise — see `LimitWindow.paceMarkerFraction`.
    let position: Double
    var radius: CGFloat = (NotchLayout.ringDiameter - NotchLayout.trackStroke) / 2
    var length: CGFloat = Self.headlineLength
    var width: CGFloat = Design.px(2)
    var edge: CGFloat = Self.edge

    /// The main ring's tick, edge and all, spans the track and stops there.
    /// Any longer, it met the outside weekly ring's tick whenever the two
    /// windows stood at the same point of their cycles, and the two read as
    /// one mark.
    static let headlineLength = NotchLayout.trackStroke - 2 * edge
    /// The weekly ring's tick: thinner and shorter, for the thinner ring.
    static let weeklyLength = NotchLayout.weeklyRingStroke + Design.px(2)
    static let weeklyWidth = Design.px(1.5)
    /// Half the bar's edge, on both rings. A full point made the weekly tick
    /// wider than the weekly ring itself and, inside the main ring, reached
    /// into the glyph's box; half a point is still one device pixel of edge on
    /// a Retina screen.
    static let edge: CGFloat = 0.5

    var body: some View {
        PaceTick(width: width, length: length, edge: edge)
            .offset(y: -radius)
            .frame(width: NotchLayout.ringDiameter, height: NotchLayout.ringDiameter)
            .rotationEffect(.degrees(ringPaceMarkerAngle(position: position)))
            .animation(NotchMotion.reading, value: position)
    }
}

/// The pace tick itself, on a bar or a ring: the primary ink with an edge of
/// the opposite ink around it, 1pt on a bar and half that on a ring. The
/// ink alone vanishes on the light fills — white is about 1.1:1 on the watch
/// yellow and 1.3:1 on the ample green — and the edge is what reads there. On
/// the card's own background the edge melts into it and the tick's ends carry
/// the contrast, which is why the ink stays the card's rather than switching
/// with the fill: black ends would vanish on a black card. Laid out at the
/// tick's own size, so the edge does not move it.
///
/// Its width is drawn in whole device pixels (`Design.devicePixels`). The
/// design's widths are fractions of a pixel — `Design.px(2)` is 1.5 on a
/// Retina screen — and the renderer snaps a stroke's edges to the pixel
/// grid, so the tick drew 1 or 2 pixels wide by where it stood: a bar's
/// changed width as it moved, and how wide a ring's came out depended on
/// where the ring sat, not on its angle. The edges are snapped before the ring's
/// rotation and any scale after layout (the notch's size choice, the Dock
/// chat) are applied, on the display's own grid, so the display's scale is
/// the right one to count by there too.
struct PaceTick: View {
    let width: CGFloat
    let length: CGFloat
    var edge: CGFloat = Self.edge
    static let edge: CGFloat = 1
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let width = Design.devicePixels(width, scale: displayScale)
        RoundedRectangle(cornerRadius: width / 2, style: .continuous)
            .fill(Palette.textPrimary)
            .frame(width: width, height: length)
            .background(
                RoundedRectangle(cornerRadius: width / 2 + edge, style: .continuous)
                    .fill(Palette.paceTickEdge)
                    .padding(-edge)
            )
    }
}

private struct WeeklyRingDashedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var weeklyRingDashed: Bool {
        get { self[WeeklyRingDashedKey.self] }
        set { self[WeeklyRingDashedKey.self] = newValue }
    }
}

/// The working arc as a shape layer: a quarter of the activity circle from
/// 3 o'clock clockwise, or the whole circle as dots while requests are queued,
/// turning clockwise once every 1.1 seconds.
private struct SpinningArc: NSViewRepresentable {
    let color: Color
    let arcFraction: CGFloat
    let dashed: Bool
    let inset: CGFloat
    let turns: Bool

    func makeNSView(context: Context) -> SpinningArcView { SpinningArcView() }

    func updateNSView(_ view: SpinningArcView, context: Context) {
        view.configure(color: NSColor(color), arcFraction: arcFraction,
                       dashed: dashed, inset: inset, turns: turns)
    }
}

final class SpinningArcView: NSView {
    static let turnDuration: CFTimeInterval = 1.1
    static let animationKey = "turn"

    let arc = CAShapeLayer()
    private var color: NSColor = .white
    private var inset: CGFloat = 0
    private var turns = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        arc.fillColor = nil
        arc.lineCap = .round
        arc.lineWidth = NotchLayout.activityStroke
        arc.strokeStart = 0
        layer?.addSublayer(arc)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Decoration only: clicks belong to the ring and the notch beneath it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(color: NSColor, arcFraction: CGFloat, dashed: Bool, inset: CGFloat, turns: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.color = color
        self.inset = inset
        self.turns = turns
        arc.strokeEnd = arcFraction
        arc.lineDashPattern = dashed
            ? [0.01, NSNumber(value: Double(NotchLayout.activityStroke * 2.2))]
            : nil
        applyColor()
        rebuildPath()
        CATransaction.commit()
        updateAnimation()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rebuildPath()
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAnimation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            arc.strokeColor = color.cgColor
        }
    }

    /// The layer's own coordinates run y-up, so a visually clockwise circle
    /// starting at 3 o'clock is drawn with decreasing angles — the same start
    /// and direction as SwiftUI's `Circle().trim(from: 0, …)`.
    private func rebuildPath() {
        arc.frame = bounds
        let radius = max(0, min(bounds.width, bounds.height) / 2 - inset)
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: radius,
                    startAngle: 0, endAngle: -2 * .pi, clockwise: true)
        arc.path = path
    }

    /// Re-added whenever it has gone missing: AppKit drops layer animations
    /// when a window leaves the screen, and the notch's panel does.
    private func updateAnimation() {
        guard turns, window != nil else {
            arc.removeAnimation(forKey: Self.animationKey)
            return
        }
        guard arc.animation(forKey: Self.animationKey) == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        turn.duration = Self.turnDuration
        turn.repeatCount = .infinity
        turn.isRemovedOnCompletion = false
        arc.add(turn, forKey: Self.animationKey)
    }
}

/// **A cell's percentage**, on its own: under its ring, or — merged into the
/// Mac's notch with a single ring — on the other side of the Mac's notch,
/// where the notch widens with nothing else to carry.
struct ProviderReading: View {
    let snapshot: ProviderSnapshot
    var weeklyRing: WeeklyRing = .off
    /// Whether the reading adds the weekly ring's percentage, as "30%/70%".
    var showsWeeklyReading: Bool = false
    /// Whether the reading says what is left rather than what is spent.
    var showsRemaining: Bool = false
    /// Drawn on its own across the Mac's notch rather than under the ring: the
    /// larger size, and no more room along the bar than `width`.
    var across: CGFloat? = nil
    /// Which end of that room it sits at — the Mac's notch's.
    var acrossAlignment: Alignment = .leading

    /// A running focus ticks every second, straight from its store, rather
    /// than waiting for the next provider poll.
    @ObservedObject private var focus = FocusStore.shared

    private var isFocusClock: Bool { snapshot.headlineID == "focus" && focus.isActive }

    /// A dash, not "0%": nothing read is not the same as nothing used.
    var text: String {
        if isFocusClock { return FocusStore.clock(focus.elapsed) }
        guard snapshot.hasReading else { return "—" }
        guard let weekly = weeklyReading else { return snapshot.headlineText(showingRemaining: showsRemaining) }
        // The second number flips with the first: in remaining mode both ends
        // read what is left, each from the tooltip's own left half.
        let second = showsRemaining ? Percent.halves(for: weekly).left : Percent.text(for: weekly)
        return "\(snapshot.headlineText(showingRemaining: showsRemaining))/\(second)%"
    }

    /// Grey only when a window is actually spent — the headline or the
    /// weekly — and only where the figure reads what is left. Grey means
    /// "nothing usable": a stale number is merely old, a dash is merely
    /// missing, and in used mode a spent window is 100% like anything else
    /// spent — red, not grey — so all of those stay white.
    var isDimmed: Bool {
        guard showsRemaining else { return false }
        return (snapshot.headline?.usedFraction ?? 0) >= 1
            || (snapshot.weeklyFraction ?? 0) >= 1
    }

    /// Secondary while dimmed or while a local speed is still unmeasured.
    private var foreground: Color {
        isDimmed || (snapshot.showsLocalPerformance && snapshot.localPerformance == nil)
            ? Palette.textSecondary : Palette.textPrimary
    }

    /// What the weekly ring draws, when it and its reading are on. The pair
    /// mirrors the two rings, so with the weekly limit as the main ring or the
    /// daily pace ring the second number is the session, as the thin ring is.
    ///
    /// Only after a percentage: a count or a cost with a percentage after it
    /// would read as one quantity, and it is not.
    private var weeklyReading: Double? {
        guard showsWeeklyReading, weeklyRing != .off, snapshot.localModel == nil,
              snapshot.usedFraction != nil, snapshot.headline?.prefersUsedText != true
        else { return nil }
        return snapshot.weeklyFraction
    }

    /// Whether it reads as the pair, "30%/70%".
    var isPair: Bool { snapshot.hasReading && weeklyReading != nil }

    @Environment(\.typographyScale) private var typographyScale

    /// How wide it is drawn across the Mac's notch at the font size setting
    /// `scale`, in design points — what the side carrying it is sized to.
    ///
    /// The setting is passed in, not read from the environment: the model
    /// asks this outside any view, where the environment has nothing to give.
    /// SwiftUI answered with the standard size and logged a fault, once per
    /// layout pass, which is to say on every pointer event.
    func acrossWidth(scale: CGFloat) -> CGFloat {
        Self.acrossWidth(of: text, size: isPair ? Typography.percentPairAcrossSize(scale: scale)
                                                : Typography.percentAcrossSize(scale: scale))
    }

    /// Widths already measured, by size and text. The layout asks for the
    /// width on every pass and the number changes a few times an hour;
    /// making the font and laying the string out each time was most of what
    /// a pointer event cost. A few sizes times a hundred-odd readings, and
    /// emptied should anything run away with it.
    private static var acrossWidths: [String: CGFloat] = [:]

    private static func acrossWidth(of text: String, size: CGFloat) -> CGFloat {
        let key = "\(size) \(text)"
        if let known = acrossWidths[key] { return known }
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        if acrossWidths.count >= 512 { acrossWidths.removeAll(keepingCapacity: true) }
        acrossWidths[key] = width
        return width
    }

    var body: some View {
        if let width = across {
            Text(text)
                .font(isPair ? Typography.percentPairAcross(scale: typographyScale) : Typography.percentAcross(scale: typographyScale))
                .monospacedDigit()
                .foregroundStyle(foreground)
                .lineLimit(1)
                // Never into the side's own curved end: smaller before that.
                .minimumScaleFactor(0.4)
                .frame(width: width, alignment: acrossAlignment)
                .contentTransition(isFocusClock ? .identity : .numericText())
                .animation(isFocusClock ? nil : NotchMotion.reading, value: text)
        } else {
            underTheRing
        }
    }

    private var underTheRing: some View {
        Text(text)
            .font(snapshot.hasReading && weeklyReading != nil ? Typography.percentPair(scale: typographyScale) : Typography.percent(scale: typographyScale))
            .foregroundStyle(foreground)
            // Keep local speeds inside the ring's column so longer units
            // cannot consume the notch's existing side margins.
            .lineLimit(1)
            .minimumScaleFactor(snapshot.localModel == nil ? 1 : 0.5)
            .fixedSize(horizontal: snapshot.localModel == nil, vertical: false)
            .frame(width: snapshot.localModel == nil ? nil : NotchLayout.ringDiameter,
                   height: NotchLayout.percentLineHeight)
            .contentTransition(isFocusClock ? .identity : .numericText())
            .animation(isFocusClock ? nil : NotchMotion.reading, value: text)
    }
}
