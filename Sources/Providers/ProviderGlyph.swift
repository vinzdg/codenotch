import SwiftUI

/// Which mark a provider cell draws.
enum ProviderGlyph: String, Codable, Equatable {
    case claude
    case devin
    case openai
    /// Codex's own mark. Never stored in a reading, which stays `.openai`: it is
    /// swapped in as the logo is drawn, so archives and the phone never meet it.
    case codex
    case third
    case cursor
    /// The raw value stays `gemini`: it is the key archived readings were
    /// written under, and renaming it would make every stored reading for this
    /// provider undecodable.
    case antigravity = "gemini"
    /// Gemini's own sparkle, for the provider that meters a raw API key.
    ///
    /// It cannot be called `gemini`: that raw value already names Antigravity's
    /// arch inside every archived snapshot, and swapping its meaning would
    /// redraw old readings as a mark they were never written for. So the
    /// sparkle gets a key of its own instead.
    case geminiSpark = "gemini-spark"
    case glm
    case qwen
    case gemma
    case meta
    case deepseek
    case mistral
    case grok
    /// Grok Bot's blob face, for the provider that reads the desktop bot's
    /// own weekly cache — a ring wearing this one is the bot's allowance,
    /// not the CLI's Grok Build.
    case grokbot
    case opencode
    case commandcode
    case copilot
    case kimi
    case kilo
    case kiro
    case amp
    case apify
    case venice
    case teamorouter
    case bf16
    case aiapiNetwork = "aiapi-network"
    case minimax
    case ollama
    case ollamaLocal = "ollama-local"
    case lmstudio
    case omlx
    case llamaCpp = "llamacpp"
    /// The Tasks ring: drawn from an SF Symbol, not a traced outline. Three
    /// marks, because the ring is a checklist at rest and a timer in focus.
    case tasks
    case focus
    case focusPaused = "focus-paused"
    /// The QianwenAI platform's own console mark, which is a different emblem
    /// from the local Qwen model brand in `.qwen` — a ring wearing this one is
    /// the platform account, not a model.
    case qoder
    case qianwenAI = "qianwenai"
    case higgsfield
    case krea
    /// Xiaomi MiMo's platform mark — the real "M", flattened from the first M
    /// of "MiMo" in Xiaomi's own wordmark SVG and dropped in as the
    /// `glyph-mimo` asset (the way `.minimax` carries its own emblem). The
    /// `.outline` is only a fallback; the asset wins at draw time.
    case mimo
    /// Qwen.ai's current mark — the blue geometric emblem carried by
    /// `glyph-qwenai`, supplied by the user on 2026-11-26. It is a different
    /// account from both the local Qwen model brand (`.qwen`) and the
    /// QianwenAI platform (`.qianwenAI`).
    case qwenAI = "qwenai"
    /// Factory's mark, for Droid's Standard usage.
    case droid
    /// The Manual provider's tally: a count kept by hand, drawn here rather
    /// than borrowed. It used to wear `.third`, which is Perplexity's mark —
    /// read in Settings as Perplexity, a provider Manual has nothing to do with.
    case manual

    /// If an asset with this name is in the bundle it wins over the traced
    /// outline — drop a PDF/SVG export from Figma in and it is picked up.
    var assetName: String { self == .ollamaLocal ? "glyph-ollama" : "glyph-\(rawValue)" }

