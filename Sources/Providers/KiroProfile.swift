import Foundation

/// One kiro-cli home, and so one account.
///
/// kiro-cli keeps its login in `$HOME/Library/Application Support/kiro-cli/
/// data.sqlite3` and has no setting for a second account. The way to hold one
/// is to start it with another `HOME`, so a profile directory is that other
/// home: `~/.kiro-<slug>`, with the CLI's own state inside it exactly where it
/// would be under the real home (`kiro-cli login` run as `HOME=~/.kiro-work`).
///
/// Discovery asks for a token, not just a directory. `~/.kiro-<anything>` is a
/// namespace other tools use too, and a signed-out home has no usage to show,
/// so only a home the CLI has actually signed into gets a ring.
struct KiroProfile: Equatable, Hashable {
    /// The provider id the default profile has always had. Kept so archived
    /// readings, connection choices and the hover-band keys survive.
    static let defaultID = "kiro"
    static let directoryPrefix = ".kiro"

    /// Nil for the real home; the part after `.kiro-` otherwise.
    let slug: String?
    /// The `HOME` the CLI is started with. For the default profile this is the
    /// real home, and the environment is left alone.
    let home: URL

    static var homeDirectory: URL { URL(fileURLWithPath: NSHomeDirectory()) }

    static func `default`(home: URL = homeDirectory) -> KiroProfile {
        KiroProfile(slug: nil, home: home)
    }

    /// The default profile followed by every `~/.kiro-<slug>` home with a
    /// kiro-cli token in it, slugs in alphabetical order so the rings never
    /// swap places between launches.
    ///
    /// `hasCredential` is injected so a test never needs a real sqlite store.
    static func discover(
        home: URL = homeDirectory,
        fileManager: FileManager = .default,
        hasCredential: (KiroProfile) -> Bool = { KiroLimits.loadAccessToken(from: $0.database) != nil }
    ) -> [KiroProfile] {
        let names = (try? fileManager.contentsOfDirectory(atPath: home.path)) ?? []
        let extras = names.compactMap { name -> KiroProfile? in
            guard let slug = slug(fromDirectoryName: name) else { return nil }
            let directory = home.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else { return nil }
            let candidate = KiroProfile(slug: slug, home: directory)
            return hasCredential(candidate) ? candidate : nil
        }
        return [.default(home: home)] + extras.sorted { $0.slug! < $1.slug! }
    }

    static func slug(fromDirectoryName name: String) -> String? {
        let prefix = directoryPrefix + "-"
        guard name.hasPrefix(prefix) else { return nil }
        let slug = String(name.dropFirst(prefix.count))
        return slug.isEmpty ? nil : slug
    }

    var id: String { slug.map { "\(Self.defaultID)-\($0)" } ?? Self.defaultID }

    var displayName: String { slug.map { "Kiro (\($0))" } ?? "Kiro" }

    static func slug(fromProviderID id: String) -> String? {
        let prefix = defaultID + "-"
        guard id.hasPrefix(prefix) else { return nil }
        let slug = String(id.dropFirst(prefix.count))
        return slug.isEmpty ? nil : slug
    }

    /// `KIRO_DATA_DIR` is ignored for a non-default profile: it would point
    /// every profile at one directory, which is the very thing a separate
    /// home exists to avoid.
    var database: URL {
        guard slug != nil else { return KiroLimits.stateDatabaseURL() }
        return KiroLimits.stateDatabaseURL(home: home, environment: [:])
    }

    /// What to change in the CLI's environment to be this account. Empty for
    /// the default profile, which runs exactly as it always has.
    var environmentOverrides: [String: String] {
        slug == nil ? [:] : ["HOME": home.path]
    }

    /// Variables that would send the CLI back to another account: a data
    /// directory shared by every home, and an API key, which names one account
    /// whatever `HOME` says (the same reason `COMMAND_CODE_API_KEY` only ever
    /// applies to Command Code's default ring).
    static let inheritedOverridesToDrop = ["KIRO_DATA_DIR", "KIRO_API_KEY"]

    var displayPath: String {
        let home = NSHomeDirectory()
        let path = self.home.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    var sourceName: String { slug == nil ? "Kiro CLI" : "Kiro CLI in \(displayPath)" }

    var signInCommand: String {
        guard slug != nil else { return "kiro-cli login" }
        // Quote the real path, spaces and apostrophes included. A quoted ~
        // would not expand, and an unquoted slug could become shell syntax.
        let path = "'" + home.path.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        return "HOME=\(path) kiro-cli login"
    }
}
