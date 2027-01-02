import XCTest
import SwiftUI
@testable import Codenotch

/// Renders the tooltip with a session in every state.
///
/// Partly a smoke test — a card that fails to lay out fails here rather than on
/// someone's screen — and partly a way to actually look at it: set
/// `TOOLTIP_RENDER_PATH` and the frame is written there.
@MainActor
final class TooltipRenderTests: XCTestCase {
    func testAmpDetailsRenderBesideTheHoveredRing() throws {
        let reading = try AmpUsage.parse(AmpFixture.tier)
        let model = NotchViewModel()
        model.edge = .right
        model.snapshots = [ProviderSnapshot(
            id: "amp", displayName: "Amp", glyph: .amp, fidelity: reading.fidelity,
            status: .ok, windows: reading.windows, headlineID: reading.headlineID, plan: reading.plan
        )]
        model.isExpanded = true
        model.hoveredIndex = 0
        for style in [NotchSurfaceStyle.solid, .glass] {
            model.surfaceStyle = style
            let renderer = ImageRenderer(content: NotchRootView(model: model)
                .frame(width: model.panelSize.width, height: model.panelSize.height)
                .environment(\.colorScheme, .dark)
                .environment(\.codenotchHeadlessGlass, true))
            let image = try XCTUnwrap(renderer.cgImage)
            let pixels = NSBitmapImageRep(cgImage: image)
            var ink = 0
            for x in stride(from: 0, to: Int(NotchLayout.cardWidth), by: 2) {
                for y in stride(from: 0, to: pixels.pixelsHigh, by: 2) {
                    if (pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { ink += 1 }
                }
            }
            XCTAssertGreaterThan(ink, 100, "\(style): no card content beside the hovered ring")
        }
    }

    func testAmpSubscriptionAndFreeCardsRenderWithTheirGlyph() throws {
        XCTAssertNotNil(NSImage(named: ProviderGlyph.amp.assetName))
        for (name, data) in [("subscription", AmpFixture.tier), ("free", AmpFixture.free)] {
            let reading = try AmpUsage.parse(data)
            let snapshot = ProviderSnapshot(
                id: "amp", displayName: "Amp", glyph: .amp, fidelity: reading.fidelity,
                status: .ok, windows: reading.windows, headlineID: reading.headlineID, plan: reading.plan
            )
            let view = HStack(spacing: 20) {
                VStack {
                    ProviderRing(usedFraction: snapshot.usedFraction, glyph: .amp)
                    Text(snapshot.headlineText).foregroundStyle(.white)
                }
                TooltipCard(snapshot: snapshot, now: Date(), direction: .trailing)
            }
            .padding(20)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.notchCardSurfaceStyle, .solid)
            .environment(\.codenotchAccentColor, .blue)
            .environment(\.codenotchHeadlessGlass, true)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertGreaterThan(image.size.width, NotchLayout.cardWidth)
            XCTAssertGreaterThan(image.size.height, 100)
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "amp-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// The card with a fixture at 80% of a $1,500 cap — the render behind
    /// docs/providers/apify.png, attached rather than compared: the point is
    /// that the money row and the reset draw beside the mark, not their pixels.
    func testApifyCardRendersWithItsGlyph() throws {
        XCTAssertNotNil(NSImage(named: ProviderGlyph.apify.assetName))
        let windows = try ApifyUsage.windows(from: Data(ApifyFixture.limits.utf8))
        let snapshot = ProviderSnapshot(
            id: "apify", displayName: "Apify", glyph: .apify, fidelity: .official,
            status: .ok, windows: windows, headlineID: ApifyUsage.headlineID, plan: "Scale"
        )
        let view = HStack(spacing: 20) {
            VStack {
                ProviderRing(usedFraction: snapshot.usedFraction, glyph: .apify)
                Text(snapshot.headlineText).foregroundStyle(.white)
            }
            TooltipCard(snapshot: snapshot, now: Date(timeIntervalSince1970: 1_790_000_000), direction: .trailing)
        }
        .padding(20)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .environment(\.notchCardSurfaceStyle, .solid)
        .environment(\.codenotchAccentColor, .blue)
        .environment(\.codenotchHeadlessGlass, true)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.nsImage)
        XCTAssertGreaterThan(image.size.width, NotchLayout.cardWidth)
        XCTAssertGreaterThan(image.size.height, 100)
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "apify-monthly"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func session(_ name: String, _ state: AgentSession.State,
                         minutes: Int) -> AgentSession {
        AgentSession(id: name, name: name, detail: "Terminal · usage-notch",
                     state: state, waitingFor: state == .waiting ? "your answer" : nil,
                     since: Date().addingTimeInterval(Double(-minutes) * 60))
    }

    func testClaudeCardRendersUnusedResetsAndShrinksAfterExpiry() throws {
        let now = Date()
        let response = try UsageResponse.decoder.decode(UsageResponse.self, from: ClaudeResetFixture.futureUsage)
        let snapshot = ProviderSnapshot(
            id: "claude", displayName: "Claude", glyph: .claude, fidelity: .official,
            status: .ok, windows: response.limitWindows(),
            resetCredits: response.cedarEmber?.credits(at: now)
        )
        let withResets = try renderClaudeResets(snapshot, now: now)
        var cached = snapshot
        cached.resetCredits?.checkedAt = now.addingTimeInterval(-184 * 60)
        let withCachedResets = try renderClaudeResets(cached, now: now)
        XCTAssertEqual(withResets.size.height, withCachedResets.size.height)
        let expiry = try XCTUnwrap(snapshot.resetCredits?.nextExpiry)
        let expired = try renderClaudeResets(snapshot, now: expiry)
        XCTAssertGreaterThan(withResets.size.height, expired.size.height)
    }

    /// Explicit manual QA only: normal tests never read the user's cache.
    func testLiveClaudeResetCard() async throws {
        guard let path = ProcessInfo.processInfo.environment["CLAUDE_RESET_LIVE_RENDER_PATH"] else {
            throw XCTSkip("Set CLAUDE_RESET_LIVE_RENDER_PATH to verify the live Desktop cache and card")
        }
        let provider = ClaudeOAuthProvider(
            loadCredentials: { throw UsageProviderError.needsAuth }, cli: nil,
            desktopCache: ClaudeDesktopUsageCache()
        )
        let snapshot = try await provider.fetchSnapshot()
        XCTAssertTrue(snapshot.hasAvailableResetCredits)
        let image = try renderClaudeResets(snapshot, now: Date())
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path))
    }