    /// How much to scale this mark so it reads the same size as the others.
    ///
    /// Every outline is normalised into the same unit box, which makes their
    /// *boxes* identical and their marks anything but: measured on screen at
    /// 16pt, the OpenAI knot covered 32px while the Gemini spark covered 25 —
    /// a fifth smaller — because a spark's points are thin and its corners are
    /// mostly empty. Boxes of equal size are not marks of equal size, and the
    /// eye reads the mark.
    ///
    /// Measured from a render rather than guessed: each value brings that
    /// glyph's ink to the same extent as Claude's.
    var opticalScale: CGFloat {
        switch self {
        case .claude: return 0.97
        case .cursor: return 0.97
        case .openai: return 0.94
        case .codex: return 0.97
        case .antigravity: return 1.0
        case .geminiSpark: return 1.0
        case .glm:    return 0.95
        case .grok:   return 1.0
        // The blob's ink already fills most of its box, so no evening out.
        case .grokbot: return 1.0
        case .opencode: return 0.95
        case .commandcode: return 0.96
        case .copilot: return 0.96
        case .kimi:   return 0.95
        case .kilo:   return 0.97
        case .kiro:   return 0.95
        case .amp:    return 1.0
        // The asset's viewBox is cropped to the ink, so the mark fills its box
        // the way Claude's outline does and takes the same scale.
        case .apify:  return 0.97
        case .minimax: return 0.95
        case .ollama: return 0.95
        case .third:  return 1.0
        case .ollamaLocal: return 0.98
        case .lmstudio: return 0.96
        case .omlx: return 1.0
        case .llamaCpp: return 1.0
        // The one value here measured off a render of the asset file rather
        // than of the app: this mark's ink fills 0.996 of its box, rasterised
        // with `rsvg-convert -w 512`. Claude's outline fills 0.997 at 0.97, so
        // the same scale brings this ink to the same extent.
        case .qianwenAI, .qoder: return 0.97
        case .higgsfield: return 0.95
        case .krea: return 0.96
        // The "M" fills its box the way Kimi's "K" does, so it takes the same
        // evening-out.
        case .mimo: return 0.95
        // The asset's viewBox is cropped to the mark, so it takes the same
        // evening-out as the other asset-backed glyphs.
        case .qwenAI: return 0.97
        // The asset's viewBox is a square cropped to the ink, like Apify's.
        case .droid: return 0.97
        // Tightly cropped to the mark's ink, like Apify's.
        case .teamorouter: return 0.97
        case .bf16: return 0.97
        case .aiapiNetwork: return 0.97
        case .devin, .qwen, .gemma, .meta, .deepseek, .mistral, .venice, .manual, .tasks, .focus, .focusPaused: return 1.0
        }
    }

    /// Glyphs drawn from SF Symbols rather than an outline of their own.
    var symbolName: String? {
        switch self {
        case .tasks: return "checklist"
        case .focus: return "play.fill"
        case .focusPaused: return "pause.fill"
        default: return nil
        }
    }

    /// The mark's own brand colour, used to tint the busy wave behind it.
    ///
    /// It comes from the brand rather than from the usage scale because the
    /// outer ring already spends `ample` / `watch` / `critical` on how much of
    /// the limit is used; a wave in one of those would read as a verdict on the
    /// limit instead of "an agent is working". Monochrome brands keep the
    /// neutral text colour until a hex is chosen for them.
    var brandColor: Color {
        switch self {
        case .claude: return Color(hex: 0xD97757)
        case .openai: return Color(hex: 0x10A37F)
        case .codex: return Color(hex: 0x7A9DFF)
        case .third: return Color(hex: 0x20808D)
        case .antigravity, .geminiSpark, .gemma: return Color(hex: 0x4285F4)
        case .qwen, .qianwenAI: return Color(hex: 0x615CED)
        // The blue of Qwen.ai's current mark (#082DFF).
        case .qwenAI: return Color(hex: 0x082DFF)
        case .meta: return Color(hex: 0x0866FF)
        case .deepseek: return Color(hex: 0x4D6BFE)
        case .mistral: return Color(hex: 0xFF7000)
        case .apify: return Color(hex: 0xFF9012)
        case .devin: return Color(hex: 0x2563EB)
        case .glm: return Color(hex: 0x2E7CF6)
        case .higgsfield: return Color(hex: 0xD1FE17)
        case .krea: return Color(hex: 0xFF4F00)
        case .mimo: return Color(hex: 0xFF6900)
        // Lobe Icons' primaries for these marks.
        case .kilo: return Color(hex: 0xF8F676)
        case .kiro: return Color(hex: 0x9046FF)
        case .amp: return Color(hex: 0xF34E3F)
        case .venice: return Color(hex: 0xE05A2D)
        case .minimax: return Color(hex: 0xF23F5D)
        case .lmstudio: return Color(hex: 0x4338CA)
        default: return Palette.textPrimary
        }
    }

