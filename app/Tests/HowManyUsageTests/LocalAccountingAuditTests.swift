import Foundation
import Testing
@testable import HowManyUsage

struct LocalAccountingAuditTests {
    private let stamp = "2026-11-18T02:00:00Z"
    private let futureStamp = "2026-11-18T04:00:00Z"
    private let todayIndex = ".config/howmanyusage/today-stats-index.json"
    private let historyIndex = ".config/howmanyusage/usage-history-index.json"
    private let codexPath = ".codex/sessions/2026/11/18/rollout.jsonl"
    private let claudePath = ".claude/projects/project/session.jsonl"
    private let piPath = ".pi/agent/sessions/project/session.jsonl"
    private let agyPath = ".gemini/antigravity/brain/conv/.system_generated/logs/transcript.jsonl"
    private let dshPath = ".dsh/sessions/project/session.jsonl.zstd"

    private static let zstd = (
        ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    ).map { URL(fileURLWithPath: $0).appendingPathComponent("zstd") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }

    private func date(_ value: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: value))
    }

    private func fixture(_ body: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hmu-accounting-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }

    @discardableResult
    private func write(_ data: Data, _ path: String, in home: URL) throws -> URL {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    private func line(_ object: [String: Any], newline: Bool = true) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object)
        if newline { data.append(10) }
        return data
    }

    private func append(_ data: Data, to file: URL) throws {
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seekToEnd()
        try writer.write(contentsOf: data)
    }

    private func index(_ path: String, in home: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: home.appendingPathComponent(path))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func cachedFile(_ path: String, from indexPath: String, section: String,
                            in home: URL) throws -> [String: Any] {
        let files = try #require(index(indexPath, in: home)[section] as? [String: [String: Any]])
        let relativePath = "/" + path
        return try #require(files.first { $0.key.hasSuffix(relativePath) }?.value)
    }

    private func snapshot(_ ts: Date, pct: Double? = nil, reset: String? = nil,
                          balance: Double? = nil, currency: String? = nil) -> UsageSnapshot {
        UsageSnapshot(ts: ts, codexWeekly: pct, codexWeeklyReset: reset,
                      claudeWeekly: nil, claudeWeeklyReset: nil, claude5h: nil, claude5hReset: nil,
                      dsBalance: balance, dsBalanceCurrency: currency, dsTodayTokens: nil)
    }

    private func codex(_ id: String, _ tokens: Int, at timestamp: String? = nil) -> [String: Any] {
        ["timestamp": timestamp ?? stamp, "type": "token_usage_record",
         "payload": ["response_id": id, "usage": ["input_tokens": tokens - 1, "output_tokens": 1]]]
    }

    private func claude(_ messageID: String, _ tokens: Int, requestID: String? = nil,
                        at timestamp: String? = nil) -> [String: Any] {
        var result: [String: Any] = [
            "type": "assistant", "timestamp": timestamp ?? stamp,
            "message": ["id": messageID, "model": "claude-sonnet-5-5",
                        "usage": ["input_tokens": tokens - 1, "output_tokens": 1]]
        ]
        result["requestId"] = requestID
        return result
    }

    private func pi(_ tokens: Int, at timestamp: String? = nil) -> [String: Any] {
        ["type": "message", "timestamp": timestamp ?? stamp,
         "message": ["provider": "deepseek", "role": "assistant", "usage": ["totalTokens": tokens]]]
    }

    private func agy(_ step: Int, _ tokens: Int, at timestamp: String? = nil) -> [String: Any] {
        ["type": "PLANNER_RESPONSE", "source": "MODEL", "step_index": step,
         "created_at": timestamp ?? stamp, "input_tokens": tokens]
    }

    @discardableResult
    private func writeDSH(_ data: Data, in home: URL) throws -> URL {
        let source = try write(data, ".dsh/sessions/project/fixture.jsonl", in: home)
        let file = home.appendingPathComponent(dshPath)
        let process = Process()
        let executable: URL = try #require(Self.zstd)
        process.executableURL = executable
        process.arguments = ["-q", "-f", "-o", file.path, source.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationReason == .exit && process.terminationStatus == 0)
        return file
    }

    @Test func walletSpendUsesOnlySnapshotsInTheWalletCurrency() throws {
        let now = try date(stamp)
        let history = [
            snapshot(now.addingTimeInterval(-180), balance: 100),
            snapshot(now.addingTimeInterval(-120), balance: 1_000, currency: "USD"),
            snapshot(now.addingTimeInterval(-60), balance: 98, currency: "cny")
        ]
        let cny = PiUsage.todayCostFromBalance(current: 95, now: now, history: history)
        #expect(cny?.cost == 5)
        #expect(cny?.rechargeObserved == false)
        #expect(PiUsage.todayCostFromBalance(current: 995, currency: "usd", now: now, history: history)?.cost == 5)
    }

    @Test func rebuildsV3TodayIndexAndClassifiesWeeklyWindowsByDuration() throws {
        try fixture { home in
            let boundary = try date("2026-11-18T00:00:00Z")
            let now = try date("2026-11-18T06:00:00Z")
            let first = try line(["type": "event_msg", "timestamp": stamp, "payload": [
                "type": "token_count", "rate_limits": ["primary": ["limit_window_seconds": 604_800, "used_percent": 7]]
            ]])
            let conflicting = try line(["type": "event_msg", "timestamp": futureStamp, "payload": [
                "type": "token_count", "rate_limits": ["primary": [
                    "limit_window_seconds": 18_000, "window_minutes": 10_080, "used_percent": 99]]
            ]])
            try write(first + conflicting, codexPath, in: home)
            let starts = ["codex": boundary]
            _ = TodayStatsScanner.scan(home: home, now: now, windowStarts: starts)
            var old = try index(todayIndex, in: home)
            var oldCodex = try #require(old["codex"] as? [String: [String: Any]])
            let key = try #require(oldCodex.keys.first)
            oldCodex[key]?["pcts"] = []
            old["codex"] = oldCodex
            old["version"] = 3
            try write(JSONSerialization.data(withJSONObject: old), todayIndex, in: home)

            let stats = TodayStatsScanner.scan(home: home, now: now, windowStarts: starts)
            #expect(stats.codexWindowPct == 7)
            #expect(try index(todayIndex, in: home)["version"] as? Int == 4)
        }
    }

    @Test func historyRebuildsV2AndV3IndexesWithUnchangedFileMetadata() throws {
        try fixture { home in
            try write(line(agy(0, 15)), agyPath, in: home)
            let now = try date(futureStamp)
            #expect(UsageHistoryScanner.scan(home: home, now: now).days.last?.antigravity == 15)
            for obsoleteVersion in [2, 3] {
                var obsolete = try index(historyIndex, in: home)
                obsolete["version"] = obsoleteVersion
                var files = try #require(obsolete["files"] as? [String: [String: Any]])
                let key = try #require(files.keys.first)
                files[key]?["antigravitySteps"] = [:]
                obsolete["files"] = files
                try write(JSONSerialization.data(withJSONObject: obsolete), historyIndex, in: home)

                var reads = 0
                let rebuilt = UsageHistoryScanner.scan(home: home, now: now, onFileRead: { _ in reads += 1 })
                #expect(reads == 1)
                #expect(rebuilt.days.last?.antigravity == 15)
                #expect(try index(historyIndex, in: home)["version"] as? Int == 4)
            }
        }
    }

    @Test func weeklyDeltaDetectsManualAndEpochResetsAndRequiresKnownEpochs() throws {
        let now = try date("2026-11-18T08:00:00Z")
        let morning = now.addingTimeInterval(-7_200)
        let reset = "1795500000"
        let first = snapshot(morning, pct: 70, reset: reset)
        let zero = snapshot(now.addingTimeInterval(-60), pct: 0, reset: reset)
        let latest = snapshot(now, pct: 5, reset: reset)
        #expect(TodayStatsScanner.todayWeeklyDeltas(history: [latest, first, zero], now: now)["codex"] == 5)
        let jitter = [
            snapshot(morning, pct: 60, reset: reset),
            snapshot(now.addingTimeInterval(-120), pct: 65, reset: reset),
            snapshot(now.addingTimeInterval(-60), pct: 64, reset: reset),
            snapshot(now, pct: 66, reset: reset)
        ]
        #expect(TodayStatsScanner.todayWeeklyDeltas(history: jitter, now: now)["codex"] == 6)
        let nextWindow = snapshot(now, pct: 75, reset: "1796104800")
        #expect(TodayStatsScanner.todayWeeklyDeltas(history: [first, nextWindow], now: now)["codex"] == 75)
        let sameWindow = snapshot(now, pct: 75, reset: "1795500001")
        #expect(TodayStatsScanner.todayWeeklyDeltas(history: [first, sameWindow], now: now)["codex"] == 5)
        for invalid in [nil, "nan", "inf", "invalid"] as [String?] {
            let noBaseline = snapshot(morning, pct: 70, reset: invalid)
            let noCurrent = snapshot(now, pct: 75, reset: invalid)
            #expect(TodayStatsScanner.todayWeeklyDeltas(history: [noBaseline, latest], now: now)["codex"] == nil)
            #expect(TodayStatsScanner.todayWeeklyDeltas(history: [first, noCurrent], now: now)["codex"] == nil)
        }
    }

    @Test func scannersShareCanonicalCodexAndClaudeAliasAccounting() throws {
        try fixture { home in
            let now = try date(futureStamp)
            let canonical = try line(codex("response-1", 50))
            try write(canonical + canonical, codexPath, in: home)
            try write(canonical, ".codex/sessions/copy.jsonl", in: home)

            try write(line(claude("message-1", 40, requestID: "request-1")), claudePath, in: home)
            let messageOnly = try line(claude("message-1", 60))
            // This row shares the request alias with the first and the message alias with a third copy.
            let bridge = try line(claude("message-2", 30, requestID: "request-1"))
            let laterCopy = try line(claude("message-2", 45))
            try write(messageOnly + bridge + laterCopy, ".claude/projects/copy/session.jsonl", in: home)

            let history = try #require(UsageHistoryScanner.scan(home: home, now: now).days.last)
            let stats = TodayStatsScanner.scan(home: home, now: now, windowStarts: [:])
            #expect(history.codex == 50)
            #expect(history.claude == 60)
            #expect(stats.claudeTodayTokens == history.claude)
            #expect(stats.tokens == history.total)
        }
    }

    @Test func historyMatchesTodayForMixedCanonicalAndLegacyCodexNotifications() throws {
        try fixture { home in
            func quota(_ total: Int, last: Int) throws -> Data {
                try line(["timestamp": stamp, "type": "event_msg", "payload": [
                    "type": "token_count", "info": [
                        "total_token_usage": ["input_tokens": total],
                        "last_token_usage": ["input_tokens": last]]
                ]])
            }
            let sameQuota = try quota(50, last: 50)
            try write(line(codex("response-1", 50)) + sameQuota + sameQuota + quota(80, last: 30), codexPath, in: home)
            let now = try date(futureStamp)
            #expect(UsageHistoryScanner.scan(home: home, now: now).days.last?.codex == 80)
            #expect(TodayStatsScanner.scan(home: home, now: now, windowStarts: [:]).tokens == 80)
        }
    }

    @Test func historyCountsCumulativeOnlyCodexNotificationsAfterCanonicalReconciliation() throws {
        try fixture { home in
            func cumulative(_ total: Int) throws -> Data {
                try line(["timestamp": stamp, "type": "event_msg", "payload": [
                    "type": "token_count", "info": ["total_token_usage": ["input_tokens": total]]
                ]])
            }
            let file = try write(line(codex("response-1", 50)) + cumulative(50), codexPath, in: home)
            let now = try date(futureStamp)
            #expect(UsageHistoryScanner.scan(home: home, now: now).days.last?.codex == 50)
            try append(cumulative(80), to: file)
            #expect(UsageHistoryScanner.scan(home: home, now: now).days.last?.codex == 80)
        }
    }

    @Test func accountingScannersRebuildAfterSameInodeRewriteThatGrowsTheFile() throws {
        try fixture { home in
            let file = try write(line(codex("old", 50)), codexPath, in: home)
            let before = try #require(AccountingJSONL.Metadata(file))
            let now = try date(futureStamp)
            #expect(TodayStatsScanner.scan(home: home, now: now, windowStarts: [:]).tokens == 50)
            #expect(UsageHistoryScanner.scan(home: home, now: now).days.last?.codex == 50)
            let previousDigest = try #require(cachedFile(codexPath, from: todayIndex, section: "codex", in: home)["prefixDigest"] as? String)

            let replacement = try line(codex("new", 10)) + line(codex("next", 20))
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            try writer.truncate(atOffset: 0)
            try writer.write(contentsOf: replacement)
            let after = try #require(AccountingJSONL.Metadata(file))
            #expect(after.inode == before.inode && after.size > before.size)
            #expect(TodayStatsScanner.scan(home: home, now: now, windowStarts: [:]).tokens == 30)
            #expect(UsageHistoryScanner.scan(home: home, now: now).days.last?.codex == 30)

            for (path, section) in [(todayIndex, "codex"), (historyIndex, "files")] {
                var legacy = try index(path, in: home)
                #expect(legacy["version"] as? Int == 4)
                var files = try #require(legacy[section] as? [String: [String: Any]])
                let key = try #require(files.keys.first)
                let digest = try #require(files[key]?.removeValue(forKey: "prefixDigest") as? String)
                #expect(digest != previousDigest)
                legacy[section] = files
                try write(JSONSerialization.data(withJSONObject: legacy), path, in: home)
            }
            #expect(TodayStatsScanner.scan(home: home, now: now, windowStarts: [:]).tokens == 30)
            #expect(UsageHistoryScanner.scan(home: home, now: now).days.last?.codex == 30)
            #expect(try cachedFile(codexPath, from: todayIndex, section: "codex", in: home)["prefixDigest"] is String)
            #expect(try cachedFile(codexPath, from: historyIndex, section: "files", in: home)["prefixDigest"] is String)
        }
    }

    @Test func accountingScanCommitsAppendsMadeAfterEnumeration() throws {
        struct Entry: AccountingFileCache {
            var modified = Date.distantPast
            var size = 0
            var inode: UInt64?
            var parsedOffset: UInt64 = 0
            var prefixDigest: String?
            var coveredFrom = Date.distantPast
            var upperBound = Date.distantPast
            var hadFutureEntries = false
            var ids: [Int] = []
        }
        try fixture { home in
            let first = try line(["timestamp": stamp, "id": 1])
            let second = try line(["timestamp": stamp, "id": 2])
            let third = try line(["timestamp": stamp, "id": 3])
            let file = try write(first, codexPath, in: home)
            let now = try date(futureStamp)
            func scan(_ metadata: AccountingJSONL.Metadata, old: Entry? = nil) -> Entry? {
                AccountingJSONL.scan(file, metadata: metadata, old: old, from: .distantPast, now: now,
                                     includesNow: true) { entry, _, row in
                    if let id = row["id"] as? Int { entry.ids.append(id) }
                }?.committed
            }

            let enumerated = try #require(AccountingJSONL.Metadata(file))
            try append(second, to: file)
            let cold = try #require(scan(enumerated))
            #expect(cold.ids == [1, 2])
            #expect(cold.size == first.count + second.count)
            let warmMetadata = try #require(AccountingJSONL.Metadata(file))
            try append(third, to: file)
            try FileManager.default.setAttributes([.modificationDate: warmMetadata.modified.addingTimeInterval(10)],
                                                  ofItemAtPath: file.path)
            let appended = try #require(scan(warmMetadata, old: cold))
            #expect(appended.ids == [1, 2, 3])
            #expect(appended.parsedOffset == UInt64(first.count + second.count + third.count))
            #expect(appended.modified == AccountingJSONL.Metadata(file)?.modified)

            // An inode replacement after enumeration requires a fresh scan.
            let previous = try #require(AccountingJSONL.Metadata(file))
            try first.write(to: file, options: .atomic)
            let replaced = try #require(scan(previous, old: appended))
            #expect(replaced.inode != previous.inode)
            #expect(replaced.ids == [1])

            // A disappearing path leaves the last valid contribution available for this scan.
            let latest = try #require(AccountingJSONL.Metadata(file))
            try FileManager.default.removeItem(at: file)
            #expect(scan(latest, old: replaced)?.ids == [1])
        }
    }

    @Test(.enabled(if: LocalAccountingAuditTests.zstd != nil, "Requires the optional zstd CLI"))
    func historyAndPiUseTheSameLegacyDSHUsageAndPromptTimestamps() throws {
        try fixture { home in
            let ms = try date(stamp).timeIntervalSince1970 * 1_000
            let prompt = try line(["type": "user/message", "time": ms, "data": ["content": "fixture"]])
            let legacy = try line(["type": "assistant/chunk", "time": ms, "data": [
                "chunk": ["type": "usage", "usage": ["inputTokens": 20, "cacheReadTokens": 30, "outputTokens": 10]]
            ]])
            let context = try line(["type": "request/header", "data": ["header": ["config": ["model": "deepseek-v4-pro"]]]])
            let modern = try line(["type": "assistant/message", "time": ms, "data": [
                "turn": 1, "step": 2, "usage": ["inputTokens": 10, "outputTokens": 5]
            ]])
            try writeDSH(prompt + legacy + context + modern + modern, in: home)
            let now = try date(futureStamp)
            let daily = try #require(UsageHistoryScanner.scan(home: home, now: now).days.last)
            #expect(daily.deepseek == 75)
            #expect(daily.deepseek == PiUsage.todayDeepSeek(home: home, now: now).totalTokens)
            #expect(daily.prompts == 1)
        }
    }

    @Test(.enabled(if: LocalAccountingAuditTests.zstd != nil, "Requires the optional zstd CLI"))
    func historyAndPiStreamLargeDSHSessionsAndRetainUsageOnDecompressionFailure() throws {
        try fixture { home in
            let ms = try date(stamp).timeIntervalSince1970 * 1_000
            func usage(_ tokens: Int, newline: Bool = true) throws -> Data {
                try line(["type": "assistant/chunk", "time": ms, "data": [
                    "chunk": ["type": "usage", "usage": ["inputTokens": tokens]]
                ]], newline: newline)
            }
            let limit = 32 * 1_048_576
            let padding = "{\"type\":\"ignored\",\"text\":\"\(String(repeating: "x", count: 4_096))\"}\n"
            var data = try usage(15)
            data.append(contentsOf: String(repeating: padding, count: 8_192).utf8)
            data.append(try line(["type": "user/message", "time": ms]))
            data.append(try usage(25, newline: false))
            #expect(data.count > limit)
            let file = try writeDSH(data, in: home)
            #expect(Zstd.decompress(file, maxBytes: limit) == nil)
            let now = try date(futureStamp)
            #expect(PiUsage.todayDeepSeek(home: home, now: now).totalTokens == 40)
            let day = try #require(UsageHistoryScanner.scan(home: home, now: now).days.last)
            #expect(day.deepseek == 40 && day.prompts == 1)

            try writeDSH(usage(999), in: home)
            try append(Data(repeating: 0xff, count: 32), to: file)
            #expect(PiUsage.dshSessionSummary(file: file) == nil)
            #expect(PiUsage.todayDeepSeek(home: home, now: now).totalTokens == 40)
            let cached = try #require(UsageHistoryScanner.scan(home: home, now: now).days.last)
            #expect(cached.deepseek == 40 && cached.prompts == 1)
        }
    }

    @Test func historyRescansUnchangedFilesWhenFutureTimestampsBecomeEligible() throws {
        try fixture { home in
            try write(line(codex("r1", 10)) + line(codex("r2", 20, at: futureStamp)), codexPath, in: home)
            try write(line(claude("m1", 10)) + line(claude("m2", 20, at: futureStamp)), claudePath, in: home)
            try write(line(pi(10)) + line(pi(20, at: futureStamp)), piPath, in: home)
            try write(line(agy(0, 10)) + line(agy(1, 20, at: futureStamp), newline: false), agyPath, in: home)
            let paths = [codexPath, claudePath, piPath, agyPath]
            let early = try date("2026-11-18T03:00:00Z")
            let late = try date("2026-11-18T05:00:00Z")
            #expect(UsageHistoryScanner.scan(home: home, now: early).days.last?.total == 40)
            for path in paths {
                #expect(try cachedFile(path, from: historyIndex, section: "files", in: home)["hadFutureEntries"] as? Bool == true)
            }
            var reads: [URL] = []
            #expect(UsageHistoryScanner.scan(home: home, now: late, onFileRead: { reads.append($0) }).days.last?.total == 120)
            #expect(reads.count == paths.count)
            #expect(UsageHistoryScanner.scan(home: home, now: late.addingTimeInterval(60)).days.last?.total == 120)
        }
    }

    @Test func cursorsResumeAppendsAndKeepCompleteTailsProvisional() throws {
        try fixture { home in
            let now = try date(futureStamp)
            let starts = ["codex": try date("2026-11-18T01:00:00Z"), "claude": try date("2026-11-18T01:00:00Z")]
            let padding = Data(String(repeating: "{\"type\":\"ignored\",\"text\":\"\(String(repeating: "x", count: 1_024))\"}\n",
                                      count: 1_100).utf8)
            let codexStart = try line(["timestamp": stamp, "type": "turn_context", "payload": ["model": "gpt-6.1-sol"]])
            let claudeStart = try line(["timestamp": stamp, "type": "user", "message": ["content": "fixture"]])
            let codexPrefix = padding + codexStart + (try line(codex("r1", 10)))
            let claudePrefix = padding + claudeStart + (try line(claude("m1", 20)))
            let codexFile = try write(codexPrefix, codexPath, in: home)
            let claudeFile = try write(claudePrefix, claudePath, in: home)
            let piFile = try write(line(pi(3)), piPath, in: home)
            let agyFile = try write(line(agy(0, 4)), agyPath, in: home)

            func today() -> TodayStats { TodayStatsScanner.scan(home: home, now: now, windowStarts: starts) }
            func history() -> UsageHistory { UsageHistoryScanner.scan(home: home, now: now) }
            func checkCursors(_ codexOffset: Int, _ claudeOffset: Int) throws {
                for (path, section, offset) in [(codexPath, "codex", codexOffset), (claudePath, "claude", claudeOffset)] {
                    #expect(try cachedFile(path, from: todayIndex, section: section, in: home)["parsedOffset"] as? Int == offset)
                    #expect(try cachedFile(path, from: historyIndex, section: "files", in: home)["parsedOffset"] as? Int == offset)
                }
            }
            #expect(today().tokens == 34)
            #expect(history().days.last?.total == 37)
            try checkCursors(codexPrefix.count, claudePrefix.count)

            let codexTail = try line(codex("r2", 30), newline: false)
            let claudeTail = try line(claude("m2", 40), newline: false)
            try append(codexTail, to: codexFile)
            try append(claudeTail, to: claudeFile)
            try append(line(pi(5)), to: piFile)
            try append(line(agy(0, 8)), to: agyFile)

            let provisional = today()
            #expect(provisional.tokens == 108)
            #expect(provisional.codexWindowTokens == 40)
            #expect(provisional.claudeWindowTokens == 60)
            #expect(history().days.last?.total == 116)
            #expect(today().tokens == provisional.tokens)
            try checkCursors(codexPrefix.count, claudePrefix.count)

            try append(Data([10]), to: codexFile)
            try append(Data([10]), to: claudeFile)
            let committed = today()
            let committedHistory = history()
            try checkCursors(codexPrefix.count + codexTail.count + 1, claudePrefix.count + claudeTail.count + 1)
            #expect(committed.tokens == provisional.tokens)
            #expect(committedHistory.days.last?.total == 116)

            for indexPath in [todayIndex, historyIndex] {
                try FileManager.default.removeItem(at: home.appendingPathComponent(indexPath))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            #expect(try encoder.encode(today()) == encoder.encode(committed))
            #expect(try encoder.encode(history()) == encoder.encode(committedHistory))
        }
    }

    @Test(.enabled(if: LocalAccountingAuditTests.zstd != nil, "Requires the optional zstd CLI"))
    func piAndDSHCachesEvictExpiredAndDeletedSessionFiles() throws {
        try fixture { home in
            let piFile = try write(line(pi(10)), piPath, in: home)
            let ms = try date(stamp).timeIntervalSince1970 * 1_000
            let dshFile = try writeDSH(line(["type": "assistant/chunk", "time": ms, "data": [
                "chunk": ["type": "usage", "usage": ["inputTokens": 15]]
            ]]), in: home)
            let now = try date(futureStamp)
            #expect(PiUsage.todayDeepSeek(home: home, now: now).totalTokens == 25)
            #expect(PiUsage.cachedSessionPaths(home: home).count == 2)

            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3 * 86_400)],
                                                  ofItemAtPath: piFile.path)
            try FileManager.default.removeItem(at: dshFile)
            #expect(PiUsage.todayDeepSeek(home: home, now: now).totalTokens == 0)
            #expect(PiUsage.cachedSessionPaths(home: home).isEmpty)
        }
    }
}
