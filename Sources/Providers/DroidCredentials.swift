import CryptoKit
import Foundation
import Security

/// Droid's own login, read from the file the CLI encrypts it into under
/// `~/.factory`.
///
/// The CLI seals its WorkOS session with AES-256-GCM and writes it as
/// `iv:tag:ciphertext`, each part base64. The 32-byte key lives beside it in one
/// of three places, and which one decides the file's name:
///
/// - `auth.v2.loginkeychain`: the key is in the login keychain, filed through
///   `/usr/bin/security` under account `auth-encryption-key-security-cli`.
///   The default on a current Mac.
/// - `auth.v2.keyring`: the key is in the keychain too, filed by the CLI's
///   native keyring module under account `auth-encryption-key`.
/// - `auth.v2.file`: `FACTORY_DISABLE_KEYRING=1`, or a keychain that refused;
///   the key is the base64 text of `auth.v2.key`.
///
/// A secure file wins over the key-file one, the order the CLI itself loads
/// them in: it refuses to write a key-file login while a secure one exists,
/// because the secure one would hide it.
///
/// Read-only. The access token lasts a day and the CLI renews it whenever it
/// runs. It is never renewed here: WorkOS rotates the refresh token on use, so
/// spending it would sign the CLI out.
enum DroidCredentials {
    static let keychainService = "Factory CLI"

    enum Store: Equatable, CaseIterable {
        case loginKeychain
        case keyring
        case keyfile

        var fileName: String {
            switch self {
            case .loginKeychain: return "auth.v2.loginkeychain"
            case .keyring:       return "auth.v2.keyring"
            case .keyfile:       return "auth.v2.file"
            }
        }

        /// The keychain account holding this store's key, or nil when the key
        /// is a file.
        var keychainAccount: String? {
            switch self {
            case .loginKeychain: return "auth-encryption-key-security-cli"
            case .keyring:       return "auth-encryption-key"
            case .keyfile:       return nil
            }
        }
    }

    static let keyFileName = "auth.v2.key"
    static let keyLength = 32

    struct Login: Equatable {
        let accessToken: String
        let organizationID: String?
        /// The organisation's residency region, which picks the API host.
        let region: String?
        let email: String?
        /// From the token's own `exp` claim. Nil when it has none.
        let expiresAt: Date?

        func isExpired(at now: Date) -> Bool { expiresAt.map { $0 <= now } ?? false }