    private func renderClaudeResets(_ snapshot: ProviderSnapshot, now: Date,
                                    resetTimeFormat: ResetTimeFormat = .automatic) throws -> NSImage {
        let view = TooltipCard(snapshot: snapshot, now: now, direction: .trailing,
                               resetTimeFormat: resetTimeFormat)
            .padding(20)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .environment(\.notchCardSurfaceStyle, .solid)
            .environment(\.codenotchAccentColor, .blue)
            .environment(\.codenotchHeadlessGlass, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        return try XCTUnwrap(renderer.nsImage)
    }

    func testUsagePaceFitsTheExistingSummaryLine() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let window = LimitWindow(id: "weekly", label: "Weekly limit", usedFraction: 1,
                                 resetsAt: now.addingTimeInterval(604800), duration: 604800)
        let pace = try XCTUnwrap(window.usagePace(now: now))
        let summary = "\(window.summary) · \(pace.summary)"
        XCTAssertEqual(summary, "100% Used · 0% left · 100% deficit")
        let font = NSFont.systemFont(ofSize: Design.fontSize(capPixels: 18))
        let width = (summary as NSString).size(withAttributes: [.font: font]).width
        XCTAssertLessThanOrEqual(width * 0.85, NotchLayout.cardTextWidth)
    }

    /// The forecast has a line of its own, and its longest form — German, the
    /// widest catalog language for it — has to fit that line unscaled.
    func testTheSpendProjectionFitsItsLine() {
        let font = NSFont.systemFont(ofSize: Design.fontSize(capPixels: 18))
        for line in ["On pace to run out Oct 26", "Aufgebraucht voraussichtlich 25. Okt."] {
            let width = (line as NSString).size(withAttributes: [.font: font]).width
            XCTAssertLessThanOrEqual(width, NotchLayout.cardTextWidth, line)
        }
    }

