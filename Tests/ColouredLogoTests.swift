import AppKit
import XCTest
@testable import Codenotch

final class ColouredLogoTests: XCTestCase {
    private let coloured: [ProviderGlyph] = [
        .claude, .openai, .antigravity, .geminiSpark, .glm, .deepseek, .mistral, .devin,
        .qwenAI, .qianwenAI, .meta, .apify, .higgsfield, .krea, .mimo, .kilo, .kiro, .amp,
        .venice, .minimax, .lmstudio,
    ]

    func testMonochromeBrandsHaveNoLogoColour() {
        for glyph in [ProviderGlyph.cursor, .grok, .copilot, .ollama, .opencode, .manual, .tasks] {
            XCTAssertNil(glyph.logoColor, "\(glyph)")
        }
    }

    func testEveryLogoColourIsLegibleOnBothSurfaces() throws {
        for glyph in coloured {
            for (name, onDark) in [(NSAppearance.Name.darkAqua, true), (.aqua, false)] {
                let rgb = try components(XCTUnwrap(glyph.logoColor), in: name)
                XCTAssertGreaterThanOrEqual(ProviderGlyph.contrast(rgb, onDark: onDark), 2.95,
                                            "\(glyph) on \(name.rawValue)")
            }
        }
    }

    func testALegibleBrandColourIsLeftAlone() throws {
        let rgb = try components(XCTUnwrap(ProviderGlyph.claude.logoColor), in: .darkAqua)
        XCTAssertEqual(rgb[0], CGFloat(0xD9) / 255, accuracy: 0.01)
        XCTAssertEqual(rgb[1], CGFloat(0x77) / 255, accuracy: 0.01)
        XCTAssertEqual(rgb[2], CGFloat(0x57) / 255, accuracy: 0.01)
    }

    func testTheMenuBarIsATemplateOnlyWithoutColour() {
        XCTAssertTrue(artwork(.claude, coloured: false).image().isTemplate)
        XCTAssertFalse(artwork(.claude, coloured: true).image().isTemplate)
    }

    func testColourDoesNotChangeTheMenuBarItemsWidth() {
        XCTAssertEqual(artwork(.claude, coloured: true).size, artwork(.claude, coloured: false).size)
    }

    /// Claude is a traced outline and Mistral a bundled asset: two ways of
    /// drawing, and both have to come out in the brand's colour.
    func testTheMenuBarDrawsMarksInTheBrandColour() throws {
        for glyph in [ProviderGlyph.claude, .mistral] {
            let expected = try components(XCTUnwrap(glyph.logoColor), in: .darkAqua)
            XCTAssertTrue(try draws(expected, artwork(glyph, coloured: true), in: .darkAqua), "\(glyph)")
        }
    }

    /// Google's marks are several colours: each has to reach the bar.
    func testGooglesMarksKeepTheirGradients() throws {
        for glyph in [ProviderGlyph.geminiSpark, .antigravity] {
            let drawn = artwork(glyph, coloured: true)
            XCTAssertTrue(try draws(drawn, in: .darkAqua) { $0[2] > 0.8 && $0[0] < 0.4 }, "\(glyph) blue")
            XCTAssertTrue(try draws(drawn, in: .darkAqua) { $0[0] > 0.8 && $0[2] < 0.5 }, "\(glyph) warm")
            XCTAssertTrue(try draws(drawn, in: .darkAqua) { $0[1] > 0.6 && $0[0] < 0.5 && $0[2] < 0.65 },
                          "\(glyph) green")
        }
    }

    /// With no template tint, a monochrome mark has to find its own ink: one
    /// image, white on a dark bar and black on a light one.
    func testAMonochromeMarkFollowsTheBar() throws {
        let cursor = artwork(.cursor, coloured: true)
        XCTAssertTrue(try draws([1, 1, 1], cursor, in: .darkAqua))
        XCTAssertFalse(try draws([0, 0, 0], cursor, in: .darkAqua))
        XCTAssertTrue(try draws([0, 0, 0], cursor, in: .aqua))
        XCTAssertFalse(try draws([1, 1, 1], cursor, in: .aqua))
    }

    private func artwork(_ glyph: ProviderGlyph, coloured: Bool) -> StatusItemArtwork {
        let entry = StatusItemSummary.Entry(
            id: "provider", glyph: glyph, label: nil, percent: "72%", countdown: "2h",
            isStale: false, weeklyFraction: nil, usedFraction: 0.72, detail: ""
        )
        return StatusItemArtwork(summary: StatusItemSummary(entries: [entry], nextChange: nil),
                                 font: .monospacedDigitSystemFont(ofSize: 13, weight: .regular),
                                 height: 22, colouredLogos: coloured)
    }

    private func components(_ color: NSColor, in name: NSAppearance.Name) throws -> [CGFloat] {
        var resolved: NSColor?
        try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        let rgb = try XCTUnwrap(resolved)
        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
    }

    /// Whether a solid pixel of the mark is the given colour.
    private func draws(_ rgb: [CGFloat], _ artwork: StatusItemArtwork,
                       in name: NSAppearance.Name) throws -> Bool {
        try draws(artwork, in: name) { zip($0, rgb).allSatisfy { abs($0 - $1) < 0.03 } }
    }

    private func draws(_ artwork: StatusItemArtwork, in name: NSAppearance.Name,
                       where matches: ([CGFloat]) -> Bool) throws -> Bool {
        let frame = try XCTUnwrap(artwork.glyphFrame(for: "provider"))
        let scale: CGFloat = 4
        let image = artwork.image()
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * scale),
            pixelsHigh: Int(image.size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = image.size
        try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(origin: .zero, size: image.size))
            NSGraphicsContext.restoreGraphicsState()
        }
        for y in 0..<rep.pixelsHigh {
            for x in 0..<Int(frame.maxX * scale) {
                guard let pixel = rep.colorAt(x: x, y: y),
                      pixel.alphaComponent > 0.98 else { continue }
                if matches([pixel.redComponent, pixel.greenComponent, pixel.blueComponent]) { return true }
            }
        }
        return false
    }
}
