import Darwin
import Foundation

/// Local state persisted at ~/.config/howmanyusage/state.json:
/// - last known resetAt per quota window (to detect resets)
/// - 7-day usage snapshots (history-based recovery, pace forecast, and short-window spike detection)
/// - provider data cache, today-work stats
struct UsageSnapshot: Codable, Sendable {
    let ts: Date
    var codexWeekly: Double?
    var codexWeeklyReset: String?
    var codex5h: Double? = nil
    var codex5hReset: String? = nil
    let claudeWeekly: Double?
    let claudeWeeklyReset: String?
    let claude5h: Double?
    let claude5hReset: String?
    var antigravityWeekly: Double? = nil
    var antigravityWeeklyReset: String? = nil
    var antigravity5h: Double? = nil
    var antigravity5hReset: String? = nil
    let dsBalance: Double?
    var dsBalanceCurrency: String? = nil
    let dsTodayTokens: Int?
    var colabBalance: Double? = nil
}

/// Last whole-window API-equivalent value and its preceding-window anchor.
/// The anchor keeps the display stable just after a quota reset, when an
/// integer 1% usage reading makes a direct cost/percent estimate very noisy.
struct QuotaValueEstimate: Codable {
    var resetEpoch: Double?
    var observedPercent: Double?
    var monthlyUSD: Double
    var previousMonthlyUSD: Double?
    /// Last value computed from a window this machine actually explains (no material
    /// cloud consumption). A cloud-heavy window must not overwrite it — otherwise the
    /// displayed multiple silently collapses toward 1×.
    var cleanMonthlyUSD: Double?

    static func isResetDrop(from old: Double, to new: Double) -> Bool {
        old.isFinite && new.isFinite && old - new >= 20 && new <= 20
    }

    static func updated(
        _ existing: Self?, resetEpoch: Double?, observedPercent: Double?, rawMonthlyUSD: Double?,
        isDiluted: Bool = false
    ) -> Self? {
        let raw = rawMonthlyUSD.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let pct = observedPercent.flatMap { $0.isFinite && (0...100).contains($0) ? $0 : nil }
        guard var value = existing else {
            guard let raw, !isDiluted else { return nil }
            return Self(resetEpoch: resetEpoch, observedPercent: pct,
                        monthlyUSD: raw, previousMonthlyUSD: nil, cleanMonthlyUSD: raw)
        }
        let resetChanged = value.resetEpoch.flatMap { old in
            resetEpoch.map { abs(old - $0) >= 300 }
        } ?? false
        let sharpDrop = value.observedPercent.flatMap { old in
            pct.map { isResetDrop(from: old, to: $0) }
        } ?? false
        if resetChanged || sharpDrop {
            value.previousMonthlyUSD = value.monthlyUSD
            value.resetEpoch = resetEpoch
        } else if let resetEpoch {
            value.resetEpoch = resetEpoch
        }
        if let pct { value.observedPercent = pct }
        if let raw {
            if let anchor = value.previousMonthlyUSD, let pct {
                let weight = min(1, pct / 20)
                value.monthlyUSD = anchor * (1 - weight) + raw * weight
            } else {
                value.monthlyUSD = raw
            }
            // Only an undiluted window may refresh the local-mix anchor.
            if !isDiluted { value.cleanMonthlyUSD = value.monthlyUSD }
        }
        return value
    }
}

// Lenient decode (extension keeps the memberwise init): a snapshot written by
// an older binary must never fail the whole history array — Swift's synthesized
// decoding ignores property defaults, so any newly added non-optional field
// would otherwise throw keyNotFound on old entries and drop every snapshot.
extension UsageSnapshot {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        codexWeekly = try c.decodeIfPresent(Double.self, forKey: .codexWeekly)
        codexWeeklyReset = try c.decodeIfPresent(String.self, forKey: .codexWeeklyReset)
        codex5h = try c.decodeIfPresent(Double.self, forKey: .codex5h)
        codex5hReset = try c.decodeIfPresent(String.self, forKey: .codex5hReset)
        claudeWeekly = try c.decodeIfPresent(Double.self, forKey: .claudeWeekly)
        claudeWeeklyReset = try c.decodeIfPresent(String.self, forKey: .claudeWeeklyReset)
        claude5h = try c.decodeIfPresent(Double.self, forKey: .claude5h)
        claude5hReset = try c.decodeIfPresent(String.self, forKey: .claude5hReset)
        antigravityWeekly = try c.decodeIfPresent(Double.self, forKey: .antigravityWeekly)
        antigravityWeeklyReset = try c.decodeIfPresent(String.self, forKey: .antigravityWeeklyReset)
        antigravity5h = try c.decodeIfPresent(Double.self, forKey: .antigravity5h)
        antigravity5hReset = try c.decodeIfPresent(String.self, forKey: .antigravity5hReset)
        dsBalance = try c.decodeIfPresent(Double.self, forKey: .dsBalance)
        dsBalanceCurrency = try c.decodeIfPresent(String.self, forKey: .dsBalanceCurrency)
        dsTodayTokens = try c.decodeIfPresent(Int.self, forKey: .dsTodayTokens)
        colabBalance = try c.decodeIfPresent(Double.self, forKey: .colabBalance)
    }
}

