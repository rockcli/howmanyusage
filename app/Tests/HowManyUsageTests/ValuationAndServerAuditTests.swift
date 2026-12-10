import Foundation
import Testing
@testable import HowManyUsage

struct ValuationAndServerAuditTests {
    private typealias Server = CodexServerUsage

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func sample(at timestamp: Date, percent: Double, reset: Date) -> UsageSnapshot {
        let resetEpoch = String(reset.timeIntervalSince1970)
        return UsageSnapshot(ts: timestamp, codexWeekly: percent, codexWeeklyReset: resetEpoch,
                             claudeWeekly: percent, claudeWeeklyReset: resetEpoch,
                             claude5h: nil, claude5hReset: nil, antigravityWeekly: percent,
                             dsBalance: nil, dsTodayTokens: nil)
    }

    private func cloudDay(_ date: String, tokens: Int) -> Server.Day {
        .init(date: date, local: .zero, cloud: .init(uncached: tokens), other: .zero)
    }

    @Test func snapshotDecodingRejectsOverflowAtEachLevelAndInMemoryCountsSaturate() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let timestamp = date("2026-11-17T12:00:00Z")
        let maxCounts = Server.TokenCounts(uncached: Int.max)
        let one = Server.TokenCounts(uncached: 1, cached: 1)
        let invalidCounts = Server.TokenCounts(uncached: Int.max, cached: 1, output: 0)
        let negativeCounts = Server.TokenCounts(uncached: -1, cached: 2)
        let maxDay = cloudDay("2026-11-16", tokens: Int.max)
        let smallDay = cloudDay("2026-11-17", tokens: 1)
        let dayOverflow = Server.Day(date: maxDay.date, local: one, cloud: maxCounts, other: .zero)
        for days in [
            [.init(date: maxDay.date, local: invalidCounts, cloud: .zero, other: .zero)],
            [.init(date: maxDay.date, local: negativeCounts, cloud: .zero, other: .zero)],
            [dayOverflow],
            [maxDay, smallDay],
        ] {
            let data = try encoder.encode(Server.Snapshot(fetchedAt: timestamp, days: days))
            #expect(throws: DecodingError.self) { try decoder.decode(Server.Snapshot.self, from: data) }
        }