    /// The brand colour as a logo is inked with it, or nil for a brand whose
    /// own mark is monochrome: that one keeps the ink of the text beside it.
    ///
    /// A logo has to be read, which the wave behind it does not, and no one hex
    /// is legible on both surfaces: Kilo's yellow vanishes on white and Qwen's
    /// blue sinks into black. So a colour short of 3:1 against its surface is
    /// moved towards the text colour until it gets there, and no further.
    var logoColor: NSColor? {
        guard brandColor != Palette.textPrimary else { return nil }
        let brand = NSColor(brandColor)
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return Self.legible(brand, onDark: isDark)
        }
    }

    /// One colour of a multi-colour mark, fading out from `start` to `end` in
    /// the mark's unit box, top-down like the outlines.
    struct LogoFade: Equatable {
        let hex: UInt32
        let start: CGPoint
        let end: CGPoint
    }

    /// The blue under `logoFades`.
    var logoFadeBase: UInt32 { self == .codex ? 0x3941FF : 0x3186FF }

    /// Marks that are several colours at once, laid over a blue ground. Codex's
    /// is its logo's own gradient, top to bottom. Gemini's are its logo's own gradients. Antigravity's logo is a dozen
    /// blurred blobs, reduced here to the three that show at this size.
    var logoFades: [LogoFade] {
        switch self {
        case .codex:
            return [
                LogoFade(hex: 0x7A9DFF, start: CGPoint(x: 0.5, y: 0.5), end: CGPoint(x: 0.5, y: 1)),
                LogoFade(hex: 0xB1A7FF, start: CGPoint(x: 0.5, y: 0), end: CGPoint(x: 0.5, y: 0.5)),
            ]
        case .geminiSpark:
            return [
                LogoFade(hex: 0x08B962, start: CGPoint(x: 0.29, y: 0.65), end: CGPoint(x: 0.46, y: 0.50)),
                LogoFade(hex: 0xF94543, start: CGPoint(x: 0.33, y: 0.23), end: CGPoint(x: 0.48, y: 0.46)),
                LogoFade(hex: 0xFABC12, start: CGPoint(x: 0.15, y: 0.56), end: CGPoint(x: 0.41, y: 0.53)),
            ]
        case .antigravity:
            return [
                LogoFade(hex: 0x00B95C, start: CGPoint(x: 0.16, y: 0.42), end: CGPoint(x: 0.50, y: 0.66)),
                LogoFade(hex: 0xFC413D, start: CGPoint(x: 0.74, y: 0.22), end: CGPoint(x: 0.58, y: 0.62)),
                LogoFade(hex: 0xFBBC04, start: CGPoint(x: 0.42, y: 0.06), end: CGPoint(x: 0.50, y: 0.42)),
            ]
        default:
            return []
        }
    }

    /// The mark to draw for a provider: Codex's own where that was chosen. By
    /// id, because a custom endpoint wears `.openai` too and is not Codex.
    func drawn(for providerID: String?, codexLogo: CodexLogo) -> ProviderGlyph {
        guard self == .openai, codexLogo == .codex, let providerID,
              CodexProfile.isCodex(providerID: providerID) else { return self }
        return .codex
    }

    static func legible(_ color: NSColor, onDark: Bool) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return color }
        let target: CGFloat = onDark ? 1 : 0
        for step in 0...20 {
            let t = CGFloat(step) / 20
            let mixed = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
                .map { $0 + (target - $0) * t }
            if contrast(mixed, onDark: onDark) >= 3 {
                return NSColor(srgbRed: mixed[0], green: mixed[1], blue: mixed[2], alpha: 1)
            }
        }
        return onDark ? .white : .black
    }

    /// WCAG contrast against black or white.
    static func contrast(_ rgb: [CGFloat], onDark: Bool) -> CGFloat {
        let linear = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        return onDark ? (luminance + 0.05) / 0.05 : 1.05 / (luminance + 0.05)
    }

    var outline: [[CGPoint]] {
        switch self {
        case .claude: return GlyphOutline.claude
        case .openai: return GlyphOutline.openai
        case .third:  return GlyphOutline.third
        case .cursor: return GlyphOutline.cursor
        case .antigravity: return GlyphOutline.antigravity
        case .geminiSpark: return GlyphOutline.gemini
        // Fallbacks only: glyph-glm, glyph-opencode, glyph-commandcode and
        // glyph-kimi in the asset catalogue are drawn instead.
        case .glm:    return GlyphOutline.glm
        case .codex, .devin, .qwen, .gemma, .meta, .deepseek, .mistral, .lmstudio,
             .omlx, .qianwenAI, .qwenAI, .qoder, .amp, .apify, .llamaCpp, .grokbot,
             .higgsfield, .krea, .droid, .venice, .teamorouter, .bf16, .aiapiNetwork,
             .tasks, .focus, .focusPaused: return []
        case .grok:   return GlyphOutline.grok
        case .opencode: return GlyphOutline.opencode
        case .commandcode: return GlyphOutline.commandcode
        case .copilot: return GlyphOutline.copilot
        case .kimi:   return GlyphOutline.kimi
        // Fallback only: the `glyph-mimo` asset carries the real mark, so this
        // geometric "M" is what shows if the asset is ever removed.
        case .mimo:   return GlyphOutline.mimo
        // Fallback only: glyph-manual adds the stroke through the four bars,
        // which an even-odd outline would punch holes in where they cross.
        case .manual: return GlyphOutline.manual
        case .kilo:   return GlyphOutline.kilo
        case .kiro:   return GlyphOutline.kiro
        // A fallback only: glyph-minimax in the asset catalogue is drawn instead.
        case .minimax: return GlyphOutline.minimax
        case .ollama, .ollamaLocal: return GlyphOutline.ollama
        }
    }
}

