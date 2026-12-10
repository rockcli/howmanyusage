import Darwin
import Foundation

/// Claude Code OAuth credentials (stored in the macOS keychain as "Claude Code-credentials")
struct ClaudeOAuthTokens {
    let accessToken: String
    let refreshToken: String
    let expiresAt: Date
    let refreshTokenExpiresAt: Date?
    let scopes: [String]?
    let subscriptionType: String?
    let rateLimitTier: String?

    /// Remaining validity; refresh well before expiry
    var expiresIn: TimeInterval { expiresAt.timeIntervalSinceNow }
}

/// Credential discovery: reuse the login state of each CLI
enum Auth {
    struct CodexAuth {
        let accessToken: String
        let accountId: String?
    }

    /// Codex: ~/.codex/auth.json
    static func codex() throws -> CodexAuth {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
        let data = try Data(contentsOf: url)
        guard
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = obj["tokens"] as? [String: Any],
            let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty
        else {
            throw AuthError("~/.codex/auth.json is missing access_token; run `codex login` first")
        }
        return CodexAuth(accessToken: accessToken, accountId: tokens["account_id"] as? String)
    }

    /// Claude Code CLI: macOS keychain OAuth credentials, with its documented
    /// ~/.claude/.credentials.json fallback when Keychain cannot be written.
    /// Read/write via the /usr/bin/security CLI (same as Claude Code itself):
    /// the CLI is trusted by the keychain and never triggers ACL prompts;
    /// calling the Security framework directly does.
    static let claudeKeychainService = "Claude Code-credentials"
    static let claudeOAuthClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let claudeOAuthBeta = "oauth-2025-04-20"

    static func claudeTokens() throws -> ClaudeOAuthTokens {
        let raw: String
        if let keychain = try? securityCLI(["find-generic-password", "-s", claudeKeychainService, "-w"]) {
            raw = keychain
        } else {
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/.credentials.json")
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let mode = attributes[.posixPermissions] as? NSNumber,
                  mode.intValue & 0o077 == 0,
                  let saved = try? String(contentsOf: file, encoding: .utf8) else {
                throw AuthError("Claude quota credential unavailable from Keychain or the CLI fallback file; check Claude Code sign-in. Local Desktop session stats still work.")
            }
            raw = saved
        }
        return try parseClaudeTokens(raw)
    }

    static func parseClaudeTokens(_ raw: String) throws -> ClaudeOAuthTokens {
        guard
            let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
            let oauth = obj["claudeAiOauth"] as? [String: Any],
            let accessToken = oauth["accessToken"] as? String, !accessToken.isEmpty,
            let refreshToken = oauth["refreshToken"] as? String, !refreshToken.isEmpty
        else {
            throw AuthError("Claude quota credential has no usable OAuth tokens; check Claude Code sign-in")
        }
        let parseDate = { (key: String) -> Date? in
            (oauth[key] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        }
        return ClaudeOAuthTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: parseDate("expiresAt") ?? .distantPast,
            refreshTokenExpiresAt: parseDate("refreshTokenExpiresAt"),
            scopes: oauth["scopes"] as? [String],
            subscriptionType: oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String
        )
    }

    static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval = 10,
        maxOutputBytes: Int = 2 * 1_048_576
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        guard timeout.isFinite, timeout >= 0, maxOutputBytes >= 0 else {
            throw AuthError("Invalid subprocess timeout or output limit")
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let stdout = try ProcessOutput(outPipe.fileHandleForReading, limit: maxOutputBytes)
        let stderr = try ProcessOutput(errPipe.fileHandleForReading, limit: maxOutputBytes)
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        let deadline = DispatchTime.now() + timeout
        try process.run()
        let pid = process.processIdentifier
        let ownsProcessGroup = getpgid(pid) == pid
        let readers = DispatchGroup()
        let outSource = stdout.start(in: readers)
        let errSource = stderr.start(in: readers)

        var didExit = exited.wait(timeout: deadline) == .success
        if didExit, readers.wait(timeout: deadline) == .success {
            return (process.terminationStatus, try stdout.text(), try stderr.text())
        }

        // A shell's children may still hold the pipes open. Only signal a group
        // when the launched process was its leader.
        if !didExit, process.isRunning { process.terminate() }
        if ownsProcessGroup { _ = kill(-pid, SIGTERM) }
        let grace = DispatchTime.now() + .milliseconds(100)
        if !didExit { didExit = exited.wait(timeout: grace) == .success }
        if !didExit || readers.wait(timeout: grace) == .timedOut {
            if ownsProcessGroup { _ = kill(-pid, SIGKILL) }
            if !didExit, process.isRunning { _ = kill(pid, SIGKILL) }
        }
        // Cancel any reader still waiting on an inherited write end.
        outSource.cancel()
        errSource.cancel()
        readers.wait()
        if !didExit, exited.wait(timeout: .now() + .seconds(1)) == .timedOut {
            throw AuthError("Subprocess timed out and its exit could not be confirmed")
        }
        throw AuthError("Subprocess timed out after \(timeout) seconds")
    }