        let valid = try encoder.encode(Server.Snapshot(fetchedAt: timestamp, days: [maxDay]))
        #expect(try decoder.decode(Server.Snapshot.self, from: valid).totalTokens == Int.max)
        #expect(invalidCounts.total == Int.max)
        #expect((maxCounts + one).uncached == Int.max)
        let oversized = Server.Snapshot(fetchedAt: timestamp, days: [maxDay, dayOverflow, smallDay])
        #expect(oversized.cloudTokens == Int.max)
        #expect(oversized.totalTokens == Int.max)
        #expect(oversized.cloudTokenShare() == 1)
        let localOverflow = Server.Snapshot(fetchedAt: timestamp, days: [
            .init(date: maxDay.date, local: maxCounts, cloud: .zero, other: .zero),
            .init(date: smallDay.date, local: one, cloud: .zero, other: .zero),
        ])
        #expect(localOverflow.localTokens == Int.max)
    }

    @Test func snapshotDecodingRejectsInvalidQuotaPercentages() throws {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        let timestamp = date("2026-11-17T12:00:00Z")
        let day = cloudDay("2026-11-17", tokens: 50)
        for percent in [-1, 101, Double.nan, .infinity, -.infinity] {
            let conversation = Server.Conversation(id: "test", weeklyPct: percent, status: "partial",
                                                   hasLocalRollout: false)
            let invalidThread = try encoder.encode(Server.Snapshot(fetchedAt: timestamp, days: [day],
                                                                    conversations: [conversation]))
            #expect(throws: DecodingError.self) { try decoder.decode(Server.Snapshot.self, from: invalidThread) }
            for snapshot in [
                Server.Snapshot(fetchedAt: timestamp, days: [day], cloudQuotaPct: percent, localQuotaPct: 10),
                Server.Snapshot(fetchedAt: timestamp, days: [day], cloudQuotaPct: 10, localQuotaPct: percent),
            ] {
                let decoded = try decoder.decode(Server.Snapshot.self, from: encoder.encode(snapshot))
                #expect(decoded.cloudQuotaPct == (snapshot.cloudQuotaPct == 10 ? 10 : nil))
                #expect(decoded.localQuotaPct == (snapshot.localQuotaPct == 10 ? 10 : nil))
                #expect(decoded.days.map(\.date) == [day.date])
                #expect(decoded.days.map(\.cloud) == [day.cloud])
            }
        }
    }

    @Test func attributionOverOneHundredPercentPreservesDailyCountsOnRoundTrip() throws {
        let rows = [
            Server.ThreadRow(id: "01a11a1f-fa4a-72a7-808a-d477cc495038", pct: 60, status: "partial"),
            Server.ThreadRow(id: "01a11787-453d-700a-8f53-c57a8e1640fb", pct: 45, status: "partial"),
        ]
        let windowStart = date("2026-10-01T00:00:00Z")
        let day = cloudDay("2026-10-10", tokens: 1_000_000)
        for localIDs in [Set<String>(), Set(rows.map(\.id))] {
            let attribution = Server.attribute(rows: rows, localIDs: localIDs, windowStart: windowStart)
            #expect(attribution.cloudPct == nil)
            #expect(attribution.localPct == nil)
            let snapshot = Server.Snapshot(fetchedAt: date("2026-10-10T12:00:00Z"), days: [day],
                                           conversations: attribution.conversations,
                                           cloudQuotaPct: attribution.cloudPct, localQuotaPct: attribution.localPct)
            let decoded = try JSONDecoder().decode(Server.Snapshot.self, from: JSONEncoder().encode(snapshot))
            #expect(decoded.conversations.map(\.weeklyPct) == [60, 45])
            #expect(decoded.days.map(\.date) == [day.date])
            #expect(decoded.days.map(\.cloud) == [day.cloud])
            #expect(decoded.cloudQuotaPct == nil)
            #expect(decoded.localQuotaPct == nil)
        }
    }

    @Test func valuationAndReportExtrapolateAfterTheObservedBoundary() throws {
        let start = date("2026-11-16T12:00:00Z")
        let now = date("2026-11-17T12:00:00Z")
        let reset = date("2026-11-22T12:00:00Z")
        let history = [sample(at: start, percent: 70, reset: reset)]
        let snapshotsWithInvalidFirst = [
            sample(at: start, percent: .infinity, reset: reset),
            sample(at: start.addingTimeInterval(-1), percent: 40, reset: reset),
        ] + history
        for id in ["codex", "claude", "antigravity"] {
            #expect(WeeklyWindow.observedPercent(id: id, windowStart: start, usedPercent: 80,
                                                history: snapshotsWithInvalidFirst) == 10)
            #expect(WeeklyWindow.observedPercent(id: id, windowStart: start, usedPercent: 80, history: []) == 80)
        }

        let stats = TodayStats(codexWindowCostUSD: 6, codexWindowTokens: 1_000_000, codexWindowStart: start,
                               claudeWindowCostUSD: 10, claudeWindowTokens: 1_000_000, claudeWindowStart: start)
        let claude = try #require(ClaudeValue.monthlyValue(stats: stats, boundary: start, usedPercent: 80, history: history))
        let monthly = 100.0 * 30.44 / 7
        #expect(abs(claude - monthly) < 1e-6)
        #expect(ClaudeValue.weeklyLimitText(stats: stats, boundary: start, usedPercent: 80, history: history) == "10M/wk")
        #expect(ClaudeValue.monthlyValue(stats: stats, boundary: start, usedPercent: 70, history: history) == nil)
        #expect(ClaudeValue.weeklyLimitText(stats: stats, boundary: start, usedPercent: 69, history: history) == nil)

        let server = Server.Snapshot(fetchedAt: now, days: [
            cloudDay("2026-11-15", tokens: 50_000_000),
            cloudDay("2026-11-16", tokens: 2_000_000),
            cloudDay("2026-11-17", tokens: 1_000_000),
            cloudDay("2026-11-18", tokens: 50_000_000),
        ])
        #expect(server.cloudTokensInWindow(windowStart: start, now: now) == 2_000_000)
        #expect(server.cloudTokensInWindow(windowStart: nil, now: now) == nil)
        #expect(server.cloudTokensInWindow(windowStart: now, now: now) == nil)
        let header = Server.codexHeaderValuation(serverUsage: server, todayStats: stats, windowStart: start,
                                                  usedPercent: 80, plan: "pro 5x", now: now, history: history)
        #expect(abs((header.monthlyUSD ?? 0) - monthly) < 1e-6)
        #expect(header.weeklyLimitText == "30M/wk")
        #expect(header.suffix == "4× · 30M/wk")

        let weekly = RateWindow(kind: "weekly", usedPercent: 80, used: nil, limit: nil,
                                remaining: nil, resetAt: reset, resetsInSeconds: nil)
        let provider = ProviderResult(id: "codex", name: "Codex", plan: "pro 5x", weekly: weekly,
                                      fiveHour: nil, balance: nil, todayUsage: nil, error: nil)
        let stateDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tempStateURL = stateDirectory.appendingPathComponent("state.json")
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let report = StateStore.withCustomURL(tempStateURL) {
            Render.textReport([provider], logStats: stats, now: now, history: history, codexServerUsage: { server })
        }
        let suffix = try #require(header.suffix)
        #expect(report.split(separator: "\n").contains("Codex(5x)  \(suffix)"))
    }

    @Test func cloudFetchBeforeSameDayResetContributesOnlyProjectedSpend() throws {
        let fetchedAt = date("2026-11-17T09:00:00Z")
        let start = date("2026-11-17T12:00:00Z")
        let now = date("2026-11-17T16:00:00Z")
        let server = Server.Snapshot(fetchedAt: fetchedAt, days: [
            cloudDay("2026-11-16", tokens: 12_000_000),
            cloudDay("2026-11-17", tokens: 9_000_000),
        ])
        #expect(server.cloudTokensInWindow(windowStart: start, now: now) == 0)
        #expect(server.cloudTokensInWindow(windowStart: fetchedAt, now: now) == 0)
        #expect(server.cloudTokensInWindow(windowStart: date("2026-11-17T06:00:00Z"), now: now) == 3_000_000)
        let projected = try #require(server.cloudUSD(windowStart: start, using: CodexValue.cloudPricing,
                                                     now: now, history: []))
        #expect(abs(projected - 4) < 1e-6)
    }

    @Test func oldSnapshotsAndOldReferenceDaysDoNotProjectCloudSpend() throws {
        let start = date("2026-11-16T12:00:00Z")
        let now = date("2026-11-17T12:00:00Z")
        let old = date("2026-10-27T12:00:00Z")
        let history = [sample(at: start, percent: 70, reset: now.addingTimeInterval(5 * 86_400))]
        var server = Server.Snapshot(fetchedAt: old, days: [cloudDay("2026-10-26", tokens: 50_000_000)])
        let result = Server.codexExtrapolatedValue(serverUsage: server, windowStart: start, usedPercent: 80,
                                                   localUSD: 10, now: now, history: history)
        #expect((result.cloudUSD ?? 0) == 0)
        #expect(result.weekly == 100)
        #expect(server.cloudTokensInWindow(windowStart: start, now: now) == 0)

        server.fetchedAt = now
        #expect(server.cloudUSD(windowStart: start, using: CodexValue.cloudPricing, now: now, history: history) == nil)
        server.fetchedAt = old
        server.days.append(cloudDay("2026-11-16", tokens: 1_000_000))
        #expect(server.cloudUSD(windowStart: start, using: CodexValue.cloudPricing, now: now, history: history) == 0)

        server.fetchedAt = now
        server.days = [cloudDay("2026-11-17", tokens: 500_000)]
        let observedToday = try #require(server.cloudUSD(windowStart: start, using: CodexValue.cloudPricing,
                                                         now: now, history: history))
        #expect(abs(observedToday - 1) < 1e-6)
    }

    @Test func harvestEnforcesBudgetAndResumesAtTheCachedOffset() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("codex-log-audit-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let log = root.appendingPathComponent("desktop.log")
        let first = "01a11a1f-fa4a-72a7-808a-d477cc495038"
        let second = "01a11787-453d-700a-8f53-c57a8e1640fb"
        let third = "01a12083-7722-76a1-91a1-aa0c41d708d1"
        let since = Date().addingTimeInterval(-3600)
        func harvest(budget: Int = 150 * 1024 * 1024) -> (ids: [String], bytesRead: Int) {
            Server.harvestConversationIDsWithStats(since: since, logsRoot: root, byteBudget: budget)
        }
        func append(_ text: String) throws -> Int {
            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            let data = Data(text.utf8)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            return data.count
        }

        // An oversized, non-UTF-8 line splits the first marker across two read chunks.
        var bytes = Data(repeating: 0xff, count: 256 * 1024 - 6)
        bytes.append(contentsOf: "conversationId=\(first)\nconversationId=\(second.prefix(10))".utf8)
        let byteBudget = bytes.count
        bytes.append(contentsOf: "\(second.dropFirst(10))\n".utf8)
        try bytes.write(to: log)

        let limited = harvest(budget: byteBudget)
        #expect(limited.bytesRead == byteBudget)
        #expect(limited.ids == [first])
        let remaining = harvest()
        #expect(remaining.bytesRead == bytes.count - byteBudget)
        #expect(Set(remaining.ids) == [first, second])
        #expect(harvest().bytesRead == 0)

        let appended = try append("conversationId=\(third.prefix(18))")
        let partial = harvest()
        #expect(partial.bytesRead == appended)
        #expect(Set(partial.ids) == [first, second])
        let completed = try append("\(third.dropFirst(18))\n")
        let grown = harvest()
        #expect(grown.bytesRead == completed)
        #expect(Set(grown.ids) == [first, second, third])

        let replacementID = "01a11a38-86eb-7c40-b9c4-2e967d1db2fb"
        let inode = try #require(fm.attributesOfItem(atPath: log.path)[.systemFileNumber] as? NSNumber)
        let oldOffset = bytes.count + appended + completed
        // Keep the first 4096 bytes identical and place the new ID before the old cursor.
        var longerLog = Data(bytes.prefix(4096))
        longerLog.append(contentsOf: "\nconversationId=\(replacementID)\n".utf8)
        longerLog.append(Data(repeating: 0x78, count: oldOffset - longerLog.count + 1))
        let rewriting = try FileHandle(forWritingTo: log)
        try rewriting.truncate(atOffset: 0)
        try rewriting.write(contentsOf: longerLog)
        try rewriting.close()
        #expect(try fm.attributesOfItem(atPath: log.path)[.systemFileNumber] as? NSNumber == inode)
        let rewritten = harvest()
        #expect(rewritten.bytesRead == longerLog.count)
        #expect(rewritten.ids == [replacementID])

        let replacement = "conversationId=\(third)\n"
        let handle = try FileHandle(forWritingTo: log)
        try handle.truncate(atOffset: 0)
        try handle.close()
        let shortSize = try append(replacement)
        let truncated = harvest()
        #expect(truncated.bytesRead == shortSize)
        #expect(truncated.ids == [third])

        let newLog = "conversationId=\(first) changed inode\n"
        try newLog.write(to: log, atomically: true, encoding: .utf8)
        let rotated = harvest()
        #expect(rotated.bytesRead == newLog.utf8.count)
        #expect(rotated.ids == [first])
    }

    @Test func utc8ClockUsesTheCorrectTimeAcrossTimeZonesAndSeasons() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let summer = date("2026-07-01T20:05:00Z")
        let winter = date("2026-01-01T17:30:00Z")
        #expect(newYork.isDaylightSavingTime(for: summer))
        #expect(!newYork.isDaylightSavingTime(for: winter))
        for (instant, expected) in [(summer, " (UTC+8 04:05)"), (winter, " (UTC+8 01:30)")] {
            #expect(Render.utc8Suffix(for: instant, localTimeZone: utc) == expected)
            #expect(Render.utc8Suffix(for: instant, localTimeZone: shanghai) == "")
            #expect(Render.utc8Suffix(for: instant, localTimeZone: newYork) == expected)
        }
    }
}