/// A traced outline scaled into the view's bounds, filled even-odd so the
/// counters inside a knot stay open.
struct GlyphShape: Shape {
    let outline: [[CGPoint]]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for loop in outline {
            guard let first = loop.first else { continue }
            path.move(to: point(first, in: rect))
            for p in loop.dropFirst() { path.addLine(to: point(p, in: rect)) }
            path.closeSubpath()
        }
        return path
    }

    private func point(_ p: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
    }
}

struct ProviderGlyphView: View {
    private let storedGlyph: ProviderGlyph
    private let providerID: String?
    private let customIconFilename: String?
    private let size: CGFloat
    /// Keeps the caller's ink even with coloured logos on, for a row whose
    /// greyed-out mark is what says the provider is switched off.
    private let isMuted: Bool

    @AppStorage(Preferences.colouredLogosKey) private var colouredLogos = false
    @AppStorage(Preferences.codexLogoKey) private var codexLogo = CodexLogo.openai

    init(glyph: ProviderGlyph, providerID: String? = nil, customIconFilename: String? = nil,
         size: CGFloat = Design.px(46), isMuted: Bool = false) {
        storedGlyph = glyph
        self.providerID = providerID
        self.customIconFilename = customIconFilename
        self.size = size
        self.isMuted = isMuted
    }

    private var glyph: ProviderGlyph { storedGlyph.drawn(for: providerID, codexLogo: codexLogo) }

    var body: some View {
        if colouredLogos, !isMuted, customIconFilename == nil, !glyph.logoFades.isEmpty {
            ZStack {
                Color(hex: glyph.logoFadeBase)
                ForEach(glyph.logoFades, id: \.hex) { fade in
                    LinearGradient(colors: [Color(hex: fade.hex), Color(hex: fade.hex).opacity(0)],
                                   startPoint: UnitPoint(x: fade.start.x, y: fade.start.y),
                                   endPoint: UnitPoint(x: fade.end.x, y: fade.end.y))
                }
            }
            .frame(width: size, height: size)
            .mask(mark)
        } else if colouredLogos, !isMuted, let color = glyph.logoColor {
            mark.foregroundStyle(Color(nsColor: color))
        } else {
            mark
        }
    }

    private var mark: some View {
        Group {
            if let customIconFilename,
               let image = CustomIconStore.loadIcon(filename: customIconFilename) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else if let symbol = glyph.symbolName {
                Image(systemName: symbol)
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.12)
            } else if let image = NSImage(named: glyph.assetName) {
                Image(nsImage: image)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
            } else {
                GlyphShape(outline: glyph.outline)
                    .fill(style: FillStyle(eoFill: true))
            }
        }
        // Scaled inside a frame of the fixed size, so the *layout* stays on a
        // single grid — every row still reserves the same width — while the ink
        // is evened out within it.
        .scaleEffect(glyph.opticalScale)
        .frame(width: size, height: size)
    }
}
