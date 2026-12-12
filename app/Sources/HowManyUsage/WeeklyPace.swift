import Foundation

/// One provider's weekly percentage points. Tokens only shape the weekday pattern.
struct WeeklyPace {
    let remaining: Double
    let demand: Double

    var change: Double { 100 * (remaining / demand - 1) }

    var symbol: String? {
        guard demand > 0, change.isFinite, abs(change) >= 10 - 1e-8 else { return nil }
        let direction = change > 0 ? "chevron.up" : "chevron.down"
        return abs(change) >= 30 - 1e-8 ? direction + ".2" : direction
    }

    var help: String {
        switch symbol {
        case "chevron.up.2": return "周额度充裕，可以放开用"
        case "chevron.up": return "周额度略有富余"
        case "chevron.down": return "周额度偏紧，建议适当节省"
        case "chevron.down.2": return "周额度紧张，可能提前耗尽"
        default: return "预计可按日常节奏使用"
        }
    }

    static func rateCeiling(_ rates: [Double]) -> Double {
        guard rates.count >= 5 else { return .infinity }
        let median = rates.sorted()[rates.count / 2]
        guard median > 0 else { return .infinity }
        let deviation = rates.map { abs($0 - median) }.sorted()[rates.count / 2]
        return max(median * 2, median + 3 * deviation)
    }

    static func estimate(id: String, window: RateWindow, history: UsageHistory?,
                         snapshots: [UsageSnapshot], now: Date) -> Self? {
        let value: KeyPath<UsageSnapshot,Double?>
        let boundary: KeyPath<UsageSnapshot,String?>
        let tokens: KeyPath<UsageHistory.Day,Int>
        switch id {
        case "antigravity": (value,boundary,tokens) = (\.antigravityWeekly,\.antigravityWeeklyReset,\.antigravity)
        case "codex": (value,boundary,tokens) = (\.codexWeekly,\.codexWeeklyReset,\.codex)
        default: return nil
        }
        let day = 86400.0
        guard let used = window.validUsedPercent, let end = window.resetAt,
              end > now, end <= now + 7 * day + 300 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 28800)!
        let today = cal.startOfDay(for: now)
        let rows = snapshots.filter { $0.ts >= now - 7 * day && $0.ts <= now && $0[keyPath:value] != nil }
            .sorted { $0.ts < $1.ts }
        let blocked = Set(rows.filter { ($0[keyPath:value] ?? 0) >= 100 }.map { cal.startOfDay(for:$0.ts) })
        let days = (history?.days ?? []).filter {
            $0.date >= today - 28 * day && $0.date < today && $0.observed && !blocked.contains($0.date)
        }
        let volumes = days.map { Double(max(0,$0[keyPath:tokens])) }.sorted()
        var weights = Array(repeating: 1.0, count: 8)
        if volumes.count >= 7 {
            let cap = volumes[volumes.count * 3 / 4] * 2
            let average = volumes.reduce(0) { $0 + min(cap,$1) } / Double(volumes.count)
            if average > 0 {
                for weekday in 1...7 {
                    let same = days.filter { cal.component(.weekday,from:$0.date) == weekday }
                    let sum = same.reduce(0.0) { $0 + min(cap, Double(max(0,$1[keyPath:tokens]))) }
                    // Two average days damp noisy weekday estimates.
                    weights[weekday] = (2 + sum / average) / Double(2 + same.count)
                }
            }
        }
        func duration(_ start: Date, _ stop: Date) -> Double {
            var cursor = start, total = 0.0
            while cursor < stop {
                let next = min(cal.startOfDay(for:cursor) + day, stop)
                total += next.timeIntervalSince(cursor) * weights[cal.component(.weekday,from:cursor)]
                cursor = next
            }
            return total
        }
        var daily: [Date: (burn: Double, exposure: Double, observed: Double)] = [:]
        for (a,b) in zip(rows,rows.dropFirst()) {
            let elapsed = b.ts.timeIntervalSince(a.ts)
            guard elapsed > 0, elapsed <= 3 * 3600,
                  let x = UsageNumbers.percent(a[keyPath:value]), x < 100,
                  let y = UsageNumbers.percent(b[keyPath:value]), y >= x,
                  let r = a[keyPath:boundary].flatMap(Double.init),
                  let s = b[keyPath:boundary].flatMap(Double.init),
                  abs(r-s) < 300, s >= b.ts.timeIntervalSince1970 else { continue }
            let key = cal.startOfDay(for:a.ts)
            daily[key, default:(0,0,0)].burn += y-x
            daily[key, default:(0,0,0)].exposure += duration(a.ts,b.ts)
            daily[key, default:(0,0,0)].observed += elapsed
        }
        // Avoid treating isolated heavy sessions as the everyday rate. Only
        // estimate a robust ceiling when at least five substantial days exist.
        let rates = daily.values.filter { $0.observed >= 12 * 3600 }.map { $0.burn / $0.exposure }
        let ceiling = rateCeiling(rates)
        var burn = 0.0, exposure = 0.0, observed = 0.0
        for (date, sample) in daily {
            let recency = date >= today - day ? 1.5 : 1.0
            observed += sample.observed
            burn += min(sample.burn, ceiling * sample.exposure) * recency
            exposure += sample.exposure * recency
        }
        guard observed >= 12 * 3600, burn > 0, exposure > 0 else { return nil }
        return Self(remaining: 100-used, demand: burn / exposure * duration(now,end))
    }
}