    /// A monthly balance gains a line for its reset and projection, and the
    /// card's budgeted height grows with it. Attached, and written to
    /// `CLAUDE_SPEND_RENDER_PATH` when set, for a look at the copy and colour.
    func testAMonthlyBalanceRendersItsProjection() throws {
        let now = Date(timeIntervalSince1970: 1_791_790_196)
        let month: TimeInterval = 31 * 86400
        func card(used: Double, resets: Bool) -> ProviderSnapshot {
            ProviderSnapshot(
                id: "claude", displayName: "Claude", glyph: .claude, fidelity: .official, status: .ok,
                windows: [LimitWindow(id: "spend", label: "Spend limit", usedFraction: used,
                                      money: UsageMoneyBreakdown(currency: "USD", spent: 800 * used,
                                                                 remaining: 800 * (1 - used)),
                                      resetsAt: resets ? now.addingTimeInterval(20 * 86400) : nil,
                                      duration: resets ? month : nil)],
                headlineID: "spend"
            )
        }
        let heavy = try renderClaudeResets(card(used: 0.45, resets: true), now: now)
        let quiet = try renderClaudeResets(card(used: 0.038, resets: true), now: now)
        let noPeriod = try renderClaudeResets(card(used: 0.45, resets: false), now: now)
        // A day into the month: a reset to show, no forecast yet.
        let early = try renderClaudeResets(card(used: 0.45, resets: true),
                                           now: now.addingTimeInterval(-10 * 86400))
        XCTAssertEqual(heavy.size.height, quiet.size.height)
        XCTAssertGreaterThan(heavy.size.height, early.size.height)
        XCTAssertGreaterThan(early.size.height, noPeriod.size.height)

        // German with the countdown: the widest the two lines get.
        L10n.testLocale = Locale(identifier: "de")
        defer { L10n.testLocale = nil }
        let german = try renderClaudeResets(card(used: 0.45, resets: true), now: now,
                                            resetTimeFormat: .remaining)
        XCTAssertEqual(german.size.height, heavy.size.height)

        for (name, image) in [("heavy", heavy), ("quiet", quiet), ("german", german)] {
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "claude-spend-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
            if let dir = ProcessInfo.processInfo.environment["CLAUDE_SPEND_RENDER_PATH"] {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("claude-spend-\(name).png"))
            }
        }
    }

    /// The deficit compares spent against elapsed — a question about what was
    /// spent, whichever end the meters draw from — so it reads the same in
    /// both modes, and the swapped line still fits the card.
    func testDeficitSurvivesTheRemainingMode() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let window = LimitWindow(id: "weekly", label: "Weekly limit", usedFraction: 1,
                                 resetsAt: now.addingTimeInterval(604800), duration: 604800)
        let pace = try XCTUnwrap(window.usagePace(now: now))
        XCTAssertEqual(pace.summary, "100% deficit")
        XCTAssertEqual("\(window.summary) · \(pace.summary)",
                       "100% Used · 0% left · 100% deficit")
        let remaining = "\(window.summary(showingRemaining: true)) · \(pace.summary)"
        XCTAssertEqual(remaining, "0% left · 100% Used · 100% deficit")
        let font = NSFont.systemFont(ofSize: Design.fontSize(capPixels: 18))
        let width = (remaining as NSString).size(withAttributes: [.font: font]).width
        XCTAssertLessThanOrEqual(width * 0.85, NotchLayout.cardTextWidth)
    }

    /// The ring draws from either end without complaint — a smoke test, the
    /// way the card renders are: the sweep maths itself is pinned in
    /// `MeteredFractionTests`.
    func testRingRendersFromTheRemainingEnd() throws {
        let view = HStack(spacing: 20) {
            ProviderRing(usedFraction: 0.25, glyph: .claude)
            ProviderRing(usedFraction: 0.25, glyph: .claude, showsRemaining: true)
            ProviderRing(usedFraction: 1.28, glyph: .claude, showsRemaining: true)
        }
        .padding(20)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .environment(\.notchSurfaceStyle, .solid)
        .environment(\.codenotchAccentColor, .blue)
        .environment(\.codenotchHeadlessGlass, true)
        let renderer = ImageRenderer(content: view)
        let image = try XCTUnwrap(renderer.nsImage)
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertGreaterThan(image.size.height, 0)
    }

    func testTheCardLaysOutEverySessionState() throws {
        let snapshot = ProviderSnapshot(
            id: "claude", displayName: "Claude", glyph: .claude,
            fidelity: .official, status: .ok,
            windows: [LimitWindow(id: "session", label: "Session", usedFraction: 0.47)]
        )
        let activity = ActivitySummary(sessions: [
            session("codenotch-6f", .idle, minutes: 0),
            session("hivinz-web-2f", .busy, minutes: 1),
            session("codenotch-18", .waiting, minutes: 3)
        ])

        let view = TooltipCard(snapshot: snapshot, activity: activity, now: Date())
            .padding(20)
            .background(Color.black)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.nsImage)

        // Three sessions of two lines each, under the window rows: a card that
        // silently collapsed would still render, just far too short.
        XCTAssertGreaterThan(image.size.height, NotchLayout.cardWidth * 0.5,
                             "the card laid out far shorter than three sessions need")
        XCTAssertGreaterThan(image.size.width, NotchLayout.cardWidth)

        if let path = ProcessInfo.processInfo.environment["TOOLTIP_RENDER_PATH"] {
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?
                .representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path))
        }
    }

    func testCodexCardRendersAccountActivity() throws {
        let usage = CodexTokenUsage(
            summary: .init(lifetimeTokens: 280_000, peakDailyTokens: 150_000,
                            longestRunningTurnSeconds: 4020,
                            currentStreakDays: 2, longestStreakDays: 11),
            dailyUsageBuckets: [
                .init(startDate: "2026-08-25", tokens: 48_000),
                .init(startDate: "2026-09-03", tokens: 192_000),
                .init(startDate: "2026-09-08", tokens: 40_000)
            ]
        )
        let snapshot = ProviderSnapshot(
            id: "codex", displayName: "Codex", glyph: .openai,
            fidelity: .official, status: .ok,
            windows: [
                LimitWindow(id: "primary", label: "5h limit", usedFraction: 0),
                LimitWindow(id: "secondary", label: "Weekly limit", usedFraction: 0.28)
            ],
            tokenUsage: usage
        )
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 9))!
        let view = TooltipCard(snapshot: snapshot, now: now)
            .padding(20)
            .background(Color.black)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.nsImage)
        XCTAssertGreaterThan(
            image.size.height,
            NotchLayout.cardHeight(windowCount: 2) + NotchLayout.codexChartHeight,
            "the account activity section was not included in the rendered card"
        )

        if let path = ProcessInfo.processInfo.environment["CODEX_TOOLTIP_RENDER_PATH"] {
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?
                .representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path))
        }
    }

    /// The glass is masked by this one outline, so anything it fails to cover
    /// is a piece of the tooltip left unpainted.
    func testTheSilhouetteIsOneShapeCoveringCardAndTail() {
        for direction in [NotchEdge.TooltipDirection.leading, .trailing, .down, .up] {
            let horizontal = direction == .leading || direction == .trailing
            // The tail is long in the direction it points, whichever that is.
            let tailLength = NotchLayout.tailLength
            let rect = horizontal
                ? CGRect(x: 0, y: 0, width: NotchLayout.cardWidth + tailLength, height: 200)
                : CGRect(x: 0, y: 0, width: NotchLayout.cardWidth, height: 200 + tailLength)

            let path = TooltipSilhouette(direction: direction).path(in: rect)
            XCTAssertFalse(path.isEmpty, "\(direction) produced no outline at all")

            let bounds = path.boundingRect
            XCTAssertEqual(bounds.minX, rect.minX, accuracy: 0.5, "\(direction)")
            XCTAssertEqual(bounds.minY, rect.minY, accuracy: 0.5, "\(direction)")
            XCTAssertEqual(bounds.maxX, rect.maxX, accuracy: 0.5, "\(direction)")
            XCTAssertEqual(bounds.maxY, rect.maxY, accuracy: 0.5, "\(direction)")

            // The middle of the card, then a point just past the card's edge on
            // the tail's centre line: one shape has to hold both.
            let cardCentre: CGPoint
            let insideTail: CGPoint
            switch direction {
            case .leading:
                cardCentre = CGPoint(x: (rect.width - tailLength) / 2, y: rect.midY)
                insideTail = CGPoint(x: rect.width - tailLength + 1, y: rect.midY)
            case .trailing:
                cardCentre = CGPoint(x: tailLength + (rect.width - tailLength) / 2, y: rect.midY)
                insideTail = CGPoint(x: tailLength - 1, y: rect.midY)
            case .down:
                cardCentre = CGPoint(x: rect.midX, y: tailLength + (rect.height - tailLength) / 2)
                insideTail = CGPoint(x: rect.midX, y: tailLength - 1)
            case .up:
                cardCentre = CGPoint(x: rect.midX, y: (rect.height - tailLength) / 2)
                insideTail = CGPoint(x: rect.midX, y: rect.height - tailLength + 1)
            }

            XCTAssertTrue(path.contains(cardCentre), "\(direction) missed the card")
            XCTAssertTrue(path.contains(insideTail), "\(direction) missed the tail")
        }
    }

    /// The tail slides along the card to stay on the cell it points at, and the
    /// glass is masked by this outline — a silhouette that ignored the nudge
    /// would leave the tail unpainted where it actually is.
    func testTheSilhouetteFollowsTheTailsOffset() {
        for direction in [NotchEdge.TooltipDirection.leading, .trailing, .down, .up] {
            let horizontal = direction == .leading || direction == .trailing
            let tailLength = NotchLayout.tailLength
            let rect = horizontal
                ? CGRect(x: 0, y: 0, width: NotchLayout.cardWidth + tailLength, height: 200)
                : CGRect(x: 0, y: 0, width: NotchLayout.cardWidth, height: 200 + tailLength)
            // A whole tail's width, so the centre line the tail used to sit on
            // is now clear of it.
            let nudge = NotchLayout.tailHeight

            let path = TooltipSilhouette(direction: direction, tailOffset: nudge).path(in: rect)

            // Just past the card's edge on the unmoved centre line: a point only
            // the tail can ever cover.
            let wasOnCentre: CGPoint
            switch direction {
            case .leading:  wasOnCentre = CGPoint(x: rect.width - tailLength + 1, y: rect.midY)
            case .trailing: wasOnCentre = CGPoint(x: tailLength - 1, y: rect.midY)
            case .down:     wasOnCentre = CGPoint(x: rect.midX, y: tailLength - 1)
            case .up:       wasOnCentre = CGPoint(x: rect.midX, y: rect.height - tailLength + 1)
            }
            // The offset runs along the card: across the tail's own direction.
            let nowOnCentre = horizontal
                ? CGPoint(x: wasOnCentre.x, y: wasOnCentre.y + nudge)
                : CGPoint(x: wasOnCentre.x + nudge, y: wasOnCentre.y)

            XCTAssertTrue(path.contains(nowOnCentre),
                          "\(direction): the outline did not follow the tail's offset")
            XCTAssertFalse(path.contains(wasOnCentre),
                           "\(direction): the outline left a tail behind where the tail no longer is")
        }
    }
}

