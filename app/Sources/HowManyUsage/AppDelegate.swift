import Cocoa
import SwiftUI

enum RefreshSchedule {
    static let data: TimeInterval = 600
    static func shouldSkip(next: Date, now: Date, force: Bool, lastSucceeded: Bool, scheduled: Bool = false) -> Bool {
        // Timer ticks already enforce the cadence. A slightly late previous tick
        // must not suppress this one, but provider backoff still takes priority.
        now < next && !(lastSucceeded && (force || scheduled))
    }
}

/// Menu bar app: NSStatusItem + periodic refresh + native usage popover
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    var report: [ProviderResult] = []
    var updatedAt: Date?
    private var refreshing = false
    private var loadingInitialState = false
    private var terminating = false
    private var waitingForTerminationDrain = false
    private var timer: Timer?
    private let speedScanner = ModelSpeedScanner()
    var speed = CodexSpeed.Snapshot()
    private let popover = NSPopover()
    private var hostingController: NSHostingController<UsagePopoverView>?
    let popoverModel = UsagePopoverModel()
    private var samplingSpeed = false
    private var speedScannedAt = Date.distantPast
    /// Last successful data per provider, used as a fallback when a live fetch fails
    private var lastData: [String: ProviderResult] = [:]
    /// Per-provider throttle: 10 min TTL after success, exponential backoff on 429
    private var nextFetchAt: [String: Date] = [:]
    private var rateLimitCount: [String: Int] = [:]
    private var successfulProviderIDs: Set<String> = []
    /// Server-side Codex attribution changes slowly (the backend recalculates daily);
    /// a 30-minute cadence is plenty and keeps an undocumented route low-traffic.
    private var nextServerUsageFetchAt = Date.distantPast
    private var codexServerUsage: CodexServerUsage.Snapshot?
    private var deepSeekLocalScannedAt = Date.distantPast
    private var deepSeekGeneration: UInt64 = 0
    private var fetchingServerUsage = false
    private var enrichingDeepSeek = false
    private let onDemandScanTTL: TimeInterval = 60

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.title = ""
            button.toolTip = nil
            button.target = self
            button.action = #selector(toggleUsagePopover)
            button.image = Render.staticStatusBarsImage()
            button.imagePosition = .imageOnly
        }
        popoverModel.onOpenProvider = { [weak self] id in self?.openUsagePage(id) }
        popoverModel.onRefresh = { [weak self] in self?.refreshNow() }
        popoverModel.onQuit = { [weak self] in self?.quitApp() }
        popoverModel.onToggleSpeed = { [weak self] in self?.resizePopoverToFit() }

        popover.behavior = .transient
        popover.delegate = self
        let hc = NSHostingController(rootView: UsagePopoverView(model: popoverModel))
        hostingController = hc
        popover.contentViewController = hc
        _ = hc.view
        loadingInitialState = true

        // Keep quota snapshots current while reserving local log scans for the visible popover.
        timer = Timer.scheduledTimer(withTimeInterval: RefreshSchedule.data, repeats: true) { [weak self] _ in
            Task {
                guard let self else { return }
                await self.refresh(scheduled: true, includeLocalScans: self.popover.isShown)
            }
        }
        timer?.tolerance = 5
        Task {
            let (providers, serverUsage) = await StateStore.readInBackground {
                (StateStore.loadProviderCache(), StateStore.loadCodexServerUsage())
            }
            loadingInitialState = false
            guard !terminating else { return }
            lastData = providers
            codexServerUsage = serverUsage
            if popover.isShown {
                seedReportFromCache()
                updateStatusItem()
            }
            await refresh(includeLocalScans: popover.isShown)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        beginTermination { sender.reply(toApplicationShouldTerminate: $0) }
    }

    func beginTermination(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if terminating { return waitingForTerminationDrain ? .terminateLater : .terminateNow }
        terminating = true
        timer?.invalidate()
        timer = nil
        waitingForTerminationDrain = StateStore.beginShutdownAndDrain {
            self.waitingForTerminationDrain = false
            reply(true)
        }
        return waitingForTerminationDrain ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
    }

    func popoverDidClose(_ notification: Notification) {
        popoverModel.isPopoverVisible = false
    }

    private func sampleSpeed(force: Bool = false) async {
        let now = Date()
        guard !samplingSpeed, force || now.timeIntervalSince(speedScannedAt) >= onDemandScanTTL else {
            popoverModel.speed.now = now
            resizePopoverToFit()
            return
        }
        samplingSpeed = true
        let scanner = speedScanner
        speed = await Task.detached(priority: .utility) { scanner.scan() }.value
        speedScannedAt = Date()
        speed.now = speedScannedAt
        samplingSpeed = false
        popoverModel.speed = speed
        resizePopoverToFit()
    }

    private func resizePopoverToFit(force: Bool = false) {
        guard force || popover.isShown else { return }
        guard let hc = hostingController else { return }
        let view = hc.view
        let screen = statusItem?.button?.window?.screen ?? NSScreen.main
        // NSPopover adds 26pt of window chrome (13pt top + 13pt bottom) around its contentView.
        let visibleHeight = (screen?.visibleFrame.height ?? 1000) - 26

        // Measure current height and compute full expanded height to detect overflow.
        hc.rootView = UsagePopoverView(model: popoverModel)
        view.layoutSubtreeIfNeeded()
        let currentHeight = ceil(view.fittingSize.height)
        guard currentHeight > 0 else { return }

        let speedBodyHeight = CGFloat(1 + max(1, popoverModel.speedRows.count)) * 25
        let expandedHeight = popoverModel.speedCollapsed ? currentHeight + speedBodyHeight : currentHeight
        let overflows = expandedHeight > visibleHeight
        let collapsed = overflows && (popoverModel.speedCollapsed || !popoverModel.userExpandedSpeed)

        let collapsibilityChanged = popoverModel.speedCollapsible != overflows
        let collapseChanged = popoverModel.speedCollapsed != collapsed
        if !overflows { popoverModel.userExpandedSpeed = false }
        var finalFittingHeight = max(300, currentHeight)
        if collapsibilityChanged || collapseChanged {
            if collapsibilityChanged { popoverModel.speedCollapsible = overflows }
            if collapseChanged { popoverModel.speedCollapsed = collapsed }
            hc.rootView = UsagePopoverView(model: popoverModel)
            view.layoutSubtreeIfNeeded()
            finalFittingHeight = max(300, ceil(view.fittingSize.height))
        }
        popover.contentSize = NSSize(width: 470, height: finalFittingHeight)

        if popover.isShown, let win = view.window {
            let chromeHeight = max(26, win.frame.height - view.frame.height)
            let neededWinHeight = finalFittingHeight + chromeHeight
            if abs(win.frame.height - neededWinHeight) > 1 {
                let topY = win.frame.maxY
                let minY = (screen?.frame.minY ?? 0) + 2
                let newOriginY = max(minY, topY - neededWinHeight)
                let newFrame = NSRect(
                    x: win.frame.origin.x,
                    y: newOriginY,
                    width: win.frame.width,
                    height: topY - newOriginY
                )
                win.setFrame(newFrame, display: true)
            }
        }
    }

    // MARK: - Popover & Actions

    @objc private func toggleUsagePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        popoverModel.userExpandedSpeed = false
        popoverModel.isPopoverVisible = true
        var visibleSpeed = speed
        visibleSpeed.now = Date()
        popoverModel.speed = visibleSpeed
        seedReportFromCache()
        refreshPopoverStats()
        resizePopoverToFit(force: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()

        Task { await refreshOnPopoverOpen() }
    }

    private func seedReportFromCache() {
        guard report.isEmpty, !lastData.isEmpty else { return }
        let installed = ProviderDetection.installedProviders()
        report = ProviderDetection.allProviderIDs
            .filter { installed.contains($0) }
            .compactMap { lastData[$0] }
    }

    private func refreshNow() {
        Task { await refresh(force: true, includeLocalScans: true) }
    }

    private func refreshOnPopoverOpen() async {
        if updatedAt == nil || Date().timeIntervalSince(updatedAt!) >= RefreshSchedule.data {
            await refresh(includeLocalScans: true)
        } else {
            popoverModel.refreshHistory()
            Task { await sampleSpeed() }
            await refreshLocalMetadataIfNeeded()
        }
    }

    private func refreshLocalMetadataIfNeeded() async {
        guard !terminating else { return }
        if popover.isShown { await refreshDeepSeekLocalMetadataIfNeeded() }
        guard !terminating else { return }
        let now = Date()
        let installed = ProviderDetection.installedProviders()
        if installed.contains("codex"), now >= nextServerUsageFetchAt && !fetchingServerUsage {
            fetchingServerUsage = true
            let snapshot = await Task.detached(priority: .utility) {
                await CodexServerUsage.fetch(days: 8, windowStart: WeeklyWindow.start(id: "codex"))
            }.value
            fetchingServerUsage = false
            guard !terminating else { return }
            if let snapshot, !snapshot.days.isEmpty {
                codexServerUsage = snapshot
                nextServerUsageFetchAt = now.addingTimeInterval(1800)
                if popover.isShown { updateStatusItem() }
                StateStore.saveCodexServerUsageAsync(snapshot)
            } else {
                nextServerUsageFetchAt = now.addingTimeInterval(300)
            }
        }
    }

    func refreshDeepSeekLocalMetadataIfNeeded(home: URL = FileManager.default.homeDirectoryForCurrentUser) async {
        guard !terminating, !enrichingDeepSeek else { return }
        enrichingDeepSeek = true
        defer { enrichingDeepSeek = false }

        // A network refresh can supersede a scan. Retry once for the new report if needed.
        for _ in 0..<2 {
            let now = Date()
            guard now.timeIntervalSince(deepSeekLocalScannedAt) >= onDemandScanTTL
                    || Self.cstDayKey(for: deepSeekLocalScannedAt) != Self.cstDayKey(for: now),
                  report.contains(where: { $0.id == "deepseek" }) else { return }
            let gen = deepSeekGeneration
            let (localUsage, history) = await StateStore.readInBackground {
                var usage = PiUsage.todayDeepSeek(home: home, now: now)
                usage.dayKey = Self.cstDayKey(for: now)
                return (usage, StateStore.history())
            }
            let finishedAt = Date()
            guard !terminating else { return }
            guard deepSeekGeneration == gen, localUsage.dayKey == Self.cstDayKey(for: finishedAt) else { continue }
            deepSeekLocalScannedAt = finishedAt
            guard let liveIdx = report.firstIndex(where: { $0.id == "deepseek" }),
                  let enriched = Self.mergeDeepSeekLocalUsage(
                    localUsage, into: report[liveIdx], scannedGeneration: gen, liveGeneration: deepSeekGeneration,
                    now: finishedAt, history: history
                  ) else { return }

            report[liveIdx] = enriched
            if popover.isShown { updateStatusItem() }
            if enriched.ok, !enriched.stale, enriched.balance != nil {
                lastData["deepseek"] = enriched
                StateStore.saveProviderCacheAsync(enriched)
            }
            return
        }
    }

    private func quitApp() {
        NSApp.terminate(nil)
    }

    private func openUsagePage(_ id: String) {
        let pages: [String: String] = [
            "codex": "https://chatgpt.com/codex/settings/usage",
            "claude": "https://claude.ai/settings/usage",
            "antigravity": "https://antigravity.google/docs",
            "deepseek": "https://platform.deepseek.com/usage",
            "flow": "https://flow.google.com/?pli=1",
            "colab": "https://colab.research.google.com/signup",
        ]
        guard let url = pages[id], let u = URL(string: url) else { return }
        NSWorkspace.shared.open(u)
    }

    // MARK: - Refresh

    private func refresh(force: Bool = false, scheduled: Bool = false, includeLocalScans: Bool = false) async {
        guard !terminating, !loadingInitialState else { return }
        if popover.isShown {
            Task { await sampleSpeed(force: force) }
            popoverModel.refreshHistory(force: force)
        }
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }

        let startedAt = Date()
        popoverModel.refreshFlow(force: force)
        var skip = Set(nextFetchAt.filter { id, next in
            RefreshSchedule.shouldSkip(next: next, now: startedAt, force: force,
                                       lastSucceeded: successfulProviderIDs.contains(id), scheduled: scheduled)
        }.keys)
        let installed = ProviderDetection.installedProviders()
        if installed.contains("colab"), !skip.contains("colab"),
           !DailyBalance.colab.begin(at: startedAt, manual: force, hasBalance: lastData["colab"]?.balance != nil) {
            skip.insert("colab")
            if DailyBalance.colab.current(at: startedAt) { successfulProviderIDs.insert("colab") }
        }
        let result = await Providers.fetchAll(only: installed, skip: skip, includeLocalUsage: includeLocalScans)
        guard !terminating else { return }
        let history = await StateStore.readInBackground { StateStore.history() }
        guard !terminating else { return }
        let now = Date()
        updatedAt = now

        let previousDisplayed = Dictionary(uniqueKeysWithValues: report.map { ($0.id, $0) })
        var shown: [ProviderResult] = []
        var freshCachesToSave: [ProviderResult] = []
        for p in result {
            let skipped = skip.contains(p.id) || p.skipped
            let merged = Self.mergeRefreshResult(
                p, skipped: skipped, previousDisplayed: previousDisplayed[p.id], cached: lastData[p.id],
                lastSucceeded: successfulProviderIDs.contains(p.id), includeLocalScans: includeLocalScans,
                fetchStartedAt: startedAt, now: now, history: history
            )
            shown.append(merged.displayed)
            guard !skipped else { continue }

            if p.id == "deepseek" {
                deepSeekGeneration &+= 1
                if includeLocalScans, merged.freshCache?.todayUsage?.dayKey == Self.cstDayKey(for: now) {
                    deepSeekLocalScannedAt = now
                }
            }
            if let fresh = merged.freshCache {
                successfulProviderIDs.insert(p.id)
                nextFetchAt[p.id] = startedAt.addingTimeInterval(RefreshSchedule.data)
                rateLimitCount[p.id] = 0
                lastData[p.id] = fresh
                freshCachesToSave.append(fresh)
            } else {
                successfulProviderIDs.remove(p.id)
                let error = p.error?.lowercased() ?? ""
                if error.contains("429") || error.contains("rate_limit") {
                    let count = (rateLimitCount[p.id] ?? 0) + 1
                    rateLimitCount[p.id] = count
                    nextFetchAt[p.id] = now.addingTimeInterval(min(60 * pow(2, Double(count - 1)), RefreshSchedule.data))
                } else {
                    nextFetchAt[p.id] = now.addingTimeInterval(60)
                }
            }
        }
        if previousDisplayed["deepseek"] != nil, !shown.contains(where: { $0.id == "deepseek" }) {
            deepSeekGeneration &+= 1
        }
        report = shown

        if !freshCachesToSave.isEmpty {
            let inputs = Self.refreshStateInputs(freshCachesToSave)
            // Wait asynchronously so valuation and scans see the committed quota boundary.
            await withCheckedContinuation { continuation in
                StateStore.commitRefreshAsync(
                    providerCaches: inputs.providerCaches, windows: inputs.windows, snapshot: inputs.snapshot, mergeWindows: true
                ) { _ in
                    continuation.resume()
                }
            }
            // The commit callback reports a reset dot, not a successful write.
            if let total = inputs.providerCaches.first(where: { $0.id == "colab" })?.balance?.total {
                let persisted = await StateStore.readInBackground { StateStore.loadProviderCache()["colab"]?.balance?.total }
                if persisted == total { DailyBalance.colab.succeeded(at: now) }
            }
        }
        guard !terminating else { return }
        if popover.isShown {
            if includeLocalScans { refreshPopoverStats(force: force) }
            else { updateStatusItem() }
        }
        if includeLocalScans { await refreshLocalMetadataIfNeeded() }
    }

    private func refreshPopoverStats(force: Bool = false) {
        let stats = TodayStatsScanner.ensureFreshStats(maxAge: force ? 0 : onDemandScanTTL) { [weak self] stats in
            guard let self, self.popover.isShown else { return }
            self.updateStatusItem(todayStats: stats)
        }
        updateStatusItem(todayStats: stats)
    }

    private func updateStatusItem(todayStats: TodayStats? = TodayStatsScanner.cachedStats()) {
        popoverModel.update(report: report, updatedAt: updatedAt, todayStats: todayStats) { codexServerUsage }
        resizePopoverToFit()
    }

    static func mergeRefreshResult(
        _ p: ProviderResult, skipped: Bool, previousDisplayed: ProviderResult?, cached: ProviderResult?,
        lastSucceeded: Bool, includeLocalScans: Bool, fetchStartedAt: Date, now: Date,
        history: @autoclosure () -> [UsageSnapshot]
    ) -> (displayed: ProviderResult, freshCache: ProviderResult?) {
        let skipped = skipped || p.skipped
        if skipped, let previousDisplayed { return (previousDisplayed, nil) }
        if !skipped, p.ok, !p.stale, hasData(p) {
            let candidate = p.id == "deepseek"
                ? mergeDeepSeekRefresh(p, previousToday: cached?.todayUsage, includeLocalScans: includeLocalScans,
                                       fetchStartedAt: fetchStartedAt, now: now)
                : p
            if hasData(candidate) { return (candidate, candidate) }
        }
        if !skipped, p.id == "claude", p.error?.hasPrefix("Claude quota credential") == true { return (p, nil) }
        if var cached, skipped || hasData(cached) {
            if !skipped || !lastSucceeded { cached.stale = true }
            return (cached, nil)
        }
        let restored = restoreFromHistory(p, history: history(), cachedPlan: cached?.plan, now: now)
        let previousDeepSeekToday = previousDisplayed?.todayUsage.flatMap { $0.dayKey == cstDayKey(for: now) ? $0 : nil }
        let placeholder = ProviderResult(
            id: p.id, name: p.name, plan: nil, weekly: nil, fiveHour: nil,
            balance: nil, todayUsage: p.id == "deepseek" ? previousDeepSeekToday : nil,
            error: p.id == "deepseek" ? p.error : nil, stale: true
        )
        return (restored ?? placeholder, nil)
    }

    nonisolated static func refreshStateInputs(
        _ results: [ProviderResult]
    ) -> (providerCaches: [ProviderResult], windows: [String: String], snapshot: UsageSnapshot?) {
        let observations = results.filter { $0.ok && !$0.skipped && !$0.stale && hasData($0) }
        let inputs = Providers.stateInputs(observations)
        var snapshot = inputs.snapshot
        let quotaPercentages = [
            snapshot.codexWeekly, snapshot.codex5h, snapshot.claudeWeekly, snapshot.claude5h,
            snapshot.antigravityWeekly, snapshot.antigravity5h,
        ]
        let hasQuota = quotaPercentages.contains { UsageNumbers.percent($0) != nil }
        let hasBalance = [snapshot.dsBalance, snapshot.colabBalance].compactMap { $0 }.contains { $0.isFinite && $0 >= 0 }
        if snapshot.dsBalance != nil {
            snapshot.dsBalanceCurrency = observations.first { $0.id == "deepseek" }?.balance?.currency
        }
        return (observations, inputs.windows, hasQuota || hasBalance ? snapshot : nil)
    }

    private static func mergeDeepSeekRefresh(
        _ p: ProviderResult, previousToday: DailyUsage?, includeLocalScans: Bool, fetchStartedAt: Date, now: Date
    ) -> ProviderResult {
        let dayKey = cstDayKey(for: now)
        var currentToday = p.todayUsage
        if (currentToday?.dayKey ?? cstDayKey(for: fetchStartedAt)) != dayKey {
            currentToday = nil
        }
        if !includeLocalScans, let previousToday, previousToday.dayKey == dayKey, previousToday.totalTokens > 0 {
            let cost = currentToday ?? previousToday
            currentToday = DailyUsage(
                inputTokens: previousToday.inputTokens, outputTokens: previousToday.outputTokens,
                totalTokens: previousToday.totalTokens, cost: cost.cost, currency: cost.currency,
                costIsEstimated: cost.costIsEstimated, costIsLowerBound: cost.costIsLowerBound, costNote: cost.costNote
            )
        }
        currentToday?.dayKey = dayKey
        return replacingDeepSeekToday(p, with: currentToday)
    }

    static func mergeDeepSeekLocalUsage(
        _ localUsage: DailyUsage, into live: ProviderResult, scannedGeneration: UInt64, liveGeneration: UInt64,
        now: Date, history: [UsageSnapshot]
    ) -> ProviderResult? {
        let dayKey = cstDayKey(for: now)
        guard scannedGeneration == liveGeneration, live.id == "deepseek", !live.skipped,
              localUsage.dayKey == dayKey, localUsage.totalTokens > 0 || localUsage.cost > 0 else { return nil }
        guard live.ok, !live.stale else { return replacingDeepSeekToday(live, with: localUsage) }

        var cost = live.todayUsage.flatMap { $0.dayKey == dayKey ? $0 : nil } ?? localUsage
        if let balance = live.balance {
            let samples = history.compactMap { sample -> (ts: Date, balance: Double)? in
                guard let total = sample.dsBalance,
                      balance.currency.caseInsensitiveCompare(sample.dsBalanceCurrency ?? "CNY") == .orderedSame else { return nil }
                return (sample.ts, total)
            }
            if let observed = PiUsage.walletSpend(
                samples: samples + [(now, balance.total)], start: cstCalendar.startOfDay(for: now), end: now
            ) {
                cost = DailyUsage(
                    inputTokens: 0, outputTokens: 0, totalTokens: 0, cost: observed.cost, currency: balance.currency,
                    costIsEstimated: true, costIsLowerBound: true,
                    costNote: observed.rechargeObserved ? "observed; recharge may hide spend"
                        : (observed.incomplete ? "observed; partial day or sampling gaps" : "observed balance drops")
                )
            }
        }
        return replacingDeepSeekToday(live, with: DailyUsage(
            inputTokens: localUsage.inputTokens, outputTokens: localUsage.outputTokens, totalTokens: localUsage.totalTokens,
            cost: cost.cost, currency: cost.currency, costIsEstimated: cost.costIsEstimated,
            costIsLowerBound: cost.costIsLowerBound, costNote: cost.costNote, dayKey: dayKey
        ))
    }

    private static func replacingDeepSeekToday(_ p: ProviderResult, with usage: DailyUsage?) -> ProviderResult {
        ProviderResult(
            id: p.id, name: p.name, plan: p.plan, weekly: p.weekly, fiveHour: p.fiveHour,
            balance: p.balance, todayUsage: usage, error: p.error, stale: p.stale, skipped: p.skipped
        )
    }

    private nonisolated static let cstCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }()

    nonisolated static func cstDayKey(for date: Date) -> String {
        let dateParts = cstCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", dateParts.year ?? 0, dateParts.month ?? 0, dateParts.day ?? 0)
    }

    /// Rebuild a provider result from the most recent snapshot that had data for it.
    static func restoreFromHistory(
        _ p: ProviderResult, history: [UsageSnapshot], cachedPlan: String? = nil, now: Date = Date()
    ) -> ProviderResult? {
        let id = p.id
        func lastValue<T>(_ keyPath: (UsageSnapshot) -> T?) -> T? {
            for s in history.reversed() {
                if let v = keyPath(s) { return v }
            }
            return nil
        }
        func window(kind: String, pct: Double?, reset: String?) -> RateWindow? {
            guard let pct else { return nil }
            let resetDate = reset.flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            return RateWindow(
                kind: kind, usedPercent: pct, used: nil, limit: nil, remaining: nil,
                resetAt: resetDate,
                resetsInSeconds: resetDate.map { $0.timeIntervalSince(now) }
            )
        }
        switch id {
        case "codex":
            guard let w = lastValue({ $0.codexWeekly }) else { return nil }
            return ProviderResult(id: id, name: p.name, plan: nil,
                weekly: window(kind: "weekly", pct: w, reset: lastValue({ $0.codexWeeklyReset })),
                fiveHour: window(kind: "fiveHour", pct: lastValue({ $0.codex5h }), reset: lastValue({ $0.codex5hReset })),
                balance: nil, todayUsage: nil, error: nil, stale: true)
        case "claude":
            let w = lastValue({ $0.claudeWeekly }), f = lastValue({ $0.claude5h })
            guard w != nil || f != nil else { return nil }
            return ProviderResult(id: id, name: p.name, plan: p.plan ?? cachedPlan,
                weekly: window(kind: "weekly", pct: w, reset: lastValue({ $0.claudeWeeklyReset })),
                fiveHour: window(kind: "fiveHour", pct: f, reset: lastValue({ $0.claude5hReset })),
                balance: nil, todayUsage: nil, error: nil, stale: true)
        case "antigravity":
            let w = lastValue({ $0.antigravityWeekly }), f = lastValue({ $0.antigravity5h })
            guard w != nil || f != nil else { return nil }
            return ProviderResult(id: id, name: p.name, plan: p.plan ?? cachedPlan,
                weekly: window(kind: "weekly", pct: w, reset: lastValue({ $0.antigravityWeeklyReset })),
                fiveHour: window(kind: "fiveHour", pct: f, reset: lastValue({ $0.antigravity5hReset })),
                balance: nil, todayUsage: nil, error: nil, stale: true)
        case "deepseek":
            let sample = history.lazy.filter { $0.dsBalance != nil }.max { $0.ts < $1.ts }
            guard let sample, let b = sample.dsBalance else { return nil }
            return ProviderResult(id: id, name: p.name, plan: nil,
                weekly: nil, fiveHour: nil,
                balance: Balance(currency: sample.dsBalanceCurrency ?? "CNY", total: b, granted: 0, toppedUp: b),
                todayUsage: nil, error: nil, stale: true)
        case "colab":
            let b = lastValue({ $0.colabBalance })
            guard let b else { return nil }
            return ProviderResult(id: id, name: p.name, plan: nil,
                weekly: nil, fiveHour: nil,
                balance: Balance(currency: "CU", total: b, granted: 0, toppedUp: b),
                todayUsage: nil, error: nil, stale: true)
        default:
            return nil
        }
    }

    /// Whether a provider result has any data to render
    private nonisolated static func hasData(_ p: ProviderResult) -> Bool {
        func hasWindowData(_ window: RateWindow?) -> Bool {
            guard let window else { return false }
            return window.validUsedPercent != nil || window.used != nil || window.limit != nil
                || window.remaining != nil || window.resetAt != nil || window.resetsInSeconds?.isFinite == true
        }
        return hasWindowData(p.weekly) || hasWindowData(p.fiveHour) || p.balance != nil
            || p.todayUsage?.isEmpty == false || p.todayUsage?.costNote != nil
    }
}
