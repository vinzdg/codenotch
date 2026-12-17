import XCTest
import SwiftUI
@testable import Codenotch

@MainActor
final class HoverSizeTests: XCTestCase {
    private struct Display: ScreenDescribing {
        var frameValue = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        var visibleFrameValue: CGRect { frameValue }
        var hardwareNotch: HardwareNotch? = HardwareNotch(width: 220, height: 38)
    }

    private let away = CGPoint(x: -300, y: -300)

    private func settle(_ duration: TimeInterval = 0.55) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    private func controller(merged: Bool = true, hold: NotchKeepOpen = .always,
                            hover: NotchSize? = .medium, edge: NotchEdge = .top,
                            count: Int = 3, active: Bool = false) -> NotchWindowController {
        let c = NotchWindowController()
        c.autoHideMode = .never
        c.model.edge = edge
        c.model.surfaceStyle = .solid
        c.model.joinsCutout = merged
        c.model.snapshots = (0..<count).map {
            ProviderSnapshot(id: "p\($0)", displayName: "P", glyph: .claude,
                             fidelity: .official, status: .ok, windows: [])
        }
        c.prime(scale: 0.8)
        c.apply(keepOpen: hold, sessionActive: active, hoverSize: hover, readingsBeforeMerge: true)
        c.relocate(on: Display())
        return c
    }

    private let smallDisplay = Display(hardwareNotch: HardwareNotch(width: 185, height: 32))

    func testAcrossReadingIsLevelWithoutHoverSizing() throws {
        for display in [smallDisplay, Display()] {
            let c = controller(hover: nil, count: 1)
            defer { c.stop() }
            let host = try host(c, readings: true, display: display)
            defer { host.window?.orderOut(nil) }
            let m = c.model
            XCTAssertNil(m.hoverSize)
            XCTAssertTrue(m.readsAcrossTheCutout)
            let root = try XCTUnwrap(host.layer?.presentation())
            // Measure the text layer, since the ink need not be centred
            // between the font's ascenders and descenders.
            var readings = [CGRect]()
            func visit(_ layer: CALayer) {
                guard !layer.isHidden, layer.opacity > 0 else { return }
                let size = layer.bounds.size
                if layer.contents != nil, size.width > size.height, size.height > NotchLayout.percentLineHeight + 1 {
                    readings.append(layer.convert(layer.bounds, to: root))
                }
                layer.sublayers?.forEach(visit)
            }
            visit(root)
            XCTAssertEqual(readings.count, 1)
            let reading = try XCTUnwrap(readings.first)
            XCTAssertEqual(root.bounds.maxY - reading.midY,
                           m.ringAcross * m.sizeScale - NotchRootView.bezelBleed, accuracy: 0.6)
        }
    }

    func testHoverStartsAtThePaintedCentre() throws {
        let c = controller(count: 2)
        defer { c.stop() }
        let host = try host(c, readings: false, display: smallDisplay)
        defer { host.window?.orderOut(nil) }
        var wall: CGRect?
        let backing = try XCTUnwrap(host.window).backingScaleFactor
        func sample() throws -> [CGRect] {
            var rings = [CGRect]()
            _ = try checkPresentation(XCTUnwrap(host.layer?.presentation()), count: 2, wall: &wall,
                                      display: smallDisplay, backing: backing) { rings.append($0) }
            return rings
        }
        // Hold the spring at its first frame long enough to see any part
        // of the translation that jumps straight to its destination. The
        // spring itself, whatever the host says about reducing motion: with
        // none there is no first frame to hold.
        let spring = NotchMotion.hoverSize.delay(0.25)
        for hover in [true, false] {
            let before = try sample()
            withAnimation(spring) { c.model.isHoverSized = hover }
            settle(0.08)
            for (start, first) in zip(before, try sample()) {
                XCTAssertEqual(first.midX, start.midX, accuracy: 0.001, "hover \(hover)")
                XCTAssertEqual(first.midY, start.midY, accuracy: 0.001, "hover \(hover)")
            }
            settle(1)
            XCTAssertNotEqual(try sample().first?.width, before.first?.width)
        }
    }

    func testHoverPresentation() throws {
        try checkHoverPresentation(on: Display())
    }

    func testHoverPresentationOnSmallDisplay() throws {
        try checkHoverPresentation(on: smallDisplay)
    }

    private func checkHoverPresentation(on display: Display) throws {
        // Every frame of the spring is held to the outline at Retina
        // precision. On a 1x display some frames between round outside it.
        try XCTSkipIf((NSScreen.main?.backingScaleFactor ?? 1) < 2, "Needs a Retina display")
        for size in NotchSize.allCases {
            for count in 1...4 {
                for readings in [false, true] {
                    let name = "\(size), \(count) rings, merged readings \(readings)"
                    try XCTContext.runActivity(named: name) { _ in
                        try checkHover(count: count, size: size, readings: readings, display: display)
                    }
                }
            }
        }
    }

    private func host(_ c: NotchWindowController, readings: Bool, paired: Bool = false,
                      display: Display) throws -> NSView {
        let count = c.model.snapshots.count
        let m = c.model
        m.showsNotchReadings = readings
        m.weeklyRing = .outside
        m.weeklyRingDashed = true
        m.weeklyReading = paired
        m.snapshots = (0..<count).map { i in
            ProviderSnapshot(id: "p\(i)", displayName: "P", glyph: [.claude, .antigravity, .cursor, .openai][i],
                             fidelity: .official, status: .ok,
                             windows: [LimitWindow(id: "w", label: "Session", usedFraction: [0.12, 0.48, 0, 0.13][i]),
                                       LimitWindow(id: "week", label: "Week", usedFraction: 0.2)],
                             headlineID: "w", weeklyID: "week")
        }
        m.sessions = ["p0": [AgentSession(id: "1", name: "P", detail: "", state: .busy, waitingFor: nil, since: Date())]]
        c.relocate(on: display)
        let host = try XCTUnwrap(c.panelContentViewForTesting)
        let window = try XCTUnwrap(host.window)
        window.alphaValue = 0.002
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        settle(0.4)
        return host
    }

    private func checkHover(count: Int, size: NotchSize, readings: Bool, display: Display) throws {
        let c = controller(hover: size, count: count)
        defer { c.stop() }
        let m = c.model
        let paired = count == 4 && !readings
        let host = try host(c, readings: readings, paired: paired, display: display)
        defer { host.window?.orderOut(nil) }
        if paired {
            XCTAssertEqual(ProviderReading(snapshot: m.snapshots[1], weeklyRing: .outside,
                                           showsWeeklyReading: true).text, "48%/20%")
        }
        var wall: CGRect?
        let backing = try XCTUnwrap(host.window).backingScaleFactor
        func sample() throws -> (CGFloat, Float, Float) {
            try checkPresentation(XCTUnwrap(host.layer?.presentation()), count: count, wall: &wall,
                                  display: display, backing: backing)
        }
        let (base, initial, across) = try sample()
        if let wall {
            XCTAssertEqual(host.bounds.maxY - wall.midY,
                           m.ringAcross * m.sizeScale - NotchRootView.bezelBleed, accuracy: 0.6)
        }
        let full = NotchLayout.ringDiameter * size.scale
        let always = readings && count > 1
        XCTAssertEqual(initial, always ? 1 : 0)
        XCTAssertEqual(across, readings && count == 1 ? 1 : 0)
        // Reverse once with the text partway through its fade, then again
        // near the middle of the arc. Repeat a full opening after the return.
        // The spring itself: a host that reduces motion has no frames between.
        let spring = NotchMotion.hoverSize
        for leg in 0...5 {
            let hover = leg.isMultiple(of: 2)
            withAnimation(spring) { m.isHoverSized = hover }
            var widths = Set<CGFloat>()
            var faded = false
            let deadline = Date().addingTimeInterval(0.85)
            repeat {
                settle(0.008)
                let (width, alpha, _) = try sample()
                let progress = (width - base) / (full - base)
                if 0.02...0.98 ~= progress { widths.insert(width) }
                if alpha > 0 && alpha < 1 { faded = true }
                if always { XCTAssertEqual(alpha, 1) }
                if leg == 0 && progress > 0.93 { break }
                if leg == 1 && progress < 0.45 { break }
            } while Date() < deadline
            // Repeated reads of the model or a single settled frame cannot pass.
            XCTAssertGreaterThanOrEqual(widths.count, leg == 1 ? 3 : 6)
            if !always && leg >= 2 { XCTAssertTrue(faded) }
            let (width, alpha, wallAlpha) = try sample()
            if leg == 0 {
                XCTAssertLessThan(width, full)
                if !always { XCTAssertTrue(alpha > 0 && alpha < 1) }
            } else if leg == 1 {
                XCTAssertGreaterThan(width, base)
                XCTAssertLessThan(width, (base + full) / 2)
            } else {
                XCTAssertEqual(wallAlpha, hover ? 0 : across, accuracy: 0.01)
                XCTAssertEqual(width, hover ? full : base, accuracy: 0.1)
                XCTAssertEqual(alpha, hover || always ? 1 : 0, accuracy: 0.01)
            }
        }
    }

