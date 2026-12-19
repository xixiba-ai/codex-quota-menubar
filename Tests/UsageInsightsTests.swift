import Foundation

#if !USAGE_INSIGHTS_CLI_TEST
import XCTest
@testable import Codex_Quota

final class UsageInsightsTests: XCTestCase {
    @MainActor
    func testHistoryBudgetForecastsAndPrivacy() async throws {
        let count = try await UsageInsightsChecks.run()
        XCTAssertGreaterThan(count, 25)
    }
}
#endif

@MainActor
private final class FixtureUsageInsightNotifications: UsageInsightNotificationDelivery {
    var granted = true
    private(set) var authorizationRequests = 0
    private(set) var delivered: [(UsageInsightWindow, UsageInsightWarning)] = []

    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        return granted
    }

    func deliver(identifier: String, window: UsageInsightWindow, warning: UsageInsightWarning) async throws {
        delivered.append((window, warning))
    }
}

private enum UsageInsightsChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    @MainActor
    static func run() async throws -> Int {
        var count = 0
        func expect(_ actual: @autoclosure () -> Bool, _ message: String) throws {
            guard actual() else { throw Failure(description: message) }
            count += 1
        }

        let suite = "UsageInsightsChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let delivery = FixtureUsageInsightNotifications()
        let store = UsageInsightsStore(defaults: defaults, notifications: delivery)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let noon = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!
        let reset = noon.addingTimeInterval(3 * 86400)
        let fixtureAccount = "fixture-account@example.invalid"
        let fixtureSource = "fixture-account-provider"

        func sample(_ minutes: Int, left: Int, account: String? = fixtureAccount, resetAt: Date = reset,
                    short: Int? = nil, duration: Int = 10080, source: String = fixtureSource) -> CodexUsageSnapshot {
            let date = noon.addingTimeInterval(Double(minutes) * 60)
            let long = UsageWindow(remainingPercent: left, resetsAt: resetAt, windowDurationMinutes: duration)
            let primary = short.map { UsageWindow(remainingPercent: $0, resetsAt: date.addingTimeInterval(3600), windowDurationMinutes: 300) } ?? long
            return CodexUsageSnapshot(shortTerm: primary, longTerm: short == nil ? nil : long, updatedAt: date,
                                      sourceDescription: source, accountID: account)
        }
        func record(_ snapshot: CodexUsageSnapshot, in insights: UsageInsightsStore = store) {
            insights.record(snapshot, now: snapshot.updatedAt, calendar: calendar)
        }
        func report(_ snapshot: CodexUsageSnapshot, isCurrent: Bool = true,
                    in insights: UsageInsightsStore = store) -> UsageInsightReport? {
            insights.reports(snapshot: snapshot, isCurrent: isCurrent, now: snapshot.updatedAt, calendar: calendar)
                .first(where: { $0.window == .longTerm })
        }

        try expect(!store.configuration.systemNotifications, "system notifications default to off")
        try expect(!store.configuration.anonymousAnalysis, "anonymous analysis defaults to off")
        let initial = sample(0, left: 75)
        record(initial)
        let first = report(initial)
        try expect(first?.history.count == 7, "seven calendar-day buckets")
        try expect(first?.history.allSatisfy { $0.consumption == nil } == true, "first sample has no claimed consumption")
        try expect(first?.forecast == .insufficient, "first sample cannot forecast")
        try expect(first?.budget?.dailyAllowance == 18.75, "split between today and the next three calendar days")

        let unchanged = sample(10, left: 75)
        record(unchanged)
        try expect(report(unchanged)?.today == UsageInsightConsumption(points: 0, isPartial: true), "observed zero is distinct from missing readings")

        record(sample(20, left: 70))
        let declining = sample(30, left: 50)
        record(declining)
        let measured = report(declining)
        try expect(measured?.today?.points == 25 && measured?.last24Hours?.points == 25, "daily and rolling consumption")
        try expect(measured?.budget == UsageInsightBudget(usedInCurrentCycle: 25, dailyAllowance: 18.75, futureAverage: 50.0 / 3),
                   "daily allocation and future average after overspend")
        try expect(measured?.recentHourlyRate == 50, "forecast uses elapsed time and declining quota points")
        try expect(measured?.forecast == .early(declining.updatedAt.addingTimeInterval(3600)), "forecasted exhaustion precedes reset")
        try expect(measured?.warnings == [.earlyExhaustion, .overBudget, .rapidUsage], "all three controls can be active")
        try expect(report(declining, isCurrent: false)?.warnings.isEmpty == true, "stale data suppresses warnings")
        try expect(report(declining, isCurrent: false)?.budget == nil, "stale data suppresses budgets")
        try expect(report(declining, isCurrent: false)?.today?.points == 25, "stale data retains measured history")

        store.update { $0.overBudget = false }
        try expect(report(declining)?.warnings == [.earlyExhaustion, .rapidUsage], "reminder toggles are independent")
        try expect(!UsageInsightsStore(defaults: defaults, notifications: delivery).configuration.overBudget, "preferences persist")

        delivery.granted = false
        await store.setSystemNotifications(true)
        try expect(store.notificationPermissionDenied && !store.configuration.systemNotifications, "denied notifications stay disabled")
        delivery.granted = true
        await store.setSystemNotifications(true)
        try expect(store.configuration.systemNotifications && delivery.authorizationRequests == 2, "notification opt-in requests permission")
        let notified = sample(40, left: 45)
        record(notified)
        await Task.yield()
        try expect(delivery.delivered.count == 1 && delivery.delivered.first?.1 == .earlyExhaustion, "send highest-priority warning")
        let deduplicated = sample(50, left: 40)
        record(deduplicated)
        await Task.yield()
        try expect(delivery.delivered.count == 1, "same-day warnings are deduplicated")
        record(deduplicated)
        record(initial)
        try expect(report(deduplicated)?.today?.points == 35, "duplicate and out-of-order samples do not change history")
        let reloaded = UsageInsightsStore(defaults: defaults, notifications: delivery)
        try expect(report(deduplicated, in: reloaded)?.today?.points == 35, "named account history survives app restart")
        record(sample(55, left: 35), in: reloaded)
        await Task.yield()
        try expect(delivery.delivered.count == 1, "daily notification deduplication survives restart")
        await store.setSystemNotifications(false)

        let stored = try require(defaults.data(forKey: UsageInsightsStore.historyKey), "encoded history")
        let saved = String(decoding: stored, as: UTF8.self)
        try expect(!saved.contains(fixtureAccount) && !saved.contains(fixtureSource), "account and data source identifiers stay out of history")

        let other = sample(60, left: 5, account: "other-account")
        record(other)
        try expect(report(other)?.today == nil, "named accounts are isolated")
        try expect(report(deduplicated) == nil, "previous account is not presented after switch")
        let returned = sample(65, left: 30)
        record(returned)
        try expect(report(returned)?.today?.points == 35, "switching back keeps the named record without bridging the gap")
        try expect(report(returned)?.forecast == .insufficient, "switching accounts resets forecast continuity")

        let increased = sample(70, left: 90)
        record(increased)
        try expect(report(increased)?.today?.points == 35, "quota increase adds no measured consumption")
        let afterIncrease = sample(80, left: 85)
        record(afterIncrease)
        try expect(report(afterIncrease)?.today?.points == 40, "consumption resumes at the recovered balance")
        try expect(report(afterIncrease)?.budget?.usedInCurrentCycle == 5, "recovery restarts the budget baseline even with an unchanged deadline")

        let newCycle = sample(90, left: 70, resetAt: reset.addingTimeInterval(86400))
        record(newCycle)
        try expect(report(newCycle)?.today?.points == 40, "changed deadline adds no consumption spike")
        try expect(report(newCycle)?.budget?.usedInCurrentCycle == nil, "today's new-cycle budget starts from the new baseline")
        let afterGap = sample(120, left: 30, resetAt: reset.addingTimeInterval(86400))
        record(afterGap)
        try expect(report(afterGap)?.today?.points == 40, "long gaps are not logged as continuous consumption")
        let shortAndLong = sample(130, left: 29, resetAt: reset.addingTimeInterval(86400), short: 3)
        record(shortAndLong)
        let twoWindows = store.reports(snapshot: shortAndLong, isCurrent: true, now: shortAndLong.updatedAt, calendar: calendar)
        try expect(twoWindows.map(\.window) == [.longTerm, .shortTerm], "the short and long windows have separate identities")
        try expect(twoWindows.first?.today?.points == 41 && twoWindows.last?.today == nil, "weekly-primary history survives dual-window mode")
        let missingAccount = sample(140, left: 75, account: nil)
        record(missingAccount)
        try expect(report(missingAccount) == nil, "unknown account has no history by default")
        store.update { $0.anonymousAnalysis = true }
        record(sample(150, left: 75, account: nil))
        let anonymous = sample(160, left: 65, account: nil)
        record(anonymous)
        try expect(report(anonymous)?.today?.points == 10, "enabled anonymous analysis measures within the current session")
        let newLaunch = UsageInsightsStore(defaults: defaults, notifications: delivery)
        try expect(report(anonymous, in: newLaunch) == nil, "anonymous observations stay out of persistent history")
        store.accountChanged()
        let nextAnonymous = sample(170, left: 55, account: nil)
        record(nextAnonymous)
        try expect(report(nextAnonymous)?.today == nil, "an account event isolates anonymous observations")

        let late = sample(715, left: 50, resetAt: reset)
        let afterMidnight = sample(725, left: 40, resetAt: reset)
        record(late)
        record(afterMidnight)
        try expect(report(afterMidnight)?.today == nil, "quota change spanning midnight has no invented daily allocation")
        try expect(report(afterMidnight)?.history.dropLast().last?.consumption?.points == 41, "yesterday's measured usage remains visible")
        let midnightReset = calendar.startOfDay(for: reset)
        let boundary = sample(730, left: 30, resetAt: midnightReset)
        record(boundary)
        try expect(report(boundary)?.budget?.dailyAllowance == 15, "a midnight reset does not include the reset date in the budget")
        let changedDuration = sample(740, left: 29, resetAt: midnightReset, duration: 24 * 60)
        record(changedDuration)
        try expect(report(changedDuration)?.today == nil, "different window durations do not share history")
        let archived = sample(9 * 24 * 60, left: 100, resetAt: reset.addingTimeInterval(14 * 86400))
        record(archived)
        try expect(report(archived)?.history.allSatisfy { $0.consumption == nil } == true, "retention removes old observations")
        return count
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(description: message) }
        return value
    }
}

#if USAGE_INSIGHTS_CLI_TEST
@main
private struct UsageInsightsTestRunner {
    @MainActor
    static func main() async throws {
        print("PASS: \(try await UsageInsightsChecks.run()) usage insights checks")
    }
}
#endif
