import AppKit
import Foundation

struct PhoneLinkSnapshotBuilder {
    /// The snapshot as the notch draws it right now.
    @MainActor
    static func current(store: UsageStore, fleet: NotchFleet, preferences: Preferences) -> PhoneLinkSnapshot {
        let drawn = AppDelegate.drawn(store.snapshots,
                                      weekly: preferences.weeklyHeadline,
                                      paced: preferences.claudeDailyPaceRing,
                                      fullest: preferences.fullestLimitHeadline,
                                      openCodeRingPeriod: preferences.openCodeRingPeriod)
        return build(
            snapshots: drawn.map { Costs.decorate($0) },
            sessions: fleet.sessions,
            disconnected: store.disconnected,
            order: preferences.providerOrder,
            serverName: PhoneLinkNetwork.getComputerName(),
            serverVersion: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0",
            now: Date(),
            vendorSnapshots: store.snapshots,
            customIcons: customIcons(for: drawn),
            projects: projectBreakdowns(for: drawn),
            showsPace: preferences.showUsagePace,
            ringSettings: ringSettings(preferences)
        )
    }

    @MainActor
    static func ringSettings(_ preferences: Preferences) -> PhoneLinkRingSettings {
        let accent: UInt32?
        if preferences.accentColor == .system {
            accent = NSColor.controlAccentColor.usingColorSpace(.sRGB).map { color in
                let channel = { (value: CGFloat) in UInt32((min(max(value, 0), 1) * 255).rounded()) }
                return channel(color.redComponent) << 16 | channel(color.greenComponent) << 8
                    | channel(color.blueComponent)
            }
        } else {
            accent = UInt32(preferences.accentColor.rawValue, radix: 16)
        }
        return PhoneLinkRingSettings(showsRemaining: preferences.showsRemainingInNotch,
                                     showsReading: preferences.showsNotchReadings,
                                     showsWeeklyReading: preferences.weeklyReading,
                                     weeklyRing: preferences.weeklyRing.rawValue,
                                     weeklyRingDashed: preferences.weeklyRingDashed,
                                     shutRingsWhenSpent: preferences.shutRingsWhenSpent,
                                     watchLimit: preferences.watchLimit,
                                     criticalLimit: preferences.criticalLimit,
                                     colorTransitionStyle: preferences.colorTransitionStyle.rawValue,
                                     accentColor: accent,
                                     busyIndicatorStyle: preferences.busyIndicatorStyle.rawValue,
                                     surfaceStyle: preferences.notchSurfaceStyle.rawValue,
                                     resetTimeFormat: preferences.resetTimeFormat.rawValue)
    }

    @MainActor
    private static func customIcons(for snapshots: [ProviderSnapshot]) -> [String: Data] {
        var result: [String: Data] = [:]
        for snapshot in snapshots {
            if let filename = snapshot.customIconFilename,
               let icon = CustomIconStore.phoneThumbnail(filename: filename) {
                result[snapshot.id] = icon
            }
        }
        return result
    }

    /// The rows each provider's card lists under "what used it", only once
    /// the cost model has finished reading them.
    @MainActor
    private static func projectBreakdowns(for snapshots: [ProviderSnapshot]) -> [String: PhoneLinkSnapshot.ProjectBreakdown] {
        var result: [String: PhoneLinkSnapshot.ProjectBreakdown] = [:]
        for snapshot in snapshots where snapshot.kind != .localRuntime {
            guard let model = CostModels.model(for: snapshot.id), model.state == .ready,
                  let period = model.rowsPeriod else { continue }
            let rows = model.rows.prefix(CostSection.maxRows).compactMap { row -> PhoneLinkSnapshot.ProjectBreakdown.Row? in
                guard row.pct.isFinite else { return nil }
                return .init(name: row.displayName, percent: row.pct,
                             cost: row.cost.flatMap { $0.isFinite ? $0 : nil })
            }
            if !rows.isEmpty {
                result[snapshot.id] = .init(period: period, currency: PriceTable.shared.currency, rows: rows)
            }
        }
        return result
    }

    static func formatISO(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return f.string(from: date)
    }

