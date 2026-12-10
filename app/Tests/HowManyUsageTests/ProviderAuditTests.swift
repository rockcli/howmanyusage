import Foundation
import Testing
@testable import HowManyUsage

struct ProviderAuditTests {
    private let colabTokenURL = "https://oauth2.googleapis.com/token"

    private func colabAuth(_ account: String, endpoint: String? = nil) -> Auth.ColabAuth {
        Auth.ColabAuth(accessToken: "disk-\(account)", refreshToken: "refresh-\(account)",
                       tokenURI: endpoint ?? colabTokenURL, clientID: "test-client",
                       clientSecret: "test-secret", expiresAt: .distantPast)
    }

    @Test func invalidColabTokenURIIsRejectedBeforeTransport() async {
        var requests = 0
        let auth = colabAuth("invalid", endpoint: "https://redirect.example.invalid/token")
        await #expect(throws: AuthError.self) {
            try await Providers.validColabAccessToken(auth, forceRefresh: true) { _ in
                requests += 1
                throw URLError(.badURL)
            }
        }
        #expect(requests == 0)
    }

    @Test func colabRefreshRejectsRedirectThatWouldReplayPOST() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ColabRedirectStub.self]
        let session = Providers.makeColabRefreshSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        do {
            _ = try await Providers.validColabAccessToken(colabAuth("redirect"), forceRefresh: true) {
                try await session.data(for: $0)
            }
            Issue.record("Colab refresh accepted a redirected response")
        } catch let error as ProvidersError {
            #expect(error.message == "Colab OAuth refresh HTTP 307")
        }
    }

    @Test func colabRefreshCachesTokensOnlyForTheMatchingAccount() async throws {
        Providers.clearColabTokenCacheForTesting()
        defer { Providers.clearColabTokenCacheForTesting() }
        var requests: [URLRequest] = []
        let transport: Providers.ColabRefreshTransport = { request in
            requests.append(request)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200,
                                                        httpVersion: nil, headerFields: nil))
            let data = try JSONSerialization.data(withJSONObject: [
                "access_token": "fresh-\(requests.count)", "expires_in": 3600,
            ])
            return (data, response)
        }

        let accountA = colabAuth("a")
        let accountB = colabAuth("b")
        #expect(try await Providers.validColabAccessToken(accountA, transport: transport) == "fresh-1")
        #expect(try await Providers.validColabAccessToken(accountA, transport: transport) == "fresh-1")
        #expect(requests.count == 1)
        #expect(try await Providers.validColabAccessToken(accountB, transport: transport) == "fresh-2")
        #expect(try await Providers.validColabAccessToken(accountB, transport: transport) == "fresh-2")
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.url?.absoluteString == colabTokenURL && $0.httpMethod == "POST" })
        let refreshBodies = requests.compactMap { $0.httpBody.flatMap { String(data: $0, encoding: .utf8) } }
        #expect(refreshBodies.count == 2)
        #expect(refreshBodies.first?.contains("refresh_token=refresh-a") == true)
        #expect(refreshBodies.last?.contains("refresh_token=refresh-b") == true)
    }

    @Test func deepSeekRequiresValidTotalBalance() throws {
        for fields: [String: Any] in [[:], ["total_balance": "broken"], ["total_balance": NSNull()],
                                      ["total_balance": "NaN"], ["total_balance": true]] {
            #expect(Providers.parseDeepSeekBalance(["balance_infos": [fields]]) == nil)
        }

        let zero = try #require(Providers.parseDeepSeekBalance([
            "balance_infos": [["total_balance": "0", "currency": ""]],
        ]))
        #expect(zero.total == 0)
        #expect(zero.currency == "CNY")
        #expect(zero.granted == 0 && zero.toppedUp == 0)
    }

    @Test func stateInputsRecordsDeepSeekCurrencyWithFreshBalanceOnly() throws {
        let balance = try #require(Providers.parseDeepSeekBalance([
            "balance_infos": [["total_balance": "12.5", "currency": "USD"]],
        ]))
        let fresh = provider("deepseek", balance: balance)
        let snapshot = Providers.stateInputs([fresh]).snapshot
        #expect(snapshot.dsBalance == 12.5)
        #expect(snapshot.dsBalanceCurrency == "USD")

        let disabled = Providers.stateInputs([fresh], recordDeepSeekBalance: false).snapshot
        #expect(disabled.dsBalance == nil && disabled.dsBalanceCurrency == nil)
        for result in [provider("deepseek", balance: balance, stale: true),
                       provider("deepseek", balance: balance, skipped: true),
                       provider("deepseek", balance: balance, error: "failed")] {
            let excluded = Providers.stateInputs([result]).snapshot
            #expect(excluded.dsBalance == nil && excluded.dsBalanceCurrency == nil)
        }
    }

    @Test func fetchAllMarksSkippedProviders() async {
        let ids: Set<String> = ["codex", "claude", "antigravity", "deepseek", "colab"]
        let results = await Providers.fetchAll(only: ids, skip: ids)
        #expect(Set(results.map(\.id)) == ids)
        #expect(results.allSatisfy { $0.skipped && $0.ok })
    }

    @Test func stateInputsIgnoresNonFreshQuotaAndResetBaselines() {
        let reset = Date(timeIntervalSince1970: 1_797_000_000)
        let weekly = RateWindow(kind: "weekly", usedPercent: 20, used: nil, limit: nil,
                                remaining: nil, resetAt: reset, resetsInSeconds: nil)
        let fiveHour = RateWindow(kind: "fiveHour", usedPercent: 30, used: nil, limit: nil,
                                  remaining: nil, resetAt: reset, resetsInSeconds: nil)
        let fresh = ["codex", "claude", "antigravity"].map { provider($0, weekly: weekly, fiveHour: fiveHour) }
        let live = Providers.stateInputs(fresh)
        #expect(live.windows.count == 6)
        #expect(live.windows["codex.weekly"] == String(reset.timeIntervalSince1970))
        #expect(live.snapshot.codexWeekly == 20 && live.snapshot.codex5h == 30)
        #expect(live.snapshot.claudeWeekly == 20 && live.snapshot.claude5h == 30)
        #expect(live.snapshot.antigravityWeekly == 20 && live.snapshot.antigravity5h == 30)

        let report = [
            provider("codex", weekly: weekly, fiveHour: fiveHour, stale: true),
            provider("claude", weekly: weekly, fiveHour: fiveHour, skipped: true),
            provider("antigravity", weekly: weekly, fiveHour: fiveHour, error: "failed"),
        ]
        let filtered = Providers.stateInputs(report)
        #expect(filtered.windows.isEmpty)
        let s = filtered.snapshot
        #expect(s.codexWeekly == nil && s.codexWeeklyReset == nil)
        #expect(s.codex5h == nil && s.codex5hReset == nil)
        #expect(s.claudeWeekly == nil && s.claudeWeeklyReset == nil)
        #expect(s.claude5h == nil && s.claude5hReset == nil)
        #expect(s.antigravityWeekly == nil && s.antigravityWeeklyReset == nil)
        #expect(s.antigravity5h == nil && s.antigravity5hReset == nil)
    }

    @Test func deepSeekKeepsObservedZeroAndMarksTheUTCPlusEightDay() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-15T16:00:00Z"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let balance = Balance(currency: "CNY", total: 10, granted: 0, toppedUp: 10)
        let result = provider("deepseek", balance: balance)

        let enriched = StateStore.withCustomURL(directory.appendingPathComponent("state.json")) {
            Providers.enrichDeepSeekUsage(result, includeLocalLogs: false, now: now)
        }
        let usage = try #require(enriched.todayUsage)
        #expect(usage.dayKey == "2026-11-16")
        #expect(usage.totalTokens == 0 && usage.cost == 0)
        #expect(usage.costIsLowerBound == true)
        #expect(Providers.cstDayKey(for: now.addingTimeInterval(-1)) == "2026-11-15")

        let unobserved = Providers.enrichDeepSeekUsage(provider("deepseek"), includeLocalLogs: false, now: now)
        #expect(unobserved.todayUsage == nil)
    }

    private func provider(
        _ id: String, weekly: RateWindow? = nil, fiveHour: RateWindow? = nil, balance: Balance? = nil,
        error: String? = nil, stale: Bool = false, skipped: Bool = false
    ) -> ProviderResult {
        ProviderResult(id: id, name: id, plan: nil, weekly: weekly, fiveHour: fiveHour,
                       balance: balance, todayUsage: nil, error: error, stale: stale, skipped: skipped)
    }
}

private final class ColabRedirectStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.host == "oauth2.googleapis.com" {
            let destination = URL(string: "https://redirect.example.invalid/token")!
            var redirected = request
            redirected.url = destination
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil,
                                           headerFields: ["Location": destination.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            Issue.record("Colab refresh followed the redirect")
            client?.urlProtocol(self, didFailWithError: URLError(.redirectToNonExistentLocation))
        }
    }

    override func stopLoading() {}
}