    func testHoverPresentationThroughController() throws {
        try checkController(on: Display())
        try checkController(on: smallDisplay)
    }

    private func checkController(on display: Display) throws {
        let c = controller(count: 1)
        defer { c.stop() }
        let host = try host(c, readings: true, display: display)
        defer { host.window?.orderOut(nil) }
        var wall: CGRect?
        let backing = try XCTUnwrap(host.window).backingScaleFactor
        func sample(folding: Bool = false) throws -> (width: CGFloat, under: Float, across: Float) {
            try checkPresentation(XCTUnwrap(host.layer?.presentation()), count: 1, wall: &wall,
                                  folding: folding, display: display, backing: backing)
        }
        let wallX = host.bounds.midX - (try XCTUnwrap(display.hardwareNotch)).width / 2
        let point = CGPoint(x: wallX + 7, y: 2)
        let base = try sample()
        XCTAssertEqual(base.across, 1)
        c.reduceMotion = { false }
        c.cursorMoved(at: point)
        settle(0.85)
        let full = try sample()
        XCTAssertEqual(full.under, 1, accuracy: 0.01)
        XCTAssertEqual(full.across, 0)
        c.cursorMoved(at: away)
        let deadline = Date().addingTimeInterval(1.5)
        var progress: CGFloat = 1
        repeat {
            settle(0.005)
            progress = (try sample().width - base.width) / (full.width - base.width)
        } while progress > 0.07 && Date() < deadline
        XCTAssertFalse(c.model.isHoverSized)
        XCTAssertLessThan(progress, 0.1)
        XCTAssertEqual(try sample().across, 0)
        c.foldForFullScreen()
        var peak: Float = 0
        for _ in 0..<80 {
            settle(0.008)
            peak = max(peak, try sample(folding: true).across)
        }
        XCTAssertEqual(peak, 0)
        XCTAssertFalse(c.model.isExpanded)

        // The controller opens straight to hover size from a folded notch.
        c.cursorMoved(at: point)
        XCTAssertTrue(c.model.isHoverSized)
        settle(0.85)
        XCTAssertEqual(try sample().under, 1, accuracy: 0.01)
        c.foldForFullScreen()
        settle(0.85)
        XCTAssertFalse(c.model.isExpanded)
        XCTAssertEqual(try sample(folding: true).under, 0)

        c.reduceMotion = { true }
        c.cursorMoved(at: point)
        settle(0.05)
        let reduced = try sample()
        XCTAssertEqual(reduced.under, 1)
        XCTAssertEqual(reduced.across, 0)
        XCTAssertTrue(c.model.isHoverSized)
        XCTAssertEqual(reduced.width, full.width, accuracy: 0.1)
        c.cursorMoved(at: away)
        settle()
        XCTAssertEqual(try sample().across, 1)
        c.foldForFullScreen()
        settle(0.05)
        XCTAssertEqual(try sample(folding: true).across, 0)
    }

