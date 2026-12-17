import AppKit

/// What the menu bar item says in place of its icon, once Settings asks it to:
/// for each chosen provider with a five-hour limit, its mark, how much of that
/// window is spent, and how long until it resets — "72% · 2h 18m".
///
/// Built from the same snapshots as the menu under it, never from a reading of
/// its own. Pure, so everything the bar can say, down to "—", can be tested
/// without a status item or a clock.
struct StatusItemSummary: Equatable {
    struct Entry: Equatable {
        let id: String
        let glyph: ProviderGlyph
        /// The profile's slug, only when another entry wears the same mark:
        /// two Claude logins would otherwise be two identical icons.
        let label: String?
        /// "72%", or `unknown` when there is no current five-hour reading.
        let percent: String
        /// "2h 18m", or `unknown` when the reset is unknown or already past.
        let countdown: String
        /// A remembered reading rather than a fresh one, dimmed the way the
        /// notch dims its ring.
        let isStale: Bool
        /// Weekly allowance consumed, for the compact ring. Nil means the
        /// provider did not publish a valid current weekly percentage.
        let weeklyFraction: Double?
        /// The metered fraction of the five-hour window used (0.0...1.0),
        /// or nil if there is no current reading or the window is over.
        let usedFraction: Double?
        /// What the tooltip and VoiceOver say about this entry, in full.
        let detail: String

        static let unknown = "—"

        /// Nothing to show at all, so it is drawn as the mark and one dash.
        var isBlank: Bool { percent == Self.unknown && countdown == Self.unknown }
    }

    let entries: [Entry]
    /// When the first countdown on show next reads differently. Nil when
    /// nothing is counting down, so nothing needs to wake up for it.
    let nextChange: Date?
    /// How much of each reading is printed, from Settings. A `var` with a
    /// default so the memberwise initialiser keeps working for everything
    /// that builds a summary without an opinion about it.
    var reading: MenuBarReading = .automatic
    /// Whether the bar displays text, compact markers, or usage bars.
    var visualMode: MenuBarVisualMode = .text
    /// The user's Watch and Critical thresholds, which colour the markers and
    /// bars the way they colour the notch's rings and the menu's cards.
    var watchLimit: Double = 0.50
    var criticalLimit: Double = 0.70

    /// Two readings sit side by side comfortably. Past that each keeps its mark
    /// and percentage, and the countdowns stay in the tooltip and the menu.
    ///
    /// The rule `MenuBarReading.automatic` follows, and what the other two
    /// answers overrule.
    static let fullEntryLimit = 2
    /// Past this many the rest are in the menu only. macOS hides a status item
    /// that does not fit rather than squeezing it, and with the app out of the
    /// Dock this item is the only way into it.
    ///
    /// Not up to Settings, unlike `fullEntryLimit`: dropping a countdown
    /// shortens the item, and a fifth reading only ever lengthens it.
    static let entryLimit = 4

    var isCompact: Bool { reading.isCompact(entryCount: entries.count) }

    /// Whether the bar has anything to say about this provider: it meters a
    /// five-hour window, or it is Claude or Codex, whose headline limit *is*
    /// that window — so a missing figure is worth a dash rather than a silent
    /// gap. Anyone else qualifies once they report one.
    ///
    /// Settings lists exactly these, so it never offers a provider the bar
    /// would not draw.
    static func canSummarise(_ snapshot: ProviderSnapshot) -> Bool {
        snapshot.kind == .usage && (snapshot.fiveHourWindow != nil || isFiveHourFamily(snapshot.id))
    }

