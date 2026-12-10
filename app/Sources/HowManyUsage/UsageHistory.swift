import Foundation

/// Local observed activity. Missing days remain unknown because session logs can be
/// deleted or unavailable; absence of a record cannot prove absence of activity.
struct UsageHistory: Codable, Sendable {
    struct Day: Codable, Sendable {
        let date: Date
        var codex = 0
        var claude = 0
        var deepseek = 0
        var antigravity = 0
        var prompts = 0
        var observed = false
        var total: Int { UsageNumbers.sum(codex, claude, deepseek, antigravity) }

        init(date: Date, codex: Int = 0, claude: Int = 0, deepseek: Int = 0, antigravity: Int = 0, prompts: Int = 0, observed: Bool = false) {
            self.date = date
            self.codex = codex
            self.claude = claude
            self.deepseek = deepseek
            self.antigravity = antigravity
            self.prompts = prompts
            self.observed = observed
        }

        enum CodingKeys: String, CodingKey {
            case date, codex, claude, deepseek, antigravity, prompts, observed
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            date = try c.decode(Date.self, forKey: .date)
            codex = try c.decodeIfPresent(Int.self, forKey: .codex) ?? 0
            claude = try c.decodeIfPresent(Int.self, forKey: .claude) ?? 0
            deepseek = try c.decodeIfPresent(Int.self, forKey: .deepseek) ?? 0
            antigravity = try c.decodeIfPresent(Int.self, forKey: .antigravity) ?? 0
            prompts = try c.decodeIfPresent(Int.self, forKey: .prompts) ?? 0
            observed = try c.decodeIfPresent(Bool.self, forKey: .observed) ?? false
        }
    }
    var days: [Day]
}

enum UsageHistoryScanner {
    static let antigravityBrainDirs = [
        ".gemini/antigravity/brain",
        ".gemini/antigravity-ide/brain",
        ".gemini/antigravity-cli/brain"
    ]

