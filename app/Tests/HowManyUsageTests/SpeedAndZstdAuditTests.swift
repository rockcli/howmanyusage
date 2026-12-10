import Darwin
import Foundation
import Testing
@testable import HowManyUsage

struct SpeedAndZstdAuditTests {
    private static let zstdExecutable = (
        ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    ).map { URL(fileURLWithPath: $0).appendingPathComponent("zstd") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hmu-w1-d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func append(_ data: Data, to file: URL) throws {
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seekToEnd()
        try writer.write(contentsOf: data)
    }

    private func compress(_ data: Data, to file: URL) throws {
        let input = file.deletingPathExtension()
        try data.write(to: input)
        let executable: URL = try #require(Self.zstdExecutable)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-q", "-f", "-o", file.path, input.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationReason == .exit && process.terminationStatus == 0)
    }

    @Test(.enabled(if: SpeedAndZstdAuditTests.zstdExecutable != nil, "Requires the optional zstd CLI"))
    func zstdChecksExitStatusUTF8AndDecompressedByteLimit() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("good.zstd")
        let text = String(repeating: "记录\n", count: 32_768)
        try compress(Data(text.utf8), to: good)
        #expect(Zstd.decompress(good, maxBytes: text.utf8.count) == text)
        #expect(Zstd.decompress(good, maxBytes: 1024) == nil)

        let corrupt = root.appendingPathComponent("corrupt.zstd")
        try FileManager.default.copyItem(at: good, to: corrupt)
        try append(Data(repeating: 0xff, count: 32), to: corrupt)
        #expect(Zstd.decompress(corrupt) == nil)
        #expect(!Zstd.streamLines(corrupt) { _ in })

        let invalidUTF8 = root.appendingPathComponent("invalid.zstd")
        try compress(Data([0x61, 0xe4, 0xb8]), to: invalidUTF8)
        #expect(Zstd.decompress(invalidUTF8) == nil)
        #expect(!Zstd.streamLines(invalidUTF8) { _ in })
    }

    @Test(.enabled(if: SpeedAndZstdAuditTests.zstdExecutable != nil, "Requires the optional zstd CLI"))
    func zstdCacheInvalidatesAfterSameSizeInPlaceRewriteWithRestoredMtime() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("cached.zstd")
        let text = "{\"id\":1}\n"
        try compress(Data(text.utf8), to: file)
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        #expect(Zstd.decompress(file) == text)

