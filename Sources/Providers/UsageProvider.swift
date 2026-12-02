import Foundation

enum ProviderKind: Equatable {
    case usage
    case localRuntime
}

/// How recent a reading has to be to answer a fetch.
///
/// Several providers hold a cheaper source that is older than a live one:
/// Claude Desktop's cache is a file somebody else writes, and reusing it for
/// half an hour is right while nothing is being spent. It is wrong while a
/// session is running — that is precisely when the number moves, eleven points
/// in fifteen minutes on the day `desktopFreshness` was measured — and wrong
/// the moment somebody opens the menu to look. Only the caller knows which of
/// those is happening, so the caller says, and each provider decides what it
/// can do about it.
enum UsageFreshness: Equatable {
    /// Whatever the provider's ordinary sources allow, cache included. The
    /// schedule's default: a number nobody is watching and nothing is moving.
    case standard
    /// Old enough to be interesting is not good enough. A provider honouring
    /// this drops a cached reading it would otherwise have served and asks a
    /// source that can answer for right now.
    case live
    /// Nothing held, at any age. The source itself, and a request spent on it.
    ///
    /// What **Refresh now** and a click on a ring ask for, and what a look asks
    /// for when "Ask the provider every time you look" is on. Strictly more
    /// expensive than `.live` and not strictly better: a provider that rate
    /// limits answers a request too many with a 429, and its back-off then holds
    /// an *older* number than the cache would have. So it is what somebody asks
    /// for, never what the schedule decides on its own.
    ///
    /// It may not leave a ring emptier than `.standard` would have. Where no
    /// live source can answer, a provider honouring this falls back to the
    /// reading it was holding rather than failing the refresh — see
    /// `ClaudeOAuthProvider.fetchSnapshot(freshness:)`.
    case fromSource
}

/// Why a fetch is being asked for, where that changes what a provider may spend
/// on answering it.
///
/// Not every source costs the same, and the differences are not about how old a
/// reading may be — `UsageFreshness` answers that. They are about *permission*:
/// one provider's answer means starting a subprocess that takes a minute and a
/// half and talks to somebody's quota endpoint, so it cannot be spent on every
/// tick that reaches it. Only the caller knows which of these it is, so the
/// caller says.
enum UsageFetchReason: Equatable {
    /// The schedule, a look, a wake, or any caller that just wants the number.
    /// A provider may hold a reading rather than go and get one.
    case scheduled
    /// Something of this provider's own has just changed: work it was doing
    /// finished, or a window it reported has rolled over. Worth one ask, not a
    /// new cadence, and not an exemption from a failure's back-off.
    case event
    /// A person asked for *this* provider — Refresh now, a click on its ring,
    /// its row in Settings. Owed an answer even inside a back-off, because they
    /// are watching; still subject to a wait the source itself stated.
    case manual
}

/// One source of usage numbers. Each adapter declares how trustworthy it is,
/// and the UI never dresses a derived number up as an official one.
protocol UsageProvider {
    var kind: ProviderKind { get }
    var id: String { get }
    /// Enough to draw the cell even when a fetch has never succeeded.
    var displayName: String { get }
    var glyph: ProviderGlyph { get }
    func fetchSnapshot() async throws -> ProviderSnapshot
    /// The same reading, with a say in how old it may be.
    ///
    /// A protocol requirement with a default below, not an extension member
    /// alone, for the reason spelled out above `account()`: the store holds
    /// providers as `any UsageProvider`, and a call that resolved statically
    /// would reach every provider's default and none of their overrides — so
    /// `.live` would be accepted everywhere and honoured nowhere.
    func fetchSnapshot(freshness: UsageFreshness) async throws -> ProviderSnapshot
    /// The same reading, with a say in why it is being asked for.
    ///
    /// A requirement with a default below, for the reason spelled out above
    /// `account()`: a member that exists only in an extension is dispatched
    /// statically, so a provider's own answer would never be reached.
    func fetchSnapshot(freshness: UsageFreshness,
                       reason: UsageFetchReason) async throws -> ProviderSnapshot
    /// Whose readings these are. Declared here rather than only in an extension:
    /// a method that exists solely in a protocol extension is dispatched
    /// *statically*, so calling it through `any UsageProvider` would always land
    /// on the default and never on the implementation — which is exactly what
    /// happened, and it failed silently by reporting every account as absent.
    func account() -> ProviderAccount?
    /// Where the user goes to sign in, when there is no account to read. A
    /// requirement for the same reason `account()` is.
    var signInRoute: SignInRoute { get }
    /// Discard whatever credential *this app* holds for the provider.
    ///
    /// For a borrowed credential there is nothing here to discard — the session
    /// belongs to Claude Code or Cursor, and ending it is their business, not
    /// ours. For a session Codenotch created itself (`WebSessionProvider`) this
    /// is a real logout. A requirement, not an extension member, for the reason
    /// spelled out above `account()`.
    func signOut() async
    /// Open whatever sign-in this provider can present.
    ///
    /// Only a `WebSessionProvider` has a modal of its own to show — it owns the
    /// session, so it can create one. Everyone else borrows a credential, and
    /// the nearest thing is launching the app that holds it, which is why the
    /// route matters as much as this call. A requirement, not an extension
    /// member, for the reason spelled out above `account()`.
    func presentSignIn()
    /// Open the provider's account-switch flow. Providers that do not own a
    /// session have no special switching UI, so their normal sign-in action is
    /// the honest fallback.
    func presentAccountSwitch()
    /// Drop any credential held in memory, so the next read goes to the
    /// keychain for real.
    ///
    /// Without this, "ask me again" does nothing whenever a valid token is
    /// still cached: the read is served from memory, macOS is never consulted,
    /// and no prompt appears. A requirement, not an extension member, for the
    /// reason spelled out above `account()`.
    func forgetCachedCredential()
    /// Whether this provider should keep a cell or placeholder in the notch when
    /// its account or daemon is unavailable. Most providers default to `true`
    /// so users see sign-in guidance; local daemon providers return `false`
    /// so an inactive service does not take up a ring in the notch.
    var isVisibleWhenAbsent: Bool { get }
    /// Whether the idle timer skips this provider. For refreshes that cost
    /// something per call, so the background never spends on its own. Such a
    /// provider still refreshes on launch, on wake, when one of its windows
    /// rolls over, and whenever asked: refresh-all, per-cell, and Settings.
    var skipsIdleRefresh: Bool { get }
    /// Optional custom icon image filename saved on disk.
    var customIconFilename: String? { get }
}