/// A malformed snapshot must not erase every other provider's seven-day history.
/// Decode each element through its own decoder so a failed entry still advances
/// the array cursor; retain the original state file before saving a repaired one.
struct SnapshotHistory: Decodable {
    private struct Entry: Decodable {
        let snapshot: UsageSnapshot?
        init(from decoder: Decoder) throws {
            snapshot = try? UsageSnapshot(from: decoder)
        }
    }
    let snapshots: [UsageSnapshot]
    let discardedEntries: Bool

    init(from decoder: Decoder) throws {
        let entries = try [Entry](from: decoder)
        snapshots = entries.compactMap(\.snapshot)
        discardedEntries = snapshots.count != entries.count
    }
}

struct StateStore {
    private struct State: Codable {
        var lastResetAt: [String: String] = [:]
        var history: [UsageSnapshot] = []
        var providerCache: [String: ProviderResult] = [:]
        var todayStats: TodayStats?
        var todayStatsSavedAt: Date?
        var todayStatsSource: String?
        var quotaValueEstimates: [String: QuotaValueEstimate] = [:]
        /// Server-side Codex usage attribution (cloud vs local tokens, per-conversation
        /// quota shares). Undocumented endpoints: cached so a failed fetch degrades to
        /// the previous snapshot instead of blanking the section.
        var codexServerUsage: CodexServerUsage.Snapshot?
        var codexServerUsageSavedAt: Date?
        /// Schema marker for `QuotaValueEstimate.cleanMonthlyUSD`.
        var cleanAnchorVersion: String?
        var codexWeeklyMigrationVersion: String?
        var antigravityGeminiQuota = true
        var repairedHistory = false

        init() {}

        enum CodingKeys: String, CodingKey {
            case lastResetAt, history, providerCache
            case todayStats, todayStatsSavedAt, todayStatsSource, quotaValueEstimates
            case codexServerUsage, codexServerUsageSavedAt, cleanAnchorVersion
            case antigravityGeminiQuota, codexWeeklyMigrationVersion
        }