    /// The chosen providers the bar can summarise, in the order the notch shows
    /// them. None at all while the feature is off — or when nothing chosen has
    /// a limit to show — which gives the item its icon back.
    ///
    /// `reading` decides how much of each one is printed; `autoOrdering`,
    /// `showingRemaining` and `hidingDepleted` are the notch's own switches,
    /// answered here for the same reason the cards in the menu below already
    /// answer the first: one account must not read two ways in one app.
    /// Depleted accounts are dropped before the count, so an empty one never
    /// takes a place from an account there is still something to say about.
    @MainActor
    static func make(from snapshots: [ProviderSnapshot], showing limits: MenuBarLimits,
                     now: Date, format: ResetTimeFormat = .automatic,
                     showingWeeklyLimit: Bool = false,
                     showingRemaining: Bool = false,
                     hidingDepleted: Bool = false,
                     reading: MenuBarReading = .automatic,
                     visualMode: MenuBarVisualMode = .text,
                     watchLimit: Double = 0.50,
                     criticalLimit: Double = 0.70,
                     autoOrdering: Bool = false) -> StatusItemSummary {
        guard limits.isOn else { return StatusItemSummary(entries: [], nextChange: nil) }
        let chosen = snapshots.filter { snapshot in
            canSummarise(snapshot) && limits.isChosen(snapshot.id)
                && !(hidingDepleted && snapshot.isDepleted)
        }
        // Before the four are taken, not after: on a bar this short the order
        // decides who is on it at all, which is the whole of what auto-order
        // is for here.
        let summarised = (autoOrdering ? ProviderOrder.byRemainingFiveHour(chosen) : chosen)
            .prefix(entryLimit)
        var marks: [ProviderGlyph: Int] = [:]
        for snapshot in summarised { marks[snapshot.glyph, default: 0] += 1 }
        let entries = summarised.map { snapshot in
            entry(for: snapshot, sharesMark: marks[snapshot.glyph, default: 0] > 1, now: now,
                  format: format, showingWeeklyLimit: showingWeeklyLimit,
                  showingRemaining: showingRemaining)
        }
        let nextChange = summarised
            .compactMap { $0.fiveHourWindow?.resetsAt }
            .compactMap { ResetCopy.nextCountdownChange(to: $0, now: now) }
            .min()
        return StatusItemSummary(entries: entries, nextChange: nextChange, reading: reading, visualMode: visualMode,
                                 watchLimit: watchLimit, criticalLimit: criticalLimit)
    }

    static func isFiveHourFamily(_ providerID: String) -> Bool {
        ClaudeProfile.isClaude(providerID: providerID) || CodexProfile.isCodex(providerID: providerID)
    }

    @MainActor
    private static func entry(for snapshot: ProviderSnapshot, sharesMark: Bool,
                              now: Date, format: ResetTimeFormat,
                              showingWeeklyLimit: Bool,
                              showingRemaining: Bool) -> Entry {
        let window = snapshot.fiveHourWindow
        // Past its reset a reading describes a window that is over. The store
        // re-reads on its first tick after a reset; until that lands the honest
        // figure is none, not the old one.
        let isOver = window?.resetsAt.map { $0 <= now } ?? false
        var percent = Entry.unknown
        if !isOver, let fraction = window?.usedFraction, fraction.isFinite {
            percent = (showingRemaining ? Percent.wholeRemaining(for: fraction)
                                        : Percent.whole(for: fraction)) + "%"
        }
        let countdown = window?.resetsAt.flatMap { ResetCopy.countdown(to: $0, now: now) }
        // A remote login's "slug" would be `<kind>-remote-<uuid>` — its
        // display name is the user's own short word for it, and the label.
        let label = sharesMark
            ? (RemoteHost.isRemote(providerID: snapshot.id)
                ? snapshot.displayName
                : ClaudeProfile.slug(fromProviderID: snapshot.id) ?? CodexProfile.slug(fromProviderID: snapshot.id)
                ?? CommandCodeProfile.slug(fromProviderID: snapshot.id)
                ?? KiroProfile.slug(fromProviderID: snapshot.id))
            : nil
        let weeklyWindow = showingWeeklyLimit ? snapshot.weeklyLimitWindow : nil
        let weeklyIsOver = weeklyWindow?.resetsAt.map { $0 <= now } ?? false
        let weeklyFraction = weeklyIsOver ? nil : weeklyWindow?.usedFraction.flatMap { fraction in
            // The ring sweeps from the end the figure beside it is read from,
            // the way the notch's own rings do. The arc clamps what it is
            // given, so an overspent week arrives here negative and draws shut.
            fraction.isFinite && fraction >= 0
                ? Percent.metered(fraction, showingRemaining: showingRemaining) : nil
        }
        var detail = detail(for: snapshot, window: window, isOver: isOver,
                            countdown: countdown, now: now, format: format,
                            showingRemaining: showingRemaining)
        if weeklyFraction != nil, let weeklyWindow {
            // The window's own label, the way the line above already names the
            // headline window. "Weekly" was baked in here when every provider
            // that had a second window called it that; QianwenAI's is a monthly
            // allowance, Claude's is "All models", and a bar that relabels
            // either one is reporting a window the provider never declared.
            detail += " · \(weeklyWindow.label): \(weeklyWindow.summary(showingRemaining: showingRemaining))"
        }
        let usedFraction = (!isOver && window?.usedFraction?.isFinite == true)
            ? window?.usedFraction
            : nil
        return Entry(
            id: snapshot.id,
            glyph: snapshot.glyph,
            label: label,
            percent: percent,
            countdown: countdown ?? Entry.unknown,
            isStale: snapshot.status.isStale
                && (percent != Entry.unknown || weeklyFraction != nil),
            weeklyFraction: weeklyFraction,
            usedFraction: usedFraction,
            detail: detail
        )
    }

