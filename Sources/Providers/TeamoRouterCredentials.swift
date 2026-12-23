import Foundation

/// Everywhere a TeamoRouter API key can come from on this Mac, as closures and
/// paths so tests can cover each source and precedence rule without touching
/// the keychain or the user's home directory.
struct TeamoRouterCredentialSources: Sendable {
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var settingsKey: @Sendable () -> String? = TeamoRouterCredentials.cachedSettingsKey
    var settingsPresent: @Sendable () -> Bool = TeamoRouterCredentials.isSettingsKeyPresent
    var deleteSettingsKey: @Sendable () -> Void = TeamoRouterCredentials.deleteSettingsKey
    var claudeSettingsURL: URL? = TeamoRouterCredentials.claudeSettingsURL
    var openCodeAuthURL: URL? = TeamoRouterCredentials.openCodeAuthURL()
    var forgetCached: @Sendable () -> Void = TeamoRouterCredentials.forgetCached
}

/// The TeamoRouter API key, from an explicit setting or borrowed from a coding
/// tool already configured for TeamoRouter.
///
/// Precedence order:
///
/// 1. `TEAMOROUTER_API_KEY` (or `TEAMO_API_KEY`, used in TeamoRouter's billing
///    API docs) in the environment.
/// 2. A key pasted in Settings, kept in the login keychain and cached until its
///    modification date changes so background polling does not re-read it.
/// 3. Claude Code (`~/.claude/settings.json`), only when `ANTHROPIC_BASE_URL`
///    targets `teamorouter.com` — claiming a key aimed elsewhere would report
///    the wrong account.
/// 4. OpenCode (`~/.local/share/opencode/auth.json` `"teamorouter"` entry).
enum TeamoRouterCredentials {
    static let keychainService = "teamorouter-api-key"
    static let keychainAccount = "codenotch"
    static let environmentKey = "TEAMOROUTER_API_KEY"
    static let alternateEnvironmentKey = "TEAMO_API_KEY"
    static let manageURL = URL(string: "https://teamorouter.com/dashboard?tab=api-keys")

    static var claudeSettingsURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/settings.json")
    }

    static func openCodeAuthURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = URL(fileURLWithPath: NSHomeDirectory())
    ) -> URL {
        if let xdg = nonEmpty(environment["XDG_DATA_HOME"]) {
            return URL(fileURLWithPath: xdg).appendingPathComponent("opencode/auth.json")
        }
        return home.appendingPathComponent(".local/share/opencode/auth.json")
    }

    struct Credential: Equatable, Sendable {
        enum Source: Equatable, Sendable {
            case environment(String)
            case settings
            case claudeCode
            case openCode

            var displayName: String {
                switch self {
                case .environment(let name): return name
                case .settings: return L10n.t("TeamoRouter API key")
                case .claudeCode: return "Claude Code"
                case .openCode: return "OpenCode"
                }
            }
        }

        let key: String
        let source: Source
    }

    static func load(_ sources: TeamoRouterCredentialSources = TeamoRouterCredentialSources()) -> Credential? {
        if let key = nonEmpty(sources.environment[environmentKey]) {
            return Credential(key: key, source: .environment(environmentKey))
        }
        if let key = nonEmpty(sources.environment[alternateEnvironmentKey]) {
            return Credential(key: key, source: .environment(alternateEnvironmentKey))
        }
        if let key = nonEmpty(sources.settingsKey()) {
            return Credential(key: key, source: .settings)
        }
        if let url = sources.claudeSettingsURL, let key = claudeCodeKey(at: url) {
            return Credential(key: key, source: .claudeCode)
        }
        if let url = sources.openCodeAuthURL, let key = openCodeKey(at: url) {
            return Credential(key: key, source: .openCode)
        }
        return nil
    }

    /// Account metadata for Settings, judged without a keychain data read so
    /// drawing Settings never prompts.
    static func account(_ sources: TeamoRouterCredentialSources = TeamoRouterCredentialSources()) -> ProviderAccount? {
        if nonEmpty(sources.environment[environmentKey]) != nil {
            return ProviderAccount(label: nil, plan: nil, source: environmentKey, manageURL: manageURL)
        }
        if nonEmpty(sources.environment[alternateEnvironmentKey]) != nil {
            return ProviderAccount(label: nil, plan: nil, source: alternateEnvironmentKey, manageURL: manageURL)
        }
        if sources.settingsPresent() {
            return ProviderAccount(label: nil, plan: nil, source: L10n.t("TeamoRouter API key"), manageURL: manageURL)
        }
        if let url = sources.claudeSettingsURL, claudeCodeKey(at: url) != nil {
            return ProviderAccount(label: nil, plan: nil, source: "Claude Code", manageURL: manageURL)
        }
        if let url = sources.openCodeAuthURL, openCodeKey(at: url) != nil {
            return ProviderAccount(label: nil, plan: nil, source: "OpenCode", manageURL: manageURL)
        }
        return nil
    }

    // MARK: - Borrowed Tool Configs

    /// `~/.claude/settings.json` → `env.ANTHROPIC_AUTH_TOKEN` (or
    /// `ANTHROPIC_API_KEY`) paired with a `teamorouter.com` `ANTHROPIC_BASE_URL`.
    static func claudeCodeKey(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = root["env"] as? [String: Any],
              let base = nonEmpty(env["ANTHROPIC_BASE_URL"] as? String),
              let host = URL(string: base)?.host,
              isTeamoRouterHost(host)
        else { return nil }
        return nonEmpty(env["ANTHROPIC_AUTH_TOKEN"] as? String)
            ?? nonEmpty(env["ANTHROPIC_API_KEY"] as? String)
    }

    static func openCodeKey(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = root["teamorouter"]
        else { return nil }
        if let direct = nonEmpty(entry as? String) {
            return direct
        }
        if let dict = entry as? [String: Any] {
            for field in ["key", "apiKey", "api_key", "access", "token"] {
                if let key = nonEmpty(dict[field] as? String) {
                    return key
                }
            }
        }
        return nil
    }

    static func isTeamoRouterHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "teamorouter.com" || lower.hasSuffix(".teamorouter.com")
    }

    // MARK: - Settings Keychain Storage

    private static let cache = CredentialCache<String> { _ in false }

    static func cachedSettingsKey() -> String? {
        try? cache.value(
            itemModifiedAt: { KeychainItem.modifiedAt(service: keychainService, account: keychainAccount) },
            reload: {
                guard let key = KeychainItem.read(service: keychainService, account: keychainAccount) else {
                    throw UsageProviderError.needsAuth
                }
                return key
            }
        )
    }

    static func isSettingsKeyPresent() -> Bool {
        KeychainItem.modifiedAt(service: keychainService, account: keychainAccount) != nil
    }

    static func storeSettingsKey(_ key: String) {
        guard let trimmed = nonEmpty(key) else { return }
        cache.forget()
        _ = KeychainItem.store(service: keychainService, account: keychainAccount, value: trimmed)
    }

    static func deleteSettingsKey() {
        cache.forget()
        _ = KeychainItem.delete(service: keychainService, account: keychainAccount)
    }

    static func forgetCached() { cache.forget() }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}
