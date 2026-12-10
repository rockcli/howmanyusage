import Darwin
import Foundation

/// Minimal zstd CLI wrapper. dsh (DeepSeek Harness) session logs are
/// zstd-compressed JSONL (`~/.dsh/sessions/**/session.jsonl.zstd`) and Apple's
/// Compression framework has no zstd codec, so we shell out to the zstd binary —
/// same pattern as Auth.swift's /usr/bin/security. The LaunchAgent environment
/// has a minimal PATH, so well-known Homebrew locations are tried first.
enum Zstd {
    private static let candidates = [
        "/opt/homebrew/bin/zstd", // Apple Silicon Homebrew
        "/usr/local/bin/zstd",    // Intel Homebrew
        "/opt/local/bin/zstd",    // MacPorts
    ]

    private struct CacheKey: Hashable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
        let size: off_t
        let maxBytes: Int

        init?(_ url: URL, maxBytes: Int) {
            let path = url.path
            var metadata = stat()
            guard stat(path, &metadata) == 0 else { return nil }
            self.path = path
            self.device = metadata.st_dev
            self.inode = metadata.st_ino
            self.modifiedSeconds = metadata.st_mtimespec.tv_sec
            self.modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
            self.changedSeconds = metadata.st_ctimespec.tv_sec
            self.changedNanoseconds = metadata.st_ctimespec.tv_nsec
            self.size = metadata.st_size
            self.maxBytes = maxBytes
        }
    }

    private struct CacheEntry {
        let text: String
        let bytes: Int
        let expiresAt: DispatchTime
        var lastAccess: DispatchTime
    }

    private static let cacheLock = NSLock()
    private static let cacheByteLimit = 16 * 1_048_576
    private static var cache: [CacheKey: CacheEntry] = [:]
    private static var inFlight: [CacheKey: DispatchGroup] = [:]

    /// Return only complete UTF-8 from a successful, size-bounded decompression.
    static func decompress(_ url: URL, maxBytes: Int = 32 * 1_048_576, timeout: TimeInterval = 15) -> String? {
        guard maxBytes >= 0, timeout.isFinite, timeout > 0,
              let key = CacheKey(url, maxBytes: maxBytes) else { return nil }
        let deadline = DispatchTime.now() + timeout
        while DispatchTime.now() < deadline {
            cacheLock.lock()
            let now = DispatchTime.now()
            if var entry = cache[key], entry.expiresAt > now {
                entry.lastAccess = now
                cache[key] = entry
                cacheLock.unlock()
                return entry.text
            }
            if let pending = inFlight[key] {
                cacheLock.unlock()
                guard pending.wait(timeout: deadline) == .success else { return nil }
                continue
            }

            // Share cacheable results across callers without locking unrelated files
            // while a subprocess runs.
            let pending = DispatchGroup()
            pending.enter()
            inFlight[key] = pending
            cacheLock.unlock()
            defer {
                cacheLock.lock()
                inFlight.removeValue(forKey: key)
                pending.leave()
                cacheLock.unlock()
            }
            var data = Data()
            guard consumeOutput(url, deadline: deadline, consume: { chunk in
                guard chunk.count <= maxBytes - data.count else { return false }
                data.append(contentsOf: chunk)
                return true
            }),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            if data.count <= cacheByteLimit, CacheKey(url, maxBytes: maxBytes) == key {
                store(text, bytes: data.count, for: key)
            }
            return text
        }
        return nil
    }

    /// An unsuccessful stream can have delivered some lines. Commit only after success.
    static func streamLines(
        _ url: URL, maxLineBytes: Int = LocalJSONL.maximumLineBytes, timeout: TimeInterval = 30,
        handle: (String) -> Void
    ) -> Bool {
        guard maxLineBytes >= 0, timeout.isFinite, timeout > 0 else { return false }
        let deadline = DispatchTime.now() + timeout
        var pending = Data()
        func emit() -> Bool {
            guard let line = String(data: pending, encoding: .utf8) else { return false }
            handle(line)
            pending.removeAll(keepingCapacity: true)
            return true
        }
        guard consumeOutput(url, deadline: deadline, consume: { chunk in
            let parts = chunk.split(separator: 10, omittingEmptySubsequences: false)
            for (index, part) in parts.enumerated() {
                guard part.count <= maxLineBytes - pending.count else { return false }
                pending.append(contentsOf: part)
                if index < parts.count - 1, !emit() { return false }
            }
            return true
        }) else { return false }
        return (pending.isEmpty || emit()) && DispatchTime.now() < deadline
    }

    static func clearCacheForTesting() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cache.removeAll()
    }

    private static func store(_ text: String, bytes: Int, for key: CacheKey) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let now = DispatchTime.now()
        cache = cache.filter { $0.value.expiresAt > now }
        cache[key] = CacheEntry(text: text, bytes: bytes, expiresAt: now + .seconds(60), lastAccess: now)

        var totalBytes = cache.values.reduce(0) { $0 + $1.bytes }
        guard totalBytes > cacheByteLimit || cache.count > 512 else { return }
        for (oldKey, entry) in cache.sorted(by: { $0.value.lastAccess < $1.value.lastAccess }) {
            // Also bound metadata for very small and empty files.
            guard totalBytes > cacheByteLimit || cache.count > 512 else { break }
            cache.removeValue(forKey: oldKey)
            totalBytes -= entry.bytes
        }
    }

    private static func consumeOutput(
        _ url: URL, deadline: DispatchTime, consume: (ArraySlice<UInt8>) -> Bool
    ) -> Bool {
        guard let exe = executable(), DispatchTime.now() < deadline else { return false }
        let pipe = Pipe()
        let exited = DispatchGroup()
        exited.enter()
        let process = Process()
        process.executableURL = exe
        process.arguments = ["-d", "-c", url.path]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.leave() }
        do {
            try process.run()
        } catch {
            return false
        }
        defer {
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + .milliseconds(100)) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
        }

        // poll keeps reads deadline-bound even when zstd stops producing stdout.
        let fd = pipe.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return false }
            let remainingMilliseconds = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            let ready = poll(&descriptor, 1, Int32(min(ceil(remainingMilliseconds), Double(Int32.max))))
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return false }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return false }
            if count == 0 { break }
            guard consume(buffer.prefix(count)) else { return false }
        }
        return exited.wait(timeout: deadline) == .success && DispatchTime.now() < deadline
            && process.terminationReason == .exit && process.terminationStatus == 0
    }

    private static func executable() -> URL? {
        let fm = FileManager.default
        if let p = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: p)
        }
        // Fall back to PATH (interactive terminals / --once runs).
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for dir in path.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("zstd")
                if fm.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }
}