extension UsageProvider {
    /// Most providers hold nothing older than their last fetch, so there is
    /// nothing for `.live` to skip past and one fetch answers both demands.
    func fetchSnapshot(freshness: UsageFreshness) async throws -> ProviderSnapshot {
        try await fetchSnapshot()
    }

    /// Most providers spend one request per fetch whatever the reason, so the
    /// reason changes nothing they can act on.
    func fetchSnapshot(freshness: UsageFreshness,
                       reason: UsageFetchReason) async throws -> ProviderSnapshot {
        try await fetchSnapshot(freshness: freshness)
    }

    func presentAccountSwitch() { presentSignIn() }

    var isVisibleWhenAbsent: Bool { true }

    var skipsIdleRefresh: Bool { false }

    var customIconFilename: String? { nil }
}

extension UsageProvider {
    var kind: ProviderKind { .usage }
}

/// A provider decided not to ask its source at all this time.
///
/// Deliberately not a `UsageProviderError`: the store answers one of those by
/// ageing or clearing a reading, and there is nothing wrong here — the reading
/// published last is still the answer, at the time it was taken. Says only
/// "keep what you have", and by carrying nothing it cannot be mistaken for a
/// failure with a cause or a duration. Providers raise it instead of inventing
/// an error, so a request held back on purpose never reaches the failure log.
struct UsageRequestHeldBack: Error {}

enum UsageProviderError: Error {
    /// No usable credential — the user has to sign in again.
    case needsAuth
    /// The credential is there, and macOS refused to hand it over — the
    /// keychain prompt was declined. Not the same as being signed out: telling
    /// someone to sign in, when they are signed in and merely pressed Deny,
    /// sends them to fix something that is not broken.
    case accessDenied
    /// The credential is there but has expired, and the app that owns it will
    /// refresh it the next time it runs. Not the same as being signed out: the
    /// last reading is still true, just old.
    case credentialExpired
    /// The owning app emptied its own stored credential — the keychain item is
    /// still there, with an empty token in it.
    ///
    /// Not the same as `needsAuth`, and the difference decides whether the last
    /// reading survives. `needsAuth` means nobody ever signed in here, so there
    /// is nothing to show. This means somebody *was* signed in, worked, and had
    /// the credential taken out from under them. Claude Code does exactly that
    /// to every profile at once after it auto-updates and then wakes from sleep
    /// (anthropics/claude-code#19456, closed as not planned). The numbers taken
    /// before that happened are still the truth about the account.
    case signedOutByOwner
    /// The fetch never came back inside the store's deadline. Says nothing
    /// about the account — the usual cause is a keychain read sitting behind an
    /// authorization prompt nobody has answered yet.
    case timedOut
    /// The endpoint answered, but not with anything we understand.
    case badResponse(status: Int)
    /// The endpoint answered with its own named business failure — QianwenAI's
    /// gateway reports these under HTTP 200, `Bad Request` among them. The name
    /// is the useful half of the answer, and `badResponse(status:)` cannot carry
    /// it: every one of these used to be reported as "HTTP 0", which named
    /// nothing and sent nobody anywhere. A signed-out session is a name too, and
    /// that one goes to `needsAuth` instead.
    case apiError(String)
    /// Asked to slow down. Carries the server's own retry hint when it gave one.
    case rateLimited(retryAfter: TimeInterval)
    /// The account is readable, but there is genuinely no quota being counted —
    /// Cursor's free plan reports an included limit of zero. Not an error, and
    /// it must not be shown as one.
    case nothingMetered(String)
}
