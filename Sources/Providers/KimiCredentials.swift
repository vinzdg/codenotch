import Foundation

/// Kimi Code owns token renewal. Read its active file and API host together
/// on each poll so an environment switch cannot mix accounts.
struct KimiCredentials {
    struct Source: Equatable {
        let authURL: URL
        let endpoint: URL
    }

    static var home: URL {
        let override = ProcessInfo.processInfo.environment["KIMI_CODE_HOME"]
            .flatMap { value -> String? in value.isEmpty ? nil : value }
        return override.map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".kimi-code")
    }

    static func source(in root: URL = home) throws -> Source {
        let config = root.appendingPathComponent("config.toml")
        let text = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        var section = ""
        var key: String?
        var base: String?
        // Only the two tables written by the CLI. Other providers and cached
        // environments can have their own base_url and OAuth keys.
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                section = line.filter { $0 != "\"" && $0 != "'" && !$0.isWhitespace }
                continue
            }
            guard let split = line.firstIndex(of: "=") else { continue }
            let name = line[..<split].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: split)...]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            switch (section, name) {
            case ("[providers.managed:kimi-code]", "base_url"): base = value
            case ("[providers.managed:kimi-code.oauth]", "key"): key = value
            default: break
            }
        }

        // Never forward the bearer token to an arbitrary configured proxy.
        let endpoint: URL
        switch base {
        case nil, "https://api.kimi.com/coding/v1", "https://api.kimi.com/coding/v1/":
            endpoint = KimiUsage.endpoint
        case "https://api.kimi.ai/coding/v1", "https://api.kimi.ai/coding/v1/":
            endpoint = URL(string: "https://api.kimi.ai/coding/v1/usages")!
        default: throw UsageProviderError.needsAuth
        }
        let path = key ?? "oauth/kimi-code"
        guard path.wholeMatch(of: #/oauth\/kimi-code(?:-env-[a-zA-Z0-9_-]+)?/#) != nil
        else { throw UsageProviderError.needsAuth }
        let file = String(path.dropFirst("oauth/".count)) + ".json"
        return Source(authURL: root.appendingPathComponent("credentials").appendingPathComponent(file),
                      endpoint: endpoint)
    }

    let accessToken: String
    let expiresAt: Date

    var isExpired: Bool { expiresAt <= Date() }

    static func account(from url: URL) -> ProviderAccount? {
        guard (try? load(from: url)) != nil else { return nil }
        return ProviderAccount(
            label: nil,   // the token carries no address
            plan: nil,
            source: "Kimi Code",
            manageURL: URL(string: "https://www.kimi.com/code/console")
        )
    }

    static func load(from url: URL) throws -> KimiCredentials {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = root["access_token"] as? String, !token.isEmpty
        else { throw UsageProviderError.needsAuth }

        // `expires_at` is epoch seconds. A file without one is not a session
        // to trust with a request that cannot succeed.
        guard let expires = (root["expires_at"] as? NSNumber)?.doubleValue, expires > 0
        else { throw UsageProviderError.needsAuth }

        return KimiCredentials(accessToken: token,
                               expiresAt: Date(timeIntervalSince1970: expires))
    }
}
