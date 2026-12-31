import Foundation

/// The AI API (aiapi.network) key, from `AIAPI_NETWORK_API_KEY` or the login keychain.
///
/// Read the way Venice's and DeepSeek's keys are: the environment wins, and
/// the keychain item is held until it changes, because polling reaches this
/// every minute.
enum AIAPINetworkCredentials {
    static let keychainService = "aiapi-network-api-key"
    static let keychainAccount = "codenotch"
    static let environmentKey = "AIAPI_NETWORK_API_KEY"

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
