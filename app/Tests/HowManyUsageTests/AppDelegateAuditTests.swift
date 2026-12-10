import Darwin
import Foundation
import Testing
@testable import HowManyUsage

@MainActor
struct AppDelegateAuditTests {
    private struct SavedHistory: Decodable {
        let history: [UsageSnapshot]
    }

    @Test func manualRefreshDuringBackoffPreservesTheDisplayedFailure() throws {
        let now = date("2026-11-17T12:00:00Z")
        let successes = [
            provider("codex", plan: "pro 5x", weekly: window(80, reset: now)),
            provider("claude", plan: "max 5x", weekly: window(80, reset: now)),
        ]
        let failures = [
            provider("codex", error: "HTTP 429: rate_limit"),
            provider("claude", error: "Claude quota credential is no longer valid"),
        ]

        for (success, failure) in zip(successes, failures) {
            let initial = merge(success, now: now)
            let cached = try #require(initial.freshCache)
            #expect(!initial.displayed.stale)

            let failed = merge(failure, cached: cached, previous: initial.displayed, now: now)
            #expect(failed.freshCache == nil)
            let manualSkip = RefreshSchedule.shouldSkip(
                next: now.addingTimeInterval(60), now: now, force: true, lastSucceeded: false
            )
            #expect(manualSkip)
            var placeholder = provider(success.id)
            // Providers may signal a skip either through the schedule or on the result itself.
            placeholder.skipped = success.id == "claude"
            let duringBackoff = merge(
                placeholder, skipped: success.id == "codex" && manualSkip, cached: cached,
                previous: failed.displayed, now: now
            )
            #expect(duringBackoff.freshCache == nil)
            if success.id == "claude" {
                #expect(duringBackoff.displayed.error == failure.error)
                #expect(!duringBackoff.displayed.stale)
            } else {
                #expect(duringBackoff.displayed.stale)
                #expect(duringBackoff.displayed.weekly?.usedPercent == 80)
            }
        }

        let cached = successes[0]
        #expect(merge(provider("codex"), skipped: true, cached: cached, now: now).displayed.stale)
        #expect(!merge(provider("codex"), skipped: true, cached: cached, lastSucceeded: true, now: now).displayed.stale)
        let coldFailure = merge(failures[0], now: now)
        let coldSkip = merge(provider("codex"), skipped: true, previous: coldFailure.displayed, now: now)
        #expect(coldSkip.displayed.stale)
        #expect(coldSkip.displayed.weekly == nil)
        #expect(coldFailure.freshCache == nil)
        #expect(coldSkip.freshCache == nil)
        #expect(merge(provider("codex"), cached: cached, now: now).freshCache == nil)
        let emptyWindow = RateWindow(kind: "weekly", usedPercent: nil, used: nil, limit: nil,
                                     remaining: nil, resetAt: nil, resetsInSeconds: nil)
        #expect(merge(provider("codex", weekly: emptyWindow), cached: cached, now: now).freshCache == nil)
        #expect(merge(provider("deepseek"), cached: provider("deepseek", usage: usage(day: "2026-11-17", cost: 2)),
                      now: now).freshCache == nil)
    }

    @Test func refreshHistoryUsesOnlyFreshQuotaAndBalanceObservations() throws {
        let now = date("2026-11-17T12:00:00Z")
        var skipped = provider("codex", weekly: window(80, reset: now))
        skipped.skipped = true
        var stale = provider("claude", weekly: window(70, reset: now))
        stale.stale = true
        let failure = provider("colab", error: "HTTP 429")
        let empty = provider("deepseek", usage: .init(
            inputTokens: 0, outputTokens: 0, totalTokens: 0, cost: 0, currency: "CNY"
        ))
        #expect(merge(empty, now: now).freshCache == nil)
        let withoutFresh = AppDelegate.refreshStateInputs([skipped, stale, failure, empty])
        #expect(withoutFresh.providerCaches.isEmpty)
        #expect(withoutFresh.windows.isEmpty)
        #expect(withoutFresh.snapshot == nil)

        let fresh = provider("deepseek", balance: balance(75, currency: "USD"))
        let inputs = AppDelegate.refreshStateInputs([skipped, stale, failure, fresh])
        #expect(inputs.providerCaches.map(\.id) == ["deepseek"])
        let snapshot = try #require(inputs.snapshot)
        #expect(inputs.windows.isEmpty)
        #expect(snapshot.codexWeekly == nil)
        #expect(snapshot.claudeWeekly == nil)
        #expect(snapshot.colabBalance == nil)
        #expect(snapshot.dsBalance == 75)
        #expect(snapshot.dsBalanceCurrency == "USD")
    }

    @Test func delayedDeepSeekScanUsesOnlyTheCurrentGenerationAndBalance() throws {
        let now = date("2026-11-17T12:00:00Z")
        let local = usage(day: "2026-11-17", cost: 2)
        let original = provider("deepseek", balance: balance(100))
        let newBalance = provider("deepseek", balance: balance(85))
        let history = [sample(at: now.addingTimeInterval(-60), balance: original.balance?.total)]

        #expect(AppDelegate.mergeDeepSeekLocalUsage(
            local, into: newBalance, scannedGeneration: 1, liveGeneration: 2, now: now, history: history
        ) == nil)
        var stale = original
        stale.stale = true
        let staleEnriched = try #require(AppDelegate.mergeDeepSeekLocalUsage(
            local, into: stale, scannedGeneration: 2, liveGeneration: 2, now: now, history: history
        ))
        #expect(staleEnriched.stale && staleEnriched.balance?.total == 100)
        #expect(staleEnriched.todayUsage?.cost == local.cost)

        let enriched = try #require(AppDelegate.mergeDeepSeekLocalUsage(
            local, into: newBalance, scannedGeneration: 2, liveGeneration: 2, now: now, history: history
        ))
        #expect(enriched.balance?.total == 85)
        #expect(enriched.todayUsage?.inputTokens == local.inputTokens)
        #expect(enriched.todayUsage?.outputTokens == local.outputTokens)
        #expect(enriched.todayUsage?.totalTokens == local.totalTokens)
        #expect(enriched.todayUsage?.cost == 15)
        #expect(enriched.todayUsage?.costIsLowerBound == true)
    }

    @Test func deepSeekFailureWithoutCacheDisplaysLocalUsageWithoutSavingABalance() async throws {
        let home = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent("state.json")
        try await StateStore.withCustomURL(url) {
            let sessions = home.appendingPathComponent(".pi/agent/sessions/fixture")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let now = Date()
            let timestamp = ISO8601DateFormatter().string(from: now)
            let log = """
            {"timestamp":"\(timestamp)","message":{"provider":"deepseek","usage":{"input":100,"output":50,"totalTokens":150,"cost":{"total":0.5}}}}
            """
            try Data(log.utf8).write(to: sessions.appendingPathComponent("session.jsonl"))

            let failure = provider("deepseek", error: "HTTP 429")
            let delegate = AppDelegate()
            delegate.report = [merge(failure, now: now).displayed]
            await delegate.refreshDeepSeekLocalMetadataIfNeeded(home: home)

            let displayed = try #require(delegate.report.first)
            #expect(displayed.error == failure.error)
            #expect(displayed.stale)
            #expect(displayed.balance == nil)
            #expect(displayed.todayUsage?.totalTokens == 150)
            #expect(displayed.todayUsage?.cost == 3.6)
            delegate.popoverModel.update(report: [displayed], updatedAt: now, deltas: [:], snapshots: [], now: now)
            #expect(delegate.popoverModel.providers.first?.todayText == displayed.todayUsage.map { Render.todayUsageText($0) })
            #expect(merge(failure, previous: displayed, now: now).displayed.todayUsage?.totalTokens == 150)
            #expect(delegate.beginTermination { _ in } == .terminateNow)
            #expect(StateStore.loadProviderCache().isEmpty)
            #expect(StateStore.history().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func terminationWaitsForQueuedSnapshotAndRejectsNewWrites() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        try await StateStore.withCustomURL(url) {
            let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            let snapshot = sample(at: Date(), balance: 42)
            StateStore.commitRefreshAsync(providerCaches: [], windows: [:], snapshot: snapshot)

            let delegate = AppDelegate()
            var response: Bool?
            let termination = delegate.beginTermination { accepted in
                #expect(Thread.isMainThread)
                #expect(FileManager.default.fileExists(atPath: url.path))
                response = accepted
            }
            #expect(termination == .terminateLater)
            #expect(response == nil)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            StateStore.commitRefreshAsync(providerCaches: [], windows: [:], snapshot: sample(at: Date(), balance: 99))
            try #require(flock(fd, LOCK_UN) == 0)

            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while response == nil, ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try #require(response == true)
            let file = try JSONDecoder().decode(SavedHistory.self, from: Data(contentsOf: url))
            #expect(file.history.compactMap(\.dsBalance) == [42])
        }
    }

    @Test func deepSeekHistoryRestoresCurrencyFromTheBalanceSample() {
        let now = date("2026-11-17T12:00:00Z")
        let old = sample(at: now.addingTimeInterval(-120), balance: 100)
        let usd = sample(at: now.addingTimeInterval(-60), balance: 75, currency: "USD")
        let unrelated = sample(at: now)
        let input = provider("deepseek")
        let recoveredUSD = AppDelegate.restoreFromHistory(input, history: [usd, unrelated, old], now: now)
        #expect(recoveredUSD?.balance?.total == 75)
        #expect(recoveredUSD?.balance?.currency == "USD")
        #expect(recoveredUSD?.stale == true)
        #expect(AppDelegate.restoreFromHistory(input, history: [old, unrelated], now: now)?.balance?.currency == "CNY")
    }

    @Test func networkOnlyDeepSeekRefreshKeepsTokensWithinTheirCSTDay() throws {
        let beforeMidnight = date("2026-11-17T15:59:00Z")
        let afterMidnight = date("2026-11-17T16:01:00Z")
        let yesterday = try #require(merge(
            provider("deepseek", balance: balance(100), usage: usage(cost: 9)),
            includeLocalScans: true, now: beforeMidnight
        ).freshCache)
        #expect(yesterday.todayUsage?.dayKey == "2026-11-17")
        let fresh = provider("deepseek", balance: balance(92))
        let sameDay = try #require(merge(fresh, cached: yesterday, now: beforeMidnight).freshCache)
        #expect(sameDay.todayUsage?.totalTokens == 150)
        #expect(sameDay.todayUsage?.cost == 9)
        let nextDay = try #require(merge(fresh, cached: yesterday, now: afterMidnight).freshCache)
        #expect(nextDay.balance?.total == 92)
        #expect(nextDay.todayUsage == nil)

        let newSpend = DailyUsage(inputTokens: 0, outputTokens: 0, totalTokens: 0, cost: 1, currency: "CNY")
        let freshWithSpend = provider("deepseek", balance: balance(91), usage: newSpend)
        let nextDaySpend = try #require(merge(freshWithSpend, cached: yesterday, now: afterMidnight).freshCache)
        #expect(nextDaySpend.todayUsage?.totalTokens == 0)
        #expect(nextDaySpend.todayUsage?.cost == 1)
        #expect(nextDaySpend.todayUsage?.dayKey == "2026-11-18")
        #expect(AppDelegate.mergeDeepSeekLocalUsage(
            usage(day: "2026-11-17", cost: 9), into: nextDay, scannedGeneration: 1, liveGeneration: 1,
            now: afterMidnight, history: []
        ) == nil)
    }

    @Test func claudeHistoryUsesTheReportedOrCachedPlan() {
        let now = date("2026-11-17T12:00:00Z")
        let history = [sample(at: now, percent: 70, reset: now.addingTimeInterval(3600))]
        let planOnlyCache = provider("claude", plan: "max 5x")
        let restored = AppDelegate.mergeRefreshResult(
            provider("claude", error: "HTTP 429"), skipped: false, previousDisplayed: nil, cached: planOnlyCache,
            lastSucceeded: false, includeLocalScans: false, fetchStartedAt: now, now: now, history: history
        )
        #expect(restored.displayed.plan == "max 5x")
        #expect(restored.displayed.weekly?.usedPercent == 70)
        #expect(restored.displayed.stale)
        #expect(restored.freshCache == nil)
        #expect(AppDelegate.restoreFromHistory(
            provider("claude", plan: "pro"), history: history, cachedPlan: planOnlyCache.plan, now: now
        )?.plan == "pro")
    }

    @Test func popoverAndCLIUseTheSameIncrementalValuation() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        StateStore.withCustomURL(directory.appendingPathComponent("state.json")) {
            assertPopoverAndCLIUseTheSameIncrementalValuation()
        }
    }

    private func assertPopoverAndCLIUseTheSameIncrementalValuation() {
        let start = date("2026-11-16T12:00:00Z")
        let now = date("2026-11-17T12:00:00Z")
        let reset = date("2026-11-22T12:00:00Z")
        let history = [sample(at: start, percent: 70, reset: reset)]
        let stats = TodayStats(codexWindowCostUSD: 6, codexWindowTokens: 1_000_000, codexWindowStart: start,
                               claudeWindowCostUSD: 10, claudeWindowTokens: 1_000_000, claudeWindowStart: start)
        let weekly = window(80, reset: reset)
        let results = [
            provider("codex", plan: "pro 5x", weekly: weekly),
            provider("claude", plan: "max 5x", weekly: weekly),
        ]
        let server = CodexServerUsage.Snapshot(fetchedAt: now, days: [
            .init(date: "2026-11-16", local: .zero, cloud: .init(uncached: 2_000_000), other: .zero),
            .init(date: "2026-11-17", local: .zero, cloud: .init(uncached: 1_000_000), other: .zero),
            .init(date: "2026-11-18", local: .zero, cloud: .init(uncached: 50_000_000), other: .zero),
        ])
        let model = UsagePopoverModel()
        model.update(report: results, updatedAt: now, todayStats: stats, deltas: [:], snapshots: history,
                     now: now, codexServerUsage: { server })
        let cli = Render.textReport(results, logStats: stats, now: now, history: history, codexServerUsage: { server })
        let expected = ["codex": "4× · 30M/wk", "claude": "4× · 10M/wk"]
        #expect(model.providers.map(\.id) == ["codex", "claude"])
        for section in model.providers {
            let suffix = expected[section.id]!
            let cliHeader = section.id == "codex" ? "Codex(5x)" : "Claude(max 5x)"
            #expect(section.headerTitle.string.hasSuffix(suffix))
            #expect(cli.split(separator: "\n").contains("\(cliHeader)  \(suffix)"))
        }
    }

    @Test func speedRowsAreRebuiltWhenTheSnapshotOrItsClockChanges() throws {
        let now = date("2026-11-17T12:00:00Z")
        let model = UsagePopoverModel()
        #expect(model.speedRows.isEmpty)
        let sol = CodexSpeed.Sample(
            responseID: "sol", model: "gpt-sol", effort: "high", outputTokens: 100, seconds: 2,
            completedAt: now, waitSeconds: 1, outputSeconds: 2
        )
        model.speed = CodexSpeed.Snapshot(samples: [sol], now: now)
        let recent = try #require(model.speedRows.first)
        #expect(recent.name == "gpt-sol")
        #expect(recent.tps == 50)
        #expect(recent.ttft == 1)

        model.speed.now = now.addingTimeInterval(4 * 3600 + 1)
        #expect(model.speedRows.isEmpty)
    }

    private func merge(
        _ fresh: ProviderResult, skipped: Bool = false, cached: ProviderResult? = nil,
        previous: ProviderResult? = nil, lastSucceeded: Bool = false, includeLocalScans: Bool = false, now: Date
    ) -> (displayed: ProviderResult, freshCache: ProviderResult?) {
        AppDelegate.mergeRefreshResult(
            fresh, skipped: skipped, previousDisplayed: previous, cached: cached, lastSucceeded: lastSucceeded,
            includeLocalScans: includeLocalScans, fetchStartedAt: now, now: now, history: []
        )
    }

    private func provider(
        _ id: String, plan: String? = nil, weekly: RateWindow? = nil, balance: Balance? = nil,
        usage: DailyUsage? = nil, error: String? = nil
    ) -> ProviderResult {
        ProviderResult(id: id, name: id.capitalized, plan: plan, weekly: weekly, fiveHour: nil,
                       balance: balance, todayUsage: usage, error: error)
    }

    private func window(_ percent: Double, reset: Date) -> RateWindow {
        RateWindow(kind: "weekly", usedPercent: percent, used: nil, limit: nil,
                   remaining: nil, resetAt: reset, resetsInSeconds: nil)
    }

    private func usage(day: String? = nil, cost: Double) -> DailyUsage {
        DailyUsage(inputTokens: 100, outputTokens: 50, totalTokens: 150, cost: cost, currency: "CNY", dayKey: day)
    }

    private func balance(_ total: Double, currency: String = "CNY") -> Balance {
        Balance(currency: currency, total: total, granted: 0, toppedUp: total)
    }

    private func sample(
        at timestamp: Date, percent: Double? = nil, reset: Date? = nil, balance: Double? = nil, currency: String? = nil
    ) -> UsageSnapshot {
        let resetEpoch = reset.map { String($0.timeIntervalSince1970) }
        return UsageSnapshot(ts: timestamp, codexWeekly: percent, codexWeeklyReset: resetEpoch,
                             claudeWeekly: percent, claudeWeeklyReset: resetEpoch, claude5h: nil, claude5hReset: nil,
                             dsBalance: balance, dsBalanceCurrency: currency, dsTodayTokens: nil)
    }

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
