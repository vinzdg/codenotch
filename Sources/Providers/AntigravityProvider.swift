import Foundation
import SQLite3
import os

/// Reads Antigravity quota from its signed-in tools, with transcript activity
/// as a fallback when no quota is available.
actor AntigravityProvider: UsageProvider {
    nonisolated let profile: AntigravityProfile
    nonisolated let id: String
    // The id stays `gemini` for default profile: it keys the archive and the user's connection
    // choice, and changing it would silently discard both. Additional profiles are `antigravity-<slug>`.
    nonisolated let displayName: String
    nonisolated let glyph = ProviderGlyph.antigravity

    /// The production host. Antigravity itself also calls a `daily-` variant,
    /// which answers 403 to this token — so it is not a fallback, it is a
    /// different audience.
    private let endpoint = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    /// The real usage figure — served by Cloud Code PA.
    private let quotaEndpoint = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    private let prodQuotaEndpoint = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    private let session: URLSession
    /// A second session, trusting loopback only, for the local language server.
    private let localSession: URLSession
    /// Re-discovering the port and token means spawning `ps` and `lsof`, which
    /// is not something to do every minute. Cached until it stops working.
    private var bridge: AntigravityBridge.Endpoint?
    /// Whether the language server has ever answered.
    ///
    /// Once it has, a failure is Antigravity being closed or restarted — its
    /// port changes every launch — not an account that cannot be read. Falling
    /// back to the request count then *replaces* a percentage with a plain
    /// number, and a ring that reads 8% one minute and 31 the next looks broken
    /// rather than degraded.
    private var completionPausedUntil: Date = .distantPast
    private var everBridged = false

    /// How the language server is asked, when a test needs to say. Production
    /// leaves this nil and goes through `localQuota()`, which spawns `ps` and
    /// `lsof` to find a port that only exists while Antigravity is running —
    /// nothing a test can arrange, and the ordering this fixes is exactly what
    /// would otherwise go uncovered.
    private let localQuotaOverride: (@Sendable () async -> [LimitWindow]?)?
    private let cliQuota: @Sendable () async throws -> [LimitWindow]?
    private let cliNow: @Sendable () -> Date
    /// Whether Antigravity itself is working right now.
    ///
    /// Injected because the answer lives in the activity coordinator, which
    /// this provider has no business knowing about. It is the only thing that
    /// may tighten the CLI's rhythm: usage cannot move while this tool is idle,
    /// and work happening in another one says nothing about this account.
    private let isBusy: @Sendable () -> Bool

    /// How often the real CLI may be started while none of Antigravity's own
    /// work is running.
    ///
    /// A real CLI run is one subprocess whose answer cannot move while nothing
    /// of Antigravity's is running, so this is a rhythm rather than a cache
    /// lifetime — and it has to stay comfortably inside `UsageStore.staleAfter`,
    /// or a reading taken on schedule would already be shown as stale when it
    /// arrived.
    static let cliIdleInterval: TimeInterval = 10 * 60
    /// While Antigravity itself is working, its number is moving, so the same
    /// subprocess is worth starting sooner. This is the only signal that may
    /// tighten the rhythm: work in another tool says nothing about this account.
    static let cliBusyInterval: TimeInterval = 3 * 60
    /// The shortest gap between two asks a rollover bought. A window that has
    /// just rolled over is a number that has certainly moved, and one ask is
    /// owed for it — but folding two ticks into it is enough.
    static let cliResetFloor: TimeInterval = 30
    /// The shortest gap between two asks a finished run bought.
    ///
    /// A session flickers between working and waiting several times a minute at
    /// its end, and every flicker is a falling edge. This is the busy interval
    /// rather than the floor above: a run finishing is worth an early answer,
    /// not an exemption from the rhythm the busy ring is already on.
    static let cliWorkFinishedFloor: TimeInterval = cliBusyInterval
    /// What a source that keeps failing is given between tries, in order. A
    /// success clears it, and no step ever shortens the intervals above: a
    /// back-off only ever adds to them.
    static let cliFailureBackoff: [TimeInterval] = [5 * 60, 10 * 60, 20 * 60, 30 * 60]

    /// When the last quota attempt that told us anything finished.
    private var lastQuotaAttempt: Date?
    /// How many attempts have failed in a row — the index into the steps above.
    private var consecutiveFailures = 0
    /// A wait the source itself stated. Honoured by every caller, including a
    /// person's own click: only the source can lift its own limit.
    private var retryAfterUntil: Date?
    /// The reset time of a window already refreshed for, so that one rollover
    /// buys one ask rather than one per tick.
    private var handledResetAt: Date?
    /// The windows the last CLI report carried, and when it was taken. The
    /// rollover below is read from them: these are the only windows this
    /// provider can answer for.
    private var lastCLIReport: (windows: [LimitWindow], takenAt: Date)?
    /// Whether a real quota request is running. `UsageStore` keeps one fetch
    /// per provider, but this actor suspends across the CLI's own awaits, so a
    /// disconnect, a reauthorize or a direct call can arrive while one is
    /// already in flight — and two of those must not become two `agy` runs.
    private var quotaRequestInFlight = false
    /// Where the reading on screen came from, in memory and across launches.
    ///
    /// `account()` is synchronous, and a relaunch has to go on saying what the
    /// archived reading already was: a first fetch that fails on the CLI must
    /// not be answered by a different source, which may be a different account.
    /// Restored at launch and dropped when this app's credential is discarded.
    private let selectedCLI: OSAllocatedUnfairLock<Bool>
    static let cliSourceKey = "AntigravityQuotaSourceIsCLI"

    init(profile: AntigravityProfile = .default(),
         session: URLSession = .shared,
         localQuota: (@Sendable () async -> [LimitWindow]?)? = nil,
         cliQuota: @escaping @Sendable () async throws -> [LimitWindow]? = {
             guard !Runtime.isUnderTest else { return nil }
             return try await AntigravityCLI.readQuota()
         },
         cliNow: @escaping @Sendable () -> Date = { Date() },
         isBusy: @escaping @Sendable () -> Bool = { false }) {
        self.profile = profile
        self.id = profile.id
        self.displayName = profile.displayName
        self.session = session
        self.localQuotaOverride = localQuota
        self.cliQuota = cliQuota
        self.cliNow = cliNow
        self.isBusy = isBusy
        self.selectedCLI = OSAllocatedUnfairLock(
            initialState: profile.slug == nil && UserDefaults.standard.bool(forKey: Self.cliSourceKey)
        )
        self.localSession = URLSession(configuration: .ephemeral,
                                       delegate: LocalhostTrust(),
                                       delegateQueue: nil)
    }

    nonisolated var signInRoute: SignInRoute {
        profile.signInRoute
    }

    /// Reached only from "Allow access…", so it may let the next read prompt.
    nonisolated func forgetCachedCredential() {
        AntigravityCredentials.forgetCached(for: profile)
        AntigravityCredentials.askAgain(for: profile)
    }

    /// The reading is being dropped, so the source that gave it goes with it: a
    /// fresh start must not re-adopt the CLI because a previous session once
    /// did.
    nonisolated func signOut() async {
        selectCLI(false)
    }

    /// Adopt the source of a reading restored from the archive.
    ///
    /// A reading written before the source was remembered still says where it
    /// came from, because the CLI's slot ids are its own — the bridge and omp
    /// name their windows `hourly`. Without this, the first fetch after an
    /// update that happens to fail would be answered from a source that may be
    /// a different account, replacing an archived reading that was the CLI's.
    nonisolated func adoptArchivedSource(_ windows: [LimitWindow]) {
        guard profile.slug == nil else { return }
        let slots = Set(AntigravityHeadlineModel.allCases.flatMap { model in
            Self.cliSlots.map { "\(model.rawValue)-\($0)" }
        })
        guard windows.contains(where: { slots.contains($0.id) }) else { return }
        selectCLI(true)
    }

    private nonisolated func selectCLI(_ isCLI: Bool) {
        selectedCLI.withLock { $0 = isCLI }
        guard profile.slug == nil else { return }
        if isCLI {
            UserDefaults.standard.set(true, forKey: Self.cliSourceKey)
        } else if UserDefaults.standard.bool(forKey: Self.cliSourceKey) {
            UserDefaults.standard.removeObject(forKey: Self.cliSourceKey)
        }
    }

    nonisolated func account() -> ProviderAccount? {
        if selectedCLI.withLock({ $0 }) {
            return ProviderAccount(label: nil, plan: nil, source: AntigravityFlavor.cli.displayName, manageURL: nil)
        }

        if AntigravityCredentials.isSignedIn(for: profile), let held = AntigravityCredentials.held(for: profile) {
            let email = held.email
            let plan = held.authMethod == "consumer" ? L10n.t("Personal") : held.authMethod
            let source = held.sourceName ?? profile.sourceName
            return ProviderAccount(
                label: email,
                plan: plan,
                source: source,
                manageURL: URL(string: "https://antigravity.google")
            )
        }

        if profile.slug == nil && UserDefaults.standard.bool(forKey: "AntigravityEverBridged") {
            return ProviderAccount(
                label: L10n.t("Local Session"),
                plan: L10n.t("Active"),
                source: "Antigravity IDE",
                manageURL: nil
            )
        }

        return nil
    }

    func fetchSnapshot() async throws -> ProviderSnapshot {
        try await fetchSnapshot(freshness: .standard)
    }

    func fetchSnapshot(freshness: UsageFreshness) async throws -> ProviderSnapshot {
        try await fetchSnapshot(freshness: freshness, reason: .scheduled)
    }

    /// How often this provider may spend a real request is decided here, one
    /// step ahead of every source it has — see `admitQuotaRequest`.
    func fetchSnapshot(freshness: UsageFreshness, reason: UsageFetchReason) async throws -> ProviderSnapshot {
        try Task.checkCancellation()
        // The rhythm is the default profile's, because the CLI is: it answers
        // for the account `agy` is signed in to. A named profile reads its own
        // credentials directly and is polled like any other provider.
        let paced = profile.slug == nil
        let resetBefore = handledResetAt
        if paced {
            guard admitQuotaRequest(reason, at: cliNow()) else {
                // Nothing is owed. The reading published last is still the
                // answer, at the time it was taken: asking again — or falling
                // through to a source that may hold a different account — is
                // what turned a look into a subprocess.
                Log.usage.debug("antigravity: quota request held back (\(String(describing: reason), privacy: .public))")
                throw UsageRequestHeldBack()
            }
            guard !quotaRequestInFlight else { throw UsageRequestHeldBack() }
            quotaRequestInFlight = true
        }
        defer { if paced { quotaRequestInFlight = false } }
        do {
            let snapshot = try await quotaSnapshot()
            if paced { noteAttemptFinished() }
            return snapshot
        } catch is CancellationError {
            // A cancelled attempt answered nothing and owes nothing: the next
            // call may ask at once rather than wait out an interval for a
            // question that was never put, and a reset it was going to refresh
            // is still due.
            if paced { handledResetAt = resetBefore }
            throw CancellationError()
        } catch {
            if paced { noteAttemptFinished() }
            throw error
        }
    }

    /// Whether this fetch may start a real quota request.
    ///
    /// The CLI below is one subprocess per answer, and the sources under it
    /// read credentials and the network, so a request is spent on a rhythm
    /// rather than on every tick that reaches this provider. `.fromSource` is a
    /// request for the *number*, not for a new subprocess: inside the interval
    /// there is already a reading of this account, and it is what the panel
    /// shows.
    private func admitQuotaRequest(_ reason: UsageFetchReason, at now: Date) -> Bool {
        if let retryAfterUntil, now < retryAfterUntil { return false }
        // A failure is not forgotten because the caller changed: the schedule,
        // a rollover and a finished run all wait the same back-off out.
        if reason != .manual, let deadline = backoffDeadline(), now < deadline { return false }

        let rollover = pendingReset(at: now)
        let allowed: Bool
        switch reason {
        case .manual:
            allowed = true
        case .event:
            allowed = atLeast(Self.cliWorkFinishedFloor, sinceLast: now)
        case .scheduled:
            if rollover != nil {
                allowed = atLeast(Self.cliResetFloor, sinceLast: now)
            } else if let lastQuotaAttempt {
                let interval = isBusy() ? Self.cliBusyInterval : Self.cliIdleInterval
                allowed = now.timeIntervalSince(lastQuotaAttempt) >= interval
            } else {
                allowed = true
            }
        }
        // A rollover is consumed by the attempt that answers it, whatever
        // reason that attempt was made for: a run finishing or a click a moment
        // after the window reset is the same answer, and must not leave the
        // reset due for a second request a tick later. Consuming it once also
        // stops an unreplaceable report's stale `resetsAt` from reading as
        // "due" on every tick.
        if allowed, let rollover { handledResetAt = rollover }
        return allowed
    }

    private func atLeast(_ floor: TimeInterval, sinceLast now: Date) -> Bool {
        guard let lastQuotaAttempt else { return true }
        return now.timeIntervalSince(lastQuotaAttempt) >= floor
    }

    /// The step of the back-off the current run of failures has reached.
    private func backoffDeadline() -> Date? {
        guard consecutiveFailures > 0, let lastQuotaAttempt else { return nil }
        let step = Self.cliFailureBackoff[min(consecutiveFailures, Self.cliFailureBackoff.count) - 1]
        return lastQuotaAttempt.addingTimeInterval(step)
    }

    /// The reset time of one of this provider's own windows, if one has rolled
    /// over since the last report and has not been refreshed for yet.
    ///
    /// `UsageStore` notices that *some* provider's window rolled over and cannot
    /// say whose, so its reset pass reaches every provider. This is the check
    /// that keeps another provider's reset from spending a subprocess here.
    private func pendingReset(at now: Date) -> Date? {
        guard let report = lastCLIReport else { return nil }
        return report.windows.compactMap { window -> Date? in
            // A reset the report already reflects is not a rollover to go and
            // ask about: only one that fell due after it was taken is new.
            guard let resetsAt = window.resetsAt, resetsAt > report.takenAt, resetsAt <= now else { return nil }
            if let handledResetAt, resetsAt <= handledResetAt { return nil }
            return resetsAt
        }.max()
    }

    /// What one real CLI call settled, kept apart from what the fetch as a
    /// whole settled.
    ///
    /// A broken `agy` sitting above a working bridge still produces a snapshot
    /// every time, and counting that as a success would reset the CLI's own
    /// back-off on every pass — so a source that cannot answer would be started
    /// again at the full rhythm for as long as the fallback keeps rescuing it.
    private enum AttemptOutcome {
        case success
        case failure(Error)
    }

    /// Record that an attempt finished. The rhythm counts from here, whatever
    /// it answered: a question was put, and the next one waits its interval.
    private func noteAttemptFinished() {
        lastQuotaAttempt = cliNow()
    }

    /// Record what the CLI itself settled.
    ///
    /// Kept to the CLI's own answer on purpose: a fallback that rescues a broken
    /// `agy` produces a snapshot every pass, and reading that as "the CLI works"
    /// would start the subprocess again at the full rhythm for as long as the
    /// fallback keeps covering for it.
    private func noteCLIOutcome(_ outcome: AttemptOutcome) {
        switch outcome {
        case .success:
            consecutiveFailures = 0
            retryAfterUntil = nil
        case .failure(let error):
            consecutiveFailures += 1
            if let providerError = error as? UsageProviderError,
               case .rateLimited(let hint) = providerError,
               hint.isFinite, hint > 0 {
                // The only duration taken from a failure is one the source
                // stated. Nothing here guesses a wait out of an error that
                // carries none — the CLI in particular reports nothing but an
                // exit status — and a model's own 429 is about a different
                // request than the one this gate is pacing.
                retryAfterUntil = cliNow().addingTimeInterval(hint)
            }
        }
    }

    /// Reads the quota from the sources this profile has, in order.
    private func quotaSnapshot() async throws -> ProviderSnapshot {
        if profile.slug == nil {
            do {
                switch try await readCLI() {
                case .report(let windows):
                    selectCLI(true)
                    return cliSnapshot(windows)
                case .notInstalled:
                    // `agy` is not on this Mac. If the reading on screen came
                    // from it, this profile's source has gone — which is not an
                    // invitation for a source that may hold another account to
                    // take over. Only an explicit switch of source does that.
                    guard !selectedCLI.withLock({ $0 }) else {
                        throw UsageProviderError.apiError(L10n.t("Antigravity CLI quota is unavailable."))
                    }
                    // A profile that never had the CLI keeps the sources it has
                    // always had.
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The CLI is this ring's source and it did not answer. Every
                // source below it can hold a different account and none can
                // prove it holds the same one, so none of them takes over: the
                // last reading stands, ages, and says it is old.
                if selectedCLI.withLock({ $0 }) { throw error }
                // Before the CLI had ever answered for this profile it was not
                // the source, and the bridge and omp below are its own history.
            }
        }

        let snapshot = try await fallbackSnapshot()
        try Task.checkCancellation()
        selectCLI(false)
        return snapshot
    }

    /// What one real `/usage` call came back with.
    private enum CLIAnswer {
        /// The CLI answered, with the windows that survived its own checks.
        case report([LimitWindow])
        /// Nothing was asked, because `agy` is not installed here.
        case notInstalled
    }

    /// Run the real CLI once, and say what it answered.
    ///
    /// A report is published as it came: the groups it reported are shown, and
    /// a group it said nothing about shows as an absent reading rather than
    /// waiting for a second, identical report to arrive. One line is logged per
    /// call — the category, how long it took, and which windows or groups it
    /// carried — and never the report itself or anything the command wrote,
    /// which is the account's own text. The categories stay apart on purpose:
    /// "timed out" and "the report was not valid" are different answers, and
    /// they used to arrive as the same empty list.
    private func readCLI() async throws -> CLIAnswer {
        let started = Date()
        do {
            let windows = try await cliQuota()
            let seconds = Date().timeIntervalSince(started)
            guard let windows, !windows.isEmpty else {
                // There is no CLI here to be failing, so whatever run of
                // failures preceded it is over rather than continuing to hold
                // the fallback back.
                noteCLIOutcome(.success)
                Log.usage.info("antigravity CLI: not installed (\(seconds, format: .fixed(precision: 1))s)")
                return .notInstalled
            }
            lastCLIReport = (windows, cliNow())
            noteCLIOutcome(.success)
            Log.usage.info("antigravity CLI: ok in \(seconds, format: .fixed(precision: 1))s \(Self.describe(windows), privacy: .public)")
            return .report(windows)
        } catch is CancellationError {
            Log.usage.debug("antigravity CLI: cancelled")
            throw CancellationError()
        } catch {
            let seconds = Date().timeIntervalSince(started)
            noteCLIOutcome(.failure(error))
            Log.usage.notice("antigravity CLI: \(Self.category(of: error), privacy: .public) after \(seconds, format: .fixed(precision: 1))s")
            throw error
        }
    }

    /// The windows a report carried, and the groups it said nothing about.
    private static func describe(_ windows: [LimitWindow]) -> String {
        let reported = windows.map(\.id).sorted().joined(separator: ",")
        let reportedGroups = reportedFamilies(in: windows)
        let missing = AntigravityHeadlineModel.allCases
            .filter { !reportedGroups.contains($0) }
            .map(\.rawValue)
        return "windows=[\(reported)] missing-groups=[\(missing.joined(separator: ","))]"
    }

    /// How a failed call is named in the log.
    private static func category(of error: Error) -> String {
        if let failure = error as? AntigravityCLI.Failure {
            switch failure {
            case .couldNotStart: return "could-not-start"
            case .unreadableOutput: return "unreadable-output"
            case .outputTooLarge: return "output-too-large"
            case .exited(let status): return "exited(\(status))"
            case .invalidQuota: return "invalid-quota"
            }
        }
        if let providerError = error as? UsageProviderError, case .timedOut = providerError {
            return "timed-out"
        }
        let nsError = error as NSError
        return "failed(\(nsError.domain)/\(nsError.code))"
    }

    /// Whether the weekly allowance in this list is used up.
    ///
    /// Read from the windows themselves rather than from a preference, so it
    /// describes what this reading says: a week that is spent is why a group
    /// stops naming its five-hour window at all.
    private nonisolated static func weekIsSpent(_ windows: [LimitWindow]) -> Bool {
        windows.contains { window in
            (window.id.contains("weekly") || window.label.lowercased().contains("weekly"))
                && (window.usedFraction ?? 0) >= 1
        }
    }

    /// The groups a report actually carries a reading for.
    nonisolated static func reportedFamilies(in windows: [LimitWindow]) -> Set<AntigravityHeadlineModel> {
        Set(AntigravityHeadlineModel.allCases.filter { family in
            windows.contains { $0.id.hasPrefix("\(family.rawValue)-") }
        })
    }

    private func fallbackSnapshot() async throws -> ProviderSnapshot {
        // Antigravity's own language server first, before anything is asked of
        // the keychain. It already holds the credential and the client identity
        // Google insists on, and answers with the same figure Antigravity's own
        // panel shows — so where it is running, the token is not needed at all.
        //
        // It used to be asked third, after a keychain read and a round trip to
        // `:loadCodeAssist`. That made the reading depend on a dialogue it did
        // not need: someone who dismissed the keychain prompt got `accessDenied`
        // and an empty ring, while the server that would have answered sat
        // running on the same machine, never asked.
        if profile.slug == nil {
            let bridged = await localQuota()
            try Task.checkCancellation()
            if let bridged, !bridged.isEmpty {
                everBridged = true
                UserDefaults.standard.set(true, forKey: "AntigravityEverBridged")

                // The language server's quota summary covers the groups it
                // serves, which is not the whole account. Measured against one
                // account: the server answered with the third-party group only,
                // while Cloud Code PA answered with the Gemini group as well —
                // and the Gemini group was where the usage actually was. Taking
                // the server's answer as the account's would report a different
                // allowance than the one asked for.
                //
                // So ask Cloud Code PA as well, but only when the answer so far
                // cannot serve the family that was chosen. Where the server
                // does report that family, nothing changes and the keychain is
                // still never read.
                return officialSnapshot(await completedWindows(bridged) ?? bridged)
            }

            if localQuotaOverride != nil && everBridged {
                throw UsageProviderError.credentialExpired
            }
        }

        if profile.slug != nil {
            var credentials = try? AntigravityCredentials.load(for: profile)
            if let creds = credentials, (creds.isExpired || creds.accessToken.isEmpty), creds.refreshToken != nil {
                if let refreshed = try? await AntigravityCredentials.refresh(credentials: creds, session: session) {
                    credentials = refreshed
                    AntigravityCredentials.updateHeld(refreshed, for: profile)
                }
            }
            if let credentials,
               let windows = try? await quota(token: credentials.accessToken,
                                              project: credentials.projectId,
                                              isACP: false),
               !windows.isEmpty {
                return officialSnapshot(windows)
            }
        } else {
            let processTable = AntigravityBridge.run("/bin/ps", ["-Ao", "pid,command"])
            let runningFlavors = AntigravityFlavor.runningFlavors(processTable: processTable)

            // 1. Query token / credentials for each flavor: IDE, CLI, ACP
            var candidates: [FlavorCandidate] = []
            for flavor in AntigravityFlavor.allCases {
                let isRunning = runningFlavors.contains(flavor)
                let creds = try? AntigravityCredentials.load(for: flavor, profile: profile)
                let lastActivity = flavor.lastActivityDate()
                let canProvide = isRunning || (creds != nil && (!creds!.isExpired || creds!.refreshToken != nil))
                let isActive = isRunning || (canProvide && (lastActivity != nil || (creds != nil && !creds!.isExpired)))
                candidates.append(FlavorCandidate(
                    flavor: flavor,
                    credentials: creds,
                    isRunning: isRunning,
                    lastActivity: lastActivity,
                    canProvideQuota: canProvide,
                    isActive: isActive
                ))
            }

            // 2. Only active ones get fetched from
            let activeCandidates = candidates.filter { $0.isActive && $0.canProvideQuota }

            // 3. If 2 or more are active, rank them to decide which one to fetch from
            let ranked = AntigravityFlavor.rankCandidates(activeCandidates)

            for candidate in ranked {
                if let snapshot = await tryFetchQuota(for: candidate, processTable: processTable) {
                    return snapshot
                }
            }
        }

        // 4. Fallback to OMP SQLite store if offline or direct call fails
        if profile.slug == nil {
            let omp = Self.ompUsage(forEmail: AntigravityCredentials.held(for: profile)?.email)
            if !omp.windows.isEmpty {
                let chosen = selection(for: omp.windows)
                var status = ProviderStatus.ok
                if let recordedAt = omp.recordedAt, Date().timeIntervalSince(recordedAt) > Self.ompFreshness {
                    status = .stale(since: recordedAt)
                }
                return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                        fidelity: .official, status: status, windows: chosen.windows,
                                        headlineID: chosen.headlineID,
                                        weeklyID: chosen.weeklyID)
            }
        }

        try Task.checkCancellation()
        if selectedCLI.withLock({ $0 }) {
            throw UsageProviderError.apiError(L10n.t("Antigravity CLI quota is unavailable."))
        }
        if everBridged { throw UsageProviderError.credentialExpired }

        // 5. Final fallback: request count activity from transcripts
        let roots = profile.slug == nil ? AntigravityActivity.transcriptRoots : [profile.brainDirectory]
        let activity = AntigravityActivity.read(roots: roots)
        return ProviderSnapshot(
            id: id,
            displayName: displayName,
            glyph: glyph,
            fidelity: .derived,
            status: .ok,
            windows: [
                LimitWindow(id: "requests",
                            label: activity.label(),
                            used: activity.requestsToday)
            ],
            headlineID: "requests"
        )
    }

    private func tryFetchQuota(for candidate: FlavorCandidate, processTable: String) async -> ProviderSnapshot? {
        switch candidate.flavor {
        case .ide:
            // The IDE's language server was asked first, before any of this,
            // and did not answer; asking it again here would only wait twice.
            if let creds = candidate.credentials {
                var activeCreds = creds
                if (activeCreds.isExpired || activeCreds.accessToken.isEmpty) && activeCreds.refreshToken != nil {
                    if let refreshed = try? await AntigravityCredentials.refresh(credentials: activeCreds, session: session) {
                        activeCreds = refreshed
                        AntigravityCredentials.updateHeld(refreshed, for: .ide, profile: profile)
                    }
                }
                if !activeCreds.isExpired,
                   let windows = try? await quota(token: activeCreds.accessToken, project: activeCreds.projectId, isACP: false),
                   !windows.isEmpty {
                    AntigravityCredentials.updateHeld(activeCreds, for: .ide, profile: profile)
                    return officialSnapshot(windows)
                }
            }
            return nil

        case .cli:
            if candidate.isRunning, let bridge = AntigravityBridge.discover(processTable: processTable) {
                if let windows = try? await AntigravityBridge.quota(from: bridge, session: localSession), !windows.isEmpty {
                    everBridged = true
                    UserDefaults.standard.set(true, forKey: "AntigravityEverBridged")
                    return officialSnapshot(windows)
                }
            }
            if let creds = candidate.credentials {
                var activeCreds = creds
                if (activeCreds.isExpired || activeCreds.accessToken.isEmpty) && activeCreds.refreshToken != nil {
                    if let refreshed = try? await AntigravityCredentials.refresh(credentials: activeCreds, session: session) {
                        activeCreds = refreshed
                        AntigravityCredentials.updateHeld(refreshed, for: .cli, profile: profile)
                    }
                }
                if !activeCreds.isExpired,
                   let windows = try? await quota(token: activeCreds.accessToken, project: activeCreds.projectId, isACP: false),
                   !windows.isEmpty {
                    AntigravityCredentials.updateHeld(activeCreds, for: .cli, profile: profile)
                    return officialSnapshot(windows)
                }
            }
            return nil

        case .acp:
            if let creds = candidate.credentials {
                var activeCreds = creds
                if (activeCreds.isExpired || activeCreds.accessToken.isEmpty) && activeCreds.refreshToken != nil {
                    if let refreshed = try? await AntigravityCredentials.refresh(credentials: activeCreds, session: session) {
                        activeCreds = refreshed
                        AntigravityCredentials.updateHeld(refreshed, for: .acp, profile: profile)
                    }
                }
                if !activeCreds.isExpired,
                   let windows = try? await quota(token: activeCreds.accessToken, project: activeCreds.projectId, isACP: true),
                   !windows.isEmpty {
                    AntigravityCredentials.updateHeld(activeCreds, for: .acp, profile: profile)
                    return officialSnapshot(windows)
                }
            }
            return nil
        }
    }

    nonisolated func resolveHeadlineID(for windows: [LimitWindow]) -> String {
        let preferredLimit = Preferences.storedAntigravityHeadlineLimit()
        let preferredModel = Preferences.storedAntigravityHeadlineModel()
        // Only the chosen family. It used to fall back to every window when
        // this came up empty, which reported a different allowance under the
        // name of the one that was asked for — the reader chose Gemini, the
        // account had no Gemini group, and the ring showed the third-party
        // group's number as if it were the answer. A family that reported
        // nothing is an absent reading, not another family's reading.
        let candidates = windows.filter { $0.id.hasPrefix(preferredModel.rawValue) }
        guard !candidates.isEmpty else { return Self.unavailableWindowID(for: preferredModel) }

        if preferredLimit != .automatic {
            let limitCandidates = candidates.filter { matches($0, cadence: preferredLimit) }
            if let mostConstrained = limitCandidates.max(by: constrainedBefore) {
                return mostConstrained.id
            }
            // The one case where the other period is not allowed to answer: the
            // reader asked for the five-hour window, the group's week is already
            // spent, and it therefore has no five-hour window to name. The
            // weekly allowance is a different one, so the cell says there is no
            // reading for what was asked for. Every other combination keeps the
            // old fall-through below.
            if preferredLimit == .fiveHour, Self.weekIsSpent(candidates) {
                return Self.unavailableWindowID(for: preferredModel)
            }
        }

        // Match CodexBar's default: an exhausted lane does not displace a
        // usable lane unless every lane is exhausted.
        let fractional = candidates.filter { $0.usedFraction != nil }
        let usable = fractional.filter { ($0.usedFraction ?? 0) < 1 }
        return (usable.isEmpty ? fractional : usable).max(by: constrainedBefore)?.id
            ?? candidates.first?.id
            ?? "\(preferredModel.rawValue)-hourly"
    }

    private nonisolated func matches(_ window: LimitWindow, cadence: AntigravityHeadlineLimit) -> Bool {
        let value = "\(window.id) \(window.label)".lowercased()
        switch cadence {
        case .fiveHour:
            return window.duration == 5 * 3600 ||
                ["5h", "5-hour", "five hour", "five-hour", "hourly", "session"]
                    .contains(where: { value.contains($0) })
        case .weekly:
            return window.duration == 7 * 86400 || value.contains("weekly")
        case .automatic:
            return true
        }
    }

    private nonisolated func constrainedBefore(_ lhs: LimitWindow, _ rhs: LimitWindow) -> Bool {
        let left = lhs.usedFraction ?? 0
        let right = rhs.usedFraction ?? 0
        if left != right { return left < right }
        return lhs.id > rhs.id
    }

    nonisolated func resolveWeeklyID(for windows: [LimitWindow]) -> String? {
        let preferredModel = Preferences.storedAntigravityHeadlineModel()
        // The chosen family only, for the same reason as the headline: the
        // weekly allowance of one family is not the weekly allowance of
        // another. No weekly window in the family means no second ring.
        let candidates = windows.filter { $0.id.hasPrefix(preferredModel.rawValue) }
        let weekly = candidates.filter { window in
            window.duration == 7 * 86400 ||
                window.id.lowercased().hasSuffix("-weekly") ||
                window.label.lowercased().contains("weekly")
        }
        return weekly.max(by: constrainedBefore)?.id
    }

    /// The id of the window that stands in for one group which reported nothing.
    ///
    /// Deliberately outside every group's id namespace, so that adding it to
    /// the windows does not make that group look present — and named for the
    /// group, so two absent groups stay two readings instead of colliding on
    /// one id.
    nonisolated static func unavailableWindowID(for model: AntigravityHeadlineModel) -> String {
        "quota-group-unavailable-\(model.rawValue)"
    }

    /// The reading shown for a group that reported nothing.
    ///
    /// The reader asked for that group, so the cell says the group is not
    /// reporting rather than going quiet or, worse, showing another group's
    /// number. The other groups stay in the list, so the account's other
    /// allowances remain visible.
    nonisolated static func unavailableWindow(for model: AntigravityHeadlineModel) -> LimitWindow {
        LimitWindow(id: unavailableWindowID(for: model),
                    group: model.explanation,
                    label: L10n.t("No reading"),
                    usedFraction: nil)
    }

    /// The windows to show, and which of them is the reading.
    ///
    /// A group that reported nothing gets an explicit reading of its own, so
    /// that its absence is shown rather than covered by another group.
    private nonisolated func selection(
        for windows: [LimitWindow]
    ) -> (windows: [LimitWindow], headlineID: String, weeklyID: String?) {
        let preferred = Preferences.storedAntigravityHeadlineModel()
        let reported = windows.contains { $0.id.hasPrefix(preferred.rawValue) }
        let shown = reported ? windows : windows + [Self.unavailableWindow(for: preferred)]
        return (shown, resolveHeadlineID(for: shown), resolveWeeklyID(for: shown))
    }

    /// The four slots the CLI reports, as the ids it gives them: two groups,
    /// each with its five-hour window and its weekly one.
    ///
    /// Spelled out here because a slot the report left out carries no id of its
    /// own to read it from — the absent one is exactly what is missing.
    private static let cliSlots = ["5h", "weekly"]

    /// A CLI report published as it arrived.
    ///
    /// Every window it carried is shown at once: it is a reading of this
    /// account, taken now, and a second identical report is not what makes it
    /// true. What it left out is named rather than filled from elsewhere — one
    /// absent reading for a group it said nothing about, and one for a slot it
    /// skipped while naming the same group's other window.
    private func cliSnapshot(_ windows: [LimitWindow]) -> ProviderSnapshot {
        var shown = windows
        let reported = Self.reportedFamilies(in: windows)
        for model in AntigravityHeadlineModel.allCases {
            guard reported.contains(model) else {
                shown.append(Self.unavailableWindow(for: model))
                continue
            }
            for slot in Self.cliSlots where !windows.contains(where: { $0.id == "\(model.rawValue)-\(slot)" }) {
                shown.append(Self.unavailableSlot(for: model, slot: slot))
            }
        }
        shown = Self.omittingMissingFiveHourRowsForSpentWeeks(shown)
        return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                fidelity: .official, status: .ok, windows: shown,
                                headlineID: resolveHeadlineID(for: shown),
                                weeklyID: resolveWeeklyID(for: shown))
    }

    /// Drops the absent-reading row for a five-hour window whose own group has
    /// already spent its week.
    ///
    /// A group with nothing left until the weekly reset has answered: its
    /// weekly window is the reading, and a second line underneath saying the
    /// five-hour window has no reading describes the same fact twice — and
    /// reads as a fault rather than as "there is nothing to spend". A group
    /// whose week is not spent keeps the reminder, because there the missing
    /// window is information.
    nonisolated static func omittingMissingFiveHourRowsForSpentWeeks(_ windows: [LimitWindow]) -> [LimitWindow] {
        let spentGroups = AntigravityHeadlineModel.allCases.filter { model in
            windows.contains { window in
                window.id == "\(model.rawValue)-weekly" && (window.usedFraction ?? 0) >= 1
            }
        }
        guard !spentGroups.isEmpty else { return windows }
        let dropped = Set(spentGroups.map { "\($0.rawValue)-5h-missing" })
        return windows.filter { !dropped.contains($0.id) }
    }

    /// The same reading with rows that are no longer worth showing dropped.
    ///
    /// For a snapshot that is re-shown rather than re-read — a remembered one
    /// restored at launch, or the last good reading after a failure. Without
    /// this a row written by an older version would survive a restart even
    /// though nothing about it is true any more.
    nonisolated func tidying(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        let windows = Self.omittingMissingFiveHourRowsForSpentWeeks(snapshot.windows)
        guard windows.count != snapshot.windows.count else { return snapshot }
        var tidied = snapshot
        tidied.windows = windows
        tidied.headlineID = resolveHeadlineID(for: windows)
        tidied.weeklyID = resolveWeeklyID(for: windows)
        return tidied
    }

    /// The reading shown for one slot a report left out while it named the same
    /// group's other window.
    ///
    /// The id is its own, so that an explicit ask for the five-hour window is
    /// answered by the absent reading rather than by the weekly one — and the
    /// automatic choice, which prefers a window that has a number, still takes
    /// the real reading.
    nonisolated static func unavailableSlot(for model: AntigravityHeadlineModel,
                                           slot: String) -> LimitWindow {
        LimitWindow(id: "\(model.rawValue)-\(slot)-missing",
                    group: model.explanation,
                    label: L10n.t("No reading"),
                    usedFraction: nil)
    }

    /// Ask Antigravity's language server, if it is running.
    ///
    /// Returns nil rather than throwing when it is not: Antigravity being
    /// closed is the ordinary case, not a fault, and the caller has an honest
    /// answer to fall back to.
    private func localQuota(processTable: String? = nil) async -> [LimitWindow]? {
        if let localQuotaOverride { return await localQuotaOverride() }
        if let bridge {
            do {
                let windows = try await AntigravityBridge.quota(from: bridge, session: localSession)
                if !windows.isEmpty { return windows }
            } catch {
                Log.usage.debug("Antigravity cached bridge endpoint gone: \(String(describing: error), privacy: .public)")
                self.bridge = nil
            }
        }
        guard let fresh = await resolveEndpoint(processTable: processTable) else {
            Log.usage.debug("Antigravity localQuota discover failed to find process")
            return nil
        }
        self.bridge = fresh
        do {
            return try await AntigravityBridge.quota(from: fresh, session: localSession)
        } catch {
            Log.usage.debug("Antigravity localQuota fresh bridge error: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Where to ask: the IDE's own server while it runs, otherwise one we start.
    private func resolveEndpoint(processTable: String? = nil) async -> AntigravityBridge.Endpoint? {
        if let running = AntigravityBridge.discover(processTable: processTable) { return running }

        guard let binary = AntigravityBridge.serverBinaryURL(),
              AntigravityBridge.owned.endpointOrStart(binary: binary) != nil,
              let pid = AntigravityBridge.owned.pid
        else { return nil }

        for _ in 0..<40 {
            let ports = AntigravityBridge.listeningPorts(ofPID: Int(pid))
            if !ports.isEmpty {
                AntigravityBridge.owned.resolvePorts(ports)
                return AntigravityBridge.owned.current
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        Log.usage.debug("Antigravity: started server never bound a port")
        return nil
    }

    /// A reading from any official source, with the chosen family answered
    /// from itself — see `selection(for:)`.
    private func officialSnapshot(_ windows: [LimitWindow]) -> ProviderSnapshot {
        let chosen = selection(for: windows)
        return ProviderSnapshot(id: id, displayName: displayName, glyph: glyph,
                                fidelity: .official, status: .ok, windows: chosen.windows,
                                headlineID: chosen.headlineID,
                                weeklyID: chosen.weeklyID)
    }

    /// Completes a language-server answer with the account's other quota
    /// groups, when it is missing the one that was chosen.
    ///
    /// The server's summary is a subset: it reports the groups it serves, and
    /// the family the reader picked can be among the ones it does not. The
    /// direct Cloud Code PA answer is the whole account, so it is asked for
    /// only when the subset cannot serve the chosen family — otherwise the
    /// reading would fall through to a different allowance and say so by
    /// displaying that allowance's name, which reads as an answer rather than
    /// as a missing one.
    ///
    /// Returns nil when there is nothing to add or the direct answer cannot be
    /// had, so the caller keeps what it already has.
    private func completedWindows(_ bridged: [LimitWindow]) async -> [LimitWindow]? {
        let preferred = Preferences.storedAntigravityHeadlineModel().rawValue
        guard !bridged.contains(where: { $0.id.hasPrefix(preferred) }) else { return nil }
        // An account that has no such group answers the same way every poll,
        // and each try is a keychain read and a round trip to Google. So a try
        // that could not help waits half an hour before the next.
        let now = Date()
        guard now >= completionPausedUntil else { return nil }
        completionPausedUntil = now.addingTimeInterval(Self.completionPause)
        guard let credentials = try? AntigravityCredentials.load(for: profile) else { return nil }
        guard let direct = try? await quota(token: credentials.accessToken,
                                            project: credentials.projectId),
              !direct.isEmpty else { return nil }
        if direct.contains(where: { $0.id.hasPrefix(preferred) }) {
            completionPausedUntil = .distantPast
        }
        return Self.union(bridged, direct)
    }

    /// How long a completion that could not help waits before the next try.
    static let completionPause: TimeInterval = 30 * 60

    /// Union by id, the second answer winning. Measured, the direct answer is a
    /// superset of the language server's, but a union loses nothing if that
    /// stops being true.
    static func union(_ first: [LimitWindow], _ second: [LimitWindow]) -> [LimitWindow] {
        var merged: [LimitWindow] = []
        var indexByID: [String: Int] = [:]
        for window in first + second {
            if let existing = indexByID[window.id] {
                merged[existing] = window
            } else {
                indexByID[window.id] = merged.count
                merged.append(window)
            }
        }
        return merged
    }

    /// Ask for the account's quota, returning nil when it is not allowed to.
    private func quota(token: String, project: String? = nil, isACP: Bool = false) async throws -> [LimitWindow]? {
        let candidateEndpoints = isACP ? [prodQuotaEndpoint, quotaEndpoint] : [quotaEndpoint, prodQuotaEndpoint]
        for url in candidateEndpoints {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let ua = isACP
                ? "antigravity/acp/1.4.1 (aidev_client; os_type=darwin; arch=arm64; proxy_client=antigravity/sdk)"
                : "antigravity/hub/2.8.0 (aidev_client; os_type=darwin; arch=arm64; cl=963137146)"
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
            request.setValue("ideType=IDE_UNSPECIFIED,platform=PLATFORM_UNSPECIFIED,pluginType=GEMINI", forHTTPHeaderField: "Client-Metadata")
            let bodyObj: [String: Any] = (project != nil && !project!.isEmpty) ? ["project": project!] : [:]
            request.httpBody = try? JSONSerialization.data(withJSONObject: bodyObj)
            request.timeoutInterval = 15

            if let (data, response) = try? await session.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                let parsed = Self.windows(in: data)
                if !parsed.isEmpty { return parsed }
            }
        }
        return nil
    }

    /// Turns a quota summary into standard limit windows.
    nonisolated static func windows(in data: Data, now: Date = Date()) -> [LimitWindow] {
        AntigravityQuotaParser.parse(data, now: now)
    }

    /// Where oh-my-pi (omp) keeps its credentials and its usage history.
    static let ompDatabaseURL = URL(fileURLWithPath: ("~/.omp/agent/agent.db" as NSString).expandingTildeInPath)

    /// The last quota omp read for this account, for when nothing live answers.
    ///
    /// omp records every usage fetch in `usage_history` (`recorded_at, provider,
    /// account_key, email, account_id, limit_id, label, window_label,
    /// used_fraction, status, resets_at`, times in milliseconds). The query has
    /// to name those columns: asking for any other one fails to prepare, and the
    /// fallback then returns nothing on every Mac.
    ///
    /// `recordedAt` is when omp took the newest reading used, so the caller can
    /// say how old it is instead of passing history off as a live answer.
    ///
    /// Left out, each because it would report a number that is not this
    /// family's current one:
    /// - a row whose window has reset since omp read it, and a row with no
    ///   reset time that is more than a week old;
    /// - omp's `gemini-argon-` buckets, since Argon's weekly allowance is its
    ///   own and folding it into the Gemini slot would show Argon's number as
    ///   Gemini's;
    /// - the `default` counter, which omp uses for a quota it could not place
    ///   in any family.
    static func ompUsage(forEmail email: String? = nil,
                         databaseURL: URL = ompDatabaseURL,
                         now: Date = Date()) -> (windows: [LimitWindow], recordedAt: Date?) {
        guard let db = SQLiteStore.open(databaseURL) else { return ([], nil) }
        defer { sqlite3_close(db) }

        var targetEmail = email
        if targetEmail == nil {
            targetEmail = SQLiteStore.rows(in: db, sql: """
                SELECT email FROM usage_history
                WHERE provider = 'google-antigravity' AND email IS NOT NULL AND email != ''
                ORDER BY recorded_at DESC, id DESC LIMIT 1;
                """).first
        }

        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let weekAgoMs = nowMs - 7 * 86_400_000
        let filtered = !(targetEmail ?? "").isEmpty
        let sql = """
        SELECT limit_id, label, window_label, used_fraction, resets_at, recorded_at
        FROM usage_history
        WHERE provider = 'google-antigravity'
          AND used_fraction IS NOT NULL
          AND (resets_at > ?1 OR (resets_at IS NULL AND recorded_at > ?2))
          AND limit_id NOT LIKE '%:gemini-argon-%'\(filtered ? "\n  AND email = ?3 COLLATE NOCASE" : "")
        ORDER BY recorded_at DESC, id DESC
        LIMIT 30;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ([], nil) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, nowMs)
        sqlite3_bind_int64(stmt, 2, weekAgoMs)
        if filtered, let targetEmail {
            sqlite3_bind_text(stmt, 3, targetEmail, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }

        var latestByID: [String: (window: LimitWindow, recordedAt: Int64)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let limitText = sqlite3_column_text(stmt, 0) else { continue }
            let limitID = String(cString: limitText)
            let rawLabel = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let windowLabel = sqlite3_column_text(stmt, 2).map { String(cString: $0).lowercased() } ?? ""
            let usedFraction = max(0, min(1, sqlite3_column_double(stmt, 3)))
            let resetsAtMs = sqlite3_column_type(stmt, 4) != SQLITE_NULL ? sqlite3_column_double(stmt, 4) : 0
            let resetsAt = resetsAtMs > 0 ? Date(timeIntervalSince1970: resetsAtMs / 1000) : nil
            let recordedAt = sqlite3_column_int64(stmt, 5)

            // `google-antigravity:<counter>:<tier>:<bucket or window>`
            let parts = limitID.split(separator: ":", omittingEmptySubsequences: false)
            let counter = parts.count > 1 ? String(parts[1]) : ""
            let isGemini: Bool
            switch counter {
            case "google": isGemini = true
            case "anthropic", "openai": isGemini = false
            case "default": continue
            default:
                guard rawLabel.contains("Google") else { continue }
                isGemini = true
            }
            let isWeekly = windowLabel.contains("week")
            let id = isGemini ? (isWeekly ? "gemini-weekly" : "gemini-hourly") : (isWeekly ? "3p-weekly" : "3p-hourly")

            // Rows come newest first. One fetch can write several rows for a
            // slot (one per tier); like the live reader, the most used of
            // those is the slot's reading. An older fetch never replaces it.
            if let kept = latestByID[id] {
                guard kept.recordedAt == recordedAt, usedFraction > (kept.window.usedFraction ?? 0) else { continue }
            }
            latestByID[id] = (LimitWindow(
                id: id,
                group: isGemini ? L10n.t("Gemini Models") : L10n.t("Claude and GPT models"),
                label: isWeekly ? L10n.t("Weekly Limit") : L10n.t("5-hour Limit"),
                usedFraction: usedFraction,
                resetsAt: resetsAt,
                // omp also files its Daily windows here, so the short slot
                // claims no length rather than a 5 hours it may not have.
                duration: isWeekly ? 7 * 86400 : nil), recordedAt)
        }

        let windows = ["gemini-hourly", "gemini-weekly", "3p-hourly", "3p-weekly"].compactMap { latestByID[$0]?.window }
        let newest = latestByID.values.map(\.recordedAt).max()
        return (windows, newest.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) })
    }

    /// How old an omp reading may be before it is shown as stale. omp reads
    /// usage on its own schedule, so anything older than a few refreshes is
    /// history rather than the current state.
    static let ompFreshness: TimeInterval = 10 * 60

    /// Read the plan name from `loadCodeAssist`.
    static func tier(in data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Gemini"
        }
        if let current = json["currentTier"] as? [String: Any],
           let name = current["name"] as? String, !name.isEmpty {
            return name
        }
        if let allowed = json["allowedTiers"] as? [[String: Any]] {
            if let def = allowed.first(where: { ($0["isDefault"] as? Bool) == true }),
               let name = def["name"] as? String, !name.isEmpty {
                return name
            }
            if let first = allowed.first,
               let name = first["name"] as? String, !name.isEmpty {
                return name
            }
        }
        return "Gemini"
    }
}
