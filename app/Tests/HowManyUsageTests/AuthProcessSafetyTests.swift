import Darwin
import Foundation
import Testing
@testable import HowManyUsage

struct AuthProcessSafetyTests {
    private let shell = URL(fileURLWithPath: "/bin/sh")
    private let largeOutputBytes = 256 * 1024

    @Test(arguments: [
        "https://oauth2.googleapis.com/token",
        "https://accounts.google.com/o/oauth2/token",
        "HTTPS://OAUTH2.GOOGLEAPIS.COM:443/token",
    ])
    func acceptsAllowedColabEndpoint(_ endpoint: String) throws {
        let url = try Auth.validatedColabTokenURL(endpoint)
        let auth = try Auth.parseColabAuth(colabTokenData(endpoint))
        #expect(auth.tokenURI == url.absoluteString)
    }

    @Test(arguments: [
        "http://oauth2.googleapis.com/token",
        "https://oauth2.googleapis.com.example.com/token",
        "https://user@oauth2.googleapis.com/token",
        "https://user:password@oauth2.googleapis.com/token",
        "https://oauth2.googleapis.com:444/token",
        "https://oauth2.googleapis.com:999999999999999999999/token",
        "https://accounts.google.com/authorize",
        "https://accounts.google.com/token",
        "https://oauth2.googleapis.com/o/oauth2/token",
        "https://oauth2.googleapis.com/token?",
        "https://oauth2.googleapis.com/token?foo=bar",
        "https://accounts.google.com/o/oauth2/token?%66oo=bar",
        "https://oauth2.googleapis.com/token#fragment",
    ])
    func rejectsDisallowedColabEndpoint(_ endpoint: String) throws {
        let data = try colabTokenData(endpoint)
        #expect(throws: AuthError.self) { try Auth.validatedColabTokenURL(endpoint) }
        #expect(throws: AuthError.self) { try Auth.parseColabAuth(data) }
    }

    @Test func defaultsToGoogleColabEndpoint() throws {
        let auth = try Auth.parseColabAuth(Data(#"{"refresh_token":"fixture-token"}"#.utf8))
        #expect(auth.tokenURI == "https://oauth2.googleapis.com/token")
    }

    @Test func drainsLargeStdout() throws {
        let result = try Auth.runProcess(
            executableURL: shell, arguments: ["-c", "printf '%\(largeOutputBytes)s' x"], timeout: 3
        )
        #expect(result.status == 0)
        #expect(result.stdout.utf8.count == largeOutputBytes)
        #expect(result.stdout.hasSuffix("x"))
        #expect(result.stderr.isEmpty)
    }

    @Test func drainsLargeStderr() throws {
        let result = try Auth.runProcess(
            executableURL: shell, arguments: ["-c", "printf '%\(largeOutputBytes)s' x >&2"], timeout: 3
        )
        #expect(result.status == 0)
        #expect(result.stderr.utf8.count == largeOutputBytes)
        #expect(result.stderr.hasSuffix("x"))
        #expect(result.stdout.isEmpty)
    }

    @Test func drainsBothStreamsAfterReachingCaptureLimit() throws {
        let result = try Auth.runProcess(
            executableURL: shell,
            arguments: ["-c", "printf 'out%\(largeOutputBytes)s' x; printf 'err%\(largeOutputBytes)s' x >&2; exit 7"],
            timeout: 3,
            maxOutputBytes: 1024
        )
        #expect(result.status == 7)
        #expect(result.stdout == "out" + String(repeating: " ", count: 1021))
        #expect(result.stderr == "err" + String(repeating: " ", count: 1021))
    }

    @Test(arguments: [
        "exec /bin/sleep 5",
        "trap '' TERM; exec /bin/sleep 5",
        "/bin/sleep 5 & wait",
    ])
    func timesOutAndReapsShellProcess(_ command: String) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")
        let start = ProcessInfo.processInfo.systemUptime
        #expect(throws: AuthError.self) {
            try Auth.runProcess(
                executableURL: shell,
                arguments: ["-c", "printf '%s' \"$$\" > \"$1\"; \(command)", "fixture", pidFile.path],
                timeout: 0.3
            )
        }
        #expect(ProcessInfo.processInfo.systemUptime - start < 2)
        let pid = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8)))
        let signalResult = kill(pid, 0)
        let signalError = errno
        #expect(signalResult == -1 && signalError == ESRCH)
    }

    @Test func deepSeekDetectionAgreesWithCredentialLookup() throws {
        let fixtureKey = "sk-fixture_1234567890"
        let fixtures: [(rc: String?, contents: String, env: [String: String], expected: String?)] = [
            (".zprofile", "export DEEPSEEK_API_KEY = \"\(fixtureKey)\"\n", [:], fixtureKey),
            (".bash_profile", "DEEPSEEK_API_KEY='\(fixtureKey)'\n", [:], fixtureKey),
            (nil, "", ["DEEPSEEK_API_KEY": fixtureKey], fixtureKey),
            (".zshrc", "  # export DEEPSEEK_API_KEY=\(fixtureKey)\n", [:], nil),
        ]

        for fixture in fixtures {
            let home = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: home) }
            if let rc = fixture.rc {
                try Data(fixture.contents.utf8).write(to: home.appendingPathComponent(rc))
            }
            let env = ProviderDetection.Environment(home: home, applicationDirs: [], binDirs: [], env: fixture.env)
            let key = Auth.deepSeekKey(home: home, env: fixture.env)
            #expect(key == fixture.expected)
            #expect(ProviderDetection.isInstalled("deepseek", in: env) == (key != nil))
        }
    }

    private func colabTokenData(_ endpoint: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["refresh_token": "fixture-token", "token_uri": endpoint])
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("howmanyusage-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
