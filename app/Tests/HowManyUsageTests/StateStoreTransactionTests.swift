import Darwin
import Foundation
import Testing
@testable import HowManyUsage

struct StateStoreTransactionTests {
    private struct StateFile: Codable {
        var lastResetAt: [String: String] = [:]
        var history: [UsageSnapshot] = []
        var providerCache: [String: ProviderResult] = [:]
        var antigravityGeminiQuota = true
        var codexWeeklyMigrationVersion: String?
    }

    private static let migrationVersion = "codex-weekly-seconds.v1"
    private static let childURLKey = "HMU_STATESTORE_TEST_CHILD_URL"
    private static let childProviderKey = "HMU_STATESTORE_TEST_CHILD_PROVIDER"

    @Test func concurrentProcessesPreserveBothRefreshes() throws {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment[Self.childURLKey], let id = environment[Self.childProviderKey] {
            try runChild(id: id, url: URL(fileURLWithPath: path))
            return
        }

        try withTemporaryState { url in
            let ids = ["claude", "codex"]
            StateStore.saveProviderCache(provider("deepseek"))
            _ = StateStore.updateWindows(["claude.weekly": "1000", "codex.weekly": "1000"])
            #expect(StateStore.history().isEmpty)

            var children: [(process: Process, output: Pipe)] = []
            defer {
                for (process, _) in children where process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }
            let command = CommandLine.arguments
            var arguments: [String] = []
            // On macOS, SwiftPM's helper loads the test bundle before running its entry point.
            if let bundleFlag = command.firstIndex(of: "--test-bundle-path"), bundleFlag + 1 < command.count {
                arguments += ["--test-bundle-path", command[bundleFlag + 1]]
            }
            arguments += ["--testing-library", "swift-testing", "--filter", "concurrentProcessesPreserveBothRefreshes"]
            for id in ids {
                let child = Process()
                child.executableURL = URL(fileURLWithPath: command[0])
                child.arguments = arguments
                child.environment = environment.merging([
                    Self.childURLKey: url.path,
                    Self.childProviderKey: id,
                ]) { _, current in current }
                let output = Pipe()
                child.standardOutput = output
                child.standardError = output
                try child.run()
                children.append((child, output))
            }

            let directory = url.deletingLastPathComponent()
            let ready = ids.map { directory.appendingPathComponent("ready-\($0)") }
            try waitUntil("both children loaded the same initial state") {
                ready.allSatisfy(exists) || children.contains { !$0.process.isRunning }
            }
            for (process, output) in children where !process.isRunning {
                let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                Issue.record("Child writer exited before the barrier with status \(process.terminationStatus). \(log)")
            }
            try #require(ready.allSatisfy(exists))
            let lockURL = url.appendingPathExtension("lock")
            let mode = try FileManager.default.attributesOfItem(atPath: lockURL.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o600)
            let fd = open(lockURL.path, O_RDWR | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            do {
                try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
                defer { flock(fd, LOCK_UN) }
                try touch(directory.appendingPathComponent("start"))
                try waitUntil("both children reached the refresh barrier") {
                    ids.allSatisfy { exists(directory.appendingPathComponent("writing-\($0)")) }
                }
                // Each writer must wait while another process owns the lock.
                Thread.sleep(forTimeInterval: 0.1)
                #expect(ids.allSatisfy { !exists(directory.appendingPathComponent("done-\($0)")) })
            }
            try waitUntil("both children exited") {
                children.allSatisfy { !$0.process.isRunning }
            }
            for (process, output) in children {
                process.waitUntilExit()
                let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                #expect(process.terminationStatus == 0, "\(log)")
            }

            let rows = StateStore.history()
            #expect(rows.count == 2)
            #expect(Set(rows.compactMap(\.dsTodayTokens)) == Set([11, 22]))
            #expect(rows.allSatisfy { $0.dsBalanceCurrency == "CNY" })
            let caches = StateStore.loadProviderCache()
            #expect(Set(caches.keys) == Set(["claude", "codex", "deepseek"]))
            for id in ids {
                #expect(caches[id]?.plan == "test-plan")
                #expect(caches[id]?.todayUsage?.dayKey == "2026-12-10")
                #expect(caches[id]?.balance?.total == 100)
                #expect(caches[id]?.skipped == true)
            }
            #expect(try readState(url).lastResetAt == ["claude.weekly": "2100", "codex.weekly": "2100"])
        }
    }

    @Test(arguments: [0.0, 120.0])
    func migrationPreservesLowFiveHourPercent(offset: TimeInterval) throws {
        try withTemporaryState { url in
            let reset = Date().addingTimeInterval(3600)
            let fiveHourReset = reset.addingTimeInterval(offset)
            let weekly = row(at: reset.addingTimeInterval(-13 * 3600), weekly: (54, reset))
            let fiveHour = row(at: reset.addingTimeInterval(-2 * 3600), fiveHour: (15, fiveHourReset))
            let baseline = epoch(fiveHourReset)
            try writeState(StateFile(
                lastResetAt: ["codex.fiveHour": baseline], history: [weekly, fiveHour],
                providerCache: ["codex": provider("codex", fiveHour: (15, fiveHourReset))]
            ), to: url)

            let state = try reloadState(url)
            #expect(state.history.last?.codex5h == 15)
            #expect(state.history.last?.codexWeekly == nil)
            #expect(state.providerCache["codex"]?.fiveHour?.usedPercent == 15)
            #expect(state.providerCache["codex"]?.weekly == nil)
            #expect(state.lastResetAt == ["codex.fiveHour": baseline])
            #expect(state.codexWeeklyMigrationVersion == Self.migrationVersion)
            #expect(!exists(backupURL(url)))
        }
    }

    @Test func repairUsesNearestStrictlyEarlierAndLaterWeeklySamples() {
        let reset = Date().addingTimeInterval(3600)
        let first = row(at: reset.addingTimeInterval(-13 * 3600), weekly: (54, reset))
        let near = row(at: reset.addingTimeInterval(-4 * 3600), weekly: (70, reset))
        let later = row(at: reset.addingTimeInterval(-2 * 3600), weekly: (80, reset))
        let tooEarly = row(at: first.ts, fiveHour: (60, reset))
        let tooLow = row(at: reset.addingTimeInterval(-3 * 3600), fiveHour: (65, reset))
        let tooHigh = row(at: reset.addingTimeInterval(-3 * 3600), fiveHour: (81, reset))
        let compatible = row(at: reset.addingTimeInterval(-3 * 3600), fiveHour: (69.5, reset))
        let outsideTime = row(at: reset.addingTimeInterval(301), fiveHour: (85, reset))
        let rows = [later, tooHigh, tooLow, first, compatible, near, outsideTime, tooEarly]
        let result = StateStore.repairMisclassifiedCodexWeekly(rows)
        #expect(result.changed)
        #expect(result.snapshots.map(\.ts) == rows.map(\.ts))
        #expect(result.snapshots.map(\.codex5h) == [nil, 81, 65, nil, nil, nil, 85, 60])
        #expect(result.snapshots[4].codexWeekly == 69.5)
    }

    @Test func overlappingFiveHourAndWeeklyResetsNeedMoreThanAnEarlierWeeklySample() throws {
        try withTemporaryState { url in
            let reset = Date().addingTimeInterval(3600)
            let fiveHourReset = reset.addingTimeInterval(120)
            let weekly = row(at: reset.addingTimeInterval(-8 * 3600), weekly: (30, reset))
            let fiveHour = row(at: reset.addingTimeInterval(-4 * 3600), fiveHour: (80, fiveHourReset))
            try writeState(StateFile(
                lastResetAt: ["codex.fiveHour": epoch(fiveHourReset)], history: [weekly, fiveHour],
                providerCache: ["codex": provider("codex", fiveHour: (80, fiveHourReset))]
            ), to: url)

            let saved = try reloadState(url)
            #expect(saved.history.map(\.codexWeekly) == [30, nil])
            #expect(saved.history.last?.codex5h == 80)
            #expect(saved.providerCache["codex"]?.fiveHour?.usedPercent == 80)
            #expect(saved.lastResetAt == ["codex.fiveHour": epoch(fiveHourReset)])
            #expect(!exists(backupURL(url)))
        }
    }

    @Test(arguments: [76.0, 80.0, 83.0, 96.0])
    func cacheAndBaselineFollowConfirmedMigration(cachedPercent: Double) throws {
        try withTemporaryState { url in
            let reset = Date().addingTimeInterval(-3600)
            let weekly = row(at: reset.addingTimeInterval(-8 * 3600), weekly: (30, reset))
            let misclassified = row(at: reset.addingTimeInterval(-6 * 3600), fiveHour: (80, reset))
            let later = row(at: reset.addingTimeInterval(-4 * 3600), weekly: (85, reset))
            try writeState(StateFile(
                lastResetAt: ["codex.fiveHour": epoch(reset)], history: [weekly, misclassified, later],
                providerCache: ["codex": provider("codex", fiveHour: (cachedPercent, reset))]
            ), to: url)

            let saved = try reloadState(url)
            let cacheMigrated = (80...85).contains(cachedPercent)
            #expect(saved.history.map(\.codexWeekly) == [30, 80, 85])
            #expect(saved.history[1].codex5h == nil)
            #expect(saved.providerCache["codex"]?.weekly?.usedPercent == (cacheMigrated ? cachedPercent : nil))
            #expect(saved.providerCache["codex"]?.fiveHour?.usedPercent == (cacheMigrated ? nil : cachedPercent))
            #expect(saved.lastResetAt == [cacheMigrated ? "codex.weekly" : "codex.fiveHour": epoch(reset)])
        }
    }

    @Test(arguments: [false, true])
    func baselineWithoutCacheFollowsLatestMatchingSnapshot(hasLaterFiveHour: Bool) throws {
        try withTemporaryState { url in
            let reset = Date().addingTimeInterval(3600)
            let weekly = row(at: reset.addingTimeInterval(-13 * 3600), weekly: (54, reset))
            let misclassified = row(at: reset.addingTimeInterval(-6 * 3600), fiveHour: (80, reset))
            let genuineFiveHour = row(at: reset.addingTimeInterval(-2 * 3600), fiveHour: (15, reset))
            let rows = hasLaterFiveHour ? [weekly, misclassified, genuineFiveHour] : [weekly, misclassified]
            try writeState(StateFile(lastResetAt: ["codex.fiveHour": epoch(reset)], history: rows), to: url)

            let state = try reloadState(url)
            let key = hasLaterFiveHour ? "codex.fiveHour" : "codex.weekly"
            #expect(state.lastResetAt == [key: epoch(reset)])
            #expect(state.history.dropFirst().first?.codexWeekly == 80)
        }
    }

    @Test func legacyRepairBacksUpOnceAndLaterSamplesStayFiveHour() throws {
        try withTemporaryState { url in
            let reset = Date().addingTimeInterval(3600)
            let before = row(at: reset.addingTimeInterval(-13 * 3600), weekly: (54, reset))
            let misclassified = row(at: reset.addingTimeInterval(-5 * 3600), fiveHour: (80, reset))
            let after = row(at: reset.addingTimeInterval(-4 * 3600), weekly: (80, reset))
            let original = StateFile(
                lastResetAt: ["codex.fiveHour": epoch(reset)], history: [before, misclassified, after],
                providerCache: ["codex": provider("codex", fiveHour: (80, reset))]
            )
            try writeState(original, to: url)
            let originalData = try Data(contentsOf: url)

            let state = try reloadState(url)
            #expect(state.codexWeeklyMigrationVersion == Self.migrationVersion)
            #expect(state.history.map(\.codexWeekly) == [54, 80, 80])
            #expect(state.history.allSatisfy { $0.codex5h == nil })
            #expect(state.providerCache["codex"]?.weekly?.usedPercent == 80)
            #expect(state.providerCache["codex"]?.fiveHour == nil)
            #expect(state.providerCache["codex"]?.skipped == true)
            #expect(state.lastResetAt == ["codex.weekly": epoch(reset)])
            #expect(try Data(contentsOf: backupURL(url)) == originalData)

            let migratedData = try Data(contentsOf: url)
            let restarted = try reloadState(url)
            #expect(restarted.history.map(\.codexWeekly) == [54, 80, 80])
            #expect(try Data(contentsOf: url) == migratedData)

            let legitimate = row(at: reset.addingTimeInterval(-2 * 3600), fiveHour: (95, reset))
            _ = StateStore.commitRefresh(providerCaches: [provider("codex", fiveHour: (95, reset))],
                                         windows: ["codex.fiveHour": epoch(reset)], snapshot: legitimate,
                                         mergeWindows: false)
            let later = try reloadState(url)
            #expect(later.history.last?.codexWeekly == nil)
            #expect(later.history.last?.codex5h == 95)
            #expect(later.providerCache["codex"]?.fiveHour?.usedPercent == 95)
            #expect(later.lastResetAt == ["codex.fiveHour": epoch(reset)])
            #expect(try Data(contentsOf: backupURL(url)) == originalData)
        }
    }

    @Test func refreshBatchesCachesWindowsAndHistory() throws {
        try withTemporaryState { url in
            let now = Date()
            try writeState(StateFile(
                lastResetAt: ["codex.weekly": "1000", "claude.weekly": "500"],
                history: [row(at: now.addingTimeInterval(-8 * 86_400))],
                providerCache: ["claude": provider("claude")]
            ), to: url)
            let codex = provider("codex")
            let deepseek = provider("deepseek")
            #expect(StateStore.commitRefresh(providerCaches: [codex, deepseek], windows: ["codex.weekly": "1400"],
                                             snapshot: row(at: now, tokens: 12)))

            let saved = try readState(url)
            #expect(Set(saved.providerCache.keys) == Set(["codex", "claude", "deepseek"]))
            #expect(saved.lastResetAt == ["codex.weekly": "1400", "claude.weekly": "500"])
            #expect(saved.history.count == 1)
            #expect(saved.history.first?.dsTodayTokens == 12)
            #expect(saved.codexWeeklyMigrationVersion == Self.migrationVersion)
            #expect(!StateStore.updateWindows(["codex.weekly": "1500"]))
            #expect(try readState(url).lastResetAt == ["codex.weekly": "1500"])
        }
    }

    @Test func asynchronousWritesUseScopedURLAndKeepSubmissionOrder() throws {
        try withTemporaryState { url in
            let fetched = Date()
            let completion = DispatchSemaphore(value: 0)
            _ = StateStore.updateWindows(["codex.weekly": "1000"])
            StateStore.saveProviderCacheAsync(provider("claude"))
            StateStore.saveCodexServerUsageAsync(.init(fetchedAt: fetched, notes: ["cached"]))
            StateStore.commitRefreshAsync(providerCaches: [provider("codex")], windows: ["codex.weekly": "1400"],
                                          snapshot: row(at: fetched, tokens: 12)) { dot in
                #expect(dot)
                #expect(Set(StateStore.loadProviderCache().keys) == Set(["claude", "codex"]))
                #expect(StateStore.loadCodexServerUsage()?.notes == ["cached"])
                completion.signal()
            }
            #expect(!StateStore.updateWindows(["codex.weekly": "1500"], merge: true))
            #expect(completion.wait(timeout: .now() + 2) == .success)
            let saved = try readState(url)
            #expect(saved.lastResetAt == ["codex.weekly": "1500"])
            #expect(saved.history.first?.dsTodayTokens == 12)
        }
    }

    @MainActor @Test func mainThreadReadUsesCacheWhileExclusiveLockIsHeld() throws {
        try withTemporaryState { url in
            StateStore.appendSnapshot(row(at: Date(), tokens: 12))
            let fd = open(url.appendingPathExtension("lock").path, O_RDWR | O_CLOEXEC)
            try #require(fd >= 0)
            do {
                try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            } catch {
                close(fd)
                throw error
            }
            let release = DispatchSemaphore(value: 0)
            let released = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                _ = release.wait(timeout: .now() + 2)
                close(fd)
                released.signal()
            }
            defer {
                release.signal()
                #expect(released.wait(timeout: .now() + 2) == .success)
            }
            let start = ProcessInfo.processInfo.systemUptime
            #expect(StateStore.history().first?.dsTodayTokens == 12)
            #expect(ProcessInfo.processInfo.systemUptime - start < 1)
        }
    }

    @Test func addedFieldsDecodeLegacyAndMalformedFlagValues() throws {
        let data = Data("""
        {"id":"codex","name":"Codex","stale":"bad","skipped":null,
         "todayUsage":{"inputTokens":1,"outputTokens":2,"totalTokens":3,"cost":1.5,"currency":"USD"}}
        """.utf8)
        let provider = try JSONDecoder().decode(ProviderResult.self, from: data)
        #expect(!provider.stale && !provider.skipped)
        #expect(provider.todayUsage?.dayKey == nil)
        #expect(provider.todayUsage?.totalTokens == 3)
        let legacy = try JSONDecoder().decode(ProviderResult.self, from: Data(#"{"id":"codex","name":"Codex"}"#.utf8))
        #expect(!legacy.stale && !legacy.skipped)
        let snapshot = try JSONDecoder().decode(UsageSnapshot.self, from: Data(#"{"ts":0,"dsBalance":42}"#.utf8))
        #expect(snapshot.dsBalance == 42)
        #expect(snapshot.dsBalanceCurrency == nil)
    }

    @Test func classifierUsesExplicitDurationAndOnlyInfersWhenAbsent() {
        typealias Classifier = CodexWindowClassifier
        #expect(Classifier.explicitKind(["limit_window_seconds": 18_000]) == .explicitFiveHour)
        #expect(Classifier.explicitKind(["window_seconds": 604_800]) == .explicitWeekly)
        #expect(Classifier.explicitKind(["window_minutes": 300]) == .explicitFiveHour)
        #expect(Classifier.explicitKind(["window_duration_minutes": "10080"]) == .explicitWeekly)
        #expect(Classifier.explicitKind(["window_duration_seconds": 604_800, "window_minutes": 10_080]) == .explicitWeekly)
        #expect(Classifier.explicitKind(["limit_window_seconds": 18_000, "window_minutes": 10_080]) == .unsupportedExplicit)
        #expect(Classifier.explicitKind(["limit_window_seconds": 86_400, "window_minutes": 300]) == .unsupportedExplicit)
        #expect(Classifier.explicitKind(["window_seconds": 86_400]) == .unsupportedExplicit)
        #expect(Classifier.explicitKind(["window_minutes": 1_440]) == .unsupportedExplicit)
        #expect(Classifier.explicitKind([:]) == nil)
        #expect(Classifier.explicitKind(["limit_window_seconds": NSNull(), "window_seconds": 604_800]) == .explicitWeekly)
        #expect(Classifier.explicitKind(["window_duration_minutes": NSNull()]) == nil)

        func parseReset(_ value: Any?) -> (Date?, TimeInterval?) { (nil, UsageNumbers.finite(value)) }
        #expect(Classifier.classify(["window_seconds": 86_400, "reset_at": 100], parseReset: parseReset) == .unsupportedExplicit)
        #expect(Classifier.classify(["window_seconds": "18000.5", "reset_at": 100], parseReset: parseReset) == .unsupportedExplicit)
        #expect(Classifier.classify([
            "window_minutes": 300, "window_duration_minutes": 10_080, "reset_at": 100,
        ], parseReset: parseReset) == .unsupportedExplicit)
        #expect(Classifier.explicitKind(["limit_window_seconds": 18_000, "window_duration_seconds": "invalid"]) == .unsupportedExplicit)
        #expect(Classifier.classify(["reset_at": 0], parseReset: parseReset) == .inferredFiveHour)
        #expect(Classifier.classify(["reset_at": 43_200], parseReset: parseReset) == .inferredFiveHour)
        #expect(Classifier.classify(["resets_at": 86_400], parseReset: parseReset) == .inferredWeekly)
        #expect(Classifier.classify(["reset_at": 43_201], parseReset: parseReset) == .unknown)
        #expect(Classifier.classify(["reset_at": -1], parseReset: parseReset) == .unknown)
        #expect(Classifier.classify([:], parseReset: parseReset) == .unknown)
    }

    private func runChild(id: String, url: URL) throws {
        try StateStore.withCustomURL(url) {
            let directory = url.deletingLastPathComponent()
            try #require(StateStore.loadProviderCache()["deepseek"] != nil)
            try #require(StateStore.history().isEmpty)
            try touch(directory.appendingPathComponent("ready-\(id)"))
            try waitUntil("parent released writers") { exists(directory.appendingPathComponent("start")) }
            try touch(directory.appendingPathComponent("writing-\(id)"))

            let snapshot = row(at: Date(), tokens: id == "claude" ? 11 : 22)
            #expect(StateStore.commitRefresh(providerCaches: [provider(id)],
                                             windows: ["\(id).weekly": "2100"], snapshot: snapshot))
            try touch(directory.appendingPathComponent("done-\(id)"))
        }
    }

    private func waitUntil(_ description: String, _ condition: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        try #require(condition(), "Timed out waiting for \(description)")
    }

    private func withTemporaryState(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        try StateStore.withCustomURL(url) { try body(url) }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func touch(_ url: URL) throws { try Data().write(to: url, options: .atomic) }

    private func backupURL(_ url: URL) -> URL { url.appendingPathExtension("pre-codex-weekly-migration.bak") }

    private func readState(_ url: URL) throws -> StateFile {
        try JSONDecoder().decode(StateFile.self, from: Data(contentsOf: url))
    }

    private func writeState(_ state: StateFile, to url: URL) throws {
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    private func reloadState(_ url: URL) throws -> StateFile {
        try StateStore.withCustomURL(url) {
            _ = StateStore.history()
            return try readState(url)
        }
    }

    private func epoch(_ date: Date) -> String { String(date.timeIntervalSince1970) }

    private func row(at date: Date, weekly: (Double, Date)? = nil,
                     fiveHour: (Double, Date)? = nil, tokens: Int? = nil) -> UsageSnapshot {
        UsageSnapshot(ts: date, codexWeekly: weekly?.0, codexWeeklyReset: weekly.map { epoch($0.1) },
                      codex5h: fiveHour?.0, codex5hReset: fiveHour.map { epoch($0.1) },
                      claudeWeekly: nil, claudeWeeklyReset: nil, claude5h: nil, claude5hReset: nil,
                      dsBalance: 42, dsBalanceCurrency: "CNY", dsTodayTokens: tokens)
    }

    private func provider(_ id: String, fiveHour: (Double, Date)? = nil) -> ProviderResult {
        let window = fiveHour.map { percent, reset in
            RateWindow(kind: "fiveHour", usedPercent: percent, used: nil, limit: nil,
                       remaining: nil, resetAt: reset, resetsInSeconds: nil)
        }
        return ProviderResult(
            id: id, name: id, plan: "test-plan", weekly: nil, fiveHour: window,
            balance: .init(currency: "USD", total: 100, granted: 20, toppedUp: 80),
            todayUsage: .init(inputTokens: 1, outputTokens: 2, totalTokens: 3, cost: 1.5, currency: "USD", dayKey: "2026-12-10"),
            error: nil, stale: true, skipped: true
        )
    }
}