    /// Discover Antigravity transcripts across CLI and client data roots, deduplicating
    /// conversations that exist in multiple roots (e.g. after IDE migration) by conversation ID.
    static func antigravityTranscriptFiles(home: URL, modifiedSince: Date? = nil) -> [URL] {
        let fm = FileManager.default
        var best: [String: (url: URL, modified: Date, size: Int)] = [:]
        for rel in antigravityBrainDirs {
            let brain = home.appendingPathComponent(rel)
            guard let convDirs = try? fm.contentsOfDirectory(
                at: brain,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for convDir in convDirs {
                let convID = convDir.lastPathComponent
                let transcript = convDir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                guard let values = try? transcript.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true,
                      let modified = values.contentModificationDate else { continue }
                if let since = modifiedSince, modified < since { continue }
                let size = values.fileSize ?? 0
                if let existing = best[convID] {
                    if modified > existing.modified || (modified == existing.modified && size > existing.size) {
                        best[convID] = (transcript, modified, size)
                    }
                } else {
                    best[convID] = (transcript, modified, size)
                }
            }
        }
        return best.values.sorted { $0.modified > $1.modified }.map(\.url)
    }

    private struct CodexResponse: Codable {
        let id: String
        let ts: Date
        let tokens: Int
    }

    private struct AntigravityStep: Codable {
        let ts: Date
        let tokens: Int
    }

    private struct FileCache: AccountingFileCache {
        var modified = Date.distantPast
        var size = 0
        var inode: UInt64?
        var parsedOffset: UInt64 = 0
        var prefixDigest: String?
        var coveredFrom = Date.distantPast
        var upperBound = Date.distantPast
        var hadFutureEntries = false
        var days: [Date: UsageHistory.Day] = [:]
        var claudeRequests: [ClaudeAccounting.Request] = []
        var codexState = CodexAccountingState()
        var codexResponses: [CodexResponse] = []
        var antigravitySteps: [Int: [Date: AntigravityStep]] = [:]
    }

    private struct Cache: Codable {
        var version = 4
        var files: [String: FileCache] = [:]
    }
    private static func cacheDirectory(_ home: URL) -> URL {
        home.appendingPathComponent(".config/howmanyusage", isDirectory: true)
    }
    static let weeks = 14
    static let dayCount = weeks * 7

    static func loadSnapshot(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date()) -> UsageHistory? {
        let path = cacheDirectory(home).appendingPathComponent("usage-history.json")
        guard let data = try? Data(contentsOf: path), let history = try? JSONDecoder().decode(UsageHistory.self, from: data) else { return nil }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let today = cal.startOfDay(for: now)
        let lookup = Dictionary(history.days.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last })
        return UsageHistory(days: (0..<dayCount).map { offset in
            let day = cal.date(byAdding: .day, value: offset - (dayCount - 1), to: today)!
            return lookup[day] ?? UsageHistory.Day(date: day)
        })
    }
    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date(),
                     onFileRead: ((URL) -> Void)? = nil,
                     progress: ((UsageHistory) -> Void)? = nil) -> UsageHistory {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -(dayCount - 1), to: today)!
        var days = (0..<dayCount).map { UsageHistory.Day(date: calendar.date(byAdding: .day, value: $0, to: start)!) }
        let directory = cacheDirectory(home)
        let indexURL = directory.appendingPathComponent("usage-history-index.json")
        let snapshotURL = directory.appendingPathComponent("usage-history.json")
        let oldCache = (try? Data(contentsOf: indexURL)).flatMap { try? JSONDecoder().decode(Cache.self, from: $0) }
        let oldFiles = oldCache?.version == 4 ? (oldCache?.files ?? [:]) : [:]
        var nextFiles: [String: FileCache] = [:]
        var requests = ClaudeAccounting.Requests()
        var responseIDs = Set<String>()
        let hadSnapshot = FileManager.default.fileExists(atPath: snapshotURL.path)
        var lastCheckpoint = Date()
        var lastUpdate = Date.distantPast

        func index(_ date: Date) -> Int? {
            guard date >= start, date <= now, let i = calendar.dateComponents([.day], from: start, to: date).day,
                  days.indices.contains(i) else { return nil }
            return i
        }
        func history() -> UsageHistory {
            var combined = days
            for request in requests.values {
                guard let i = index(request.timestamp) else { continue }
                combined[i].claude = UsageNumbers.sum(combined[i].claude, request.tokens)
                combined[i].observed = true
            }
            return UsageHistory(days: combined)
        }
        func publish(force: Bool = false) {
            guard progress != nil, force || Date().timeIntervalSince(lastUpdate) >= 1 else { return }
            lastUpdate = Date()
            progress?(history())
        }
        func record(_ count: Int, at ts: Date, in entry: inout FileCache,
                    field: WritableKeyPath<UsageHistory.Day, Int>) {
            guard count > 0, ts >= entry.coveredFrom else { return }
            let day = calendar.startOfDay(for: ts)
            var bucket = entry.days[day] ?? UsageHistory.Day(date: day)
            bucket[keyPath: field] = UsageNumbers.sum(bucket[keyPath: field], count)
            bucket.observed = true
            entry.days[day] = bucket
        }
        func merge(_ entry: FileCache) {
            for day in entry.days.values {
                guard let i = index(day.date) else { continue }
                days[i].codex = UsageNumbers.sum(days[i].codex, day.codex)
                days[i].deepseek = UsageNumbers.sum(days[i].deepseek, day.deepseek)
                days[i].antigravity = UsageNumbers.sum(days[i].antigravity, day.antigravity)
                days[i].prompts = UsageNumbers.sum(days[i].prompts, day.prompts)
                days[i].observed = days[i].observed || day.observed
            }
            for response in entry.codexResponses {
                guard let i = index(response.ts), responseIDs.insert(response.id).inserted, response.tokens > 0 else {
                    continue
                }
                days[i].codex = UsageNumbers.sum(days[i].codex, response.tokens)
                days[i].observed = true
            }
            for request in entry.claudeRequests where index(request.timestamp) != nil {
                requests.merge(request)
            }
            for byDay in entry.antigravitySteps.values {
                let best = byDay.values.filter { index($0.ts) != nil }.max {
                    $0.tokens == $1.tokens ? $0.ts > $1.ts : $0.tokens < $1.tokens
                }
                guard let best, let i = index(best.ts) else { continue }
                days[i].antigravity = UsageNumbers.sum(days[i].antigravity, best.tokens)
                days[i].observed = true
            }
        }
        func finishFile(_ file: URL, committed: FileCache, current: FileCache) {
            nextFiles[file.path] = committed
            merge(current)
            publish()
            if Date().timeIntervalSince(lastCheckpoint) >= 10 {
                lastCheckpoint = Date()
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let checkpoint = oldFiles.merging(nextFiles) { _, new in new }
                if let data = try? JSONEncoder().encode(Cache(files: checkpoint)) { try? data.write(to: indexURL, options: .atomic) }
                if !hadSnapshot, let data = try? JSONEncoder().encode(history()) { try? data.write(to: snapshotURL, options: .atomic) }
            }
        }
        func process(_ file: URL, _ metadata: AccountingJSONL.Metadata,
                     _ consume: (inout FileCache, Date, [String: Any]) -> Void) {
            guard let scanned = AccountingJSONL.scan(file, metadata: metadata, old: oldFiles[file.path],
                                                    from: start, now: now, includesNow: true,
                                                    onFileRead: onFileRead, consume: consume) else { return }
            finishFile(file, committed: scanned.committed, current: scanned.current)
        }

        publish(force: true)
        for (file, meta) in AccountingJSONL.files(in: home.appendingPathComponent(".codex/sessions"), modifiedSince: start) {
            process(file, meta) { entry, ts, row in
                let type = row["type"] as? String
                guard let payload = row["payload"] as? [String: Any] else { return }
                if let usage = entry.codexState.consume(type: type, payload: payload, cumulativeFallback: true),
                   ts >= entry.coveredFrom {
                    if let id = usage.responseID {
                        entry.codexResponses.append(CodexResponse(id: id, ts: ts, tokens: usage.tokens))
                    } else {
                        record(usage.tokens, at: ts, in: &entry, field: \.codex)
                    }
                }
                if type == "event_msg", payload["type"] as? String == "user_message", payload["message"] is String {
                    record(1, at: ts, in: &entry, field: \.prompts)
                }
            }
        }
        for (file, meta) in AccountingJSONL.files(in: home.appendingPathComponent(".claude/projects"), modifiedSince: start) {
            let child = file.pathComponents.contains("subagents")
            process(file, meta) { entry, ts, row in
                guard ts >= entry.coveredFrom, let message = row["message"] as? [String: Any] else { return }
                switch row["type"] as? String {
                case "user" where !child && !TodayStatsScanner.isToolResultOnly(message["content"]):
                    record(1, at: ts, in: &entry, field: \.prompts)
                case "assistant":
                    if let request = ClaudeAccounting.Request(row: row, message: message, timestamp: ts), !request.ids.isEmpty {
                        entry.claudeRequests.append(request)
                    }
                default: break
                }
            }
        }
        for (file, meta) in AccountingJSONL.files(in: home.appendingPathComponent(".pi/agent/sessions"), modifiedSince: start) {
            process(file, meta) { entry, ts, row in
                guard row["type"] as? String == "message", let message = row["message"] as? [String: Any] else { return }
                if message["role"] as? String == "user" { record(1, at: ts, in: &entry, field: \.prompts) }
                if message["provider"] as? String == "deepseek", let usage = message["usage"] as? [String: Any] {
                    record(UsageNumbers.count(usage["totalTokens"]), at: ts, in: &entry, field: \.deepseek)
                }
            }
        }
        let versions = ["session.jsonl.zstd": 1, "session.v3.jsonl.zstd": 3, "session.v4.jsonl.zstd": 4]
        var selected: [String: (file: URL, meta: AccountingJSONL.Metadata, version: Int)] = [:]
        let dshRoot = home.appendingPathComponent(".dsh/sessions")
        for (file, meta) in AccountingJSONL.files(in: dshRoot, modifiedSince: start,
                                                  matching: { versions[$0.lastPathComponent] != nil }) {
            let key = file.deletingLastPathComponent().path
            let version = versions[file.lastPathComponent]!
            if version > (selected[key]?.version ?? 0) { selected[key] = (file, meta, version) }
        }
        for (file, meta, _) in selected.values {
            let old = oldFiles[file.path]
            let entry: FileCache
            if let old, old.modified == meta.modified, old.size == meta.size, old.inode == meta.inode,
               old.coveredFrom <= start, old.upperBound <= now, !old.hadFutureEntries || old.upperBound == now {
                entry = old
            } else {
                onFileRead?(file)
                guard let summary = PiUsage.dshSessionSummary(file: file), AccountingJSONL.Metadata(file) == meta else {
                    if let old, old.upperBound <= now { finishFile(file, committed: old, current: old) }
                    continue
                }
                var parsed = FileCache()
                parsed.modified = meta.modified
                parsed.size = meta.size
                parsed.inode = meta.inode
                parsed.coveredFrom = start
                parsed.upperBound = now
                parsed.hadFutureEntries = summary.latestTimestamp.map { $0 > now } ?? false
                for step in summary.entries where step.ts <= now {
                    record(step.total, at: step.ts, in: &parsed, field: \.deepseek)
                }
                for ts in summary.promptTimestamps where ts <= now {
                    record(1, at: ts, in: &parsed, field: \.prompts)
                }
                entry = parsed
            }
            finishFile(file, committed: entry, current: entry)
        }
        for file in antigravityTranscriptFiles(home: home, modifiedSince: start) {
            guard let meta = AccountingJSONL.Metadata(file) else { continue }
            process(file, meta) { entry, ts, row in
                guard ts >= entry.coveredFrom else { return }
                let type = row["type"] as? String
                if type == "USER_INPUT", row["source"] as? String == "USER_EXPLICIT" {
                    record(1, at: ts, in: &entry, field: \.prompts)
                } else if type == "PLANNER_RESPONSE" {
                    let count = UsageNumbers.sum(UsageNumbers.count(row["input_tokens"]), UsageNumbers.count(row["cache_read_tokens"]),
                                                 UsageNumbers.count(row["cache_write_tokens"]), UsageNumbers.count(row["output_tokens"]))
                    guard count > 0 else { return }
                    if let step = (row["step_index"] as? NSNumber)?.intValue {
                        let day = calendar.startOfDay(for: ts)
                        if count > (entry.antigravitySteps[step]?[day]?.tokens ?? 0) {
                            entry.antigravitySteps[step, default: [:]][day] = AntigravityStep(ts: ts, tokens: count)
                        }
                    } else {
                        record(count, at: ts, in: &entry, field: \.antigravity)
                    }
                }
            }
        }
        publish(force: true)
        let result = history()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Cache(files: nextFiles)) { try? data.write(to: indexURL, options: .atomic) }
        if let data = try? JSONEncoder().encode(result) { try? data.write(to: snapshotURL, options: .atomic) }
        return result
    }
}
