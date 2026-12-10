import Foundation

/// Unified quota window
struct RateWindow: Sendable, Codable {
    let kind: String // "weekly" | "fiveHour"
    let usedPercent: Double?
    let used: Double?
    let limit: Double?
    let remaining: Double?
    let resetAt: Date?
    let resetsInSeconds: TimeInterval?

    var validUsedPercent: Double? { UsageNumbers.percent(usedPercent) }

    /// Absolute reset time wins over the countdown captured at the last fetch.
    func remainingSeconds(at now: Date = Date()) -> TimeInterval? {
        let seconds = resetAt.map { $0.timeIntervalSince(now) } ?? resetsInSeconds
        return seconds.flatMap { $0.isFinite ? $0 : nil }
    }
}

/// Account balance (pay-as-you-go accounts)
struct Balance: Sendable, Codable {
    let currency: String
    let total: Double
    let granted: Double
    let toppedUp: Double
}

/// Today's usage
struct DailyUsage: Sendable, Codable {
    let inputTokens: Int
    let outputTokens: Int
    let totalTokens: Int
    let cost: Double
    let currency: String
    /// A recharge between wallet snapshots can hide some spend.
    var costIsEstimated: Bool? = nil
    var costIsLowerBound: Bool? = nil
    var costNote: String? = nil
    var dayKey: String? = nil

    var isEmpty: Bool { totalTokens == 0 && cost == 0 && costIsLowerBound != true }
}

/// Result for a single tool
struct ProviderResult: Sendable, Codable {
    let id: String
    let name: String
    let plan: String?
    let weekly: RateWindow?
    let fiveHour: RateWindow?
    let balance: Balance?
    let todayUsage: DailyUsage?
    let error: String?
    /// True when this data is a cached copy (the live fetch failed) — rendered with a tinted background
    var stale: Bool = false
    var skipped: Bool = false

    var ok: Bool { error == nil }
}

extension ProviderResult {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        weekly = try c.decodeIfPresent(RateWindow.self, forKey: .weekly)
        fiveHour = try c.decodeIfPresent(RateWindow.self, forKey: .fiveHour)
        balance = try c.decodeIfPresent(Balance.self, forKey: .balance)
        todayUsage = try c.decodeIfPresent(DailyUsage.self, forKey: .todayUsage)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        stale = (try? c.decodeIfPresent(Bool.self, forKey: .stale)) ?? false
        skipped = (try? c.decodeIfPresent(Bool.self, forKey: .skipped)) ?? false
    }

    /// Whether the 5h window carries useful information: it exists AND the weekly
    /// window hasn't already hit 100% (then the 5h number is meaningless).
    /// Tools without a 5h limit return false and the row is omitted.
    var fiveHourValid: Bool {
        guard fiveHour != nil else { return false }
        if let weekly = weekly?.usedPercent, weekly >= 100 { return false }
        return true
    }
}

enum CodexWindowClassifier {
    enum Role: Equatable {
        case explicitWeekly, explicitFiveHour, unsupportedExplicit
        case inferredWeekly, inferredFiveHour, unknown
    }

    static func explicitKind(_ dict: [String: Any]) -> Role? {
        let durations = [
            (keys: ["limit_window_seconds", "window_seconds", "window_duration_seconds"], fiveHour: 18_000, weekly: 604_800),
            (keys: ["window_minutes", "window_duration_minutes"], fiveHour: 300, weekly: 10_080),
        ]
        var role: Role?
        for (keys, fiveHour, weekly) in durations {
            for key in keys {
                guard let raw = dict[key], !(raw is NSNull) else { continue }
                guard let duration = UsageNumbers.integer(raw) else { return .unsupportedExplicit }
                let candidate = explicitRole(duration, fiveHour: fiveHour, weekly: weekly)
                guard candidate != .unsupportedExplicit, role == nil || role == candidate else { return .unsupportedExplicit }
                role = candidate
            }
        }
        return role
    }

    static func classify(_ dict: [String: Any], parseReset: (Any?) -> (Date?, TimeInterval?)) -> Role {
        if let explicit = explicitKind(dict) { return explicit }
        guard let remaining = parseReset(dict["reset_at"] ?? dict["resets_at"]).1 else { return .unknown }
        if (0...(12 * 3600)).contains(remaining) { return .inferredFiveHour }
        if remaining >= 24 * 3600 { return .inferredWeekly }
        return .unknown
    }

    private static func explicitRole(_ duration: Int, fiveHour: Int, weekly: Int) -> Role {
        switch duration {
        case fiveHour: return .explicitFiveHour
        case weekly: return .explicitWeekly
        default: return .unsupportedExplicit
        }
    }
}