    static func build(
        snapshots: [ProviderSnapshot],
        sessions: [String: [AgentSession]],
        disconnected: Set<String>,
        order: [String],
        serverName: String,
        serverVersion: String,
        now: Date,
        vendorSnapshots: [ProviderSnapshot] = [],
        customIcons: [String: Data] = [:],
        projects: [String: PhoneLinkSnapshot.ProjectBreakdown] = [:],
        showsPace: Bool = false,
        ringSettings: PhoneLinkRingSettings? = nil
    ) -> PhoneLinkSnapshot {
        let server = PhoneLinkSnapshot.ServerInfo(
            name: serverName,
            version: serverVersion,
            generatedAt: formatISO(now),
            demo: false
        )
        
        var providers: [PhoneLinkSnapshot.Provider] = []
        var orderedSnaps = snapshots
        
        if !order.isEmpty {
            orderedSnaps.sort { a, b in
                let aIndex = order.firstIndex(of: a.providerID) ?? Int.max
                let bIndex = order.firstIndex(of: b.providerID) ?? Int.max
                return aIndex < bIndex
            }
        }
        
        // The rings may lead with another window than the vendor declared;
        // the five-hour and weekly limits are still the vendor's own.
        let vendor = Dictionary(vendorSnapshots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let showsRemaining = ringSettings?.showsRemaining ?? false
        for snap in orderedSnaps {
            if disconnected.contains(snap.providerID) { continue }
            if snap.kind == .localRuntime { continue }
            
            var kindStr = "ok"
            var sinceStr: String? = nil
            var whyStr: String? = nil
            
            switch snap.status {
            case .ok: kindStr = "ok"
            case .stale(let since): 
                kindStr = "stale"
                sinceStr = formatISO(since)
            case .needsAuth, .signedOutByOwner: kindStr = "needsAuth"
            case .accessDenied: kindStr = "accessDenied"
            case .unsupported(let why):
                kindStr = "unsupported"
                whyStr = why
            case .error(let why):
                kindStr = "error"
                whyStr = why
            }
            
            let status = PhoneLinkSnapshot.Status(kind: kindStr, since: sinceStr, why: whyStr)
            
            let windows = snap.windows.map { w in
                let pace = showsPace ? w.usagePace(now: now) : nil
                return PhoneLinkSnapshot.Window(
                    id: w.id,
                    label: w.label,
                    usedFraction: w.usedFraction,
                    remaining: w.remaining,
                    used: w.used,
                    resetsAt: w.resetsAt.map { formatISO($0) },
                    group: w.group,
                    detail: w.detail,
                    usedText: w.usedText,
                    prefersUsedText: w.prefersUsedText ? true : nil,
                    bandOverride: w.bandOverride?.rawValue,
                    summary: w.summary(showingRemaining: showsRemaining),
                    paceSummary: pace?.summary,
                    paceIsDeficit: pace?.isDeficit,
                    paceMarker: showsPace ? w.paceMarkerFraction(now: now, showingRemaining: showsRemaining) : nil
                )
            }
            
            let block = snap.block.map { b in
                PhoneLinkSnapshot.Block(reason: b.reason, resetsAt: b.resetsAt.map { formatISO($0) })
            }
            
            let account = snap.plan.map { PhoneLinkSnapshot.Account(plan: $0, source: "Codenotch") }
            
            let p = PhoneLinkSnapshot.Provider(
                id: snap.id,
                displayName: snap.displayName,
                fidelity: String(describing: snap.fidelity),
                status: status,
                windows: windows,
                headlineId: snap.headlineID,
                block: block,
                account: account,
                glyph: snap.glyph.rawValue,
                customIcon: customIcons[snap.id],
                fiveHourId: (vendor[snap.id] ?? snap).fiveHourWindow?.id,
                weeklyId: snap.weeklyWindow?.id,
                compactWeeklyId: (vendor[snap.id] ?? snap).weeklyLimitWindow?.id,
                weeklyExhausted: snap.block?.isWeeklyExhaustion == true ? true : nil,
                headlineReading: snap.hasReading ? snap.headlineText(showingRemaining: showsRemaining) : nil,
                headlinePace: showsPace ? snap.headline?.paceMarkerFraction(now: now, showingRemaining: showsRemaining) : nil,
                weeklyPace: showsPace ? snap.weeklyLimitWindow?.paceMarkerFraction(now: now, showingRemaining: showsRemaining) : nil,
                resetCredits: snap.availableResetCredits(at: now).map {
                    .init(availableCount: $0.availableCount,
                          nextExpiry: $0.nextExpiry.map { formatISO($0) },
                          checkedAt: $0.checkedAt.map { formatISO($0) })
                },
                tokenHistory: (snap.tokenUsage ?? snap.customUsageHistory?.codexUsage).map {
                    tokenHistory($0, now: now)
                },
                projects: projects[snap.id]
            )
            providers.append(p)
        }
        
        var sessionsOut: [PhoneLinkSnapshot.Session] = []
        for providerId in sessions.keys.sorted() {
            for s in sessions[providerId] ?? [] {
                var stateStr = "idle"
                switch s.state {
                case .busy: stateStr = "busy"
                case .waiting: stateStr = "waiting"
                case .success, .idle: stateStr = "idle"
                }
                
                sessionsOut.append(PhoneLinkSnapshot.Session(
                    id: s.id,
                    name: s.name,
                    detail: s.detail,
                    state: stateStr,
                    waitingFor: s.waitingFor,
                    since: formatISO(s.since),
                    providerId: providerId
                ))
            }
        }
        
        return PhoneLinkSnapshot(server: server, providers: providers, sessions: sessionsOut,
                                 ringSettings: ringSettings)
    }

    private static func tokenHistory(_ usage: CodexTokenUsage, now: Date) -> PhoneLinkSnapshot.TokenHistory {
        let summary = usage.summary
        return .init(lifetime: summary?.lifetimeTokens,
                     peak: summary?.peakDailyTokens,
                     longestTurnSeconds: summary?.longestRunningTurnSeconds.flatMap { $0.isFinite ? $0 : nil },
                     currentStreakDays: summary?.currentStreakDays,
                     longestStreakDays: summary?.longestStreakDays,
                     today: usage.usageToday(now: now),
                     days: usage.last30Days(now: now).map { .init(date: $0.startDate, tokens: $0.tokens) })
    }
}
