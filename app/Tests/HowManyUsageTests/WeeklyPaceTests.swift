import Cocoa
import SwiftUI
import Testing
@testable import HowManyUsage

struct WeeklyPaceTests {
    @MainActor @Test func balancesRefreshOncePerUTC8Day() throws {
        let suite = "DailyBalanceTests." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-12T23:59:00+08:00"))
        for provider in [DailyBalance.flow, .colab] {
            #expect(!provider.failed(at: now, defaults: store))
            #expect(provider.begin(at: now, manual: false, hasBalance: true, defaults: store))
            #expect(provider.failed(at: now, defaults: store))
            #expect(!provider.begin(at: now, manual: false, hasBalance: true, defaults: store))
            #expect(provider.begin(at: now, manual: true, hasBalance: true, defaults: store))
            provider.succeeded(at: now, defaults: store)
            let restored = try #require(UserDefaults(suiteName: suite))
            #expect(!provider.begin(at: now, manual: true, hasBalance: true, defaults: restored))
            #expect(!provider.failed(at: now+60, defaults: restored))
            #expect(provider.begin(at: now, manual: false, hasBalance: false, defaults: restored))
            #expect(!provider.current(at: now, defaults: restored))
            #expect(provider.begin(at: now+60, manual: false, hasBalance: true, defaults: restored))
        }
    }

    @MainActor @Test func onlyQuotaProvidersHaveColumns() {
        let model = UsagePopoverModel()
        let title = NSAttributedString(string: "")
        model.providers = ["deepseek", "colab"].map { .init(id: $0, headerTitle: title) }
        #expect(model.quotaProviders.isEmpty)
        model.providers.append(.init(id: "claude", headerTitle: title))
        #expect(model.quotaProviders.map(\.id) == ["claude"])
    }

    @Test func flowUsesOnlyAuthenticatedWebsiteCredits() {
        #expect(FlowCredits.parse(#"{"status":"ok","authenticated":true,"credits":25050}"#) == 25050)
        #expect(FlowCredits.parse(#"{"status":"ok","authenticated":true,"credits":0}"#) == 0)
        #expect(FlowCredits.parse(#"{"status":"ok","authenticated":false,"credits":10}"#) == nil)
        #expect(FlowCredits.parse(#"{"status":"ok","authenticated":true,"credits":-1}"#) == nil)
        #expect(FlowCredits.parse(#"{"availableFlowCredits":100}"#) == nil)
    }

    @Test func isolatedBurstsDoNotDefineNormalPace() {
        #expect(WeeklyPace.rateCeiling([3,4,5,6,8,50,68]) == 12)
        #expect(WeeklyPace.rateCeiling([3,4,50]).isInfinite)
    }

    @Test func intensityAndQuietZone() {
        for (remaining, expected) in [(11.0,"chevron.up"), (13,"chevron.up.2"), (9,"chevron.down"), (7,"chevron.down.2"), (43.7,"chevron.up.2")] {
            let pace = WeeklyPace(remaining:remaining, demand:10)
            #expect(pace.symbol == expected)
            #expect(NSImage(systemSymbolName:expected, accessibilityDescription:nil) != nil)
            #expect(!pace.help.contains("%"))
        }
        #expect(WeeklyPace(remaining:19,demand:10).symbol == "chevron.up.2")
        #expect(WeeklyPace(remaining:30,demand:45).symbol == "chevron.down.2")
        #expect(WeeklyPace(remaining:21,demand:20).symbol == nil)
        #expect(WeeklyPace(remaining:0,demand:20).symbol == "chevron.down.2")
        #expect(WeeklyPace(remaining:20,demand:0).symbol == nil)
    }

    @Test func excludesExhaustionAndReset() throws {
        let now = Date(timeIntervalSince1970: 1790000000)
        let end = now + 86400
        let window = RateWindow(kind:"weekly",usedPercent:60,used:nil,limit:nil,remaining:nil,resetAt:end,resetsInSeconds:nil)
        let rows = (0...24).map { i in
            UsageSnapshot(ts: now - Double(24-i)*3600, codexWeekly:i < 12 ? 100 : Double(i+36),
                          codexWeeklyReset:String((i < 12 ? now - 43200 : end).timeIntervalSince1970),
                          claudeWeekly:nil,claudeWeeklyReset:nil,claude5h:nil,claude5hReset:nil,dsBalance:nil,dsTodayTokens:nil)
        }
        let pace = try #require(WeeklyPace.estimate(id:"codex",window:window,history:nil,snapshots:rows,now:now))
        #expect(abs(pace.demand-24) < 0.001)
        #expect(WeeklyPace.estimate(id:"antigravity",window:window,history:nil,snapshots:rows,now:now) == nil)
        #expect(WeeklyPace.estimate(id:"claude",window:window,history:nil,snapshots:rows,now:now) == nil)
    }

    @MainActor @Test func localPreview() throws {
        guard let path = ProcessInfo.processInfo.environment["HMU_OUTLOOK_PREVIEW"] else { return }
        let model = UsagePopoverModel()
        let report = Array(StateStore.loadProviderCache().values)
        model.update(report: report, updatedAt: Date())
        for provider in model.providers {
            if let pace = provider.windows.first?.weeklyPace { print(provider.id,pace.help) }
        }
        let view = NSHostingView(rootView: UsagePopoverView(model:model))
        view.setFrameSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
        view.cacheDisplay(in:view.bounds,to:rep)
        try rep.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path+".png"))
    }
}
