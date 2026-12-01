import AppKit
import SwiftUI

/// The dark values are sampled from `docs/design/frame-124-hover-tooltip.png`,
/// not invented, and they differ slightly from the hexes written in the design
/// spec — the frame is the source of truth, so the sampled values win.
///
/// The light values are not sampled from anything, because there is no light
/// frame: they exist only because the glass surface (`NotchSurfaceStyle.glass`)
/// hands light and dark to the Mac's Appearance settings, and white ink on
/// light glass is unreadable. They were picked for at least 3:1 against white.
/// `solid` pins the panel to `darkAqua`, so it keeps the frame's hexes exactly.
///
/// The two tracks are translucent white / black rather than a fixed grey so
/// they darken or lighten whatever is behind them instead of looking painted
/// on top of the glass. Their dark alphas are the ones that composite to the
/// frame's `#303030` / `#2D2D2D` over black, so the solid style is unchanged.
///
/// `notch` and `card` stay pure black: they paint the resting pill, which has
/// to read as the bezel, and the whole surface in the solid style.
enum Palette {
    static let notch         = Color.black                    // #000000
    static let card          = Color.black                    // #000000
    static let ringTrack     = Color(dark: .white.withAlphaComponent(0.188),
                                     light: .black.withAlphaComponent(0.16))
    static let barTrack      = Color(dark: .white.withAlphaComponent(0.176),
                                     light: .black.withAlphaComponent(0.15))

    /// Named so `UsageBand.rampColor` can interpolate between them per-appearance rather
    /// than blending two already-resolved `Color`s (which would mix in whichever appearance
    /// happened to be current when the `Color` was built, not the one it draws in).
    static let amplePair: (dark: UInt32, light: UInt32) = (0x00FF88, 0x00A356)
    static let watchPair: (dark: UInt32, light: UInt32) = (0xF2FF00, 0xB08800)
    /// Already 3.5:1 on white, so the warning colour is the same in both.
    static let criticalPair: (dark: UInt32, light: UInt32) = (0xFF3F00, 0xFF3F00)

    static let ample         = Color(dark: NSColor(hex: amplePair.dark), light: NSColor(hex: amplePair.light))
    static let watch         = Color(dark: NSColor(hex: watchPair.dark), light: NSColor(hex: watchPair.light))
    static let critical      = Color(dark: NSColor(hex: criticalPair.dark), light: NSColor(hex: criticalPair.light))

