/// Which mark Codex wears: OpenAI's knot, or the one of its own.
enum CodexLogo: String, CaseIterable, Identifiable {
    case openai
    case codex

    var id: String { rawValue }

    /// Brand names, so not translated.
    var title: String {
        switch self {
        case .openai: return "OpenAI"
        case .codex: return "Codex"
        }
    }
}