/// The pace tick on the card's bars: a white mark where the fill *should* be,
/// a quarter along in used mode for a window a quarter through its cycle,
/// mirrored to three-quarters when the bar reads remaining — and drawn only
/// while the deficit option is on.
@MainActor
final class PaceMarkerRenderTests: XCTestCase {
    private let scale: CGFloat = 2

    private func snapshot(now: Date) -> ProviderSnapshot {
        ProviderSnapshot(
            id: "pace", displayName: "Pace", glyph: .amp, fidelity: .official,
            status: .ok,
            windows: [LimitWindow(id: "w", label: "Session", usedFraction: 0.8,
                                  resetsAt: now.addingTimeInterval(2700), duration: 3600)],
            headlineID: "w", plan: nil
        )
    }

    /// The solid card in either appearance. Light ink is what the glass card
    /// draws in the light appearance, but a renderer cannot draw the glass
    /// itself, and the tests read the bar's fill, not the card around it.
    private func render(snapshot: ProviderSnapshot, now: Date, light: Bool = false) throws -> NSBitmapImageRep {
        let view = TooltipCard(snapshot: snapshot, now: now, direction: .down)
            .padding(20)
            .background(Color.black)
            .environment(\.colorScheme, light ? .light : .dark)
            .environment(\.notchSurfaceStyle, .solid)
            .environment(\.notchCardSurfaceStyle, .solid)
            .environment(\.codenotchAccentColor, .blue)
            .environment(\.colorTransitionStyle, .hardStep)
            .environment(\.codenotchHeadlessGlass, true)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
    }

    /// Device pixels from the card's own metrics, so the probe follows the
    /// layout rather than pinning a number the frame owns.
    private func markerColumn(fraction: CGFloat) -> Int {
        let track = NotchLayout.cardWidth - 2 * NotchLayout.cardPadding
        return Int(((20 + NotchLayout.cardPadding + track * fraction) * scale).rounded())
    }

    private func isMarkerWhite(_ color: NSColor) -> Bool {
        color.alphaComponent > 0.5
            && color.redComponent > 0.9 && color.greenComponent > 0.9 && color.blueComponent > 0.9
    }