    // Each stream has one dispatch source writing its capture. The cancellation
    // handler leaves the group only after that source's last write.
    private final class ProcessOutput: @unchecked Sendable {
        private let handle: FileHandle
        private let limit: Int
        private var data = Data()
        private var readError: AuthError?

        init(_ handle: FileHandle, limit: Int) throws {
            self.handle = handle
            self.limit = limit
            let fd = handle.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
                throw AuthError("Could not configure subprocess output pipe")
            }
        }

        func start(in group: DispatchGroup) -> DispatchSourceRead {
            let fd = handle.fileDescriptor
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
            group.enter()
            source.setEventHandler { self.drain(fd, source: source) }
            source.setCancelHandler { [handle] in
                try? handle.close()
                group.leave()
            }
            source.activate()
            return source
        }

        private func drain(_ fd: Int32, source: DispatchSourceRead) {
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16 * 1024) { buffer in
                while !source.isCancelled {
                    let count = Darwin.read(fd, buffer.baseAddress!, buffer.count)
                    if count > 0 {
                        let retained = min(count, limit - data.count)
                        if retained > 0 { data.append(buffer.baseAddress!, count: retained) }
                    } else if count == 0 {
                        source.cancel()
                    } else if errno == EAGAIN {
                        return
                    } else if errno != EINTR {
                        readError = AuthError("Could not read subprocess output (errno \(errno))")
                        source.cancel()
                    }
                }
            }
        }

        func text() throws -> String {
            if let readError { throw readError }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// Run a security command and return stdout on success.
    static func securityCLI(_ args: [String]) throws -> String {
        let result = try runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/security"),
            arguments: args,
            timeout: 10
        )
        guard result.status == 0 else {
            throw AuthError("security command failed: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return result.stdout
    }

    private static let deepSeekAssignment = try! NSRegularExpression(
        pattern: #"^(?:export\s+)?DEEPSEEK_API_KEY\s*=\s*["']?([A-Za-z0-9_-]{20,})["']?(?=\s|[;&|]|$)"#
    )

    /// Read the environment or a literal shell startup assignment.
    static func deepSeekKey(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let key = env["DEEPSEEK_API_KEY"], !key.isEmpty { return key }
        for rc in [".zshrc", ".zprofile", ".bashrc", ".bash_profile"] {
            let url = home.appendingPathComponent(rc)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                let lineRange = NSRange(trimmed.startIndex..., in: trimmed)
                guard let match = deepSeekAssignment.firstMatch(in: trimmed, range: lineRange),
                      let range = Range(match.range(at: 1), in: trimmed) else { continue }
                return String(trimmed[range])
            }
        }
        return nil
    }

    static func deepSeek() throws -> String {
        guard let key = deepSeekKey() else {
            throw AuthError("No DeepSeek API key. Set DEEPSEEK_API_KEY in the environment or in ~/.zshrc, ~/.zprofile, ~/.bashrc, or ~/.bash_profile. Get a key at https://platform.deepseek.com")
        }
        return key
    }

    struct ColabAuth: Sendable {
        let accessToken: String?
        let refreshToken: String?
        let tokenURI: String
        let clientID: String?
        let clientSecret: String?
        let expiresAt: Date?
    }

    /// Google Colab CLI: ~/.config/colab-cli/token.json
    static func colab(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> ColabAuth {
        let url = home.appendingPathComponent(".config/colab-cli/token.json")
        guard let data = try? Data(contentsOf: url) else {
            throw AuthError("~/.config/colab-cli/token.json not found; run `colab usage` first")
        }
        return try parseColabAuth(data)
    }

    static func validatedColabTokenURL(_ raw: String) throws -> URL {
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil, components.fragment == nil,
              components.query == nil, components.percentEncodedQuery == nil,
              components.rangeOfPort == nil || components.port == 443,
              let host = components.host?.lowercased(),
              (host == "oauth2.googleapis.com" && components.percentEncodedPath == "/token")
                  || (host == "accounts.google.com" && components.percentEncodedPath == "/o/oauth2/token"),
              let url = components.url else {
            throw AuthError("Colab token_uri is not an allowed Google OAuth HTTPS token endpoint")
        }
        return url
    }

    static func parseColabAuth(_ data: Data) throws -> ColabAuth {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AuthError("~/.config/colab-cli/token.json is invalid JSON")
        }
        let accessToken = (obj["token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let refreshToken = (obj["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard accessToken != nil || refreshToken != nil else {
            throw AuthError("~/.config/colab-cli/token.json has no usable OAuth token")
        }
        let tokenURI = (obj["token_uri"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "https://oauth2.googleapis.com/token"
        let tokenURL = try validatedColabTokenURL(tokenURI)
        let clientID = (obj["client_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let clientSecret = (obj["client_secret"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var expiresAt: Date?
        if let expiry = obj["expiry"] as? String {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let plain = ISO8601DateFormatter()
            expiresAt = fractional.date(from: expiry) ?? plain.date(from: expiry)
        }
        return ColabAuth(
            accessToken: accessToken,
            refreshToken: refreshToken,
            tokenURI: tokenURL.absoluteString,
            clientID: clientID,
            clientSecret: clientSecret,
            expiresAt: expiresAt
        )
    }

}

struct AuthError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
