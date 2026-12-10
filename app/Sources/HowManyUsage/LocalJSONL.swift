import Darwin
import Foundation

/// Copy bytes from an open descriptor: truncation/rotation cannot invalidate a mapping.
/// Invalid UTF-8/JSON is isolated to its own line; no transcript is ever changed.
enum LocalJSONL {
    static let maximumLineBytes = 8 * 1_048_576

    struct IncrementalResult {
        let success: Bool
        let safeNextOffset: UInt64
        let fileSize: UInt64
        let inode: UInt64?
        let modified: Date?
    }

    @discardableResult
    static func read(_ url: URL, matching: ((String) -> Bool)? = nil, handle: (String, [String: Any]) -> Void) -> Bool {
        readLines(url, fromOffset: 0, matching: matching, allowShortRead: true) { text, row, _ in
            handle(text, row)
        }.success
    }

    /// An unterminated object is provisional and will be read again on the next scan.
    @discardableResult
    static func readIncremental(
        _ url: URL,
        fromOffset: UInt64 = 0,
        matching: ((String) -> Bool)? = nil,
        handle: (String, [String: Any], Bool) -> Void
    ) -> IncrementalResult {
        readLines(url, fromOffset: fromOffset, matching: matching, allowShortRead: false, handle: handle)
    }

    static func readIncremental(
        _ file: FileHandle,
        fromOffset: UInt64,
        matching: ((String) -> Bool)? = nil,
        handle: (String, [String: Any], Bool) -> Void
    ) -> IncrementalResult {
        readLines(file, fromOffset: fromOffset, matching: matching, allowShortRead: false, handle: handle)
    }

    private static func readLines(
        _ url: URL,
        fromOffset: UInt64,
        matching: ((String) -> Bool)?,
        allowShortRead: Bool,
        handle: (String, [String: Any], Bool) -> Void
    ) -> IncrementalResult {
        guard let file = try? FileHandle(forReadingFrom: url) else {
            return IncrementalResult(success: false, safeNextOffset: fromOffset, fileSize: 0, inode: nil, modified: nil)
        }
        defer { try? file.close() }
        return readLines(file, fromOffset: fromOffset, matching: matching, allowShortRead: allowShortRead, handle: handle)
    }

    private static func readLines(
        _ file: FileHandle,
        fromOffset: UInt64,
        matching: ((String) -> Bool)?,
        allowShortRead: Bool,
        handle: (String, [String: Any], Bool) -> Void
    ) -> IncrementalResult {
        var metadata = stat()
        guard fstat(file.fileDescriptor, &metadata) == 0, let end = UInt64(exactly: metadata.st_size) else {
            return IncrementalResult(success: false, safeNextOffset: fromOffset, fileSize: 0, inode: nil, modified: nil)
        }
        let inode = UInt64(metadata.st_ino)
        var safeNextOffset = fromOffset
        var pending = Data()
        var discarding = false
        func result(_ success: Bool) -> IncrementalResult {
            var current = metadata
            if !success {
                var latest = stat()
                if fstat(file.fileDescriptor, &latest) == 0 { current = latest }
            }
            let modified = Date(timeIntervalSince1970: Double(current.st_mtimespec.tv_sec)
                                + Double(current.st_mtimespec.tv_nsec) / 1e9)
            return IncrementalResult(success: success, safeNextOffset: safeNextOffset,
                                     fileSize: UInt64(exactly: current.st_size) ?? end, inode: inode, modified: modified)
        }
        func emit(isNewlineTerminated: Bool) {
            guard !discarding, !pending.isEmpty,
                  let text = String(data: pending, encoding: .utf8),
                  matching?(text) != false,
                  let row = try? JSONSerialization.jsonObject(with: pending) as? [String: Any] else { return }
            handle(text, row, isNewlineTerminated)
        }
        do {
            // Snapshot the readable extent so an active writer cannot keep this scan alive.
            guard fromOffset <= end else {
                safeNextOffset = 0
                return result(false)
            }
            try file.seek(toOffset: fromOffset)
            var offset = fromOffset
            while offset < end {
                guard let data = try file.read(upToCount: Int(min(end - offset, 256 * 1024))), !data.isEmpty else {
                    guard allowShortRead else { return result(false) }
                    break
                }
                let parts = data.split(separator: 10, omittingEmptySubsequences: false)
                for (index, part) in parts.enumerated() {
                    offset += UInt64(part.count)
                    if !discarding {
                        if part.count > maximumLineBytes - pending.count {
                            pending.removeAll(keepingCapacity: true)
                            discarding = true
                        } else { pending.append(contentsOf: part) }
                    }
                    if index < parts.count - 1 {
                        emit(isNewlineTerminated: true)
                        offset += 1
                        safeNextOffset = offset
                        pending.removeAll(keepingCapacity: true)
                        discarding = false
                    }
                }
            }
            // A complete JSON object without a final newline is valid; a partial tail is skipped.
            emit(isNewlineTerminated: false)
            if !allowShortRead {
                var current = stat()
                guard fstat(file.fileDescriptor, &current) == 0, current.st_size >= metadata.st_size else {
                    return result(false)
                }
            }
            return result(true)
        } catch { return result(false) }
    }
}