    /// A continuous point between two palette anchors, each resolved for the current
    /// appearance first and interpolated in sRGB channels second — resolving after
    /// interpolating would blend whichever appearance was current when the ramp was
    /// evaluated into every later draw, not the appearance it is actually drawn in.
    static func ramp(from: (dark: UInt32, light: UInt32), to: (dark: UInt32, light: UInt32), fraction: Double) -> Color {
        let t = min(max(fraction, 0), 1)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: isDark ? from.dark : from.light)
                .blendedByChannel(with: NSColor(hex: isDark ? to.dark : to.light), fraction: t)
        })
    }

    // Generation-speed bands are independent of cloud quota usage.
    static let generationFast = Color(hex: 0x0A84FF)          // blue
    static let generationSlow = Color(hex: 0xFF453A)          // red

    /// The one wash of our own laid *under* the system's glass, and only for
    /// `NotchSurfaceStyle.darkGlass`: that style exists because a black notch
    /// was asked for regardless of the Mac's Appearance, which the untinted
    /// `glass` cannot promise. It is a background beneath `Glass.clear`, not a
    /// `Glass.tint` — tinting only colourises an adaptive material and made the
    /// surface lighter, so the darkening has to happen behind the glass. 0.45
    /// was the first value tried and read too light through `Glass.clear` on a
    /// real Mac (macOS 27) against a light desktop; 0.60 is what the user
    /// chose by eye instead — opaque enough to be the bezel, thin enough not
    /// to be `solid`.
    static let darkGlassDim = Color.black.opacity(0.60)

    /// The tint on the dock style's slab (`NotchSurfaceStyle.slabGlass`).
    /// 0.15 read closest to the real Dock beside it, but the Dock carries no
    /// text and the slab does: over a white window it came out nearly white,
    /// and the white percentage on it all but vanished. 0.60 keeps the slab
    /// reading as dark glass over a light desktop, as the style promises.
    static let dockGlassTint = Color.black.opacity(0.60)

    /// The backing beneath Dark glass's tooltip. It needs a deeper local
    /// backing than the notch itself when a light desktop is visible through
    /// `Glass.clear`, otherwise the card and its secondary ink merge.
    static let darkGlassTooltipDim = Color.black.opacity(0.80)

    /// The backing beneath the dock style's tooltip and cards. The floating
    /// panel claims active appearance so the slab's clear glass is truly
    /// clear, and a clear card over a terminal let the text behind it
    /// through; the cards take frosted `.regular` glass over this dim instead
    /// (`NotchSurfaceStyle.glass`). 0.40 was chosen by eye over a dark
    /// terminal, but `.regular` glass reads what is behind it: over a white
    /// window the card came out #7C7C7C and its #808080 reset times measured
    /// 1.1:1 on screen. The style promises "always dark", so the card has to
    /// be dark over white too. 0.80 is Dark glass's own tooltip backing; with
    /// it the card measured #474747 over white and the secondary ink 5.0:1.
    static let dockCardDim = Color.black.opacity(0.80)

    /// A dark disc beneath each ring while the dock style floats. The ring
    /// colours were sampled for a black notch and go faint over clear glass
    /// on a light desktop; the Dock's own icons carry their own ground for
    /// the same reason. 0.25 was chosen by eye over a white window; 0.45
    /// keeps the ring's ground clearly darker than the now darker slab.
    static let dockRingBacking = Color.black.opacity(0.45)

    /// A tooltip-only wash for standard Liquid Glass in dark appearance. It is
    /// intentionally weaker than `darkGlassDim`: regular glass stays visibly
    /// distinct from the user-selected always-dark surface.
    static let liquidGlassTooltipDim = Color.black.opacity(0.35)

    static let textPrimary   = Color(dark: .white, light: .black)
    /// The edge around the pace tick: `textPrimary`'s opposite, so the tick
    /// reads on a fill as light as its own ink — see `PaceTick`.
    static let paceTickEdge  = Color(dark: .black, light: .white)
    static let textSecondary = Color(dark: NSColor(hex: 0x808080), light: NSColor(hex: 0x6B6B6B))
    /// Secondary ink for cards drawn on glass that is meant to read dark: dark
    /// standard Liquid Glass, Dark glass and the dock. The frame's #808080 was
    /// sampled on pure black; on a dimmed glass card over a light desktop the
    /// card is lighter than black and #808080 falls to about 3:1. `solid`
    /// keeps the frame-accurate #808080.
    static let readableTooltipTextSecondary = Color(dark: NSColor(hex: 0xC2C2C2), light: NSColor(hex: 0x6B6B6B))

    /// The surface of a card in the menu bar's menu: a wash over the menu's own
    /// glass rather than a slab on top of it, so the blur behind the menu still
    /// reads through.
    ///
    /// The menu's glass takes its tint from what is behind it, not from the
    /// Mac's appearance, so a Light menu can sit over a dark wallpaper and come
    /// out dark. The wash is opaque enough that the ink chosen for the
    /// appearance keeps its contrast whichever way the glass went: black on the
    /// light wash, white on the dark one, with the secondary ink above 3:1 even
    /// over glass tinted the other way.
    static let menuCardSurface = Color(dark: NSColor(white: 0.08, alpha: 0.72),
                                       light: NSColor(white: 1.0, alpha: 0.80))
    /// The card's edge: enough to separate it from the glass, never a frame.
    static let menuCardStroke = Color(dark: .white.withAlphaComponent(0.12),
                                      light: .black.withAlphaComponent(0.08))
    /// Secondary ink on a menu card. `textSecondary`'s #808080 is the notch's
    /// frame-accurate grey on pure black; on the menu's lighter, translucent
    /// card it fell under 3:1, so the card takes a lighter grey in dark and a
    /// slightly darker one in light.
    static let menuTextSecondary = Color(dark: NSColor(hex: 0xA8A8A8), light: NSColor(hex: 0x5E5E5E))
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red:   Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue:  Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }

    /// Resolved against whatever appearance is current when the colour is
    /// drawn, which for the notch is the panel's: `nil` for glass (so the Mac
    /// decides) and `darkAqua` for solid.
    init(dark: NSColor, light: NSColor) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green:   CGFloat((hex >> 8) & 0xFF) / 255,
            blue:    CGFloat(hex & 0xFF) / 255,
            alpha:   1
        )
    }

    /// A linear per-channel sRGB lerp — the same arithmetic the Windows ramp does in JS, kept
    /// deliberately simple rather than going through `blended(withFraction:of:)`, whose
    /// blending colour space is not something either side of a Mac/Windows parity claim
    /// should depend on.
    func blendedByChannel(with other: NSColor, fraction: CGFloat) -> NSColor {
        guard let a = usingColorSpace(.sRGB), let b = other.usingColorSpace(.sRGB) else { return self }
        func lerp(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * fraction }
        return NSColor(
            srgbRed: lerp(a.redComponent, b.redComponent),
            green:   lerp(a.greenComponent, b.greenComponent),
            blue:    lerp(a.blueComponent, b.blueComponent),
            alpha:   1
        )
    }
}

private struct CodenotchReduceTransparencyKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    /// True when macOS Accessibility "Reduce Transparency" is enabled in system settings,
    /// or explicitly overridden via `.environment(\.codenotchReduceTransparency, ...)`.
    var codenotchReduceTransparency: Bool {
        get { self[CodenotchReduceTransparencyKey.self] || self.accessibilityReduceTransparency }
        set { self[CodenotchReduceTransparencyKey.self] = newValue }
    }
}

private struct CodenotchHeadlessGlassKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

private struct TooltipSecondaryInkKey: EnvironmentKey {
    static let defaultValue = Palette.textSecondary
}

extension EnvironmentValues {
    /// Secondary ink resolved for the current tooltip surface. This stays
    /// frame-accurate unless ordinary dark Liquid Glass needs extra contrast.
    var tooltipSecondaryInk: Color {
        get { self[TooltipSecondaryInkKey.self] }
        set { self[TooltipSecondaryInkKey.self] = newValue }
    }
}

extension EnvironmentValues {
    /// Draw the glass path with the system material left out. Tests only; the
    /// app never sets it.
    ///
    /// `ImageRenderer` cannot draw the material faithfully: in a cold process
    /// it paints `glassEffect` as nothing at all, and once any test has shown
    /// a live `NotchPanel` it paints it as an opaque flat grey over its ZStack
    /// siblings for the rest of the process. Either way the pixels say nothing
    /// about the product. So the glass pixel tests render everything *around*
    /// the material — the transparent body fill, the `darkGlass` dim, the
    /// opaque hardware band — which is the part that is ours to get wrong.
    /// See TASKS.md, "The hardware's band stays black".
    var codenotchHeadlessGlass: Bool {
        get { self[CodenotchHeadlessGlassKey.self] }
        set { self[CodenotchHeadlessGlassKey.self] = newValue }
    }
}