    /// The bar's figures with the words it has no room for: whose they are,
    /// which window, and what is left. The countdown is the bar's own, so the
    /// two never disagree by the minute that rounding would put between them.
    @MainActor
    private static func detail(for snapshot: ProviderSnapshot, window: LimitWindow?,
                               isOver: Bool, countdown: String?, now: Date,
                               format: ResetTimeFormat,
                               showingRemaining: Bool) -> String {
        let reading: String
        if let window {
            // Both ends are on this line whichever way round it reads — the
            // tooltip is the detailed view. The setting decides which leads,
            // so it leads with the figure the bar itself is showing.
            let figures = isOver
                ? [L10n.t("Resetting…")]
                : [window.summary(showingRemaining: showingRemaining)] + [countdown].compactMap { $0 }
            reading = "\(window.label): \(figures.joined(separator: " · "))"
        } else if let headline = snapshot.headline {
            // What the account does meter, so a dash in the bar is explained
            // rather than merely shown.
            reading = StatusItemController.windowLine(for: headline, now: now, format: format)
        } else {
            reading = snapshot.statusMessage ?? L10n.t("No reading")
        }
        var line = "\(snapshot.displayName) — \(reading)"
        if snapshot.hasReading, let since = snapshot.status.staleSince, since != .distantPast {
            line += " · \(ElapsedCopy.ago(since: since, now: now))"
        }
        return line
    }
}

/// The summary as the menu bar draws it: one template image, so AppKit tints it
/// for whatever bar it is on — dark on light, light on dark, right against a
/// wallpaper-tinted bar — exactly as it does the icon it stands in for.
///
/// Measured here and drawn by the image's handler whenever AppKit wants pixels,
/// so it is sharp at whatever scale the display has.
struct StatusItemArtwork {
    let summary: StatusItemSummary
    let font: NSFont
    let height: CGFloat
    /// Reduce Motion's stand-in for the pulse: a still dot on each working
    /// provider's mark. It is part of the template image, so AppKit gives it
    /// the same tint as the rest of the item.
    let activityBadgeProviderIDs: Set<String>
    /// Providers with a session waiting on a reply. Their mark gets a hole in
    /// its top trailing corner, and the red dot that fills it is drawn outside
    /// this image — see `StatusItemWaitingBadges` — because a template image
    /// is all one colour and the dot's whole point is that it is not.
    let waitingBadgeProviderIDs: Set<String>
    /// Draws the marks in their brand's colour. A template image has no colours,
    /// so this one is not a template, and picks its ink from the appearance it
    /// is drawn in instead of being tinted by AppKit.
    let colouredLogos: Bool
    let codexLogo: CodexLogo