        var before = stat()
        try #require(stat(file.path, &before) == 0)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.write(contentsOf: Data(repeating: 0xff, count: Int(before.st_size)))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        var after = stat()
        try #require(stat(file.path, &after) == 0)
        #expect(after.st_ino == before.st_ino && after.st_size == before.st_size)
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
        #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
        #expect(Zstd.decompress(file) == nil)
    }

    @Test(.enabled(if: SpeedAndZstdAuditTests.zstdExecutable != nil, "Requires the optional zstd CLI"))
    func zstdCacheInvalidatesAfterAtomicReplacementWithSameSizeAndMtime() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("cached.zstd")
        let replacement = root.appendingPathComponent("replacement.zstd")
        let oldText = "{\"id\":1}\n"
        let newText = "{\"id\":2}\n"
        let modified = Date(timeIntervalSince1970: 1_800_000_000)
        try compress(Data(oldText.utf8), to: file)
        try compress(Data(newText.utf8), to: replacement)
        for path in [file, replacement] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path.path)
        }

        var before = stat()
        try #require(stat(file.path, &before) == 0)
        #expect(Zstd.decompress(file) == oldText)
        try #require(rename(replacement.path, file.path) == 0)
        var after = stat()
        try #require(stat(file.path, &after) == 0)
        #expect(after.st_ino != before.st_ino && after.st_size == before.st_size)
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
        #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
        #expect(Zstd.decompress(file) == newText)
    }

    @Test(.enabled(if: SpeedAndZstdAuditTests.zstdExecutable != nil, "Requires the optional zstd CLI"))
    func zstdStreamsUTF8LinesWithASeparateByteLimitForEachLine() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("lines.zstd")
        try compress(Data("记录\n\nlast".utf8), to: file)
        var lines: [String] = []
        #expect(Zstd.streamLines(file, maxLineBytes: 6, handle: { lines.append($0) }))
        #expect(lines == ["记录", "", "last"])
        #expect(!Zstd.streamLines(file, maxLineBytes: 5) { _ in })
    }

    @Test(.enabled(if: SpeedAndZstdAuditTests.zstdExecutable != nil, "Requires the optional zstd CLI"))
    func zstdTimesOutWhileWaitingForStdout() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("blocked.zstd")
        try #require(mkfifo(file.path, 0o600) == 0)
        let start = ProcessInfo.processInfo.systemUptime
        #expect(Zstd.decompress(file, timeout: 0.2) == nil)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect((0.15...3).contains(elapsed))
        #expect(!Zstd.streamLines(file, timeout: 0.2) { _ in })
    }

    @Test func incrementalJSONLCommitsOnlyTerminatedRowsAndAdvancesPastSkippedLines() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("active.jsonl")
        var prefix = Data("{\"id\":1,\"text\":\"记录\"}\n".utf8)
        prefix.append(Data(repeating: 120, count: LocalJSONL.maximumLineBytes + 1))
        prefix.append(Data("\n{\"id\":3}\n{\"id\":2,\"skip\":true}\ninvalid\n".utf8))
        let tail = Data("{\"id\":4}".utf8)
        try (prefix + tail).write(to: file)

        var committed: [Int] = []
        var provisional: [Int] = []
        let first = LocalJSONL.readIncremental(file, matching: { !$0.contains("skip") }) { _, row, terminated in
            guard let id = row["id"] as? Int else { return }
            if terminated { committed.append(id) } else { provisional.append(id) }
        }
        #expect(first.success)
        #expect(first.inode != nil)
        #expect(first.safeNextOffset == UInt64(prefix.count))
        #expect(first.fileSize == UInt64(prefix.count + tail.count))
        #expect(committed == [1, 3])
        #expect(provisional == [4])

        try append(Data("\n{\"id\":5}\n".utf8), to: file)
        let next = LocalJSONL.readIncremental(file, fromOffset: first.safeNextOffset) { _, row, terminated in
            if terminated, let id = row["id"] as? Int { committed.append(id) }
        }
        #expect(next.success && next.inode == first.inode)
        #expect(next.safeNextOffset == next.fileSize)
        #expect(committed == [1, 3, 4, 5])

        try Data().write(to: file)
        let truncated = LocalJSONL.readIncremental(file, fromOffset: next.safeNextOffset) { _, _, _ in
            Issue.record("A truncated file cannot emit a row from the old offset")
        }
        #expect(!truncated.success && truncated.fileSize == 0)
    }

    private func sessionFile(in root: URL) throws -> URL {
        let directory = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("session.jsonl")
    }

    private func record(_ time: Double, _ type: String, _ payload: [String: Any]) -> [String: Any] {
        ["timestamp": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: time)),
         "type": type, "payload": payload]
    }

    private func context(_ time: Double, turn: String, model: String) -> [String: Any] {
        record(time, "turn_context", ["turn_id": turn, "model": model, "effort": "high"])
    }

    private func response(_ time: Double, turn: String, id: String) -> [[String: Any]] {
        [
            record(time, "response_item", ["type": "function_call_output"]),
            record(time + 4, "event_msg", ["type": "item_completed", "turn_id": turn,
                "item": ["type": "AgentMessage"], "started_at_ms": (time + 2) * 1000,
                "completed_at_ms": (time + 4) * 1000]),
            record(time + 4, "response_item", ["type": "message", "role": "assistant"]),
            record(time + 5, "token_usage_record", ["response_id": id, "turn_id": turn,
                "usage": ["output_tokens": 300]])
        ]
    }

    private func jsonl(_ records: [[String: Any]]) throws -> Data {
        var data = Data()
        for record in records {
            data.append(try JSONSerialization.data(withJSONObject: record))
            data.append(10)
        }
        return data
    }

    @Test func codexSkipsAnOversizedLineAcrossAppends() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try sessionFile(in: root)
        let now = Date()
        let start = floor(now.timeIntervalSince1970) - 30
        let model = "gpt-6-sol"
        try jsonl([context(start, turn: "turn", model: model)] + response(start, turn: "turn", id: "first"))
            .write(to: file)
        let scanner = CodexSpeedScanner(home: root)
        #expect(scanner.scan(now: now).samples.map(\.responseID) == ["first"])

        try append(Data(repeating: 120, count: 2 * 1_048_576 + 64), to: file)
        #expect(scanner.scan(now: now).samples.map(\.responseID) == ["first"])

        // The apparent context is part of the oversized line until its newline.
        try append(jsonl([context(start + 10, turn: "turn", model: "gpt-6-luna")]
            + response(start + 10, turn: "turn", id: "second")), to: file)
        let samples = scanner.scan(now: now).samples
        #expect(samples.map(\.responseID) == ["first", "second"])
        #expect(samples.allSatisfy { $0.model == model && $0.rate == 100 })
        #expect(scanner.scan(now: now).samples.count == 2)
    }

    @Test func codexReverseSeedStopsAtLatestContextSpanningTwoChunks() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try sessionFile(in: root)
        let now = Date()
        let start = floor(now.timeIntervalSince1970) - 15
        var data = try jsonl([context(start, turn: "old", model: "gpt-6-luna")])
        data.append(Data(repeating: 120, count: 4 * 1_048_576))
        data.append(10)
        let latest = try jsonl([context(start, turn: "latest", model: "gpt-6-sol")])
        let seedLimit = data.count + latest.count / 2 + 512 * 1024
        data.append(latest)
        let tail = try jsonl(response(start + 1, turn: "latest", id: "tail"))
        data.append(Data(repeating: 120, count: seedLimit + 2 * 1_048_576 - data.count - tail.count - 1))
        data.append(10)
        data.append(tail)
        try data.write(to: file)

        let scanner = CodexSpeedScanner(home: root)
        let sample = try #require(scanner.scan(now: now).samples.first)
        #expect(sample.model == "gpt-6-sol")
        #expect(sample.rate == 100)
        #expect(scanner.lastSeedBytesReadForTesting == 2 * 512 * 1024)
        #expect(scanner.lastSeedBytesReadForTesting < UInt64(seedLimit / 4))
    }

    @Test func codexReverseSeedFindsContextAtOffsetZero() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try sessionFile(in: root)
        let now = Date()
        let start = floor(now.timeIntervalSince1970) - 15
        var data = try jsonl([context(start, turn: "turn", model: "gpt-6-sol")])
        data.append(Data(repeating: 120, count: 2 * 1_048_576 + 128 * 1024))
        data.append(10)
        data.append(try jsonl(response(start + 1, turn: "turn", id: "tail")))
        try data.write(to: file)

        let scanner = CodexSpeedScanner(home: root)
        let sample = try #require(scanner.scan(now: now).samples.first)
        #expect(sample.model == "gpt-6-sol")
        #expect(sample.waitSeconds == 2)
    }

    @Test func codexAggregatesCompletionTTFTOnlyForTurnsWithoutDerivedWait() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try sessionFile(in: root)
        let now = Date()
        let start = floor(now.timeIntervalSince1970) - 20
        let records = [
            context(start, turn: "derived", model: "gpt-6-sol")
        ] + response(start, turn: "derived", id: "sample") + [
            record(start + 6, "event_msg", ["type": "task_complete", "turn_id": "derived", "time_to_first_token_ms": 12000]),
            record(start + 7, "event_msg", ["type": "task_completed", "turn_id": "derived", "time_to_first_token_ms": 12000]),
            context(start + 8, turn: "completion", model: "gpt-completion-only"),
            record(start + 9, "event_msg", ["type": "task_completed", "time_to_first_token_ms": 2500]),
            context(start + 10, turn: "next", model: "gpt-completion-only"),
            record(start + 11, "event_msg", ["type": "task_complete", "time_to_first_token_ms": 3500])
        ]
        try jsonl(records).write(to: file)

        let scanner = CodexSpeedScanner(home: root)
        let snapshot = scanner.scan(now: now)
        let derived = try #require(snapshot.rows.first { $0.name == "gpt-6-sol" })
        #expect(derived.ttft == 2 && derived.waitCount == 1)
        let completion = try #require(snapshot.rows.first { $0.name == "gpt-completion-only" })
        #expect(completion.ttft == 3 && completion.waitCount == 2 && completion.tps == nil)
        #expect(Set(snapshot.completionFirstTokens.compactMap(\.turnID)) == ["completion", "next"])
        #expect(snapshot.firstTokens.first { $0.label == "gpt-6-sol · high" }?.seconds == 12)

        let afterFourHours = scanner.scan(now: now.addingTimeInterval(14_401))
        #expect(afterFourHours.completionFirstTokens.count == 2)
        #expect(afterFourHours.rows.isEmpty)
        #expect(scanner.scan(now: now.addingTimeInterval(86_401)).completionFirstTokens.isEmpty)
    }

    @Test func modelScannerUsesClaudeOutputTimingAndTranscriptCacheUsage() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let statusline = root.appendingPathComponent("statusline")
        for directory in [projects, statusline] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let now = Date()
        let time = floor(now.timeIntervalSince1970)
        let model = "claude-opus-audit"
        let statusOnly = "claude-haiku-audit"
        let formatter = ISO8601DateFormatter()
        let transcript: [[String: Any]] = [
            ["type": "user", "timestamp": formatter.string(from: Date(timeIntervalSince1970: time - 30))],
            ["type": "assistant", "timestamp": formatter.string(from: Date(timeIntervalSince1970: time - 20)),
             "message": ["id": "reply", "model": model, "usage": ["output_tokens": 100, "input_tokens": 100,
                "cache_creation_input_tokens": 100, "cache_read_input_tokens": 800]]]
        ]
        try jsonl(transcript).write(to: projects.appendingPathComponent("chat.jsonl"))
        let output: [[String: Any]] = [
            ["id": "opus", "model": model, "tokens": 300, "seconds": 1.5, "timestamp": time - 10],
            ["id": "haiku", "model": statusOnly, "tokens": 100, "seconds": 2, "timestamp": time - 5],
            ["id": "idle", "model": model, "tokens": 1000, "seconds": 2.1, "timestamp": time - 1]
        ]
        try JSONSerialization.data(withJSONObject: ["samples": output])
            .write(to: statusline.appendingPathComponent("session.json"))

        let scanner = ModelSpeedScanner(codexHome: root, dshRoot: root, claudeRoot: projects,
                                        claudeSpeedRoot: statusline, agyRoot: root)
        let snapshot = scanner.scan(now: now)
        let row = try #require(snapshot.rows.first { $0.name == model })
        #expect(row.tps == 200 && row.outputCount == 1 && !row.includesWait)
        #expect(row.cachePercent == 80)
        #expect(snapshot.samples.count == 3)
        #expect(snapshot.observedModels[model] == Date(timeIntervalSince1970: time - 10))
        #expect(snapshot.observedModels[statusOnly] == Date(timeIntervalSince1970: time - 5))
    }
}