    /// The critical band's fixed orange — 0.8 used sits above the critical
    /// limit whatever the accent is.
    private func isCriticalOrange(_ color: NSColor) -> Bool {
        color.alphaComponent > 0.5
            && color.redComponent > 0.85
            && color.greenComponent > 0.15 && color.greenComponent < 0.45
            && color.blueComponent < 0.2
    }

    /// The bare track: white at 17.6% over the card — a neutral grey, about
    /// 0.23 over a clear card and 0.35 over the solid one, which is what the
    /// card draws once a notch has been shown in the same test run.
    private func isBarTrack(_ color: NSColor) -> Bool {
        guard color.alphaComponent > 0.5 else { return false }
        let channels = [color.redComponent, color.greenComponent, color.blueComponent]
        return channels.allSatisfy { $0 > 0.08 && $0 < 0.45 }
            && channels.max()! - channels.min()! < 0.06
    }

    /// A white pixel with the expected bar colour 12pt either side — title and
    /// percentage text are white too, but nothing orange or track-grey sits
    /// beside them, so only the tick matches.
    private func markerPresent(in pixels: NSBitmapImageRep, column: Int,
                               neighbor: (NSColor) -> Bool) -> Bool {
        let reach = Int((12 * scale).rounded())
        for y in 0..<pixels.pixelsHigh {
            for x in (column - 1)...(column + 1) {
                guard let center = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let left = pixels.colorAt(x: x - reach, y: y)?.usingColorSpace(.sRGB),
                      let right = pixels.colorAt(x: x + reach, y: y)?.usingColorSpace(.sRGB)
                else { continue }
                if isMarkerWhite(center) && neighbor(left) && neighbor(right) { return true }
            }
        }
        return false
    }

    func testPaceMarkerMarksExpectedBurnInBothModes() throws {
        let paceKey = Preferences.showUsagePaceKey
        let remainingKey = Preferences.showsRemainingInNotchKey
        let savedPace = UserDefaults.standard.object(forKey: paceKey)
        let savedRemaining = UserDefaults.standard.object(forKey: remainingKey)
        defer {
            if let savedPace { UserDefaults.standard.set(savedPace, forKey: paceKey) }
            else { UserDefaults.standard.removeObject(forKey: paceKey) }
            if let savedRemaining { UserDefaults.standard.set(savedRemaining, forKey: remainingKey) }
            else { UserDefaults.standard.removeObject(forKey: remainingKey) }
        }
        UserDefaults.standard.set(true, forKey: paceKey)

        let now = Date()
        let card = snapshot(now: now)

        // A quarter through the cycle: the tick sits a quarter along the bar,
        // on the orange fill.
        UserDefaults.standard.set(false, forKey: remainingKey)
        let used = try render(snapshot: card, now: now)
        XCTAssertTrue(markerPresent(in: used, column: markerColumn(fraction: 0.25),
                                    neighbor: isCriticalOrange),
                      "used mode: no pace tick a quarter along the bar")

        // The same moment reads as three-quarters expected left — the tick
        // mirrors with the bar, onto the bare track past the short fill.
        UserDefaults.standard.set(true, forKey: remainingKey)
        let remaining = try render(snapshot: card, now: now)
        XCTAssertTrue(markerPresent(in: remaining, column: markerColumn(fraction: 0.75),
                                    neighbor: isBarTrack),
                      "remaining mode: no pace tick three-quarters along the bar")

        // The tick belongs to the deficit option: off, the bar carries none.
        UserDefaults.standard.set(false, forKey: paceKey)
        UserDefaults.standard.set(false, forKey: remainingKey)
        let off = try render(snapshot: card, now: now)
        XCTAssertFalse(markerPresent(in: off, column: markerColumn(fraction: 0.25),
                                     neighbor: isCriticalOrange),
                       "pace off: the bar carries a tick it should not")
    }

    /// When `usedFraction` is invalid, `usagePace(now:)` returns nil and hides
    /// the pace text; the bar's pace tick must stay hidden too.
    func testPaceMarkerHiddenWhenUsedFractionIsInvalid() throws {
        let paceKey = Preferences.showUsagePaceKey
        let remainingKey = Preferences.showsRemainingInNotchKey
        let savedPace = UserDefaults.standard.object(forKey: paceKey)
        let savedRemaining = UserDefaults.standard.object(forKey: remainingKey)
        defer {
            if let savedPace { UserDefaults.standard.set(savedPace, forKey: paceKey) }
            else { UserDefaults.standard.removeObject(forKey: paceKey) }
            if let savedRemaining { UserDefaults.standard.set(savedRemaining, forKey: remainingKey) }
            else { UserDefaults.standard.removeObject(forKey: remainingKey) }
        }
        UserDefaults.standard.set(true, forKey: paceKey)
        UserDefaults.standard.set(false, forKey: remainingKey)

        let now = Date()
        let invalid = ProviderSnapshot(
            id: "pace", displayName: "Pace", glyph: .amp, fidelity: .official, status: .ok,
            windows: [LimitWindow(id: "w", label: "Session", usedFraction: -0.1,
                                  resetsAt: now.addingTimeInterval(2700), duration: 3600)],
            headlineID: "w", plan: nil)
        XCTAssertNil(invalid.windows[0].usagePace(now: now))
        let on = try render(snapshot: invalid, now: now)

        UserDefaults.standard.set(false, forKey: paceKey)
        let off = try render(snapshot: invalid, now: now)

        // Compare the tick column across the full height: because `usagePace`
        // is nil, turning pace on must draw nothing extra at 0.25 (neither the
        // tick nor its dark edge).
        let column = markerColumn(fraction: 0.25)
        var maxDelta: CGFloat = 0
        for y in 0..<min(on.pixelsHigh, off.pixelsHigh) {
            for x in (column - 2)...(column + 2) {
                guard let a = on.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let b = off.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let delta = max(abs(a.redComponent - b.redComponent),
                                abs(a.greenComponent - b.greenComponent),
                                abs(a.blueComponent - b.blueComponent))
                maxDelta = max(maxDelta, delta)
            }
        }
        XCTAssertLessThan(maxDelta, 0.05,
                          "invalid usedFraction: pace text is hidden but the bar still draws a pace tick")
    }

