import Foundation

/// Keep the last successful value separate from today's attempt. A failed
/// background read can be retried explicitly but never on every menu open.
enum DailyBalance: String {
    case flow, colab

    private var attemptKey: String { "dailyBalance.\(rawValue).attempt" }
    private var successKey: String { "dailyBalance.\(rawValue).success" }

    func current(at now: Date, defaults: UserDefaults = .standard) -> Bool {
        defaults.string(forKey: successKey) == AppDelegate.cstDayKey(for: now)
    }

    func failed(at now: Date, defaults: UserDefaults = .standard) -> Bool {
        defaults.string(forKey: attemptKey) == AppDelegate.cstDayKey(for: now) && !current(at: now, defaults: defaults)
    }

    @MainActor
    func begin(at now: Date, manual: Bool, hasBalance: Bool, defaults: UserDefaults = .standard) -> Bool {
        let day = AppDelegate.cstDayKey(for: now)
        if current(at: now, defaults: defaults) {
            guard !hasBalance else { return false }
            // The balance store was cleared or could not be restored.
            defaults.removeObject(forKey: successKey)
        } else if !manual && defaults.string(forKey: attemptKey) == day {
            return false
        }
        defaults.set(day, forKey: attemptKey)
        return true
    }

    func succeeded(at now: Date, defaults: UserDefaults = .standard) {
        defaults.set(AppDelegate.cstDayKey(for: now), forKey: successKey)
    }
}