    // Read the hosted layer tree in provider order, before the shared mask can
    // hide a misplaced label. The container's coordinate system is bottom-up.
    private func checkPresentation(_ root: CALayer, count: Int, wall: inout CGRect?, folding: Bool = false,
                                   display: Display, backing: CGFloat,
                                   observeRing: (CGRect) -> Void = { _ in }) throws
        -> (width: CGFloat, under: Float, across: Float) {
        var rings = [CGRect](), weeks = [CGRect](), glyphs = [CGRect]()
        var labels = [CALayer]()
        var across: CGRect?
        var acrossOpacity: Float = 0
        var spinner: CGRect?
        var outline: CAShapeLayer?
        let diameter = NotchLayout.ringDiameter
        func visit(_ layer: CALayer) {
            if layer.contents != nil { XCTAssertTrue((0...1).contains(layer.opacity)) }
            guard !layer.isHidden, layer.opacity > 0 else { return }
            let box = layer.convert(layer.bounds, to: root)
            let size = layer.bounds.size
            if size.width == diameter && layer.cornerRadius == diameter / 2 {
                rings.append(box)
                observeRing(box)
            } else if let shape = layer as? CAShapeLayer, size.width > 2 * diameter {
                outline = shape
            } else if let shape = layer as? CAShapeLayer, size.width == diameter {
                if abs(shape.lineWidth - NotchLayout.weeklyRingStroke) < 0.01 {
                    weeks.append(box)
                } else if abs(shape.lineWidth - NotchLayout.activityStroke) < 0.01 {
                    spinner = box
                }
            } else if size.width == size.height && abs(size.width - NotchLayout.glyphSize) < 1,
                      layer is CAShapeLayer {
                glyphs.append(box)
            } else if layer.contents != nil && size.width > size.height && size.height > 0 {
                if size.height > NotchLayout.percentLineHeight + 1 {
                    acrossOpacity = layer.opacity
                    across = box
                    if wall == nil { wall = box }
                    XCTAssertEqual(box, wall)
                } else {
                    labels.append(layer)
                }
            }
            layer.sublayers?.forEach(visit)
        }
        visit(root)
        let state = (rings.first?.width ?? 0, labels.first?.opacity ?? 0, acrossOpacity)
        // Folding deliberately swallows the whole cell behind the closing mask.
        if folding { return state }
        let surface = try XCTUnwrap(outline)
        let path = try XCTUnwrap(surface.path)
        func inside(_ x: CGFloat, _ y: CGFloat) -> Bool {
            path.contains(surface.convert(CGPoint(x: x, y: y), from: root))
        }
        func contains(_ rect: CGRect) -> Bool {
            [rect.minX, rect.maxX].allSatisfy { x in
                inside(x, rect.minY) && inside(x, rect.maxY)
            }
        }
        let rims = rings.map { ring in
            let radius = (NotchLayout.weeklyOutsideRadius + NotchLayout.weeklyRingStroke / 2) * ring.width / diameter
            return ring.insetBy(dx: ring.width / 2 - radius, dy: ring.height / 2 - radius)
        }
        for (left, right) in zip(rims, rims.dropFirst()) {
            XCTAssertLessThanOrEqual(left.maxX, right.minX, "Adjacent weekly rims overlap")
        }
        if let across {
            XCTAssertTrue(contains(across))
            XCTAssertFalse(rims.contains { $0.intersects(across) })
        }
        XCTAssertEqual(rings.count, count)
        XCTAssertEqual(weeks.count, count * 2)
        XCTAssertEqual(glyphs.count, count)
        XCTAssertTrue(labels.isEmpty || labels.count == count)
        let boxes = labels.map { $0.convert($0.bounds, to: root) }
        let hole = try XCTUnwrap(display.hardwareNotch)
        for (i, ring) in rings.enumerated() {
            XCTAssertTrue(abs(ring.midX - root.bounds.midX) + ring.width / 2 > hole.width / 2
                          || root.bounds.maxY - ring.minY > hole.height, "Hidden ring \(ring)")
            var centred = Array(weeks.dropFirst(2 * i).prefix(2)) + glyphs.dropFirst(i).prefix(1)
            if i == 0 { centred.append(try XCTUnwrap(spinner)) }
            for mark in centred {
                XCTAssertEqual(mark.midX, ring.midX, accuracy: 0.6)
                XCTAssertEqual(mark.midY, ring.midY, accuracy: 0.6)
            }
            let scale = ring.width / diameter
            // Layout can round a moving centre by half a device pixel.
            // The rim itself must stay on screen to that precision. Keep
            // the two-point probe just inside the path at the hidden top.
            XCTAssertLessThanOrEqual(rims[i].maxY, root.bounds.maxY + 0.5 / backing, "Rim above screen \(ring)")
            let radius = rims[i].width / 2 + 2
            for angle in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 12) {
                let y = min(ring.midY + radius * sin(angle), root.bounds.maxY + NotchRootView.bezelBleed - 0.001)
                XCTAssertTrue(inside(ring.midX + radius * cos(angle), y), "Rim outside \(ring)")
            }
            guard i < labels.count else { continue }
            let label = boxes[i]
            let offset = diameter / 2 + NotchLayout.ringLabelGap + NotchLayout.percentLineHeight / 2
            // The ring and its reading are laid out apart and each is
            // rounded to the pixel grid before the pair is scaled. On a 1x
            // display that is a whole point each way, times the ring's scale.
            let accuracy = backing >= 2 ? 0.6 : max(0.6, scale / backing)
            XCTAssertEqual(label.midX, ring.midX, accuracy: accuracy, "backing \(backing)")
            XCTAssertEqual(ring.midY - label.midY, offset * scale, accuracy: accuracy, "backing \(backing)")
            XCTAssertFalse(boxes.prefix(i).contains { $0.intersects(label) })
            XCTAssertFalse(rims.contains { $0.intersects(label) })
            if let across { XCTAssertFalse(across.intersects(label)) }
            if !contains(label) {
                // The transparent corners of a text layer can cross a fillet.
                // Render it without the mask so clipping cannot hide lost ink.
                let text = labels[i]
                let w = Int(ceil(text.bounds.width * 2)), h = Int(ceil(text.bounds.height * 2))
                let bitmap = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                bitmap.translateBy(x: 0, y: CGFloat(h))
                bitmap.scaleBy(x: 2, y: -2)
                // A faint reading can round to zero in an eight-bit bitmap.
                // Draw its backing at full opacity without touching the live layer.
                let copy = CALayer()
                copy.bounds = text.bounds
                copy.contentsScale = text.contentsScale
                copy.contents = text.contents
                copy.render(in: bitmap)
                let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
                // A partially covered edge pixel can straddle the outline.
                // Allow one Retina pixel in panel space for antialiasing.
                let scale = surface.convert(surface.bounds, to: root).width / surface.bounds.width
                let edge = path.copy(strokingWithWidth: 1 / scale, lineCap: .round, lineJoin: .round, miterLimit: 1)
                var seen = false
                var clipped = 0
                for y in 0..<h {
                    for x in 0..<w where pixels[y * bitmap.bytesPerRow + 4 * x + 3] > 0 {
                        let local = CGPoint(x: (CGFloat(x) + 0.5) / 2, y: (CGFloat(y) + 0.5) / 2)
                        seen = true
                        let point = surface.convert(local, from: text)
                        if !path.contains(point) && !edge.contains(point) { clipped += 1 }
                    }
                }
                XCTAssertTrue(seen)
                XCTAssertEqual(clipped, 0, "Clipped reading \(label)")
            }
        }
        return state
    }

    func testHoldsHoverAndMerge() throws {
        var cases: [(NotchWindowController, Bool)] = []
        defer { for (c, _) in cases { c.stop() } }
        for merged in [false, true] {
            for mode in [NotchKeepOpen.off, .whenActive, .always] {
                for active in [false, true] {
                    for enabled in [false, true] {
                        let held = mode == .always || (mode == .whenActive && active)
                        let c = controller(merged: merged, hold: mode,
                                           hover: enabled ? .large : nil, active: active)
                        cases.append((c, held))
                        let m = c.model
                        XCTAssertEqual(m.isExpanded, held)
                        XCTAssertEqual(m.mergesWithCutout, merged)
                        let base = m.sizeScale
                        let frame = try XCTUnwrap(c.panelFrameForTesting)
                        let point = CGPoint(x: frame.midX - frame.minX, y: 5)
                        let sets = c.panelFrameSetCount
                        c.cursorMoved(at: point)
                        let grows = enabled && mode != .off
                        XCTAssertTrue(m.isExpanded)
                        XCTAssertEqual(m.isHoverSized, grows)
                        XCTAssertEqual(m.sizeScale, grows ? 1.25 : base)
                        XCTAssertEqual(m.mergesWithCutout, merged && !grows)
                        XCTAssertEqual(m.showsCellReading, merged && grows)
                        // Leaving from a handle would add its turn back to the fold's grace.
                        XCTAssertFalse(m.isHoveringSettings || m.isHoveringMove)
                        c.cursorMoved(at: away)
                        if !held { XCTAssertTrue(m.handlesTuckedAway) }
                        XCTAssertTrue(m.isExpanded)
                        XCTAssertEqual(m.isHoverSized, grows)
                        XCTAssertEqual(c.panelFrameForTesting, frame)
                        XCTAssertEqual(c.panelFrameSetCount, sets)
                    }
                }
            }
        }
        // Pump the main run loop until all scheduled model changes are visible.
        let deadline = Date().addingTimeInterval(2)
        repeat {
            settle(0.01)
        } while Date() < deadline && cases.contains { c, held in
            c.model.isExpanded != held || c.model.isHoverSized
                || c.model.mergesWithCutout != c.model.joinsCutout
        }
        for (c, held) in cases {
            XCTAssertEqual(c.model.isExpanded, held)
            XCTAssertFalse(c.model.isHoverSized)
            XCTAssertEqual(c.model.mergesWithCutout, c.model.joinsCutout)
            XCTAssertEqual(c.panelFrameSetCount, 0)
        }
    }

    func testWingsKeepHoverButDoNotTakeClicksAndCellsStayMounted() throws {
        let c = controller(hover: .small)
        defer { c.stop() }
        let m = c.model
        let container = try XCTUnwrap(c.panelContentViewForTesting)
        var appearances: [String: Int] = [:]
        m.cellAppearedForTesting = { appearances[$0, default: 0] += 1 }
        container.layoutSubtreeIfNeeded()
        settle(0.1)
        let frame = c.panelFrameForTesting
        let sets = c.panelFrameSetCount
        let base = CursorGeometry(model: m, placement: m.placement).notchRect
        let left = CGPoint(x: base.minX + 3, y: 4)
        let right = CGPoint(x: base.maxX - 3, y: 4)
        for point in [left, right] {
            let hit = CGPoint(x: point.x, y: container.bounds.height - point.y)
            XCTAssertNotNil(container.hitTest(hit))
            c.cursorMoved(at: point)
            XCTAssertNil(container.hitTest(hit))
            XCTAssertTrue(m.isHoverSized)
            let hits = CursorGeometry(model: m, placement: m.placement)
            XCTAssertFalse(hits.clickRect(gripRevealed: false).contains(point))
            XCTAssertNil(hits.cellIndex(at: point))
            c.cursorMoved(at: away)
            c.cursorMoved(at: point)
            settle()
            XCTAssertTrue(m.isHoverSized)
            c.cursorMoved(at: away)
            settle()
            XCTAssertFalse(m.isHoverSized)
        }
        XCTAssertEqual(c.panelFrameForTesting, frame)
        XCTAssertEqual(c.panelFrameSetCount, sets)
        XCTAssertEqual(appearances, ["p0": 1, "p1": 1, "p2": 1])
    }

    func testHoverMatchesLooseBarAcrossPresetsAndCounts() throws {
        for count in [0, 1, 3, 4] {
            for size in NotchSize.allCases {
                let c = controller(hover: size, count: count)
                defer { c.stop() }
                let m = c.model
                let frame = try XCTUnwrap(c.panelFrameForTesting)
                c.cursorMoved(at: CGPoint(x: frame.width / 2, y: 1))
                let plain = NotchViewModel()
                plain.edge = .top
                plain.snapshots = m.snapshots
                plain.joinsCutout = false
                plain.showsNotchReadings = true
                plain.requestedScale = size.scale
                plain.isExpanded = true
                plain.adopt(screen: Display())
                let other = plain.reservePanel(on: Display(), cellCount: nil, dragging: false)
                XCTAssertEqual(m.sizeScale, plain.sizeScale)
                XCTAssertEqual(m.looseHole, plain.looseHole)
                XCTAssertEqual(m.looseBodyInset, plain.looseBodyInset)
                XCTAssertEqual(m.contentDepth, plain.contentDepth)
                XCTAssertEqual(m.notchDepth, plain.notchDepth)
                XCTAssertEqual(m.wings.count, 1)
                XCTAssertEqual(m.cellWing.length, plain.cellWing.length)
                XCTAssertEqual(m.cellWing.lead + frame.minX, plain.cellWing.lead + other.minX, accuracy: 0.001)
                let geometry = CursorGeometry(model: m, placement: m.placement)
                for i in m.snapshots.indices {
                    XCTAssertEqual(m.ringCenter(index: i), plain.ringCenter(index: i))
                    let card = try XCTUnwrap(geometry.tooltipRect(index: i))
                    XCTAssertTrue(CGRect(origin: .zero, size: frame.size).contains(card))
                    XCTAssertEqual(card.midX, m.ringAlong(index: i, in: m.cellWing), accuracy: 0.001)
                }
            }
        }
    }

    func testPresetsNeverShrinkAndFoldedAwayDoesNoMeasuring() throws {
        for edge in NotchEdge.allCases {
            let c = controller(merged: false, hold: .whenActive, hover: .small, edge: edge)
            defer { c.stop() }
            c.prime(scale: 1.4)
            c.relocate(on: Display())
            let m = c.model
            let frame = c.panelFrameForTesting
            c.cursorMoved(at: away)
            let wings = m.wingEvaluationCount
            let cards = m.cardHeightEvaluationCount
            for _ in 0..<50 { c.cursorMoved(at: away) }
            XCTAssertEqual(m.wingEvaluationCount, wings)
            XCTAssertEqual(m.cardHeightEvaluationCount, cards)
            let pill = CursorGeometry(model: m, placement: m.placement).restingRect
            c.cursorMoved(at: CGPoint(x: pill.midX, y: pill.midY))
            XCTAssertTrue(m.isHoverSized)
            XCTAssertEqual(m.sizeScale, 1.4)
            XCTAssertEqual(c.panelFrameForTesting, frame)
        }
    }

    func testPreferencesAndTransientPresentationAcrossFleet() throws {
        let suite = "HoverSizeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let p = Preferences(defaults: defaults)
        XCTAssertFalse(p.changeSizeOnHover)
        XCTAssertEqual(p.hoverSize, .medium)
        p.notchVisibility = .onHover
        p.notchJoinsCutout = false
        p.showsNotchReadings = true
        p.setNotchJoinsCutoutFromSettings(true)
        p.setOffset(-36, for: .top)
        p.keepOpenWhileSessionActive = true
        p.alwaysKeepOpen = true
        p.changeSizeOnHover = true
        p.hoverSize = .large
        let restored = Preferences(defaults: defaults)
        XCTAssertEqual(restored.hoverSize, .large)
        XCTAssertTrue(restored.changeSizeOnHover)
        let fleet = NotchFleet(scope: .allDisplays, edge: .top)
        defer { fleet.stop() }
        fleet.apply(showsNotchReadings: restored.showsNotchReadings)
        fleet.apply(alongOffset: -36)
        fleet.bindVisibility(to: restored)
        fleet.reconcileForTesting(screens: [SyntheticNSScreen(number: 984)])
        let c = try XCTUnwrap(fleet.controllersForTesting.first)
        let m = c.model
        c.relocate(on: Display())
        let before = defaults.persistentDomain(forName: suite) as NSDictionary?
        c.cursorMoved(at: CGPoint(x: m.panelSize.width / 2, y: 5))
        XCTAssertEqual(m.sizeScale, 1.25)
        XCTAssertTrue(m.showsCellReading)
        XCTAssertFalse(m.showsNotchReadings)
        XCTAssertEqual(m.alongOffset, -36)
        XCTAssertTrue(m.joinsCutout)
        XCTAssertEqual(defaults.persistentDomain(forName: suite) as NSDictionary?, before)
        c.foldForFullScreen()
        XCTAssertFalse(m.isHoverSized)
        XCTAssertEqual(defaults.persistentDomain(forName: suite) as NSDictionary?, before)
        for visibility in [NotchVisibility.hidden, .alwaysShow, .onHover] {
            restored.notchVisibility = visibility
            XCTAssertEqual(m.hoverSize, visibility == .onHover ? .large : nil)
        }
        restored.keepOpenWhileSessionActive = false
        XCTAssertNil(m.hoverSize)
        restored.hoverSize = .small
        restored.keepOpenWhileSessionActive = true
        XCTAssertEqual(m.hoverSize, .small)
        restored.changeSizeOnHover = false
        XCTAssertNil(m.hoverSize)
        XCTAssertEqual(Preferences(defaults: defaults).hoverSize, .small)
    }

    func testCardCorridorReversalAndSizeShake() throws {
        let c = controller(hover: .large)
        defer { c.stop() }
        c.mouseButtonHeld = { false }
        c.reduceMotion = { false }
        let m = c.model
        let frame = try XCTUnwrap(c.panelFrameForTesting)
        let wake = CGPoint(x: frame.width / 2, y: 4)
        c.cursorMoved(at: wake)
        let ring = CGPoint(x: m.ringAlong(index: 1, in: m.cellWing), y: m.ringAcross * m.sizeScale)
        c.cursorMoved(at: ring)
        let geometry = CursorGeometry(model: m, placement: m.placement)
        let card = try XCTUnwrap(geometry.tooltipRect(index: 1))
        let clicks = geometry.cardClickRect(card)
        XCTAssertFalse(clicks.contains(CGPoint(x: ring.x, y: card.minY + 1)))
        XCTAssertTrue(clicks.contains(CGPoint(x: ring.x, y: card.midY)))
        for y in [card.minY + 1, card.midY] {
            c.cursorMoved(at: CGPoint(x: ring.x, y: y))
            settle()
            XCTAssertTrue(m.isHoverSized)
            XCTAssertEqual(m.hoveredIndex, 1)
        }
        c.apply(scale: 1.5)
        XCTAssertEqual(m.sizeShake.count, 1)
        XCTAssertEqual(m.sizeScale, 1.25)
        c.cursorMoved(at: away)
        settle(0.51)
        XCTAssertFalse(m.isHoverSized)
        c.cursorMoved(at: wake)
        XCTAssertTrue(m.isHoverSized)
        XCTAssertEqual(c.panelFrameForTesting, frame)
        XCTAssertEqual(c.panelFrameSetCount, 0)
        c.reduceMotion = { true }
        c.apply(scale: 1.2)
        XCTAssertEqual(m.sizeShake.count, 1)
    }

    func testPanelReservationAndAllEdges() throws {
        for edge in NotchEdge.allCases {
            let off = controller(hover: nil, edge: edge)
            let on = controller(hover: .large, edge: edge)
            defer { off.stop(); on.stop() }
            let base = try XCTUnwrap(off.panelFrameForTesting)
            let both = try XCTUnwrap(on.panelFrameForTesting)
            XCTAssertTrue(both.contains(base))
            XCTAssertEqual(base.size.width, ceil(off.model.panelSize.width))
            XCTAssertEqual(base.size.height, ceil(off.model.panelSize.height))
            let m = on.model
            let rect = CursorGeometry(model: m, placement: m.placement).notchRect
            on.cursorMoved(at: CGPoint(x: rect.midX, y: rect.midY))
            XCTAssertEqual(m.sizeScale, 1.25)
            XCTAssertEqual(on.panelFrameForTesting, both)
            let hover = CursorGeometry(model: m, placement: m.placement)
            for i in m.snapshots.indices {
                let card = try XCTUnwrap(hover.tooltipRect(index: i))
                XCTAssertTrue(CGRect(origin: .zero, size: both.size).contains(card))
            }
        }
    }

    func testSingleSurfaceAndRingTravelPastTheHousing() throws {
        for count in [1, 2, 3, 4] {
            for preset in NotchSize.allCases {
                for readings in [false, true] {
                    let c = controller(hover: preset, count: count)
                    defer { c.stop() }
                    let m = c.model
                    m.showsNotchReadings = readings
                    c.relocate(on: Display())
                    let base = m.surfaces(in: m.wings)
                    let scale = m.sizeScale
                    let startY = m.ringAcross * scale
                    let centres = m.snapshots.indices.map { m.ringAlong(index: $0, in: m.cellWing(index: $0)) }
                    let mid = m.panelSize.width / 2
                    c.cursorMoved(at: CGPoint(x: mid, y: 2))
                    let arcs = m.snapshots.indices.map { m.hoverArc(index: $0) }
                    let bar = m.surfaces(in: m.wings)
                    XCTAssertEqual(base.map(\.id), [0])
                    XCTAssertEqual(bar.map(\.id), [0])
                    XCTAssertEqual(m.surfaceScale, scale)
                    XCTAssertEqual(bar[0].depth * m.surfaceScale, m.notchDepth * m.sizeScale, accuracy: 0.001)
                    // Sample the products of the offsets and scale the view interpolates.
                    // Even on the narrowest row the camera may never swallow a whole ring.
                    for i in m.snapshots.indices {
                        let endX = m.ringAlong(index: i, in: m.cellWing)
                        for t in stride(from: CGFloat(0), through: 1, by: 0.025) {
                            let growth = m.sizeScale - scale
                            let bend = -growth * t * (1 - t)
                            let x = centres[i] * (1 - t) + endX * t + arcs[i].width * bend
                            let y = startY * (1 - t) + m.ringAcross * m.sizeScale * t
                                + arcs[i].height * bend - NotchRootView.bezelBleed
                            let radius = (scale + growth * t) * NotchLayout.ringDiameter / 2
                            XCTAssertTrue(abs(x - mid) + radius > 110 || y + radius > 38,
                                          "Hidden ring \(i) of \(count) at \(t) on \(preset)")
                        }
                    }
                }
            }
        }
    }

    func testPeekAndPromptOpenAtBaseAndHoldAfterExit() throws {
        let c = controller(hold: .whenActive)
        defer { c.stop() }
        let m = c.model
        c.peek(for: 4, focusing: nil)
        XCTAssertTrue(m.mergesWithCutout)
        XCTAssertTrue(m.isExpanded)
        c.cursorMoved(at: CGPoint(x: m.panelSize.width / 2, y: 3))
        XCTAssertTrue(m.isHoverSized)
        c.cursorMoved(at: away)
        settle()
        XCTAssertTrue(m.mergesWithCutout)
        XCTAssertTrue(m.isExpanded)
        c.apply(updatePrompt: UpdatePrompt(version: "2", notes: "", phase: .available))
        XCTAssertFalse(m.isHoverSized)
        let card = try XCTUnwrap(CursorGeometry(model: m, placement: m.placement).updateCardRect)
        c.cursorMoved(at: CGPoint(x: card.midX, y: card.midY))
        XCTAssertTrue(m.isHoverSized)
        XCTAssertNil(m.hoveredIndex)
        c.cursorMoved(at: away)
        settle()
        XCTAssertFalse(m.isHoverSized)
        XCTAssertTrue(m.isExpanded)
    }

    // Render the same strip of the display, including the handles. The
    // transparent window around that strip is intentionally a different size.
    private func pixels(_ m: NotchViewModel, scheme: ColorScheme) throws -> Data {
        let screen = Display()
        m.adopt(screen: screen)
        let frame = m.reservePanel(on: screen, cellCount: nil, dragging: false)
        let renderer = ImageRenderer(content: NotchRootView(model: m)
            .frame(width: frame.width, height: frame.height)
            .environment(\.codenotchHeadlessGlass, true)
            .environment(\.colorScheme, scheme)
            .offset(x: frame.minX - screen.frameValue.midX + 400)
            .frame(width: 800, height: 180, alignment: .topLeading)
            .clipped())
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        return try XCTUnwrap(image.dataProvider?.data) as Data
    }

    func testRestingPixels() throws {
        for merged in [true, false] {
            for count in 1...4 {
                let m = NotchViewModel()
                m.edge = .top
                m.isExpanded = true
                m.joinsCutout = merged
                m.requestedScale = 0.8
                m.snapshots = (0..<count).map {
                    ProviderSnapshot(id: "p\($0)", displayName: "P", glyph: .claude,
                                     fidelity: .official, status: .ok,
                                     windows: [LimitWindow(id: "w", label: "Session", usedFraction: 0.4)],
                                     headlineID: "w")
                }
                for readings in [true, false] {
                    m.showsNotchReadings = readings
                    for style in NotchSurfaceStyle.allCases {
                        m.surfaceStyle = style
                        for scheme in [ColorScheme.light, .dark] {
                            m.hoverSize = nil
                            let original = try pixels(m, scheme: scheme)
                            m.hoverSize = .large
                            let actual = try pixels(m, scheme: scheme)
                            let note = "\(merged) n=\(count) readings=\(readings) \(style) \(scheme)"
                            if actual == original { continue }
                            XCTAssertTrue(merged, note)
                            let a = [UInt8](original), b = [UInt8](actual)
                            var changed = 0, rgb = 0, alpha = 0, outsideRim = 0
                            // One mask changes compositing precision by one code
                            // value. The old two washes also antialiased their
                            // edges independently. Only that rim may change alpha.
                            let rowBytes = 1600 * 4
                            for y in 0..<360 {
                                let row = y * rowBytes..<(y + 1) * rowBytes
                                if original[row] == actual[row] { continue }
                                for i in stride(from: row.lowerBound, to: row.upperBound, by: 4) {
                                    let colour = max(abs(Int(a[i]) - Int(b[i])),
                                                     abs(Int(a[i + 1]) - Int(b[i + 1])),
                                                     abs(Int(a[i + 2]) - Int(b[i + 2])))
                                    let opacity = abs(Int(a[i + 3]) - Int(b[i + 3]))
                                    if colour == 0 && opacity == 0 { continue }
                                    changed += 1
                                    rgb = max(rgb, colour)
                                    alpha = max(alpha, opacity)
                                    if opacity > 0 {
                                        let edge = (1...254).contains(a[i + 3]) || (1...254).contains(b[i + 3])
                                        if !edge || y > 80 { outsideRim += 1 }
                                    }
                                }
                            }
                            XCTContext.runActivity(named: "Pixels \(note) count=\(changed) rgb=\(rgb) alpha=\(alpha)") { _ in }
                            XCTAssertLessThanOrEqual(rgb, 1, note)
                            XCTAssertEqual(outsideRim, 0, note)
                            XCTAssertLessThanOrEqual(alpha, style == .solid || style == .glass ? 0 : 93, note)
                            XCTAssertLessThanOrEqual(changed, 800, note)
                        }
                    }
                }
            }
        }
    }

    func testDraggingKeepsTheHeldLayoutAndConvertsWithFrozenLength() throws {
        let screen = Display()
        let track = BorderTrack(width: screen.frameValue.width, height: screen.frameValue.height)
        for landing: CGFloat in [20, -20, 550, -550] {
            let c = controller(hover: .small)
            defer { c.stop() }
            let m = c.model
            c.prime(scale: 1.5)
            c.relocate(on: screen)
            c.cursorMoved(at: CGPoint(x: m.panelSize.width / 2, y: 3))
            let scale = m.sizeScale
            let bar = m.plainBarLength
            XCTAssertEqual(scale, 0.8)
            XCTAssertNotNil(m.looseHole)
            c.pickUp(on: screen)
            let plain = NotchViewModel()
            plain.edge = .top
            plain.snapshots = m.snapshots
            plain.isExpanded = true
            plain.requestedScale = scale
            plain.showsNotchReadings = true
            let travel = plain.travelSize(on: .top)
            func assertHeld() {
                XCTAssertTrue(m.holdsOffTheCutout)
                XCTAssertFalse(m.mergesWithCutout)
                XCTAssertNil(m.looseHole)
                XCTAssertEqual(m.sizeScale, scale)
                XCTAssertEqual(m.travelSize(on: .top).depth, travel.depth)
                XCTAssertEqual(m.travelSize(on: .top).ringAcross, travel.ringAcross)
                XCTAssertEqual(m.cellWing.length, bar, accuracy: 0.001)
                XCTAssertEqual(m.cellWing.depth, plain.cellWing.depth)
                XCTAssertEqual(m.ringAcross, plain.ringAcross)
                let path = m.notchShape(for: m.cellWing).path(in: CGRect(
                    x: 0, y: 0, width: bar / scale, height: m.cellWing.depth))
                for i in m.snapshots.indices {
                    XCTAssertTrue(path.contains(CGPoint(x: m.ringCenter(index: i), y: m.ringAcross)))
                }
            }
            assertHeld()
            for offset: CGFloat in [100, 240, 490, -220, -500, landing] {
                c.put(at: track.width / 2 + offset, on: track, frame: screen.frameValue, screen: screen)
                assertHeld()
            }
            let free = m.alongOffset
            let joined = NotchGeometry.cutoutLanding(alongOffset: free, width: 220, bar: bar)
            let saved = joined ?? NotchGeometry.standingOffset(fromFree: free, width: 220, bar: bar)
            c.putDown(on: screen)
            XCTAssertEqual(m.alongOffset, saved, accuracy: 0.001)
            XCTAssertEqual(m.baseMergesWithCutout, abs(landing) < 100)
            XCTAssertTrue(m.isHoverSized)
            XCTAssertFalse(m.holdsOffTheCutout)
            XCTAssertNil(m.dragScale)
            XCTAssertNil(m.dragShowsReading)
        }
    }

    func testNoCutoutCornersAndNoRememberedReading() {
        for hole in [nil, Display().hardwareNotch] {
            let screen = Display(hardwareNotch: hole)
            for offset: CGFloat in [0, -770, 770] {
                let c = controller(hover: .large, count: 1)
                defer { c.stop() }
                let m = c.model
                m.readingsBeforeMerge = false
                m.alongOffset = offset
                c.relocate(on: screen)
                let base = CursorGeometry(model: m, placement: m.placement).notchRect
                c.cursorMoved(at: CGPoint(x: base.midX, y: 4))
                XCTAssertTrue(m.isHoverSized)
                XCTAssertFalse(m.showsCellReading)
                XCTAssertEqual(m.looseHole != nil, hole != nil && offset == 0)
                XCTAssertEqual(m.sizeScale, 1.25)
                if let card = CursorGeometry(model: m, placement: m.placement).tooltipRect(index: 0),
                   let frame = c.panelFrameForTesting {
                    XCTAssertGreaterThanOrEqual(frame.minX + card.minX, 0)
                    XCTAssertLessThanOrEqual(frame.minX + card.maxX, screen.frameValue.maxX)
                } else { XCTFail("Missing panel or card") }
            }
        }
    }

    func testStationaryPointerAcrossBothCardFootprints() throws {
        enum Kind: CaseIterable { case update, reset, tooltip }
        // Reuse one panel per grid position so AppKit never has hundreds
        // of test windows waiting for the next autorelease pool to drain.
        let panels = (0..<68).map { _ in controller() }
        defer { panels.forEach { $0.stop() } }
        for kind in Kind.allCases {
            for size in NotchSize.allCases {
                var samples: [(NotchWindowController, CGPoint, String)] = []
                for c in panels {
                    let m = c.model
                    m.isHoverSized = false
                    m.hoverSize = size
                    m.hoveredIndex = kind == .tooltip ? 0 : nil
                    m.updatePrompt = kind == .update
                        ? UpdatePrompt(version: "2", notes: "", phase: .available) : nil
                    m.activeResetAlert = kind == .reset
                        ? UsageResetEvent(providerID: "p0", providerName: "P", windowLabel: "Session",
                                          glyph: .claude, previousFraction: 0.9, currentFraction: 0,
                                          resetsAt: m.now) : nil
                    c.relocate(on: Display(), immediate: true)
                }
                let m = panels[0].model
                let base = try XCTUnwrap(CursorGeometry(model: m, placement: m.placement).visibleCardRect)
                m.isHoverSized = true
                let hover = try XCTUnwrap(CursorGeometry(model: m, placement: m.placement).visibleCardRect)
                m.isHoverSized = false
                var empty = Set<Int>()
                func add(_ point: CGPoint, hovering: Bool) {
                    let c = panels[samples.count]
                    c.model.isHoverSized = hovering
                    let g = CursorGeometry(model: c.model, placement: c.model.placement)
                    let onBar = g.liveRect(gripRevealed: false).contains(point)
                        || c.model.baseHoverRect?.contains(point) == true
                    let card = hovering ? hover : base
                    let onCard = (kind == .tooltip ? card : g.cardClickRect(card)).contains(point)
                    if !onBar && !onCard { empty.insert(samples.count) }
                    samples.append((c, point, "\(kind) \(size) hovering=\(hovering)"))
                }
                // A tooltip is only ever on the enlarged row. Probe the
                // coordinates of the hypothetical base tooltip there too.
                for rect in [base, hover] {
                    for x in [rect.minX - 2, rect.minX + 2, rect.midX, rect.maxX - 2, rect.maxX + 2] {
                        for y in [rect.minY - 2, rect.minY + 2, rect.midY, rect.maxY - 2, rect.maxY + 2] {
                            add(CGPoint(x: x, y: y), hovering: kind == .tooltip || rect == hover)
                        }
                    }
                }
                // Cross the undrawn footprint at the other size, including
                // the desktop beyond the lower edge of the visible card.
                for hovering in [false, true] {
                    let opposite = hovering ? base : hover
                    for x in [opposite.minX + 5, opposite.midX, opposite.maxX - 5] {
                        for y in [opposite.minY + 5, opposite.maxY - 5, max(base.maxY, hover.maxY) + 30] {
                            add(CGPoint(x: x, y: y), hovering: hovering || kind == .tooltip)
                        }
                    }
                }
                let started = samples.map { $0.0.model.isHoverSized }
                XCTAssertFalse(empty.isEmpty)
                var changes = Array(repeating: 0, count: samples.count)
                for poll in 0..<12 {
                    for (i, sample) in samples.enumerated() {
                        let (c, point, _) = sample
                        let before = c.model.isHoverSized
                        c.cursorMoved(at: point)
                        if before != c.model.isHoverSized { changes[i] += 1 }
                    }
                    let before = samples.map { $0.0.model.isHoverSized }
                    settle(0.3)
                    for (i, sample) in samples.enumerated() {
                        if sample.0.model.isHoverSized != before[i] { changes[i] += 1 }
                        if poll == 1, empty.contains(i) {
                            XCTAssertFalse(sample.0.model.isHoverSized, "Still enlarged at \(sample.1) after 0.6s")
                        }
                    }
                }
                for (i, sample) in samples.enumerated() {
                    let note = "\(sample.2) at \(sample.1)"
                    if empty.contains(i) {
                        XCTAssertEqual(changes[i], started[i] ? 1 : 0, note)
                    } else {
                        XCTAssertLessThanOrEqual(changes[i], 1, note)
                    }
                }
            }
        }
    }

    func testEdgeDisplayScopeAndHideInterruptions() throws {
        for folding in [true, false] {
            let c = controller()
            defer { c.stop() }
            c.cursorMoved(at: CGPoint(x: c.model.panelSize.width / 2, y: 5))
            if folding { c.foldForFullScreen() }
            c.apply(edge: .bottom)
            let deadline = Date().addingTimeInterval(1.5)
            while c.model.edge == .top && Date() < deadline { settle(0.005) }
            let screen = try XCTUnwrap(c.currentScreen())
            XCTAssertEqual(c.model.edge, .bottom)
            XCTAssertEqual(try XCTUnwrap(c.panelFrameForTesting).minY, screen.frame.minY, accuracy: 1)
        }
        let c = controller()
        defer { c.stop() }
        c.cursorMoved(at: CGPoint(x: c.model.panelSize.width / 2, y: 5))
        c.relocate(on: Display())
        let replacement = Display(frameValue: CGRect(x: 2000, y: 0, width: 1600, height: 900), hardwareNotch: nil)
        c.relocate(on: replacement)
        XCTAssertNil(c.model.looseHole)
        XCTAssertEqual(try XCTUnwrap(c.panelFrameForTesting).midX, replacement.frameValue.midX, accuracy: 1)
        settle()
        XCTAssertEqual(c.model.screenSize, replacement.frameValue.size)
        c.apply(.hidden)
        c.cursorMoved(at: CGPoint(x: c.model.panelSize.width / 2, y: 3))
        XCTAssertFalse(c.model.isExpanded)
        XCTAssertFalse(c.model.isHoverSized)

        let fleet = NotchFleet(scope: .allDisplays, edge: .top)
        defer { fleet.stop() }
        let a = SyntheticNSScreen(number: 981)
        let b = SyntheticNSScreen(number: 982)
        fleet.reconcileForTesting(screens: [a, b])
        let retiring = try XCTUnwrap(fleet.controllersByDisplayKeyForTesting[NotchFleet.key(for: b)])
        retiring.apply(keepOpen: .always, sessionActive: false, hoverSize: .large)
        retiring.cursorMoved(at: CGPoint(x: retiring.model.panelSize.width / 2, y: 3))
        XCTAssertTrue(retiring.model.isHoverSized)
        fleet.apply(scope: .mainDisplay)
        fleet.reconcileForTesting(screens: [a])
        settle()
        XCTAssertFalse(retiring.model.isExpanded)
        XCTAssertFalse(retiring.model.isHoverSized)
        XCTAssertEqual(fleet.controllersForTesting.count, 1)
    }

    func testHostedMainThreadTime() throws {
        // The same window setup, providers, material and sampling interval are
        // used for both movements. Thread CPU excludes waiting for the spring.
        for resize in [false, true] {
            let c = controller(hold: resize ? .always : .whenActive, hover: resize ? .large : nil, count: 2)
            defer { c.stop() }
            let m = c.model
            m.surfaceStyle = .glass
            let window = try XCTUnwrap(c.panelContentViewForTesting?.window)
            window.alphaValue = 0.002
            window.ignoresMouseEvents = true
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            let point = CGPoint(x: m.panelSize.width / 2 - 103, y: 2)
            var count = 0
            m.bodyEvaluatedForTesting = { count += 1 }
            for trial in 0...3 {
                m.isExpanded = resize
                m.isHoverSized = false
                m.hoveredIndex = nil
                settle(1.1)
                count = 0
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                c.cursorMoved(at: point)
                settle(1.1)
                let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
                XCTAssertNil(m.hoveredIndex)
                XCTAssertEqual(m.isHoverSized, resize)
                XCTAssertTrue(m.isExpanded)
                XCTAssertGreaterThan(count, 0)
                if trial > 0 {
                    let name = resize ? "Merged hover" : "Ordinary unfold"
                    XCTContext.runActivity(named: "\(name) \(trial) CPU \(cpu) ms, root bodies \(count)") { _ in }
                }
            }
        }
    }

    func testGlassMaterialAboveBlackOnBothSides() throws {
        guard NotchSurfaceStyle.glassAvailable else { throw XCTSkip("Liquid Glass requires macOS 26") }
        let c = controller(count: 4)
        defer { c.stop() }
        let m = c.model
        // The real material requires a desktop. Substitute opaque colour at
        // the same layer to detect even a perfectly aligned black overpaint.
        for style in [NotchSurfaceStyle.glass, .darkGlass, .dock] {
            m.surfaceStyle = style
            for scheme in [ColorScheme.light, .dark] {
                for hovering in [false, true] {
                    m.isHoverSized = hovering
                    m.glassSampleForTesting = .red
                    let red = try pixels(m, scheme: scheme)
                    m.glassSampleForTesting = .green
                    let green = try pixels(m, scheme: scheme)
                    for sign in [-1, 1] {
                        let x = 800 + sign * (hovering ? 120 : 285)
                        let y = hovering ? 90 : 6
                        let i = (y * 1600 + x) * 4
                        XCTAssertNotEqual(red[i..<i+4], green[i..<i+4], "\(style) \(scheme) \(hovering)")
                    }
                }
            }
        }
    }

    func testEmptyDesktopDoesNotGrowOrTrapCards() throws {
        let c = controller(hover: .large, count: 4)
        defer { c.stop() }
        let m = c.model
        m.updatePrompt = UpdatePrompt(version: "2", notes: "", phase: .available)
        let base = try XCTUnwrap(CursorGeometry(model: m, placement: m.placement).visibleCardRect)
        let empty = CGPoint(x: base.midX, y: base.maxY + 10)
        c.cursorMoved(at: empty)
        XCTAssertFalse(m.isHoverSized, "An undrawn update card woke the bar")
        m.updatePrompt = nil
        m.isHoverSized = true
        m.hoveredIndex = 0
        let point = CGPoint(x: m.panelSize.width / 2 - 270, y: 120)
        let g = CursorGeometry(model: m, placement: m.placement)
        XCTAssertFalse(g.liveRect(gripRevealed: false).contains(point))
        XCTAssertFalse(try XCTUnwrap(g.visibleCardRect).contains(point))
        c.cursorMoved(at: point)
        settle()
        XCTAssertNil(m.hoveredIndex)
        XCTAssertFalse(m.isHoverSized, "A tooltip that never appeared held the bar")
    }

    private typealias Layer = (wing: NotchViewModel.Wing, shape: SideNotchShape, scale: CGFloat)

    private func layers(_ m: NotchViewModel, _ name: String) throws -> [Layer] {
        var layers: [Int: Layer] = [:]
        m.layerForTesting = { role, wing, shape, scale in
            if role == name { layers[wing.id] = (wing, shape, scale) }
        }
        defer { m.layerForTesting = nil }
        _ = try pixels(m, scheme: .dark)
        return layers.sorted { $0.key < $1.key }.map(\.value)
    }

    func testMaskUsesOneStableShape() throws {
        let c = controller()
        defer { c.stop() }
        let m = c.model
        for hover in [false, true] {
            m.isHoverSized = hover
            let masks = try layers(m, "mask")
            XCTAssertEqual(masks.map(\.wing), m.surfaces(in: m.wings))
            for mask in masks {
                XCTAssertNotNil(mask.shape.filletRadius)
                XCTAssertFalse(mask.shape.reflected)
                XCTAssertNil(mask.shape.dip)
                XCTAssertNil(mask.shape.cutout)
                XCTAssertNil(mask.shape.filletDepth)
                XCTAssertNil(mask.shape.emergesFrom)
                XCTAssertEqual(mask.shape.leadingJoin, 0)
                XCTAssertEqual(mask.shape.trailingJoin, 0)
                XCTAssertEqual(mask.scale, m.surfaceScale)
            }
        }
    }

    func testWashFollowsTheSurface() throws {
        guard NotchSurfaceStyle.glassAvailable else { throw XCTSkip("Requires Liquid Glass") }
        let c = controller(hover: .large)
        defer { c.stop() }
        let m = c.model
        for style in [NotchSurfaceStyle.darkGlass, .dock] {
            m.surfaceStyle = style
            for hover in [false, true] {
                m.isHoverSized = hover
                let wash = try layers(m, "wash")
                XCTAssertEqual(wash.map(\.wing), m.surfaces(in: m.wings))
                XCTAssertEqual(wash.first?.scale, m.surfaceScale)
            }
        }
    }

    func testAcrossReadingStaysOnItsWall() throws {
        for offset: CGFloat in [0, -16, -36, -48] {
            let c = controller(count: 1)
            defer { c.stop() }
            let m = c.model
            m.showsNotchReadings = true
            m.alongOffset = offset
            let start = try XCTUnwrap(layers(m, "reading").first)
            m.isHoverSized = true
            let finish = try XCTUnwrap(layers(m, "reading").first)
            XCTAssertEqual(finish.wing.onTheLeft, start.wing.onTheLeft)
            XCTAssertEqual(finish.wing.lead, start.wing.lead, accuracy: 0.001)
            XCTAssertEqual(finish.wing.length, start.wing.length, accuracy: 0.001)
            XCTAssertEqual(finish.scale, start.scale)
        }
    }

    func testGlassFillsCompactPanelAtBothEnds() throws {
        guard NotchSurfaceStyle.glassAvailable else { throw XCTSkip("Requires Liquid Glass") }
        let c = controller(hover: .large, count: 2)
        defer { c.stop() }
        let m = c.model
        m.showsNotchReadings = true
        m.isHoverSized = true
        m.snapshots = ProviderSnapshot(id: "local", displayName: "Local", glyph: .lmstudio,
            fidelity: .official, status: .ok, windows: [], kind: .localRuntime,
            localRuntime: LocalRuntimeReading(models: ["A", "B"].map {
                .init(name: $0, memoryBytes: nil, contextLength: nil, quantizationLevel: nil)
            })).notchSnapshots
        XCTAssertEqual(m.snapshots.count, 2)
        for style in [NotchSurfaceStyle.glass, .darkGlass, .dock] {
            m.surfaceStyle = style
            m.glassSampleForTesting = .red
            let red = try pixels(m, scheme: .light)
            m.glassSampleForTesting = .green
            let green = try pixels(m, scheme: .light)
            let depth = m.notchDepth * m.sizeScale
            XCTAssertGreaterThan(depth / m.surfaceScale, m.panelSize.height)
            for y in [2, Int(2 * (depth - NotchRootView.bezelBleed)) - 3] {
                let i = (y * 1600 + 800) * 4
                XCTAssertNotEqual(red[i..<i+4], green[i..<i+4], "Missing \(style) at row \(y), depth \(depth), panel \(m.panelSize.height)")
            }
        }
    }

    func testHoverSurvivesLandingUnderPointer() {
        let c = controller()
        defer { c.stop() }
        let m = c.model
        c.cursorMoved(at: CGPoint(x: m.panelSize.width / 2, y: 4))
        c.pickUp(on: Display())
        var changes: [Bool] = []
        let token = m.$isHoverSized.dropFirst().sink { changes.append($0) }
        defer { token.cancel() }
        c.putDown(on: Display())
        c.cursorMoved(at: CGPoint(x: m.panelSize.width / 2, y: 4))
        XCTAssertTrue(m.baseMergesWithCutout)
        XCTAssertTrue(changes.isEmpty, "Hover bounced \(changes)")
        c.cursorMoved(at: away)
        settle()
        XCTAssertTrue(m.mergesWithCutout)
    }

    func testLoosePickupKeepsHousingBand() {
        let c = controller(merged: false, hover: .large)
        defer { c.stop() }
        let m = c.model
        c.cursorMoved(at: CGPoint(x: m.panelSize.width / 2, y: 4))
        let depth = m.notchDepth * m.sizeScale
        let centre = (m.looseBodyInset + m.contentDepth / 2) * m.sizeScale
        c.pickUp(on: Display())
        let held = m.travelSize(on: .top)
        XCTAssertEqual(held.depth, depth, accuracy: 0.001)
        XCTAssertEqual(held.ringAcross, centre, accuracy: 0.001)
    }

    func testNoticeEntryExpiresOnFirstExit() throws {
        for update in [true, false] {
            let c = controller(hover: .large)
            defer { c.stop() }
            let m = c.model
            if update {
                c.apply(updatePrompt: UpdatePrompt(version: "2", notes: "", phase: .available))
            } else {
                m.activeResetAlert = UsageResetEvent(providerID: "p0", providerName: "P", windowLabel: "Session",
                    glyph: .claude, previousFraction: 0.9, currentFraction: 0, resetsAt: m.now)
            }
            let base = CursorGeometry(model: m, placement: m.placement)
            let old = base.cardClickRect(try XCTUnwrap(base.visibleCardRect))
            let point = CGPoint(x: old.minX + 8, y: old.maxY - 10)
            c.cursorMoved(at: point)
            XCTAssertTrue(m.isHoverSized)
            let bar = CursorGeometry(model: m, placement: m.placement)
            let current = bar.cardClickRect(try XCTUnwrap(bar.visibleCardRect))
            XCTAssertFalse(current.contains(point))
            XCTAssertFalse(bar.liveRect(gripRevealed: false).contains(point))
            c.cursorMoved(at: point)
            settle()
            XCTAssertTrue(m.isHoverSized)
            let exit = CGPoint(x: current.midX, y: current.maxY - 2)
            XCTAssertFalse(old.contains(exit))
            c.cursorMoved(at: exit)
            c.cursorMoved(at: point)
            settle()
            XCTAssertFalse(m.isHoverSized)
            c.cursorMoved(at: point)
            XCTAssertFalse(m.isHoverSized, "The return animation moved the card under a still pointer")
        }
    }
}
