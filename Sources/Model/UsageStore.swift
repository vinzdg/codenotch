import AppKit
import Combine
import os

/// Quota readings remain useful during transient failures. Clear local inventory
/// when the server cannot confirm which models are still loaded.
@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshots: [ProviderSnapshot] = [] {
        didSet { updateNotchSnapshots() }
    }
    /// Settings and every display share the same ordered, visible model cells.
    @Published private(set) var notchSnapshots: [ProviderSnapshot] = []
    /// Providers with a fetch in flight, so the cell can show it happening.
    @Published private(set) var refreshing: Set<String> = []
    /// Providers whose last fetch was refused by macOS, cleared as soon as one
    /// succeeds. The settings row's only honest basis for offering to ask again.
    @Published private(set) var refusedAccess: Set<String> = []
    /// Providers whose saved login has aged out and could not be renewed.
    ///
    /// Kept beside `refusedAccess`, and for the same reason: it is a fact about
    /// the *credential*, not about the numbers on screen. An expired token
    /// leaves the last reading standing and still roughly true, so nothing in
    /// any snapshot says anything is wrong — which is exactly how a frozen
    /// reading went unnoticed for twelve hours. Reading it off the snapshot
    /// would reproduce the bug.
    @Published private(set) var needsRenewal: Set<String> = []
    /// Bumped when a provider's authentication state changes. Settings listens
    /// to this separately from usage snapshots so it can re-read account
    /// summaries without re-reading every credential on every polling pass.
    @Published private(set) var providerAccountRevision = 0

    private var providers: [UsageProvider]

    /// Names chosen in Settings, by provider id. Applied to every snapshot the
    /// store publishes, so the notch, the menu bar, the cards and the
    /// notifications all call an account what its owner does.
    var nicknames: [String: String] = [:] {
        didSet {
            guard nicknames != oldValue else { return }
            snapshots = snapshots.map(named)
        }
    }

    /// The snapshot with the chosen name, or the provider's own one back when
    /// the name was cleared.
    private func named(_ snapshot: ProviderSnapshot) -> ProviderSnapshot {
        var snapshot = snapshot
        if let nickname = nicknames[snapshot.id] {
            snapshot.displayName = nickname
        } else if let provider = providers.first(where: { $0.id == snapshot.id }) {
            snapshot.displayName = provider.displayName
        }
        return snapshot
    }

    func registerCustomProviders(_ custom: [UsageProvider]) {
        providers.removeAll { $0.id.hasPrefix("custom-endpoint-") }
        providers.append(contentsOf: custom)
        for provider in custom {
            publish(Self.placeholder(provider))
        }
        refreshNow()
    }

    func registerRemoteProviders(_ remote: [UsageProvider]) {
        providers.removeAll { RemoteHost.isRemote(providerID: $0.id) }
        providers.append(contentsOf: remote)
        for provider in remote {
            publish(Self.placeholder(provider))
        }
        refreshNow()
    }

    /// Synchronizes local multi-account profile providers (`Claude`, `Codex`,
    /// `Antigravity`, `Command Code`) at runtime when profiles are added,
    /// removed, or discovered without restarting Codenotch. Existing provider
    /// instances whose id and display name have not changed are kept in place
    /// so their cached credentials, rate-limit back-offs, and in-flight fetches
    /// survive untouched.
    func syncProfileProviders(_ incoming: [UsageProvider]) {
        let existingByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        let incomingIDs = Set(incoming.map(\.id))

        var removedIDs: [String] = []
        for provider in providers where ProfileFamily.family(forProviderID: provider.id) != nil {
            if !incomingIDs.contains(provider.id) {
                removedIDs.append(provider.id)
            }
        }

        var addedProviders: [UsageProvider] = []
        var renamedIDs: Set<String> = []
        var resolvedByFamily: [ProfileFamily: [UsageProvider]] = [:]
        for candidate in incoming {
            guard let family = ProfileFamily.family(forProviderID: candidate.id) else { continue }
            if let existing = existingByID[candidate.id] {
                if existing.displayName == candidate.displayName {
                    resolvedByFamily[family, default: []].append(existing)
                } else {
                    renamedIDs.insert(candidate.id)
                    resolvedByFamily[family, default: []].append(candidate)
                }
            } else {
                addedProviders.append(candidate)
                resolvedByFamily[family, default: []].append(candidate)
            }
        }

        guard !removedIDs.isEmpty || !addedProviders.isEmpty || !renamedIDs.isEmpty else { return }

        for id in removedIDs {
            cancelRefresh(providerID: id)
            refusedAccess.remove(id)
            needsRenewal.remove(id)
            snapshots.removeAll { $0.id == id }
        }

        var rebuilt: [UsageProvider] = []
        var emittedFamilies: Set<ProfileFamily> = []
        for provider in providers {
            if let family = ProfileFamily.family(forProviderID: provider.id) {
                if emittedFamilies.insert(family).inserted,
                   let familyProviders = resolvedByFamily[family] {
                    rebuilt.append(contentsOf: familyProviders)
                }
            } else {
                rebuilt.append(provider)
            }
        }
        for family in ProfileFamily.allCases where !emittedFamilies.contains(family) {
            if let familyProviders = resolvedByFamily[family] {
                rebuilt.append(contentsOf: familyProviders)
            }
        }
        providers = rebuilt

        if !renamedIDs.isEmpty {
            snapshots = snapshots.map(named)
        }

        for provider in addedProviders where !disconnected.contains(provider.id) {
            if let remembered = lastGood[provider.id] {
                var snapshot = remembered.snapshot
                snapshot.status = .stale(since: remembered.fetchedAt)
                publish(snapshot)
            } else {
                publish(Self.placeholder(provider))
            }
            _ = refresh(providerID: provider.id)
        }

        providerAccountRevision &+= 1
    }

    /// Provider ids plus any model cells currently on screen.
    var knownIDs: [String] {
        Array(Set(providers.map(\.id) + snapshots.map(\.id) + localModelSummaries.map(\.id)))
    }
    /// Provider IDs block fetching before credential access. Model IDs only hide
    /// their cells so disabling one model does not stop the shared runtime.
    @Published var disconnected: Set<String> = [] {
        didSet {
            guard disconnected != oldValue else { return }
            for id in disconnected.subtracting(oldValue) { cancelRefresh(providerID: id) }
            snapshots.removeAll { disconnected.contains($0.id) }
            refusedAccess.subtract(disconnected)
            // The remembered reading has to go as well. Dropping it from
            // `snapshots` alone left it in `lastGood`, which is written to the
            // archive wholesale on every fetch — so a switched-off provider was
            // remembered forever and rebuilt from the archive at the next
            // launch, ring and all.
            for id in disconnected { lastGood.removeValue(forKey: id) }
            archive.save(lastGood)
            for provider in providers where oldValue.contains(provider.id) && !disconnected.contains(provider.id) {
                publish(Self.placeholder(provider))
            }
            let changed = disconnected.symmetricDifference(oldValue)
            if providers.contains(where: { changed.contains($0.id) && $0.kind == .usage }) {
                refreshNow()
            } else if providers.contains(where: { changed.contains($0.id) && $0.kind == .localRuntime }) {
                refreshLocalRuntimes()
            }
        }
    }

    /// The order the user has put the rings in, as provider ids.
    ///
    /// Held here rather than at each consumer because there are two consumers —
    /// the notch reads `notchSnapshots`, settings reads `providerSummaries` — and
    /// they have to agree. Sorting each of them separately makes that agreement
    /// something two call sites have to keep remembering.
    @Published var order: [String] = [] {
        didSet {
            guard order != oldValue else { return }
            // Reordered in place, not refetched. The user has just dragged a
            // row and the rings have to follow now; re-reading every credential
            // to answer a question about layout would spend Claude's
            // rate-limit budget on nothing.
            snapshots = ProviderOrder.arrange(snapshots, by: order, id: \.id)
        }
    }

    /// `providers` in the user's order. Every read of `providers` that ends up
    /// on screen goes through this.
    private var orderedProviders: [UsageProvider] {
        ProviderOrder.arrange(providers, by: order, id: \.id)
    }

    /// Whether any provider is actively being used right now. Your usage cannot
    /// move while nothing is running, so polling hard through a quiet afternoon
    /// spends rate-limit budget to re-read a number that has not changed.
    var isBusy: () -> Bool = { false }

    /// Whether a look should refuse every reading a provider is holding, however
    /// new, and ask the provider itself — the "Ask the provider every time you
    /// look" setting.
    ///
    /// A closure for the reason `isBusy` is one: the answer lives in
    /// `Preferences` and changes while the store is running, and reading it as a
    /// stored value would answer with whatever it was at launch. It reaches only
    /// the *look*; the schedule asks for what the schedule asks for, so a
    /// setting nobody is looking at cannot quietly triple the app's requests.
    var asksProviderOnLook: () -> Bool = { false }

    /// How often the schedule *looks*, which is not how often it fetches.
    ///
    /// Four times a minute, so the two things that have to happen promptly can:
    /// a window rolling over is noticed within a tick rather than within a
    /// minute, and a busy interval of any length under a minute is expressible
    /// at all. Every tick that is not owed a fetch compares two dates and
    /// returns — see `tick`.
    private let refreshInterval: TimeInterval
    /// How often to fetch while something is actually running.
    ///
    /// The numbers only move while work is happening, so this is the one
    /// stretch where polling harder buys something. Thirty seconds rather than
    /// the old sixty: the measurement behind
    /// `ClaudeOAuthProvider.desktopFreshness` had a session window moving
    /// eleven points in fifteen minutes, so a minute is most of a point, and a
    /// minute of them is a figure somebody is watching being wrong. It is not
    /// lower than thirty because the providers that answer over the network
    /// answer to a 429, and walking into one trades half a minute of lag for
    /// fifteen minutes of it.
    private let busyRefreshInterval: TimeInterval
    private let localRefreshInterval: TimeInterval
    /// How long a snapshot stays believable after its last successful fetch.
    ///
    /// Comfortably above `idleRefreshInterval`, on purpose. With the two equal,
    /// a ring dimmed the instant the *first* idle refresh attempt failed —
    /// which reads as "nothing is being read any more" when what actually
    /// happened is one attempt, five minutes ago, out of what will keep being
    /// tried every five minutes after. The margin buys room for a couple of
    /// those attempts to have genuinely failed before the ring says so; it
    /// must never fire merely because the idle schedule hasn't come round yet.
    private let staleAfter: TimeInterval
    /// How often to look when nothing is running.
    private let idleRefreshInterval: TimeInterval
    private var lastAttempt: Date?
    /// When each provider last had a fetch asked of it by its work stopping.
    private var lastWorkFinished: [String: Date] = [:]
    /// The least time between two refreshes somebody's attention asked for.
    ///
    /// Opening the menu, or putting the pointer on a ring, is the clearest
    /// possible statement that these numbers are about to be read — so they are
    /// re-read then, rather than whenever the schedule next comes round. What
    /// it must not become is a way to poll the endpoint as fast as a pointer can
    /// move: hovering four rings in four seconds is four looks and one fetch.
    private let onLookInterval: TimeInterval
    private let pollingNow: () -> Date

    private let archive: UsageArchive
    private var lastGood: [String: (snapshot: ProviderSnapshot, fetchedAt: Date)] = [:]
    private var timer: Timer?
    private var localTimer: Timer?
    private var fetchTasks: [String: Task<Void, Never>] = [:]
    private var generations: [String: Int] = [:]
    private var refreshTask: Task<Void, Never>?
    /// Set synchronously before the task exists, so "is one already running"
    /// never depends on when the task body happens to start.
    private var isRefreshing = false
    private var wakeObserver: NSObjectProtocol?
    private var languageObserver: NSObjectProtocol?

    /// How long one pass gets before the store stops waiting for it.
    ///
    /// **Not a cancellation, and it cannot be one.** At the bottom of a Claude
    /// fetch is `SecItemCopyMatching`, which is synchronous and blocks its
    /// thread until macOS resolves the authorization prompt sitting in front of
    /// it. `Task.cancel()` sets a flag; it does not reach into a blocked C
    /// call. What the deadline buys is that *the store* stops waiting — which
    /// is the part that was broken.
    ///
    /// It happened for real: a keychain prompt went unanswered, the pass never
    /// returned, `isRefreshing` stayed true, and every tick after it logged
    /// "refresh skipped: one already in flight" for eighty minutes. The app
    /// looked alive and had silently stopped reading anything.
    ///
    /// The blocked read is not on the main actor — providers are actors, so it
    /// blocks one cooperative thread and the UI keeps running. Left to finish
    /// whenever it finishes; the provider's own entry in `generations` stops
    /// its late answer overwriting a newer one.
    private let refreshDeadline: TimeInterval
    private var deadlineTask: Task<Void, Never>?

    init(
        providers: [UsageProvider],
        refreshInterval: TimeInterval = 15,
        busyRefreshInterval: TimeInterval = 30,
        localRefreshInterval: TimeInterval = 1,
        idleRefreshInterval: TimeInterval = 5 * 60,
        staleAfter: TimeInterval = 15 * 60,
        // Thirty times a normal pass, which is a second or two. High enough
        // never to fire on a slow network, low enough that a wedged read costs
        // one tick rather than the rest of the day.
        refreshDeadline: TimeInterval = 60,
        onLookInterval: TimeInterval = 15,
        archive: UsageArchive = UsageArchive(),
        disconnected: Set<String> = [],
        order: [String] = [],
        pollingNow: @escaping () -> Date = Date.init
    ) {
        self.pollingNow = pollingNow
        self.providers = providers
        self.refreshInterval = refreshInterval
        self.busyRefreshInterval = busyRefreshInterval
        self.localRefreshInterval = localRefreshInterval
        self.idleRefreshInterval = idleRefreshInterval
        self.staleAfter = staleAfter
        self.refreshDeadline = refreshDeadline
        self.onLookInterval = onLookInterval
        self.archive = archive

        // Open on what we knew last time rather than on an empty ring; the
        // first fetch will either confirm it or replace it.
        // Set through the wrapper's storage, not `self.disconnected = …`.
        // `disconnected` is `@Published`, so a plain assignment here runs its
        // `didSet` — which saves `lastGood` to the archive. At this point
        // `lastGood` is still empty, so it wrote an empty archive and destroyed
        // every remembered reading on any launch with a provider switched off.
        _disconnected = Published(initialValue: disconnected)
        _order = Published(initialValue: order)
        lastGood = archive.load()
        for provider in providers where provider.kind == .localRuntime {
            lastGood.removeValue(forKey: provider.id)
        }
        // Pruned here as well as in `didSet`, because `didSet` cannot be relied
        // on to run: it guards against a no-op change, and the value the
        // preference binding delivers a moment later is usually identical to
        // the one passed in here. A provider switched off in a previous session
        // would then keep its archived reading indefinitely.
        if lastGood.keys.contains(where: disconnected.contains) {
            for id in disconnected { lastGood.removeValue(forKey: id) }
            archive.save(lastGood)
        }
        // Filtered here, not only in `didSet`. The store is built before the
        // preference reaches it, so an unfiltered first pass draws every
        // switched-off provider for as long as it takes the binding to arrive.
        snapshots = orderedProviders.filter { !disconnected.contains($0.id) }.compactMap { provider in
            if !provider.isVisibleWhenAbsent && provider.account() == nil {
                return nil
            }
            guard let remembered = lastGood[provider.id] else { return Self.placeholder(provider) }
            var snapshot = remembered.snapshot
            snapshot.status = .stale(since: remembered.fetchedAt)
            return snapshot
        }
        updateNotchSnapshots()
    }

    private func updateNotchSnapshots() {
        let cells = ProviderOrder.cells(from: snapshots, keeping: notchSnapshots)
        notchSnapshots = ProviderOrder.arrange(cells, by: order, id: \.id)
            .filter { !disconnected.contains($0.id) }
    }

    /// Model discovery does not need to re-read any cloud account's credential.
    var localModelSummaries: [ProviderSummary] {
        ProviderOrder.cells(from: snapshots, keeping: notchSnapshots).compactMap { cell in
            guard let model = cell.localModel else { return nil }
            let runtime = providers.first { $0.id == cell.providerID }?.displayName ?? cell.displayName
            return ProviderSummary(kind: .localRuntime, localModel: model,
                                   sourceProviderID: cell.providerID, runtimeName: runtime,
                                   id: cell.id, name: model.name, glyph: cell.glyph,
                                   account: nil, signIn: .guidance(L10n.t("Loaded in \(runtime).")))
        }
    }

    /// Enough to list the providers in settings without exposing them.
    var providerSummaries: [ProviderSummary] {
        let models = localModelSummaries
        let summaries = orderedProviders.flatMap { provider in
            let reportedWindowIDs = snapshots.first { $0.id == provider.id }?.windows.map(\.id) ?? []
            let summary = ProviderSummary(kind: provider.kind, id: provider.id, name: provider.displayName,
                            glyph: provider.glyph,
                            customIconFilename: provider.customIconFilename,
                            account: disconnected.contains(provider.id) ? nil : provider.account(),
                            signIn: provider.signInRoute,
                            wasRefusedAccess: refusedAccess.contains(provider.id),
                            needsSignInRenewal: needsRenewal.contains(provider.id),
                            reportedWindowIDs: reportedWindowIDs)
            return [summary] + models.filter { $0.sourceProviderID == provider.id }
        }
        return ProviderOrder.arrange(summaries, by: order, id: \.id)
    }

    func start() {
        refreshNow()

        let timer = Timer(timeInterval: refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let localTimer = Timer(timeInterval: localRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshLocalRuntimes() }
        }
        RunLoop.main.add(localTimer, forMode: .common)
        self.localTimer = localTimer

        // Waking up is the one moment the numbers are guaranteed to be wrong —
        // and the one moment a cache is guaranteed to be wrong with them, having
        // been written before the Mac went to sleep. So: live.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.refreshNow(freshness: .live) }
        }

        // A window's `label` is display text a provider resolved while it was
        // parsing, and it is stored — archived to disk with the rest of the
        // reading. Everything else on a tooltip is computed as it is drawn and
        // so follows a language change immediately; the labels do not, and
        // stayed in the old language across a relaunch. Re-reading is what
        // rebuilds them, because it is the parse that names them.
        languageObserver = NotificationCenter.default.addObserver(
            forName: L10n.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.refreshNow() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        localTimer?.invalidate()
        localTimer = nil
        refreshTask?.cancel()
        for id in Array(fetchTasks.keys) { cancelRefresh(providerID: id) }
        deadlineTask?.cancel()
        deadlineTask = nil
        isRefreshing = false
        // Block-based observers are not removed by `removeObserver(self)`.
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
            self.languageObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    /// Decides whether this tick is worth a request at all.
    private func tick() {
        let now = pollingNow()
        let waited = lastAttempt.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        let rolledOver = Self.hasWindowRolledOver(in: snapshots, since: lastAttempt, at: now)
        guard Self.shouldRefresh(
            isBusy: isBusy(),
            sinceLastAttempt: waited,
            idleInterval: idleRefreshInterval,
            busyInterval: busyRefreshInterval,
            resetDue: rolledOver
        ) else { return }
        // A manual-only provider still refreshes the moment a window rolls
        // over: its numbers are guaranteed to have moved, and a reset is rare
        // enough that the cost is nothing like the idle tick's.
        refreshNow(freshness: freshnessWanted, includeIdleSkipped: rolledOver)
    }

    /// True when a window's `resetsAt` fell between the last attempt and now.
    ///
    /// That boundary is the one moment the numbers are certain to have moved,
    /// and it is the moment a reset alert is owed — waiting out the idle
    /// interval there is what made the alert arrive minutes late. It fires once
    /// per rollover: the refresh it asks for puts `lastAttempt` past the
    /// boundary, so the next tick no longer sees it.
    ///
    /// Pure, for the reason `shouldRefresh` is: the boundary it looks for is a
    /// date, and a test of it should not need a store or a clock.
    static func hasWindowRolledOver(in snapshots: [ProviderSnapshot], since last: Date?, at now: Date) -> Bool {
        guard let last else { return false }
        return snapshots.contains { snapshot in
            snapshot.windows.contains { window in
                guard let resetsAt = window.resetsAt else { return false }
                return resetsAt > last && resetsAt <= now
            }
        }
    }

    /// Poll at the busy rate while something is running, at once when a window
    /// has just rolled over, and otherwise wait out the idle interval. Pure, so
    /// the schedule can be tested without a clock.
    ///
    /// `busyInterval` defaults to zero, which is "every tick" — the behaviour
    /// from when the tick *was* the interval. What the app passes is the real
    /// spacing; the tick is now four times a minute and a fetch on each of them
    /// is neither wanted nor affordable.
    static func shouldRefresh(
        isBusy: Bool,
        sinceLastAttempt: TimeInterval,
        idleInterval: TimeInterval,
        busyInterval: TimeInterval = 0,
        resetDue: Bool = false
    ) -> Bool {
        if resetDue { return true }
        if isBusy { return sinceLastAttempt >= busyInterval }
        return sinceLastAttempt >= idleInterval
    }

    /// Whether an event outside the schedule — a look, a run that just
    /// finished — is owed a fetch of its own, or falls inside one already taken.
    /// Pure, for the reason `shouldRefresh` is.
    static func shouldRefreshOnEvent(sinceLastRefresh: TimeInterval,
                                     spacing: TimeInterval) -> Bool {
        sinceLastRefresh >= spacing
    }

    /// Starts a pass over every provider, or joins the one already running.
    ///
    /// Returns that pass for a caller that has to say when it is over — the
    /// menu's "Refresh all" reads "Refreshing…" until then. A pass wedged
    /// behind a keychain prompt can outlive `refreshDeadline`, so a caller
    /// waiting on it needs a way to stop waiting of its own.
    @discardableResult
    func refreshNow() -> Task<Void, Never>? {
        refreshNow(freshness: freshnessWanted)
    }

    /// What the numbers on screen are worth at this moment.
    ///
    /// While something is running they are moving, so a provider's own cached
    /// source is no longer good enough to answer with — see `UsageFreshness`.
    /// While nothing is running the cache is the better answer: it is free, and
    /// it cannot be wrong about a number that is not changing.
    private var freshnessWanted: UsageFreshness { isBusy() ? .live : .standard }

    /// - Parameter includeIdleSkipped: false leaves manual-only providers out:
    ///   their fetch is expensive enough to spend only on a look, a rollover,
    ///   or a click — not on every idle tick.
    @discardableResult
    func refreshNow(freshness: UsageFreshness, includeIdleSkipped: Bool = true) -> Task<Void, Never>? {
        guard !isRefreshing else {
            Log.usage.notice("refresh skipped: one already in flight")
            return refreshTask
        }
        isRefreshing = true
        lastAttempt = pollingNow()
        let pass = Task { [weak self] in
            await self?.refresh(freshness: freshness, includeIdleSkipped: includeIdleSkipped)
            self?.finish()
        }
        refreshTask = pass
        armDeadline()
        return pass
    }

    /// A provider's work has just stopped, so its number has just finished
    /// moving — and the schedule is about to drop to the idle interval and leave
    /// it alone for five minutes.
    ///
    /// That is the number people come to this app for: what the run they just
    /// watched actually cost. Asking on the falling edge is what puts it on the
    /// menu bar within a second or two instead of within five minutes.
    ///
    /// Spaced per provider, because a session's state is read from a transcript
    /// and legitimately flickers between busy and waiting several times through
    /// one long run. At the busy interval, a flickering monitor costs exactly
    /// what running flat out already costs and no more.
    func refreshBecauseWorkFinished(providerID: String) {
        let now = pollingNow()
        let waited = lastWorkFinished[providerID].map { now.timeIntervalSince($0) }
            ?? .greatestFiniteMagnitude
        guard Self.shouldRefreshOnEvent(sinceLastRefresh: waited, spacing: busyRefreshInterval) else { return }
        lastWorkFinished[providerID] = now
        refresh(providerID: providerID)
    }

    /// Somebody is about to read these numbers: the menu is opening, or the
    /// pointer has landed on a ring and its card is coming up.
    ///
    /// Asks for a live reading, because a look is the moment a cached one is
    /// least excusable — and spaced by `onLookInterval`, because attention is
    /// not a budget. Nothing here waits for the answer: the card opens on what
    /// is known now, and redraws when the fetch lands a moment later.
    func refreshBecauseSomeoneIsLooking() {
        let waited = lastAttempt.map { pollingNow().timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        guard Self.shouldRefreshOnEvent(sinceLastRefresh: waited, spacing: onLookInterval) else { return }
        // The spacing is not relaxed for `.fromSource`, and not tightened
        // either: what the setting changes is what an answer may be served from,
        // never how often one is asked for.
        refreshNow(freshness: asksProviderOnLook() ? .fromSource : .live)
    }

    /// Stops waiting for a pass that has not come back, so the next tick can
    /// run. Deliberately does not touch the pass itself — there is nothing here
    /// that could stop it.
    private func armDeadline() {
        let deadline = refreshDeadline
        deadlineTask?.cancel()
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.abandon()
        }
    }

    /// A pass came back. Clears the flag whatever the outcome — success, thrown
    /// error, or cancellation — because the one thing that must never happen is
    /// the flag outliving the work.
    ///
    /// `refreshing` is not this function's to clear: each provider's own task
    /// removes itself from it as it lands, so a second write here would only
    /// ever repeat what that one just did — or clear a cell that a
    /// single-provider refresh still genuinely owns.
    private func finish() {
        deadlineTask?.cancel()
        deadlineTask = nil
        isRefreshing = false
    }

    /// A pass outlived its deadline.
    ///
    /// Says so on the providers that never answered, using the same degrading
    /// path as any other failure: a remembered reading is re-shown and ages,
    /// and a provider with nothing to show says it got no response. Then frees
    /// the flag so the schedule resumes.
    private func abandon() {
        guard isRefreshing else { return }
        // Whatever is still in the task table never answered. The tasks are
        // left exactly where they are: a provider is an actor, so cancelling
        // one that is blocked inside a synchronous keychain call changes
        // nothing, and dropping it from the table would let the next pass
        // queue a second call behind the first — which is how one stuck
        // provider used to take all of them down.
        let stuck = fetchTasks.keys.sorted()
        Log.usage.error("refresh abandoned after \(self.refreshDeadline, format: .fixed(precision: 0))s; no answer from: \(stuck.joined(separator: ", "), privacy: .public)")
        for id in stuck {
            guard let provider = providers.first(where: { $0.id == id }) else { continue }
            // The same two outcomes any other failure has: a provider worth
            // showing without a reading ages in place, one that is not drops
            // out of the notch entirely.
            if let stale = degraded(provider: provider, error: UsageProviderError.timedOut) {
                publish(stale)
            } else {
                snapshots.removeAll { $0.id == id }
            }
            // Only the cells this pass gave up on. Clearing the whole set
            // would take the spinner off work a newer pass is genuinely still
            // doing — every other provider clears its own entry as it lands.
            refreshing.remove(id)
        }
        isRefreshing = false
    }

    func refresh() async {
        await refresh(freshness: freshnessWanted)
    }

    func refresh(freshness: UsageFreshness, includeIdleSkipped: Bool = true) async {
        // The provider tasks below do not inherit this task's cancellation.
        guard !Task.isCancelled else { return }
        let tasks = orderedProviders.filter {
            !disconnected.contains($0.id) && (includeIdleSkipped || !$0.skipsIdleRefresh)
        }.map {
            beginRefresh($0, freshness: freshness)
        }
        for task in tasks { await task.value }
    }

    /// Refetch one provider, leaving the others alone.
    ///
    /// Deliberately not routed through `refreshNow`: asking one cell for a fresh
    /// reading should not spend every other provider's rate-limit budget, and
    /// Claude's in particular is easy to exhaust.
    ///
    /// `.live` by default, because every caller of this is an event — a response
    /// that just finished, a provider just signed into, a model just loaded — and
    /// an event asks about the state it has this second, not about the state a
    /// cache was left in. A caller that is somebody's own click asks for
    /// `.fromSource` instead.
    @discardableResult
    func refresh(providerID: String, freshness: UsageFreshness = .live) -> Task<Void, Never>? {
        guard let provider = providers.first(where: { $0.id == providerID }),
              !disconnected.contains(providerID) else { return nil }
        if let task = fetchTasks[providerID] { return task }
        if provider.kind == .usage { lastAttempt = pollingNow() }
        return beginRefresh(provider, freshness: freshness, holdIndicator: true)
    }

    func refreshLocalRuntimes() {
        for provider in providers where provider.kind == .localRuntime && !disconnected.contains(provider.id) {
            _ = beginRefresh(provider)
        }
    }

    func updateOllamaEndpoint(_ endpoint: URL) {
        guard let provider = providers.first(where: { $0.id == "ollama-local" }) as? OllamaLocalProvider,
              provider.endpoint != endpoint else { return }
        restart(provider) { provider.endpoint = endpoint }
    }

    func updateLMStudioEndpoint(_ endpoint: URL) {
        guard let provider = providers.first(where: { $0.id == LMStudioMetrics.providerID }) as? LMStudioLocalProvider,
              provider.endpoint != endpoint else { return }
        restart(provider) { provider.endpoint = endpoint }
    }

    func updateOMLXEndpoint(_ endpoint: URL) {
        guard let provider = providers.first(where: { $0.id == OMLXIdentity.providerID }) as? OMLXLocalProvider,
              provider.endpoint != endpoint else { return }
        restart(provider) { provider.endpoint = endpoint }
    }

    /// A changed address makes whatever the old one was about to answer
    /// untrue; the reading is cleared and the new address asked at once.
    private func restart(_ provider: UsageProvider, applying change: () -> Void) {
        cancelRefresh(providerID: provider.id)
        change()
        guard !disconnected.contains(provider.id) else { return }
        publish(Self.placeholder(provider))
        _ = beginRefresh(provider)
    }

    private func beginRefresh(_ provider: UsageProvider, freshness: UsageFreshness = .standard,
                             holdIndicator: Bool = false) -> Task<Void, Never> {
        if let task = fetchTasks[provider.id] { return task }
        let generation = generations[provider.id, default: 0]
        refreshing.insert(provider.id)
        let task = Task { [weak self] in
            guard let self else { return }
            if let fresh = await snapshot(from: provider, generation: generation, freshness: freshness) {
                publish(fresh)
            } else if acceptsResult(from: provider, generation: generation) {
                snapshots.removeAll { $0.id == provider.id }
            }
            if holdIndicator { try? await Task.sleep(nanoseconds: 380_000_000) }
            guard generations[provider.id, default: 0] == generation else { return }
            refreshing.remove(provider.id)
            fetchTasks.removeValue(forKey: provider.id)
        }
        fetchTasks[provider.id] = task
        return task
    }

    private func cancelRefresh(providerID: String) {
        generations[providerID, default: 0] += 1
        fetchTasks.removeValue(forKey: providerID)?.cancel()
        refreshing.remove(providerID)
    }

    private func publish(_ snapshot: ProviderSnapshot) {
        guard !disconnected.contains(snapshot.id) else { return }
        var current = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        current[snapshot.id] = named(snapshot).blockingSpentWeek()
        snapshots = orderedProviders.compactMap { disconnected.contains($0.id) ? nil : current[$0.id] }
    }

    /// Sign out of one provider: discard anything of its account that this app
    /// is holding, and stop reading it.
    ///
    /// Deliberately more than `disconnected` alone. Switching a provider off
    /// stops the *next* read; it leaves the last one archived, so the numbers
    /// come back on the next launch. Someone who presses Sign out means those
    /// numbers to be gone.
    ///
    /// What it cannot do is end the session at the vendor: for every provider
    /// shipping today the credential belongs to Claude Code, Cursor or Codex,
    /// and deleting their keychain item would sign the user out of an app they
    /// did not ask us to touch. `SignInRoute.signOutCaveat` says so on the row.
    func signOut(providerID: String) {
        guard let provider = providers.first(where: { $0.id == providerID }) else { return }
        cancelRefresh(providerID: providerID)
        refusedAccess.remove(providerID)
        snapshots.removeAll { $0.id == providerID }
        lastGood.removeValue(forKey: providerID)
        archive.forget(providerID)

        Task { await provider.signOut() }
    }

    /// Take the user to wherever this provider's account is signed into.
    ///
    /// Three different places, because the providers differ in what they own: a
    /// `WebSessionProvider` presents its own modal, Cursor and Codex hold the
    /// credential in their app so the app is launched, and Claude Code is a
    /// command with nothing to open — the row's guidance is all there is.
    /// Returns whether anything was actually opened, so the sheet can say so
    /// when nothing was.
    @discardableResult
    func signIn(providerID: String) -> Bool {
        guard let provider = providers.first(where: { $0.id == providerID }) else { return false }

        // Already holding a usable credential: connecting is the whole job, and
        // throwing up a sign-in window over a signed-in account is just noise.
        if provider.account() != nil {
            refresh(providerID: providerID)
            return true
        }

        return openAccountSource(providerID: providerID)
    }

    /// A new region is a different account: discard the old reading before
    /// rebinding, so stale fallback cannot show the other region's quota.
    func providerContextChanged(providerID: String, applying change: () -> Void) {
        cancelRefresh(providerID: providerID)
        lastGood.removeValue(forKey: providerID)
        archive.forget(providerID)
        snapshots.removeAll { $0.id == providerID }
        change()
        providerAuthenticationChanged(providerID: providerID)
    }

    /// Tell consumers that a provider has just confirmed authentication. The
    /// refresh updates the notch; the revision updates Settings' account row.
    func providerAuthenticationChanged(providerID: String) {
        providerAccountRevision &+= 1
        refresh(providerID: providerID)
    }

    /// Say that a provider's saved login needs renewing by hand.
    ///
    /// Called by `ClaudeTokenRefresher` when it tried and the expiry did not
    /// move. The store only carries the fact so Settings can show it; it starts
    /// nothing and retries nothing.
    func reportRenewalFailed(providerID: String) {
        guard !needsRenewal.contains(providerID) else { return }
        needsRenewal.insert(providerID)
        Log.usage.notice("\(providerID, privacy: .public): saved login needs renewing by hand")
    }

    /// Ask macOS for this provider's credential again.
    ///
    /// The remedy for a declined keychain prompt. Dropping the in-memory copy
    /// first is the part that matters: a plain refresh is served from the cache
    /// whenever the token is still valid, so the keychain is never touched and
    /// the prompt never returns — the button would appear to do nothing.
    func reauthorize(providerID: String) {
        providers.first { $0.id == providerID }?.forgetCachedCredential()
        refresh(providerID: providerID)
    }

    /// Take the user to where this provider's account is *changed*.
    ///
    /// Same destination as signing in, but unconditional: switching accounts is
    /// something you do while already signed in, so the shortcut `signIn` takes
    /// when a credential exists is exactly wrong here.
    ///
    /// Codenotch cannot switch the account itself. The credential belongs to
    /// Claude Code, Cursor or Codex, and the most this can honestly do is open
    /// the thing that owns it.
    @discardableResult
    func openAccountSource(providerID: String, switching: Bool = false) -> Bool {
        guard let provider = providers.first(where: { $0.id == providerID }) else { return false }

        switch provider.signInRoute {
        case .modal:
            if switching {
                provider.presentAccountSwitch()
            } else {
                provider.presentSignIn()
            }
            return true
        case .openApp(let bundleID, _):
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            else { return false }
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
            return true
        case .guidance:
            // Claude Code: nothing to open. The row's guidance is the whole
            // answer, so the sheet has to show it rather than pretend.
            return false
        case .command(let command, _, let install):
            // Without the tool there is nothing to run; the button opens its
            // install page instead, and the row's guidance says so.
            if let install, !TerminalCommand.isInstalled(command: command) {
                NSWorkspace.shared.open(install)
            } else {
                Self.ensureProfileDirectoryIfNeeded(for: provider)
                // By full path: found off the user's own PATH, the bare name
                // was "command not found" in the window it opened.
                TerminalCommand.run(TerminalCommand.resolved(command: command))
            }
            return true
        }
    }

    /// Creates the target profile directory before launching a CLI login
    /// command (`codex login`, `claude auth login`, `commandcode login`) so the
    /// tool never fails on a missing folder when signing into a new profile.
    private static func ensureProfileDirectoryIfNeeded(for provider: UsageProvider) {
        if let claude = provider as? ClaudeOAuthProvider, claude.profile.slug != nil {
            try? FileManager.default.createDirectory(at: claude.profile.configDirectory,
                                                     withIntermediateDirectories: true)
        } else if let codex = provider as? CodexLocalProvider, codex.profile.slug != nil {
            try? FileManager.default.createDirectory(at: codex.profile.configDirectory,
                                                     withIntermediateDirectories: true)
        } else if let commandCode = provider as? CommandCodeProvider, commandCode.profile.slug != nil {
            try? FileManager.default.createDirectory(
                at: commandCode.profile.configDirectory.appendingPathComponent(".commandcode"),
                withIntermediateDirectories: true
            )
        }
    }

    func reevaluate(providerID: String) {
        guard let provider = providers.first(where: { $0.id == providerID }) else { return }
        if let idx = snapshots.firstIndex(where: { $0.id == providerID }) {
            var snapshot = snapshots[idx]
            if let ag = provider as? AntigravityProvider {
                snapshot.headlineID = ag.resolveHeadlineID(for: snapshot.windows)
                snapshot.weeklyID = ag.resolveWeeklyID(for: snapshot.windows)
                snapshots[idx] = snapshot
                updateNotchSnapshots()
            }
        }
    }

    private func snapshot(from provider: UsageProvider, generation: Int,
                          freshness: UsageFreshness) async -> ProviderSnapshot? {
        // A scheduled task can be disconnected before it begins; avoid reading
        // its credential at all, as well as rejecting an obsolete response.
        guard acceptsResult(from: provider, generation: generation) else { return nil }
        do {
            let fresh = try await provider.fetchSnapshot(freshness: freshness)
            guard acceptsResult(from: provider, generation: generation) else { return nil }
            // Model residency becomes untrue as soon as a server stops. It must
            // never use quota's last-good cache or survive an app relaunch.
            if provider.kind == .usage {
                lastGood[provider.id] = (fresh, Date())
                archive.save(lastGood)
            }
            refusedAccess.remove(provider.id)
            // A reading that actually came back is proof the credential works,
            // whatever was thought a moment ago. The only way this clears —
            // there is no timer and nothing retries.
            needsRenewal.remove(provider.id)
            Log.usage.debug("\(provider.id, privacy: .public): \(fresh.windows.count) window(s)")
            return fresh
        } catch {
            guard acceptsResult(from: provider, generation: generation) else { return nil }
            if provider.kind == .localRuntime {
                var empty = Self.placeholder(provider)
                empty.status = .error(error.localizedDescription)
                return empty
            }
            Log.usage.error("\(provider.id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return degraded(provider: provider, error: error)
        }
    }

    private func acceptsResult(from provider: UsageProvider, generation: Int) -> Bool {
        !Task.isCancelled && !disconnected.contains(provider.id)
            && generations[provider.id, default: 0] == generation
    }

    /// A failed fetch never invents a number: it either re-shows the last good
    /// one marked stale, or shows the cell with no reading at all.
    private func degraded(provider: UsageProvider, error: Error) -> ProviderSnapshot? {
        if !provider.isVisibleWhenAbsent {
            lastGood[provider.id] = nil
            archive.save(lastGood)
            return nil
        }

        let status = Self.status(for: error)

        // Remembered apart from the snapshot on purpose. The snapshot answers
        // "how good are the numbers I am showing", and for a refusal the honest
        // answer is "still fine, just ageing" — which is why `supersedesHistory`
        // keeps the old reading and its status. That deliberately loses the one
        // fact the settings row needs: whether macOS let us in last time. Two
        // different questions, so two different places to keep the answer.
        if case .accessDenied = status {
            refusedAccess.insert(provider.id)
        } else {
            refusedAccess.remove(provider.id)
        }

        // Some failures are statements about the account rather than a hiccup:
        // signed out, or a plan that meters nothing. Re-showing an old reading
        // through one of those would present a number that is no longer true —
        // and, after an endpoint change, one that came from somewhere we no
        // longer read. So the remembered reading is dropped, not dimmed.
        if Self.supersedesHistory(status) {
            lastGood[provider.id] = nil
            archive.save(lastGood)
            var empty = Self.placeholder(provider)
            empty.status = status
            return empty
        }

        guard let previous = lastGood[provider.id] else {
            var empty = Self.placeholder(provider)
            empty.status = status
            return empty
        }

        // A stale-but-recent reading is still worth showing undimmed; past the
        // window it gets marked, and the ring dims.
        let age = Date().timeIntervalSince(previous.fetchedAt)
        var snapshot = previous.snapshot
        snapshot.status = age > staleAfter ? .stale(since: previous.fetchedAt) : previous.snapshot.status
        // A quota that is effectively exhausted (about 1% left or less) and is
        // now being rejected has, in practice, hit zero: the last successful
        // poll simply never reached 100%. Reflect that rather than leaving a
        // stuck 1% on screen. Muse is the case that trips this, but the rule
        // is general — a 429 at ~1% remaining means there is nothing left.
        if case UsageProviderError.rateLimited = error,
           let used = snapshot.headline?.usedFraction, used >= 0.99 {
            if let headlineID = snapshot.headlineID,
               let idx = snapshot.windows.firstIndex(where: { $0.id == headlineID }) {
                let w = snapshot.windows[idx]
                snapshot.windows[idx] = LimitWindow(id: w.id, group: w.group, label: w.label,
                    usedFraction: 1, remaining: w.remaining, used: w.used, usedText: w.usedText,
                    detail: w.detail, money: w.money, resetsAt: w.resetsAt, duration: w.duration,
                    bandOverride: w.bandOverride, prefersUsedText: w.prefersUsedText)
            }
            if let weeklyID = snapshot.weeklyID, weeklyID != snapshot.headlineID,
               let idx = snapshot.windows.firstIndex(where: { $0.id == weeklyID }),
               let used = snapshot.windows[idx].usedFraction, used >= 0.99 {
                let w = snapshot.windows[idx]
                snapshot.windows[idx] = LimitWindow(id: w.id, group: w.group, label: w.label,
                    usedFraction: 1, remaining: w.remaining, used: w.used, usedText: w.usedText,
                    detail: w.detail, money: w.money, resetsAt: w.resetsAt, duration: w.duration,
                    bandOverride: w.bandOverride, prefersUsedText: w.prefersUsedText)
            }
        }
        return snapshot
    }

    /// True when the new status makes any remembered reading untrue rather than
    /// merely old.
    static func supersedesHistory(_ status: ProviderStatus) -> Bool {
        switch status {
        case .needsAuth, .unsupported: return true
        // A refusal says nothing about the reading — the credential is there
        // and still valid, we were simply not let in to re-read it. Discarding
        // the last number would punish someone for pressing the wrong button.
        case .accessDenied:            return false
        // The account was not closed and the numbers were not wrong — the
        // owning app dropped its own token. Blanking the ring here is what
        // turned a recurring overnight glitch into apparent data loss.
        case .signedOutByOwner:        return false
        case .ok, .stale, .error:      return false
        }
    }

    /// Exposed for the tests: the store never invents a reading, so what a
    /// failure looks like is worth pinning down.
    static func statusForTesting(_ error: Error) -> ProviderStatus { status(for: error) }

    /// Exposed so a test can hold the shipped defaults to the margin they are
    /// supposed to keep, without re-typing the numbers on both sides.
    var staleAfterForTesting: TimeInterval { staleAfter }
    /// Exposed so a test can prove the flag was released rather than infer it
    /// from a second refresh happening to work.
    var isRefreshingForTesting: Bool { isRefreshing }
    var inFlightForTesting: Set<String> { Set(fetchTasks.keys) }
    var idleRefreshIntervalForTesting: TimeInterval { idleRefreshInterval }
    /// Exposed together, so a test can hold the shipped schedule to the shape it
    /// claims rather than to whatever the numbers happen to be: a tick fine
    /// enough to express the busy interval, and a busy interval well inside the
    /// idle one.
    var refreshIntervalForTesting: TimeInterval { refreshInterval }
    var busyRefreshIntervalForTesting: TimeInterval { busyRefreshInterval }
    var onLookIntervalForTesting: TimeInterval { onLookInterval }
    /// Exposed so a test can wait for what a fire-and-forget refresh started,
    /// rather than sleeping for a plausible length of time and hoping.
    func settleForTesting() async {
        await refreshTask?.value
        for task in Array(fetchTasks.values) { await task.value }
    }

    private static func status(for error: Error) -> ProviderStatus {
        switch error {
        case UsageProviderError.needsAuth:
            return .needsAuth
        case UsageProviderError.credentialExpired:
            // Ages the reading rather than discarding it: the number was true
            // when it was taken, and the token will refresh itself in the
            // ordinary course of using the app that owns it.
            return .stale(since: Date())
        case UsageProviderError.rateLimited:
            // Not an error the user can do anything about, and the last good
            // reading is still roughly true, so it reads as staleness.
            return .stale(since: Date())
        case UsageProviderError.signedOutByOwner:
            return .signedOutByOwner
        case UsageProviderError.accessDenied:
            return .accessDenied
        case UsageProviderError.timedOut:
            // Nothing is known about the account, so a remembered reading stays
            // and simply ages. `degraded` handles that; this is only what a
            // provider with nothing to show says.
            return .error("no response")
        case UsageProviderError.nothingMetered(let why):
            return .unsupported(why)
        case UsageProviderError.badResponse(let code):
            return .error("HTTP \(code)")
        case UsageProviderError.apiError(let name):
            // The server's own words. It is the only part of such a failure
            // that says what went wrong — the status is 200 either way.
            return .error(name)
        default:
            return .error((error as NSError).localizedDescription)
        }
    }

    private static func placeholder(_ provider: UsageProvider) -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(
            id: provider.id,
            displayName: provider.displayName,
            glyph: provider.glyph,
            fidelity: .official,
            status: .stale(since: .distantPast),
            windows: [],
            kind: provider.kind
        )
        snapshot.customIconFilename = provider.customIconFilename
        return snapshot
    }
}