        // Field-isolated decode: one cache field written in an older shape (a
        // binary built before a struct change) must not fail the whole file and
        // silently wipe quota history — that is how the today-marker baseline
        // was lost on 2026-08-31.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            lastResetAt = (try? c.decode([String: String].self, forKey: .lastResetAt)) ?? [:]
            let decodedHistory = try? c.decode(SnapshotHistory.self, forKey: .history)
            history = decodedHistory?.snapshots ?? []
            repairedHistory = decodedHistory?.discardedEntries == true
                || (c.contains(.history) && decodedHistory == nil)
            providerCache = (try? c.decode([String: ProviderResult].self, forKey: .providerCache)) ?? [:]
            todayStats = (try? c.decodeIfPresent(TodayStats.self, forKey: .todayStats)) ?? nil
            todayStatsSavedAt = (try? c.decodeIfPresent(Date.self, forKey: .todayStatsSavedAt)) ?? nil
            todayStatsSource = (try? c.decodeIfPresent(String.self, forKey: .todayStatsSource)) ?? nil
            quotaValueEstimates = (try? c.decode([String: QuotaValueEstimate].self, forKey: .quotaValueEstimates)) ?? [:]
            codexServerUsage = (try? c.decodeIfPresent(CodexServerUsage.Snapshot.self, forKey: .codexServerUsage)) ?? nil
            codexServerUsageSavedAt = (try? c.decodeIfPresent(Date.self, forKey: .codexServerUsageSavedAt)) ?? nil
            cleanAnchorVersion = (try? c.decodeIfPresent(String.self, forKey: .cleanAnchorVersion)) ?? nil
            codexWeeklyMigrationVersion = (try? c.decodeIfPresent(String.self, forKey: .codexWeeklyMigrationVersion)) ?? nil
            antigravityGeminiQuota = (try? c.decode(Bool.self, forKey: .antigravityGeminiQuota)) ?? false
        }
    }

    private struct FileIdentity: Equatable {
        let inode: UInt64
        let modifiedAt: Date
        let size: UInt64

        static func read(at url: URL) throws -> Self? {
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return nil
            }
            guard let inode = attributes[.systemFileNumber] as? NSNumber,
                  let modifiedAt = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else {
                throw CocoaError(.fileReadUnknown)
            }
            return Self(inode: inode.uint64Value, modifiedAt: modifiedAt, size: size.uint64Value)
        }
    }

    private final class Scope: @unchecked Sendable {
        let url: URL
        let lock = NSLock()
        var cache: (identity: FileIdentity?, state: State)?
        let pendingWrites = DispatchGroup()
        var shuttingDown = false

        init(url: URL) { self.url = url }
    }

    @TaskLocal private static var customScope: Scope?
    private static let defaultScope = Scope(url: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/howmanyusage/state.json"))
    private static var scope: Scope { customScope ?? defaultScope }
    private static let writeQueueKey = DispatchSpecificKey<Bool>()
    private static let writeQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.local.howmanyusage.statestore", qos: .utility)
        queue.setSpecific(key: writeQueueKey, value: true)
        return queue
    }()
    // Version changes when model prices or window accounting change, so an
    // installed upgrade never displays a value calculated by the old binary.
    private static let todayStatsSourceID = "today-stats.raw-scan.v14"
    /// Bumped when the meaning of `QuotaValueEstimate.cleanMonthlyUSD` changes. Builds
    /// that wrote the anchor without the cloud-dilution guard must not be trusted.
    private static let cleanAnchorVersionID = "codex-clean-anchor.v2"
    private static let codexWeeklyMigrationVersionID = "codex-weekly-seconds.v1"

    static func withCustomURL<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        try $customScope.withValue(Scope(url: url), operation: body)
    }

    static func withCustomURL<T>(_ url: URL, _ body: () async throws -> T) async rethrows -> T {
        try await $customScope.withValue(Scope(url: url), operation: body)
    }

    static func readInBackground<T: Sendable>(_ read: @escaping @Sendable () -> T) async -> T {
        let custom = customScope
        return await Task.detached(priority: .utility) {
            $customScope.withValue(custom, operation: read)
        }.value
    }

    private static func withLockedState<T>(
        _ fallback: T, readOnly: Bool = false, _ body: (inout State) -> (value: T, changed: Bool)
    ) -> T {
        let scope = self.scope
        let url = scope.url
        let nonBlocking = readOnly && Thread.isMainThread

        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return fallback }
            defer { close(fd) }
            func acquire(_ mode: Int32) -> Bool {
                while flock(fd, nonBlocking ? mode | LOCK_NB : mode) != 0 {
                    if errno != EINTR { return false }
                }
                return true
            }
            guard acquire(readOnly ? LOCK_SH : LOCK_EX) else {
                guard nonBlocking, errno == EWOULDBLOCK,
                      var state = scope.lock.withLock({ scope.cache?.state }) else { return fallback }
                return body(&state).value
            }
            func currentState(persistRepairs: Bool) throws -> (FileIdentity?, State, Bool) {
                // The lock file remains stable when atomic replacement changes the state file's inode.
                let identity = try FileIdentity.read(at: url)
                if let cached = scope.lock.withLock({ scope.cache }), cached.identity == identity {
                    return (identity, cached.state, false)
                }
                let (state, changed) = try loadState(at: url, exists: identity != nil, persistRepairs: persistRepairs)
                return (identity, state, changed)
            }
            var (identity, state, migrated) = try currentState(persistRepairs: !readOnly)
            if readOnly && migrated {
                // Re-read under an exclusive lock before persisting repairs. Another process may win the lock first.
                guard flock(fd, LOCK_UN) == 0, acquire(LOCK_EX) else { return body(&state).value }
                (identity, state, migrated) = try currentState(persistRepairs: true)
            }

            let result = body(&state)
            if result.changed || migrated {
                do {
                    try JSONEncoder().encode(state).write(to: url, options: [.atomic])
                } catch {
                    return result.changed ? fallback : result.value
                }
                let savedIdentity = try? FileIdentity.read(at: url)
                scope.lock.withLock { scope.cache = savedIdentity.map { ($0, state) } }
            } else {
                scope.lock.withLock { scope.cache = (identity, state) }
            }
            return result.value
        } catch {
            return fallback
        }
    }

    private static func writeInOrder<T>(_ write: () -> T) -> T {
        // A synchronous write must follow any writes already queued by this process.
        if DispatchQueue.getSpecific(key: writeQueueKey) == true { return write() }
        let custom = customScope
        let scope = self.scope
        scope.lock.withLock { scope.pendingWrites.enter() }
        return writeQueue.sync {
            defer { scope.pendingWrites.leave() }
            return $customScope.withValue(custom, operation: write)
        }
    }

    @discardableResult
    private static func enqueueWrite(_ write: @escaping () -> Void) -> Bool {
        let custom = customScope
        let scope = self.scope
        return scope.lock.withLock {
            guard !scope.shuttingDown else { return false }
            scope.pendingWrites.enter()
            writeQueue.async {
                defer { scope.pendingWrites.leave() }
                $customScope.withValue(custom, operation: write)
            }
            return true
        }
    }

    /// Seals async submissions and reports whether termination must wait for pending writes.
    /// When there are pending writes, completion runs on the main thread even if the deadline expires.
    @discardableResult
    static func beginShutdownAndDrain(timeout: TimeInterval = 3, completion: @escaping () -> Void) -> Bool {
        let scope = self.scope
        let hasPending = scope.lock.withLock {
            scope.shuttingDown = true
            return scope.pendingWrites.wait(timeout: .now()) == .timedOut
        }
        guard hasPending else { return false }
        let deadline = DispatchTime.now() + timeout
        DispatchQueue.global(qos: .utility).async {
            _ = scope.pendingWrites.wait(timeout: deadline)
            DispatchQueue.main.async { completion() }
        }
        return true
    }

    private static func loadState(at url: URL, exists: Bool, persistRepairs: Bool) throws -> (State, Bool) {
        let data = exists ? try Data(contentsOf: url) : nil
        let decoded = data.flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        var state = decoded ?? State()
        if persistRepairs, let data, state.repairedHistory || (decoded == nil && !data.isEmpty) {
            // Keep the original if any history entries or the entire file were unreadable.
            try data.write(to: url.appendingPathExtension("bak"), options: [.atomic])
        }
        var changed = state.repairedHistory
        state.repairedHistory = false
        if state.todayStatsSource != todayStatsSourceID && !state.quotaValueEstimates.isEmpty {
            state.quotaValueEstimates = [:]
            changed = true
        }

        // The local-mix anchor may only be written by an undiluted window. Earlier builds
        // of this feature seeded it from a diluted window, so drop those values once.
        if state.cleanAnchorVersion != cleanAnchorVersionID {
            for (id, var estimate) in state.quotaValueEstimates where estimate.cleanMonthlyUSD != nil {
                estimate.cleanMonthlyUSD = nil
                state.quotaValueEstimates[id] = estimate
            }
            // A Codex estimate recorded while the weekly quota was consumed mostly
            // off-machine carries no information about this machine's rate — every field
            // of it (including the reset anchor) is diluted, so start that entry over.
            // The row shows "estimating" until an undiluted window completes.
            let usedPercent = state.providerCache["codex"]?.weekly?.usedPercent
            if state.codexServerUsage?.isDiluted(usedPercent: usedPercent) == true {
                state.quotaValueEstimates.removeValue(forKey: "codex")
            }
            state.cleanAnchorVersion = cleanAnchorVersionID
            changed = true
        }
        // Drop caches and reset markers for the retired Kimi provider.
        let hadRetiredCache = state.providerCache.removeValue(forKey: "kimi") != nil
        let previousWindowCount = state.lastResetAt.count
        state.lastResetAt = state.lastResetAt.filter { !$0.key.hasPrefix("kimi.") }
        changed = changed || hadRetiredCache || state.lastResetAt.count != previousWindowCount
        let now = Date()
        if state.codexWeeklyMigrationVersion != codexWeeklyMigrationVersionID {
            if repairCodexWeekly(in: &state), persistRepairs, let data {
                let backup = url.appendingPathExtension("pre-codex-weekly-migration.bak")
                if !FileManager.default.fileExists(atPath: backup.path) {
                    try data.write(to: backup, options: [.atomic])
                }
            }
            state.codexWeeklyMigrationVersion = codexWeeklyMigrationVersionID
            changed = true
        }
        let previousHistoryCount = state.history.count
        trimHistory(&state, now: now)
        changed = changed || state.history.count != previousHistoryCount
        if !state.antigravityGeminiQuota {
            // Older samples could come from either model group, with no group ID recorded.
            state.providerCache.removeValue(forKey: "antigravity")
            state.lastResetAt.removeValue(forKey: "antigravity.weekly")
            state.lastResetAt.removeValue(forKey: "antigravity.fiveHour")
            for index in state.history.indices {
                state.history[index].antigravityWeekly = nil
                state.history[index].antigravityWeeklyReset = nil
                state.history[index].antigravity5h = nil
                state.history[index].antigravity5hReset = nil
            }
            state.todayStats?.antigravityWindowStart = nil
            state.todayStats?.antigravityWindowTokens = nil
            state.todayStats?.antigravityWindowCostUSD = nil
            state.antigravityGeminiQuota = true
            changed = true
        }
        return (state, exists && changed)
    }

    /// Reclassify Codex snapshots that were mistakenly stored under `codex5h` when
    /// `limit_window_seconds` was missing from duration parsing and `< 12h` remained
    /// on a known weekly reset window.
    static func repairMisclassifiedCodexWeekly(_ history: [UsageSnapshot]) -> (snapshots: [UsageSnapshot], changed: Bool) {
        repairMisclassifiedCodexWeekly(history, weeklySamples: weeklySamples(in: history))
    }

    private struct WeeklySample {
        let ts: Date
        let reset: Double
        let percent: Double
    }

    private static func weeklySamples(in history: [UsageSnapshot]) -> [WeeklySample] {
        history.compactMap { row -> WeeklySample? in
            guard let percent = UsageNumbers.percent(row.codexWeekly),
                  let reset = row.codexWeeklyReset.flatMap(Double.init), reset.isFinite else { return nil }
            return WeeklySample(ts: row.ts, reset: reset, percent: percent)
        }.sorted { $0.ts < $1.ts }
    }

    private static func lastWeeklySample(before ts: Date, reset: Double, in samples: [WeeklySample]) -> WeeklySample? {
        samples.last { $0.ts < ts && abs($0.reset - reset) < 300 }
    }

    private static func repairMisclassifiedCodexWeekly(
        _ history: [UsageSnapshot], weeklySamples: [WeeklySample]
    ) -> (snapshots: [UsageSnapshot], changed: Bool) {
        guard !weeklySamples.isEmpty else { return (history, false) }

        var snapshots = history
        var changed = false
        for (index, row) in history.enumerated() {
            guard row.codexWeekly == nil, row.codexWeeklyReset == nil,
                  let pct = UsageNumbers.percent(row.codex5h),
                  let reset = row.codex5hReset, let resetEpoch = Double(reset),
                  resetEpoch.isFinite else { continue }
            let remaining = resetEpoch - row.ts.timeIntervalSince1970
            guard (-300...(12 * 3600 + 300)).contains(remaining),
                  followsWeeklyUsage(pct, at: row.ts, reset: resetEpoch, samples: weeklySamples) else { continue }
            if let later = weeklySamples.first(where: { $0.ts > row.ts && abs($0.reset - resetEpoch) < 300 }) {
                guard pct <= later.percent + 0.5 else { continue }
            } else {
                guard remaining > 5 * 3600 + 300 else { continue }
            }
            snapshots[index].codexWeekly = pct
            snapshots[index].codexWeeklyReset = reset
            snapshots[index].codex5h = nil
            snapshots[index].codex5hReset = nil
            changed = true
        }
        return (snapshots, changed)
    }

    private static func repairCodexWeekly(in state: inout State) -> Bool {
        let originalHistory = state.history
        let samples = weeklySamples(in: originalHistory)
        let repaired = repairMisclassifiedCodexWeekly(originalHistory, weeklySamples: samples)
        guard repaired.changed else { return false }
        state.history = repaired.snapshots

        // A newer five-hour observation with this reset may be genuine. Match the latest original row
        // and require that specific row to have passed the history migration.
        func confirmedMigration(matching reset: Double) -> Int? {
            let latest = originalHistory.indices.filter { index in
                let row = originalHistory[index]
                guard row.codex5h != nil, let rowReset = row.codex5hReset.flatMap(Double.init) else { return false }
                return abs(rowReset - reset) < 300
            }.max { originalHistory[$0].ts < originalHistory[$1].ts }
            guard let latest, repaired.snapshots[latest].codex5h == nil else { return nil }
            return latest
        }

        let cached = state.providerCache["codex"]
        let cachedReset = cached?.fiveHour?.resetAt?.timeIntervalSince1970
        var migratedCacheIndex: Int?
        if let cached, cached.weekly == nil, let fiveHour = cached.fiveHour, let reset = cachedReset,
           let index = confirmedMigration(matching: reset), let percent = fiveHour.validUsedPercent,
           let migratedPercent = repaired.snapshots[index].codexWeekly,
           let migratedReset = originalHistory[index].codex5hReset.flatMap(Double.init) {
            let later = samples.first { $0.ts > originalHistory[index].ts && abs($0.reset - migratedReset) < 300 }
            let upperBound = max(migratedPercent, later?.percent ?? migratedPercent)
            if percent >= migratedPercent - 0.5, percent <= upperBound + 0.5 {
                state.providerCache["codex"] = ProviderResult(
                    id: cached.id, name: cached.name, plan: cached.plan,
                    weekly: RateWindow(
                        kind: "weekly", usedPercent: fiveHour.usedPercent, used: fiveHour.used,
                        limit: fiveHour.limit, remaining: fiveHour.remaining, resetAt: fiveHour.resetAt,
                        resetsInSeconds: fiveHour.resetsInSeconds
                    ),
                    fiveHour: nil, balance: cached.balance, todayUsage: cached.todayUsage, error: cached.error,
                    stale: cached.stale, skipped: cached.skipped
                )
                migratedCacheIndex = index
            }
        }
        if state.lastResetAt["codex.weekly"] == nil, let baseline = state.lastResetAt["codex.fiveHour"],
           let reset = Double(baseline), let index = confirmedMigration(matching: reset) {
            let matchingCache = cachedReset.map { abs($0 - reset) < 300 } ?? false
            if !matchingCache || migratedCacheIndex == index {
                state.lastResetAt["codex.weekly"] = baseline
                state.lastResetAt.removeValue(forKey: "codex.fiveHour")
            }
        }
        return true
    }

    private static func followsWeeklyUsage(_ percent: Double?, at ts: Date, reset: Double, samples: [WeeklySample]) -> Bool {
        guard let percent, let earlier = lastWeeklySample(before: ts, reset: reset, in: samples) else { return false }
        return percent >= earlier.percent - 0.5
    }

    // MARK: - Reset detection (green dot)

    /// Returns true if any window reset since the last refresh, and records the new baselines.
    static func updateWindows(_ windows: [String: String], merge: Bool = false) -> Bool {
        commitRefresh(providerCaches: [], windows: windows, snapshot: nil, mergeWindows: merge)
    }

    private static func recordWindows(_ windows: [String: String], in state: inout State, merge: Bool) -> Bool {
        // Claude's resets_at carries ~1s of floating noise (recomputed per request),
        // so compare with tolerance: differences < 5 min mean "same window".
        // A real reset shifts the window by 5h or 7d, far beyond the tolerance.
        let dot = windows.contains { key, resetAt in
            guard let previous = state.lastResetAt[key].flatMap(Double.init),
                  let current = Double(resetAt) else { return false }
            return abs(previous - current) >= 300
        }
        if merge {
            state.lastResetAt.merge(windows) { _, current in current }
        } else {
            state.lastResetAt = windows
        }
        return dot
    }

    /// Saves the entire refresh in one transaction and returns the reset dot.
    static func commitRefresh(
        providerCaches: [ProviderResult], windows: [String: String], snapshot: UsageSnapshot?, mergeWindows: Bool = true
    ) -> Bool {
        writeInOrder {
            withLockedState(false) { state in
                for provider in providerCaches { state.providerCache[provider.id] = provider }
                let dot = recordWindows(windows, in: &state, merge: mergeWindows)
                if let snapshot {
                    state.history.append(snapshot)
                    trimHistory(&state, now: Date())
                }
                return (dot, true)
            }
        }
    }

    /// Completion receives the reset dot on the write queue, or false immediately after shutdown starts.
    static func commitRefreshAsync(
        providerCaches: [ProviderResult], windows: [String: String], snapshot: UsageSnapshot?, mergeWindows: Bool = true,
        completion: ((Bool) -> Void)? = nil
    ) {
        let accepted = enqueueWrite {
            let dot = commitRefresh(providerCaches: providerCaches, windows: windows, snapshot: snapshot,
                                    mergeWindows: mergeWindows)
            completion?(dot)
        }
        if !accepted { completion?(false) }
    }

    // MARK: - History

    private static func trimHistory(_ state: inout State, now: Date) {
        let cutoff = now.addingTimeInterval(-7 * 86_400)
        state.history = state.history.filter { $0.ts >= cutoff }
    }

    static func appendSnapshot(_ snapshot: UsageSnapshot) {
        _ = commitRefresh(providerCaches: [], windows: [:], snapshot: snapshot)
    }

    static func history() -> [UsageSnapshot] {
        withLockedState([], readOnly: true) { ($0.history, false) }
    }

    /// Blend the previous window's value with the new window's raw estimate.
    /// Returns nil only when no usable current or historical estimate exists.
    static func monthlyQuotaValue(
        id: String, resetAt: Date?, observedPercent: Double?, rawMonthlyUSD: Double?
    ) -> Double? {
        writeInOrder {
            withLockedState(nil) { state in
                guard let value = QuotaValueEstimate.updated(
                    state.quotaValueEstimates[id], resetEpoch: resetAt?.timeIntervalSince1970,
                    observedPercent: observedPercent, rawMonthlyUSD: rawMonthlyUSD
                ) else { return (nil, false) }
                state.quotaValueEstimates[id] = value
                return (value.monthlyUSD, true)
            }
        }
    }

    // MARK: - Provider data cache (persisted, survives restarts)

    static func loadProviderCache() -> [String: ProviderResult] {
        withLockedState([:], readOnly: true) { ($0.providerCache, false) }
    }

    static func saveProviderCache(_ p: ProviderResult) {
        _ = commitRefresh(providerCaches: [p], windows: [:], snapshot: nil)
    }

    static func saveProviderCacheAsync(_ p: ProviderResult) {
        enqueueWrite { saveProviderCache(p) }
    }

    // MARK: - Today-work stats cache (persisted: shown instantly while the rescan runs)

    static func loadTodayStats() -> TodayStats? {
        withLockedState(nil, readOnly: true) { state in
            (state.todayStatsSource == todayStatsSourceID ? state.todayStats : nil, false)
        }
    }

    static func saveTodayStats(_ stats: TodayStats) {
        writeInOrder {
            withLockedState(()) { state in
                state.todayStats = stats
                state.todayStatsSavedAt = Date()
                state.todayStatsSource = todayStatsSourceID
                return ((), true)
            }
        }
    }

    // MARK: - Server-side Codex usage attribution

    /// Compatibility accessor: only the supplied current-window estimate is admissible.
    /// No persisted prior-window value is read or written.
    static func codexQuotaValue(
        resetAt: Date?, observedPercent: Double?, rawMonthlyUSD: Double?, isDiluted: Bool
    ) -> (monthly: Double, isPrior: Bool)? {
        // A previous-window anchor must not leak pre-reset consumption into this estimate.
        guard let rawMonthlyUSD, rawMonthlyUSD.isFinite, rawMonthlyUSD > 0 else { return nil }
        return (rawMonthlyUSD, false)
    }

    /// Last successfully fetched server attribution, regardless of age — the menu
    /// prefers a stale split (with its timestamp) over showing nothing.
    static func loadCodexServerUsage() -> CodexServerUsage.Snapshot? {
        withLockedState(nil, readOnly: true) { ($0.codexServerUsage, false) }
    }

    static func saveCodexServerUsage(_ snapshot: CodexServerUsage.Snapshot) {
        writeInOrder {
            withLockedState(()) { state in
                state.codexServerUsage = snapshot
                state.codexServerUsageSavedAt = Date()
                return ((), true)
            }
        }
    }

    static func saveCodexServerUsageAsync(_ snapshot: CodexServerUsage.Snapshot) {
        enqueueWrite { saveCodexServerUsage(snapshot) }
    }

}