    /// The menu bar's own type size, with figures of one width: "72%" and
    /// "18%" take the same room, so nothing jitters as the numbers move.
    init(summary: StatusItemSummary,
         font: NSFont = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize,
                                                   weight: .regular),
         height: CGFloat = NSStatusBar.system.thickness,
         activityBadgeProviderIDs: Set<String> = [],
         waitingBadgeProviderIDs: Set<String> = [],
         colouredLogos: Bool = false,
         codexLogo: CodexLogo = .openai) {
        self.summary = summary
        self.font = font
        self.height = height
        self.activityBadgeProviderIDs = activityBadgeProviderIDs
        self.waitingBadgeProviderIDs = waitingBadgeProviderIDs
        self.colouredLogos = colouredLogos
        self.codexLogo = codexLogo
    }

    private enum Mark {
        case glyph(ProviderGlyph, NSRect, weeklyFraction: Double?)
        case text(String, NSPoint)
        /// The upright rule between two providers' readings.
        case rule(NSRect)
        /// Reduce Motion's still indication, cut clear of the mark below it.
        case activityBadge(NSRect)
        /// Room for the waiting dot: a clear disc with nothing drawn in it.
        case waitingCutout(NSRect)
        /// Compact status marker point.
        case marker(NSRect, isBlank: Bool)
        /// Usage bar with track and filled progress.
        case bar(track: NSRect, fill: NSRect, isBlank: Bool)
    }

    private var separator: String { " · " }
    private var glyphSize: CGFloat { (font.pointSize * 1.1).rounded() }
    private var glyphGap: CGFloat { (font.pointSize * 0.3).rounded() }
    /// Either side of the rule between two readings.
    private var entryGap: CGFloat { (font.pointSize * 0.55).rounded() }
    /// Lighter than the figures on either side of it: it divides, it does not
    /// say anything.
    private var ruleAlpha: CGFloat { 0.35 }

    /// As wide as what it says, and no wider.
    ///
    /// The figures used to be padded to the widest reading each could take, so
    /// the item held one width from the start of a window to its reset. That
    /// room is empty whenever the figures are shorter, and it is emptiest
    /// exactly when the bar is most worth reading: "0% · 8m" is eight
    /// characters printed in a space kept for thirteen, and no arrangement of
    /// it inside the item looked like anything but a hole — in front of the
    /// figure it left "0%" adrift of its own mark, behind it left the item
    /// trailing blank into its neighbour.
    ///
    /// The width moves instead, and less often than the padding suggests:
    /// monospaced digits mean it changes only when a figure gains or loses a
    /// character, which across a whole five-hour window happens five times for
    /// one provider — see `testTheItemChangesWidthOnlyAsTheFiguresChangeShape`.
    var size: NSSize { NSSize(width: layout().width, height: height) }

    func image() -> NSImage {
        let (width, marks, _, _, _) = layout()
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            for (mark, alpha) in marks { draw(mark, alpha: alpha) }
            return true
        }
        // Not cached in colour: the same image is drawn on a light bar and a
        // dark one, and a cached drawing would keep the first one's ink.
        image.cacheMode = colouredLogos ? .never : .always
        image.isTemplate = !colouredLogos
        return image
    }

    func glyphFrame(for providerID: String) -> NSRect? {
        layout().glyphFrames[providerID]
    }

    func indicatorFrame(for providerID: String) -> NSRect? {
        layout().indicatorFrames[providerID]
    }

    /// Where each waiting dot goes, in the image's coordinates.
    var waitingBadgeFrames: [String: NSRect] { layout().waitingBadges }

    /// Where each visual indicator goes, in the image's coordinates.
    var indicatorFrames: [String: NSRect] { layout().indicatorFrames }

    private func layout() -> (width: CGFloat, marks: [(Mark, CGFloat)], glyphFrames: [String: NSRect],
                              waitingBadges: [String: NSRect], indicatorFrames: [String: NSRect]) {
        // Figures centred on the bar by their cap height, which is what the eye
        // measures digits by; the marks are centred on the same line.
        let baseline = ((height - font.capHeight) / 2 * 2).rounded() / 2
        let middle = baseline + font.capHeight / 2
        var marks: [(Mark, CGFloat)] = []
        var glyphFrames: [String: NSRect] = [:]
        var waitingBadges: [String: NSRect] = [:]
        var indicatorFrames: [String: NSRect] = [:]
        var x: CGFloat = 0
        func text(_ string: String, alpha: CGFloat) {
            marks.append((.text(string, NSPoint(x: x, y: baseline)), alpha))
            x += width(string)
        }
        for (index, entry) in summary.entries.enumerated() {
            if index > 0 {
                // "72% · 2h 18m | 41% · 4h 05m": without the rule, two readings
                // run together into one line of figures. As tall as the marks,
                // and on whole points so it stays one crisp line.
                x = (x + entryGap).rounded()
                marks.append((.rule(NSRect(x: x, y: middle - glyphSize / 2, width: 1, height: glyphSize)),
                              ruleAlpha))
                x += 1 + entryGap
            }
            let alpha: CGFloat = entry.isStale ? 0.5 : 1
            let box = NSRect(x: x, y: middle - glyphSize / 2, width: glyphSize, height: glyphSize)
            glyphFrames[entry.id] = box
            let glyph = entry.glyph.drawn(for: entry.id, codexLogo: codexLogo)
            marks.append((.glyph(glyph, box, weeklyFraction: entry.weeklyFraction), alpha))
            if waitingBadgeProviderIDs.contains(entry.id) {
                let dot = waitingBadge(on: box)
                waitingBadges[entry.id] = dot
                marks.append((.waitingCutout(dot), alpha))
            } else if activityBadgeProviderIDs.contains(entry.id) {
                marks.append((.activityBadge(activityBadge(on: box)), alpha))
            }
            x += glyphSize + glyphGap
            if let label = entry.label {
                text(label, alpha: alpha)
                x += glyphGap
            }
            switch summary.visualMode {
            case .text:
                if entry.isBlank {
                    text(StatusItemSummary.Entry.unknown, alpha: alpha)
                    continue
                }
                text(entry.percent, alpha: alpha)
                if !summary.isCompact {
                    text(separator, alpha: alpha)
                    text(entry.countdown, alpha: alpha)
                }
            case .markers:
                let diameter: CGFloat = 8
                let markerRect = NSRect(x: x, y: (middle - diameter / 2).rounded(), width: diameter, height: diameter)
                indicatorFrames[entry.id] = markerRect
                marks.append((.marker(markerRect, isBlank: entry.isBlank), alpha))
                x += diameter
            case .bars:
                let barWidth: CGFloat = 28
                let barHeight: CGFloat = 5
                let trackRect = NSRect(x: x, y: (middle - barHeight / 2).rounded(), width: barWidth, height: barHeight)
                let fillWidth: CGFloat
                if entry.isBlank {
                    fillWidth = 0
                } else {
                    let f = CGFloat(min(max(entry.usedFraction ?? 0, 0), 1))
                    fillWidth = (barWidth * f).rounded()
                }
                let fillRect = NSRect(x: trackRect.minX, y: trackRect.minY,
                                      width: max(0, min(fillWidth, barWidth)), height: barHeight)
                indicatorFrames[entry.id] = trackRect
                marks.append((.bar(track: trackRect, fill: fillRect, isBlank: entry.isBlank), alpha))
                x += barWidth
            }
        }
        return (x.rounded(.up), marks, glyphFrames, waitingBadges, indicatorFrames)
    }

    /// The upper trailing corner, where a notification badge sits on a Dock
    /// icon — and the opposite corner from Reduce Motion's working dot, so the
    /// two never read as the same thing even before the colour does. Larger
    /// than that dot: this one is asking for something.
    private func waitingBadge(on box: NSRect) -> NSRect {
        let diameter = max(4, (glyphSize * 0.45).rounded())
        return NSRect(x: (box.maxX - diameter * 0.7).rounded(),
                      y: (box.maxY - diameter * 0.7).rounded(),
                      width: diameter, height: diameter)
    }

    /// The badge sits in the lower trailing corner, where macOS icon badges
    /// normally sit, and lands on whole points so it stays round at 1x.
    private func activityBadge(on box: NSRect) -> NSRect {
        let diameter = max(3, (glyphSize * 0.32).rounded())
        return NSRect(x: (box.maxX - diameter * 0.8).rounded(),
                      y: (box.minY - diameter * 0.2).rounded(),
                      width: diameter, height: diameter)
    }

    private func width(_ string: String) -> CGFloat {
        (string as NSString).size(withAttributes: [.font: font]).width
    }

    /// A multi-colour mark's colours across its whole box; the caller has
    /// already limited the drawing to the mark's shape.
    private func drawFades(of glyph: ProviderGlyph, in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor(hex: glyph.logoFadeBase).cgColor)
        context.fill(rect)
        for fade in glyph.logoFades {
            let color = NSColor(hex: fade.hex)
            NSGradient(starting: color, ending: color.withAlphaComponent(0))?.draw(
                from: NSPoint(x: rect.minX + fade.start.x * rect.width, y: rect.maxY - fade.start.y * rect.height),
                to: NSPoint(x: rect.minX + fade.end.x * rect.width, y: rect.maxY - fade.end.y * rect.height),
                options: [.drawsBeforeStartingLocation])
        }
    }

    private func draw(_ mark: Mark, alpha: CGFloat) {
        // Black at some opacity: a template image is read only for its alpha,
        // and AppKit supplies the colour. In colour nothing does, so the ink
        // is the text colour of the bar being drawn on.
        let ink = (colouredLogos ? NSColor.textColor : .black).withAlphaComponent(alpha)
        switch mark {
        case .text(let string, let origin):
            // Without `.usesLineFragmentOrigin` the rect's origin is the baseline.
            NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: ink])
                .draw(with: NSRect(origin: origin, size: .zero), options: [], context: nil)
        case .rule(let rect):
            ink.setFill()
            // Composited like everything else here; plain `fill()` copies.
            rect.fill(using: .sourceOver)
        case .glyph(let glyph, let box, let weeklyFraction):
            var glyphBox = box
            if let weeklyFraction {
                // Weekly usage borrows the app's established ring language and
                // occupies the glyph's existing box, so enabling it adds no
                // width even with several providers. The faint complete track
                // makes 0% visible; the clockwise arc grows to a full circle.
                let circle = box.insetBy(dx: 0.75, dy: 0.75)
                let radius = min(circle.width, circle.height) / 2
                let track = NSBezierPath()
                track.appendArc(withCenter: NSPoint(x: circle.midX, y: circle.midY),
                                radius: radius, startAngle: 90, endAngle: -270,
                                clockwise: true)
                track.lineWidth = 1
                ink.withAlphaComponent(alpha * 0.32).setStroke()
                track.stroke()

                let clamped = CGFloat(min(max(weeklyFraction, 0), 1))
                if clamped > 0 {
                    let progress = NSBezierPath()
                    progress.appendArc(withCenter: NSPoint(x: circle.midX, y: circle.midY),
                                       radius: radius, startAngle: 90,
                                       endAngle: 90 - 360 * clamped, clockwise: true)
                    progress.lineWidth = 1.25
                    progress.lineCapStyle = .round
                    ink.setStroke()
                    progress.stroke()
                }
                glyphBox = box.insetBy(dx: 2.25, dy: 2.25)
            }
            let inset = glyphBox.width * (1 - glyph.opticalScale) / 2
            let rect = glyphBox.insetBy(dx: inset, dy: inset)
            // The same preference as the notch: a bundled asset over the trace,
            // fitted rather than stretched, since not every mark is square.
            if let asset = NSImage(named: glyph.assetName), asset.size.width > 0, asset.size.height > 0 {
                let scale = min(rect.width / asset.size.width, rect.height / asset.size.height)
                let fitted = NSSize(width: asset.size.width * scale, height: asset.size.height * scale)
                let frame = NSRect(x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2,
                                   width: fitted.width, height: fitted.height)
                guard colouredLogos, let context = NSGraphicsContext.current?.cgContext else {
                    asset.draw(in: frame, from: .zero, operation: .sourceOver, fraction: alpha)
                    return
                }
                // The asset is black ink; its shape is kept and refilled, in a
                // layer of its own so the fill cannot reach what is under it.
                context.saveGState()
                context.setAlpha(alpha)
                context.beginTransparencyLayer(in: frame, auxiliaryInfo: nil)
                asset.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1)
                if glyph.logoFades.isEmpty {
                    (glyph.logoColor ?? .textColor).setFill()
                    frame.fill(using: .sourceIn)
                } else {
                    // Atop, not over: only the mark's own pixels take the colours.
                    context.setBlendMode(.sourceAtop)
                    drawFades(of: glyph, in: frame)
                }
                context.endTransparencyLayer()
                context.restoreGState()
                return
            }
            let path = NSBezierPath()
            path.windingRule = .evenOdd
            // Outlines are traced top-down in a unit box; the image is not flipped.
            func point(_ p: CGPoint) -> NSPoint {
                NSPoint(x: rect.minX + p.x * rect.width, y: rect.maxY - p.y * rect.height)
            }
            for loop in glyph.outline {
                guard let first = loop.first else { continue }
                path.move(to: point(first))
                for p in loop.dropFirst() { path.line(to: point(p)) }
                path.close()
            }
            if colouredLogos, !glyph.logoFades.isEmpty, let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.setAlpha(alpha)
                path.addClip()
                context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                drawFades(of: glyph, in: rect)
                context.endTransparencyLayer()
                context.restoreGState()
                return
            }
            ((colouredLogos ? glyph.logoColor?.withAlphaComponent(alpha) : nil) ?? ink).setFill()
            path.fill()
        case .activityBadge(let dot):
            // A clear ring separates the dot from the mark it overlaps.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.restoreGraphicsState()
            ink.setFill()
            NSBezierPath(ovalIn: dot).fill()
        case .waitingCutout(let dot):
            // The same clear ring, around a disc left empty for the red dot.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.restoreGraphicsState()
        case .marker(let rect, let isBlank):
            if isBlank {
                ink.withAlphaComponent(alpha * 0.35).setFill()
                NSBezierPath(ovalIn: rect).fill()
            } else {
                ink.setFill()
                NSBezierPath(ovalIn: rect).fill()
            }
        case .bar(let track, let fill, let isBlank):
            ink.withAlphaComponent(alpha * 0.22).setFill()
            NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
            if !isBlank && fill.width > 0 {
                ink.setFill()
                NSBezierPath(roundedRect: fill, xRadius: fill.height / 2, yRadius: fill.height / 2).fill()
            }
        }
    }
}
