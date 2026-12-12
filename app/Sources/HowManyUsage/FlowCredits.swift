import Foundation

enum FlowCredits {
    static let cli = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/flow")

    private struct Response: Decodable {
        let status: String
        let authenticated: Bool
        let credits: Int
    }

    static func parse(_ text: String) -> Int? {
        guard let response = try? JSONDecoder().decode(Response.self, from: Data(text.utf8)),
              response.status == "ok", response.authenticated, response.credits >= 0 else { return nil }
        return response.credits
    }

    static func read() -> Int? {
        guard FileManager.default.isExecutableFile(atPath: cli.path),
              let result = try? Auth.runProcess(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
                  arguments: ["GFLOW_CLI_BROWSER_VISIBILITY=headless", cli.path, "credits", "user", "--json"],
                  timeout: 60, maxOutputBytes: 65536), result.status == 0 else { return nil }
        return parse(result.stdout)
    }
}