    /// The rows of one column that are the critical orange — the bar's
    /// thickness wherever that column crosses the fill.
    private func orangeRows(in pixels: NSBitmapImageRep, column: Int) -> [Int] {
        (0..<pixels.pixelsHigh).filter { y in
            pixels.colorAt(x: column, y: y)?.usingColorSpace(.sRGB).map(isCriticalOrange) ?? false
        }
    }

    private func isEdgeDark(_ color: NSColor) -> Bool {
        color.alphaComponent > 0.5
            && color.redComponent < 0.2 && color.greenComponent < 0.2 && color.blueComponent < 0.2
    }

    /// The tick sat inside the bar's stack once, and the bar grew to the
    /// tick's height instead of the tick sticking out of the bar. The bar
    /// keeps `barHeight` with the tick on; the tick's ends clear it above
    /// and below; and over the fill it carries the dark edge that keeps it
    /// readable on a light fill.
    func testPaceMarkerOverhangsABarThatKeepsItsHeight() throws {
        let paceKey = Preferences.showUsagePaceKey
        let remainingKey = Preferences.showsRemainingInNotchKey
        let savedPace = UserDefaults.standard.object(forKey: paceKey)
        let savedRemaining = UserDefaults.standard.object(forKey: remainingKey)
        defer {
            if let savedPace { UserDefaults.standard.set(savedPace, forKey: paceKey) }
            else { UserDefaults.standard.removeObject(forKey: paceKey) }
            if let savedRemaining { UserDefaults.standard.set(savedRemaining, forKey: remainingKey) }
            else { UserDefaults.standard.removeObject(forKey: remainingKey) }
        }
        UserDefaults.standard.set(false, forKey: remainingKey)

        let now = Date()
        let card = snapshot(now: now)
        // Well clear of the tick, on the fill: 0.8 used, tick at 0.25.
        let barColumn = markerColumn(fraction: 0.6)

        UserDefaults.standard.set(false, forKey: paceKey)
        let off = try render(snapshot: card, now: now)
        UserDefaults.standard.set(true, forKey: paceKey)
        let on = try render(snapshot: card, now: now)

        let barOff = orangeRows(in: off, column: barColumn)
        let barOn = orangeRows(in: on, column: barColumn)
        let expected = Int((NotchLayout.barHeight * scale).rounded())
        XCTAssertEqual(barOff.count, expected, "pace off: the bar is not barHeight tall")
        XCTAssertEqual(barOn.count, expected, "pace on: the tick changed the bar's height")
        XCTAssertEqual(barOn, barOff, "pace on: the tick moved the bar")
        XCTAssertEqual(on.pixelsHigh, off.pixelsHigh, "pace on: the tick changed the card's height")
        let top = try XCTUnwrap(barOn.first)
        let bottom = try XCTUnwrap(barOn.last)

        // The tick's column: whichever of the three around its centre is
        // white on the most rows near the bar.
        let near = (top - Int(4 * scale))...(bottom + Int(4 * scale))
        let tickColumn = markerColumn(fraction: 0.25)
        let whiteRows = ((tickColumn - 1)...(tickColumn + 1)).map { x in
            near.filter { y in on.colorAt(x: x, y: y)?.usingColorSpace(.sRGB).map(isMarkerWhite) ?? false }
        }.max { $0.count < $1.count } ?? []
        let tickTop = try XCTUnwrap(whiteRows.first, "pace on: no tick on the bar")
        let tickBottom = try XCTUnwrap(whiteRows.last)
        // 2pt each side: the tick's height is whole points, so its ends
        // land on whole device pixels with nothing for antialiasing to take.
        let overhang = Int((2 * scale).rounded())
        XCTAssertGreaterThanOrEqual(top - tickTop, overhang, "the tick does not stick out 2pt above the bar")
        XCTAssertGreaterThanOrEqual(tickBottom - bottom, overhang, "the tick does not stick out 2pt below the bar")

        let middle = (top + bottom) / 2
        let edged = ((tickColumn - 4)...(tickColumn + 4)).contains { x in
            on.colorAt(x: x, y: middle)?.usingColorSpace(.sRGB).map(isEdgeDark) ?? false
        }
        XCTAssertTrue(edged, "the tick carries no dark edge over the fill")
    }