        var apiBaseURL: URL {
            URL(string: region == "eu" ? "https://api.eu.factory.ai" : "https://api.factory.ai")!
        }
    }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".factory")
    }

    /// The store whose ciphertext is on disk, in the CLI's own load order.
    static func activeStore(in directory: URL = directory) -> Store? {
        Store.allCases.first {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.fileName).path)
        }
    }

    static func anySourceExists(in directory: URL = directory) -> Bool {
        activeStore(in: directory) != nil
    }

    /// The login, decrypted with the key `secureKey` hands back for a keychain
    /// store. A key-file store never reaches `secureKey`.
    static func load(from directory: URL = directory,
                     secureKey: (Store) throws -> Data) throws -> Login {
        // No ciphertext is no login: `droid` deletes the file when it signs out.
        guard let store = activeStore(in: directory),
              let sealed = try? String(contentsOf: directory.appendingPathComponent(store.fileName),
                                       encoding: .utf8)
        else { throw UsageProviderError.needsAuth }

        let key: Data
        if store == .keyfile {
            guard let text = try? String(contentsOf: directory.appendingPathComponent(keyFileName),
                                         encoding: .utf8),
                  let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines))
            else { throw UsageProviderError.needsAuth }
            key = data
        } else {
            key = try secureKey(store)
        }
        guard key.count == keyLength else { throw UsageProviderError.needsAuth }
        return try parse(decrypt(sealed, key: key))
    }

    /// `iv:tag:ciphertext`, each base64, sealed with AES-256-GCM. A file that
    /// will not open with its own key is a login the CLI has to make again.
    static func decrypt(_ sealed: String, key: Data) throws -> Data {
        let parts = sealed.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
            .map { Data(base64Encoded: String($0)) }
        guard parts.count == 3, let iv = parts[0], let tag = parts[1], let body = parts[2],
              iv.count == 16, tag.count == 16,
              let nonce = try? AES.GCM.Nonce(data: iv),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: body, tag: tag),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: key))
        else { throw UsageProviderError.needsAuth }
        return plain
    }

    /// The CLI's credential record. Only what the request needs is kept; the
    /// refresh token is never decoded into anything.
    static func parse(_ plaintext: Data) throws -> Login {
        guard let root = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              let token = nonEmpty(root["access_token"])
        else { throw UsageProviderError.needsAuth }
        let whoami = root["whoami"] as? [String: Any]
        let claims = jwtClaims(token)
        return Login(
            accessToken: token,
            organizationID: nonEmpty(root["active_organization_id"]),
            region: nonEmpty(whoami?["region"]) ?? nonEmpty(root["region"]),
            email: nonEmpty(claims?["email"]),
            expiresAt: (claims?["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        )
    }

    /// The token's payload, unverified: it is only read for when it expires and
    /// whose it is, never trusted for anything the server would check.
    static func jwtClaims(_ token: String) -> [String: Any]? {
        let segments = token.split(separator: ".")
        guard segments.count == 3 else { return nil }
        var payload = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// The store's key out of the keychain: base64 text of 32 bytes.
    ///
    /// The `security-cli` item was written by `/usr/bin/security`, so its
    /// partition list admits only Apple's tools. A background read is refused
    /// without a dialogue and retried through that same tool, which is how
    /// Droid reads it too.
    static func readKey(account: String, interactive: Bool) throws -> Data {
        guard let winner = KeychainItem.newest(service: keychainService, account: account) else {
            throw UsageProviderError.needsAuth
        }
        let (status, item) = KeychainSecret.read(
            query: [
                kSecClass: kSecClassGenericPassword,
                kSecValuePersistentRef: winner.persistentRef,
                kSecReturnData: true,
                kSecMatchLimit: kSecMatchLimitOne,
            ],
            interactive: interactive,
            rescue: (service: keychainService, account: account)
        )
        guard status == errSecSuccess, let data = item,
              let text = String(data: data, encoding: .utf8),
              let key = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            Log.usage.error("droid keychain read failed: OSStatus \(status)")
            if ClaudeCredentials.wasTransient(status) { throw UsageProviderError.credentialExpired }
            throw ClaudeCredentials.wasRefused(status)
                ? UsageProviderError.accessDenied
                : UsageProviderError.needsAuth
        }
        return key
    }
}

/// Droid's encryption key, read from the keychain as rarely as it allows.
///
/// The key outlives every login — the CLI generates it once and re-encrypts
/// each new session under it — so a held copy stays good until the item moves.
/// Only a real Deny is permanent, the same bargain as `MuseKeychain`.
final class DroidKeychain: @unchecked Sendable {
    private let caches: [String: CredentialCache<Data>]
    private let reader: (_ account: String, _ interactive: Bool) throws -> Data
    private let prompt: PromptPermission
    private let refusal: KeychainRefusal

    init(now: @escaping () -> Date = Date.init,
         refusals: UserDefaults? = Runtime.isUnderTest ? nil : .standard,
         reader: @escaping (_ account: String, _ interactive: Bool) throws -> Data
            = { try DroidCredentials.readKey(account: $0, interactive: $1) }) {
        self.prompt = PromptPermission(now: now)
        self.refusal = KeychainRefusal(key: "droid", defaults: refusals)
        self.reader = reader
        let accounts = DroidCredentials.Store.allCases.compactMap(\.keychainAccount)
        self.caches = Dictionary(uniqueKeysWithValues: accounts.map { account in
            (account, CredentialCache<Data>(
                isPermanentFailure: { if case UsageProviderError.accessDenied = $0 { return true }; return false },
                isExpired: { _ in false }
            ))
        })
    }

    var isRefused: Bool { refusal.isRefused && !prompt.isOwed }

    func key(for store: DroidCredentials.Store) throws -> Data {
        if isRefused { throw UsageProviderError.accessDenied }
        guard let account = store.keychainAccount, let cache = caches[account] else {
            throw UsageProviderError.needsAuth
        }
        return try cache.value(
            itemModifiedAt: {
                KeychainItem.modifiedAt(service: DroidCredentials.keychainService, account: account)
            },
            reload: { [self] in
                let interactive = prompt.take()
                do {
                    let key = try reader(account, interactive)
                    if interactive { refusal.set(false) }
                    return key
                } catch UsageProviderError.accessDenied where interactive {
                    refusal.set(true)
                    throw UsageProviderError.accessDenied
                }
            }
        )
    }

    /// Forget the held key. A ciphertext that will not open under it means the
    /// CLI made a new key, and the copy in hand is then wrong.
    func forgetCached() { caches.values.forEach { $0.forget() } }

    /// "Allow access…": let the next read show the dialogue.
    func askAgain() {
        prompt.grant()
        forgetCached()
    }
}
