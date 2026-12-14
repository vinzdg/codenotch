import Foundation

/// The Venice API key, from `VENICE_API_KEY` or the login keychain.
///
/// Read the way DeepSeek's key is: the environment wins, and the keychain item
/// is held until it changes, because polling reaches this every minute. Venice
/// has no CLI login to borrow, so a key is the only credential there is.
enum VeniceCredentials {
    static let keychainService = "venice-api-key"
    static let keychainAccount = "codenotch"
    static let environmentKey = "VENICE_API_KEY"

    private static let cache = CredentialCache<String> { _ in false }

    private static func cachedAPIKey() -> String? {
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

    static func loadAPIKey(environment: [String: String] = ProcessInfo.processInfo.environment,
                           keychain: () -> String? = cachedAPIKey) -> String? {
        nonEmpty(environment[environmentKey]) ?? nonEmpty(keychain())
    }

    /// Judged without a data read, so drawing Settings never prompts.
    static func isAPIKeyPresent(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        nonEmpty(environment[environmentKey]) != nil
            || KeychainItem.modifiedAt(service: keychainService, account: keychainAccount) != nil
    }

    static func storeAPIKey(_ key: String) {
        guard let trimmed = nonEmpty(key) else { return }
        cache.forget()
        _ = KeychainItem.store(service: keychainService, account: keychainAccount, value: trimmed)
    }

    static func deleteAPIKey() {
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