    /// In the light appearance the tick is black with a white edge, and the
    /// bar keeps its height there too.
    func testPaceMarkerInTheLightAppearanceIsBlackWithAWhiteEdge() throws {
        let paceKey = Preferences.showUsagePaceKey
        let remainingKey = Preferences.showsRemainingInNotchKey
        let savedPace = UserDefaults.standard.object(forKey: paceKey)
        let savedRemaining = UserDefaults.standard.object(forKey: remainingKey)
        defer {
            if let savedPace { UserDefaults.standard.set(savedPace, forKey: paceKey) }
            else { UserDefaults.standard.removeObject(forKey: paceKey) }
            if let savedRemaining { UserDefaults.standard.set(savedRemaining, forKey: remainingKey) }
            else { UserDefaults.standard.removeObject(forKey: remainingKey) }
        }
        UserDefaults.standard.set(true, forKey: paceKey)
        UserDefaults.standard.set(false, forKey: remainingKey)

        let now = Date()
        let pixels = try render(snapshot: snapshot(now: now), now: now, light: true)
        let bar = orangeRows(in: pixels, column: markerColumn(fraction: 0.6))
        XCTAssertEqual(bar.count, Int((NotchLayout.barHeight * scale).rounded()),
                       "light: the tick changed the bar's height")
        let middle = try XCTUnwrap(bar.first) + bar.count / 2
        // Black in the middle, white on both sides of it: the reverse of the
        // dark appearance's tick, which has the same two colours.
        func colour(_ x: Int) -> NSColor? { pixels.colorAt(x: x, y: middle)?.usingColorSpace(.sRGB) }
        let column = markerColumn(fraction: 0.25)
        let core = try XCTUnwrap(((column - 1)...(column + 1)).first { colour($0).map(isEdgeDark) ?? false },
                                 "light: no black tick on the bar")
        XCTAssertTrue(((core - 3)...(core - 1)).contains { colour($0).map(isMarkerWhite) ?? false },
                      "light: no white edge before the tick")
        XCTAssertTrue(((core + 1)...(core + 3)).contains { colour($0).map(isMarkerWhite) ?? false },
                      "light: no white edge after the tick")
    }

    /// When the session and the week stand at the same point of their cycles,
    /// the main ring's tick and the outside weekly ring's point the same way.
    /// At a Retina screen's scale, some background must still show between
    /// their edges, or the two read as one mark.
    func testAlignedRingTicksLeaveAGapAtRetinaScale() throws {
        let pad: CGFloat = 8
        func render(pace: Double?) throws -> NSBitmapImageRep {
            let ring = ProviderRing(usedFraction: 0.62, glyph: .opencode, weeklyFraction: 0.6,
                                    weeklyRing: .outside,
                                    paceMarkerFraction: pace, weeklyPaceMarkerFraction: pace)
                .padding(pad)
                .background(Color(white: 0.5))
                .environment(\.colorScheme, .dark)
                .environment(\.codenotchAccentColor, .blue)
            let renderer = ImageRenderer(content: ring)
            renderer.scale = scale
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        // Both ticks at 0.5, straight down from the centre; the same ring
        // without them says what each probed pixel would be otherwise.
        let on = try render(pace: 0.5)
        let off = try render(pace: nil)
        let centre = Int(((pad + NotchLayout.ringDiameter / 2) * scale).rounded())
        func luminance(_ pixels: NSBitmapImageRep, x: Int, radius: CGFloat) -> CGFloat {
            let y = centre + Int((radius * scale).rounded(.down))
            let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
            return c.map { ($0.redComponent + $0.greenComponent + $0.blueComponent) / 3 } ?? 0
        }
        func change(atRadius radius: CGFloat) -> CGFloat {
            ((centre - 1)...centre).map {
                abs(luminance(on, x: $0, radius: radius) - luminance(off, x: $0, radius: radius))
            }.max() ?? 0
        }

        let headlineRadius = (NotchLayout.ringDiameter - NotchLayout.trackStroke) / 2
        XCTAssertGreaterThan(change(atRadius: headlineRadius), 0.3, "no main ring pace tick")
        XCTAssertGreaterThan(change(atRadius: NotchLayout.weeklyOutsideRadius), 0.2, "no weekly ring pace tick")
        // The main tick's dark edge, just inside the track's outer edge.
        XCTAssertLessThan(luminance(on, x: centre, radius: NotchLayout.ringDiameter / 2 - RingPaceMarker.edge / 2),
                          0.25, "the main ring's pace tick carries no edge")
        // Between the main ring's outer edge and the weekly tick's: untouched.
        let between = (NotchLayout.ringDiameter / 2
                       + NotchLayout.weeklyOutsideRadius - RingPaceMarker.weeklyLength / 2 - RingPaceMarker.edge) / 2
        XCTAssertLessThan(change(atRadius: between), 0.05,
                          "aligned, the two pace ticks' edges meet with no background between them")
    }

    /// The tick's design widths are fractions of a device pixel, and the
    /// renderer snaps a stroke's edges to the pixel grid, so the tick drew 1
    /// or 2 pixels wide by where it stood and changed width as it moved. It
    /// is drawn in whole pixels now, the same count at any offset, at every
    /// display scale, for the bar's and both rings' widths.
    func testPaceTickDrawsTheSameWholePixelsWhereverItStands() throws {
        for displayScale: CGFloat in [1, 2, 3] {
            for width in [Design.px(2), RingPaceMarker.weeklyWidth] {
                let expected = Int((Design.devicePixels(width, scale: displayScale) * displayScale).rounded())
                for step in 0..<10 {
                    let offset = CGFloat(step) / 10
                    let tick = PaceTick(width: width, length: 6, edge: RingPaceMarker.edge)
                        .offset(x: offset)
                        .frame(width: 12, height: 10)
                        .background(Color(white: 0.5))
                        .environment(\.colorScheme, .dark)
                    let renderer = ImageRenderer(content: tick)
                    renderer.scale = displayScale
                    let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                    let middle = pixels.pixelsHigh / 2
                    let core = (0..<pixels.pixelsWide).filter { x in
                        guard let c = pixels.colorAt(x: x, y: middle)?.usingColorSpace(.sRGB) else { return false }
                        return c.redComponent > 0.9 && c.greenComponent > 0.9 && c.blueComponent > 0.9
                    }.count
                    XCTAssertEqual(core, expected,
                                   "width \(width)pt at \(displayScale)x, offset \(offset)pt: \(core) white pixels, not \(expected)")
                }
            }
        }
    }

    /// A ring's tick is turned to its angle with `rotationEffect`, and the
    /// notch's size choice, the corner passage and the Dock chat scale the
    /// rings with `scaleEffect`, both after layout. The renderer snaps the
    /// tick's edges before either, on the display's own grid, so the
    /// display's whole pixels are what keep the tick even there too: the ink
    /// it draws stays the same at every offset, at every angle and size. A
    /// width of 1.5 display pixels came out as 1 or 2 pixels' worth by where
    /// the tick sat, whatever the angle — about 0.84 or 1.67 at Small.
    func testPaceTickKeepsItsInkInsideARotationOrScaleEffect() throws {
        let displayScale: CGFloat = 2
        // Ring angles off and on the axes; Small and Large, the Dock chat's
        // badge, and about what a notch merged with the hardware's is drawn at.
        let transforms: [(degrees: Double, scale: CGFloat)] = [
            (30, 1), (45, 1), (90, 1), (135, 1),
            (0, NotchSize.small.scale), (0, NotchSize.large.scale),
            (0, 49 / NotchLayout.ringDiameter), (30, 0.5),
        ]
        for (degrees, drawingScale) in transforms {
            for width in [Design.px(2), RingPaceMarker.weeklyWidth] {
                var inks: [CGFloat] = []
                for step in 0..<10 {
                    let tick = PaceTick(width: width, length: 6, edge: RingPaceMarker.edge)
                        .offset(x: CGFloat(step) / 10)
                        .frame(width: 12, height: 12)
                        .rotationEffect(.degrees(degrees))
                        .scaleEffect(drawingScale)
                        .background(Color.black)
                        .environment(\.colorScheme, .dark)
                    let renderer = ImageRenderer(content: tick)
                    renderer.scale = displayScale
                    let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                    var ink: CGFloat = 0
                    for y in 0..<pixels.pixelsHigh {
                        for x in 0..<pixels.pixelsWide {
                            ink += pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0
                        }
                    }
                    inks.append(ink)
                }
                let least = try XCTUnwrap(inks.min()), most = try XCTUnwrap(inks.max())
                XCTAssertGreaterThan(least, 0, "width \(width)pt at \(degrees)° scaled \(drawingScale): no tick drawn")
                XCTAssertLessThan(most / least, 1.2,
                                  "width \(width)pt at \(degrees)° scaled \(drawingScale): ink ranges \(least) to \(most) by offset")
            }
        }
    }

    /// The same on a bar in the card, as the tick moves along it with time:
    /// two device pixels wherever it stands. It drew one pixel wide in some
    /// places and two in others before.
    func testPaceMarkerKeepsItsWidthAsItMovesAlongTheBar() throws {
        let paceKey = Preferences.showUsagePaceKey
        let remainingKey = Preferences.showsRemainingInNotchKey
        let savedPace = UserDefaults.standard.object(forKey: paceKey)
        let savedRemaining = UserDefaults.standard.object(forKey: remainingKey)
        defer {
            if let savedPace { UserDefaults.standard.set(savedPace, forKey: paceKey) }
            else { UserDefaults.standard.removeObject(forKey: paceKey) }
            if let savedRemaining { UserDefaults.standard.set(savedRemaining, forKey: remainingKey) }
            else { UserDefaults.standard.removeObject(forKey: remainingKey) }
        }
        UserDefaults.standard.set(true, forKey: paceKey)
        UserDefaults.standard.set(false, forKey: remainingKey)

        let now = Date()
        let expected = Int((Design.devicePixels(Design.px(2), scale: scale) * scale).rounded())
        // Steps of about 1.09 device pixels, so twelve of them land the tick
        // across a whole pixel's worth of fractions, all on the 0.8-used fill.
        for step in 0..<12 {
            let elapsed = 0.2 + Double(step) * 0.0027
            let card = ProviderSnapshot(
                id: "pace", displayName: "Pace", glyph: .amp, fidelity: .official, status: .ok,
                windows: [LimitWindow(id: "w", label: "Session", usedFraction: 0.8,
                                      resetsAt: now.addingTimeInterval(3600 * (1 - elapsed)), duration: 3600)],
                headlineID: "w", plan: nil)
            let pixels = try render(snapshot: card, now: now)
            let bar = orangeRows(in: pixels, column: markerColumn(fraction: 0.75))
            let middle = try XCTUnwrap(bar.first) + bar.count / 2
            let column = markerColumn(fraction: CGFloat(elapsed))
            let core = ((column - 6)...(column + 6)).filter { x in
                pixels.colorAt(x: x, y: middle)?.usingColorSpace(.sRGB).map(isMarkerWhite) ?? false
            }.count
            XCTAssertEqual(core, expected, "tick \(elapsed) along the bar: \(core) pixels wide, not \(expected)")
        }
    }
}
