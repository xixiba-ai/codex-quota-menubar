import Combine
import CryptoKit
import Foundation
import UserNotifications

enum UsageInsightWindow: String, Codable, Hashable, CaseIterable {
    case longTerm, shortTerm

    var title: String {
        switch self {
        case .longTerm: L10n.tr("长期")
        case .shortTerm: L10n.tr("短周期")
        }
    }
}

struct UsageInsightsConfiguration: Codable, Equatable {
    var anonymousAnalysis = false
    var rapidUsage = true
    var overBudget = true
    var earlyExhaustion = true
    var systemNotifications = false
}

enum UsageInsightWarning: String, CaseIterable, Codable, Hashable {
    case earlyExhaustion, overBudget, rapidUsage

    var title: String {
        switch self {
        case .earlyExhaustion: L10n.tr("预计在重置前耗尽")
        case .overBudget: L10n.tr("今日预算已超出")
        case .rapidUsage: L10n.tr("近期消耗过快")
        }
    }
}

struct UsageInsightConsumption: Equatable {
    let points: Int
    let isPartial: Bool
}

struct UsageInsightDay: Identifiable {
    var id: Date { date }
    let date: Date
    let consumption: UsageInsightConsumption?
}

struct UsageInsightBudget: Equatable {
    let usedInCurrentCycle: Int?
    let dailyAllowance: Double
    let futureAverage: Double?
}

enum UsageInsightForecast: Equatable {
    case insufficient
    case reachesReset
    case exhausted
    case early(Date)
}

struct UsageInsightReport: Identifiable {
    var id: UsageInsightWindow { window }
    let window: UsageInsightWindow
    let history: [UsageInsightDay]
    let today: UsageInsightConsumption?
    let last24Hours: UsageInsightConsumption?
    let budget: UsageInsightBudget?
    let forecast: UsageInsightForecast?
    let recentHourlyRate: Double?
    let warnings: [UsageInsightWarning]
}

@MainActor
protocol UsageInsightNotificationDelivery {
    func requestAuthorization() async -> Bool
    func deliver(identifier: String, window: UsageInsightWindow, warning: UsageInsightWarning) async throws
}

struct SystemUsageInsightNotifications: UsageInsightNotificationDelivery {
    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
    }

    func deliver(identifier: String, window: UsageInsightWindow, warning: UsageInsightWarning) async throws {
        let content = UNMutableNotificationContent()
        content.title = L10n.tr("Codex 用量提醒")
        content.body = window.title + " · " + warning.title
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
}

@MainActor
final class UsageInsightsStore: ObservableObject {
    static let historyKey = "usageInsightsHistory.v1"
    static let configurationKey = "usageInsightsConfiguration.v1"
    private static let accountKey = "usageInsightsAccountKey.v1"
    nonisolated private static let maximumSampleGap: TimeInterval = 15 * 60
    nonisolated private static let progressionWindow: TimeInterval = 3 * 3600
    static let retention: TimeInterval = 8 * 24 * 3600

    @Published private(set) var configuration: UsageInsightsConfiguration
    @Published private(set) var notificationPermissionDenied = false
    @Published private(set) var isRequestingNotificationPermission = false
    @Published private var history: History
    private let defaults: UserDefaults
    private let notifications: any UsageInsightNotificationDelivery
    private lazy var identityKey: SymmetricKey = {
        if let saved = defaults.data(forKey: Self.accountKey), saved.count == 32 {
            return SymmetricKey(data: saved)
        }
        let key = SymmetricKey(size: .bits256)
        defaults.set(key.withUnsafeBytes { Data($0) }, forKey: Self.accountKey)
        return key
    }()
    private var anonymousID = UUID().uuidString

    init(defaults: UserDefaults = .standard, notifications: (any UsageInsightNotificationDelivery)? = nil) {
        self.defaults = defaults
        self.notifications = notifications ?? SystemUsageInsightNotifications()
        configuration = defaults.data(forKey: Self.configurationKey)
            .flatMap { try? JSONDecoder().decode(UsageInsightsConfiguration.self, from: $0) } ?? UsageInsightsConfiguration()
        history = defaults.data(forKey: Self.historyKey)
            .flatMap { try? JSONDecoder().decode(History.self, from: $0) } ?? History()
        // Anonymous observations never cross an app launch, even if the source supplies no account-change event.
        history.series.removeAll { $0.key.account.isAnonymous }
        if history.activeAccount?.isAnonymous == true { history.activeAccount = nil }
    }

    func update(_ change: (inout UsageInsightsConfiguration) -> Void) {
        var updated = configuration
        change(&updated)
        guard updated != configuration, let data = try? JSONEncoder().encode(updated) else { return }
        defaults.set(data, forKey: Self.configurationKey)
        let anonymousChanged = configuration.anonymousAnalysis != updated.anonymousAnalysis
        configuration = updated
        if anonymousChanged { resetAnonymousHistory() }
    }

    func setSystemNotifications(_ enabled: Bool) async {
        guard !isRequestingNotificationPermission else { return }
        notificationPermissionDenied = false
        if enabled {
            isRequestingNotificationPermission = true
            let granted = await notifications.requestAuthorization()
            isRequestingNotificationPermission = false
            notificationPermissionDenied = !granted
            update { $0.systemNotifications = granted }
        } else {
            update { $0.systemNotifications = false }
        }
    }

    func accountChanged() {
        resetAnonymousHistory(clearKnownBaseline: true)
    }

    func resetAnonymousHistory() {
        resetAnonymousHistory(clearKnownBaseline: false)
    }

    private func resetAnonymousHistory(clearKnownBaseline: Bool) {
        anonymousID = UUID().uuidString
        var updated = history
        if clearKnownBaseline || updated.activeAccount?.isAnonymous == true {
            updated.activeAccount = nil
            updated.activeWindows = []
        }
        updated.series.removeAll { $0.key.account.isAnonymous }
        save(updated)
    }

    func hasAccount(for snapshot: CodexUsageSnapshot?) -> Bool {
        snapshot.flatMap(account(for:)) != nil
    }

    func record(_ snapshot: CodexUsageSnapshot, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
        let time = snapshot.updatedAt
        guard Self.isCurrent(time, at: now), history.latestSnapshot.map({ time > $0 }) ?? true else { return }

        let account = account(for: snapshot)
        let samples = samples(in: snapshot).filter { _, window in
            (0...100).contains(window.remainingPercent) && window.resetsAt.timeIntervalSince1970.isFinite && window.resetsAt > time
        }
        let cutoff = time.addingTimeInterval(-Self.retention)
        var updated = history
        updated.latestSnapshot = time
        updated.activeAccount = account
        updated.activeWindows = []
        updated.series.removeAll { $0.latest.date < cutoff }
        if let account {
            for (kind, window) in samples {
                let key = Key(account: account, window: kind, duration: Self.duration(of: window))
                updated.activeWindows.append(key)
                let sample = Sample(date: time, reset: window.resetsAt, remaining: window.remainingPercent)
                if let index = updated.series.firstIndex(where: { $0.key == key }) {
                    updated.series[index].append(sample, continuous: history.activeAccount == account && history.activeWindows.contains(key),
                                                 cutoff: cutoff, calendar: calendar)
                } else {
                    updated.series.append(Series(key: key, latest: sample))
                }
            }
        }
        save(updated)
        if configuration.systemNotifications {
            publishNewWarnings(snapshot: snapshot, now: now, calendar: calendar)
        }
    }

    func reports(snapshot: CodexUsageSnapshot?, isCurrent: Bool, now: Date = .now,
                 calendar: Calendar = .autoupdatingCurrent) -> [UsageInsightReport] {
        guard let snapshot, let account = account(for: snapshot), account == history.activeAccount else { return [] }
        let current = isCurrent && Self.isCurrent(snapshot.updatedAt, at: now)
        return samples(in: snapshot).compactMap { kind, window in
            let key = Key(account: account, window: kind, duration: Self.duration(of: window))
            guard let series = history.series.first(where: { $0.key == key }) else { return nil }
            let asOf = min(now, snapshot.updatedAt)
            let todayStart = calendar.startOfDay(for: now)
            let history = (0..<7).reversed().compactMap { offset -> UsageInsightDay? in
                guard let date = calendar.date(byAdding: .day, value: -offset, to: todayStart),
                      let next = calendar.date(byAdding: .day, value: 1, to: date) else { return nil }
                return UsageInsightDay(date: date, consumption: series.consumption(from: date, through: min(next, asOf)))
            }

            let today = history.last?.consumption
            let last24Hours = series.consumption(from: now.addingTimeInterval(-86400), through: asOf)
            let canEstimate = current && window.resetsAt > now && series.latest.date == snapshot.updatedAt
            let budget = canEstimate ? Self.budget(series: series, now: now, calendar: calendar) : nil
            let rate = canEstimate ? series.hourlyRate : nil
            let forecast = canEstimate ? Self.forecast(rate: rate, sample: series.latest, now: now) : nil
            let warnings = Self.warnings(rate: rate, forecast: forecast, budget: budget, configuration: configuration)
            return UsageInsightReport(window: kind, history: history, today: today, last24Hours: last24Hours,
                                      budget: budget, forecast: forecast, recentHourlyRate: rate, warnings: warnings)
        }
    }

    func menuSummary(snapshot: CodexUsageSnapshot?, isCurrent: Bool, now: Date = .now) -> String? {
        guard isCurrent, let snapshot, Self.isCurrent(snapshot.updatedAt, at: now) else { return nil }
        let reports = reports(snapshot: snapshot, isCurrent: isCurrent, now: now)
        for warning in UsageInsightWarning.allCases {
            if let report = reports.first(where: { $0.warnings.contains(warning) }) {
                return report.window.title + " · " + warning.title
            }
        }
        guard let report = reports.first(where: { $0.budget != nil }), let budget = report.budget else { return nil }
        let today = report.today.map(Self.consumptionText) ?? L10n.tr("采样不足")
        return L10n.tr("今日已用 \(today) · 今日预算 \(Self.pointsText(budget.dailyAllowance))")
    }

    static func pointsText(_ points: Double) -> String {
        let value = points.formatted(.number.precision(.fractionLength(0...1)).locale(L10n.locale))
        return L10n.tr("\(value) 个百分点")
    }

    static func consumptionText(_ value: UsageInsightConsumption) -> String {
        let points = pointsText(Double(value.points))
        return value.isPartial ? L10n.tr("至少 \(points)") : points
    }

    private func account(for snapshot: CodexUsageSnapshot) -> Account? {
        guard snapshot.sourceDescription != "Sample data" else { return nil }
        let identifier = snapshot.accountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAnonymous = identifier?.isEmpty ?? true
        guard !isAnonymous || configuration.anonymousAnalysis,
              let input = try? JSONEncoder().encode([snapshot.sourceDescription, isAnonymous ? anonymousID : identifier ?? ""]) else { return nil }
        let hash = HMAC<SHA256>.authenticationCode(for: input, using: identityKey)
        return Account(id: Data(hash).base64EncodedString(), isAnonymous: isAnonymous)
    }

    private func samples(in snapshot: CodexUsageSnapshot) -> [(UsageInsightWindow, UsageWindow)] {
        if snapshot.hasOnlyLongTermWindow { return [(.longTerm, snapshot.shortTerm)] }
        if let longTerm = snapshot.longTerm { return [(.longTerm, longTerm), (.shortTerm, snapshot.shortTerm)] }
        return [(.shortTerm, snapshot.shortTerm)]
    }

    private func save(_ updated: History) {
        var persisted = updated
        persisted.series.removeAll { $0.key.account.isAnonymous }
        persisted.activeWindows.removeAll { $0.account.isAnonymous }
        if persisted.activeAccount?.isAnonymous == true { persisted.activeAccount = nil }
        if let data = try? JSONEncoder().encode(persisted) { defaults.set(data, forKey: Self.historyKey) }
        history = updated
    }

    private func publishNewWarnings(snapshot: CodexUsageSnapshot, now: Date, calendar: Calendar) {
        guard let account = account(for: snapshot) else { return }
        let reports = reports(snapshot: snapshot, isCurrent: true, now: now, calendar: calendar)
        let day = calendar.startOfDay(for: now)
        var updated = history
        for report in reports {
            guard let index = history.series.firstIndex(where: { $0.key.account == account && $0.key.window == report.window &&
                history.activeWindows.contains($0.key) }) else { continue }
            let series = updated.series[index]
            // One generic notification per window and local day. Display every active warning in the app.
            guard series.lastNotice.map({ !calendar.isDate($0, inSameDayAs: day) }) ?? true,
                  let warning = report.warnings.first else { continue }
            updated.series[index].lastNotice = now
            let notifications = notifications
            Task { [weak self] in
                guard let self, self.configuration.systemNotifications, self.history.activeAccount == account else { return }
                try? await notifications.deliver(identifier: "usage-insight-\(UUID().uuidString)", window: report.window, warning: warning)
            }
        }
        if updated.series.map(\.lastNotice) != history.series.map(\.lastNotice) { save(updated) }
    }

    private static func isCurrent(_ time: Date, at now: Date) -> Bool {
        let age = now.timeIntervalSince(time)
        return age.isFinite && (-30...180).contains(age)
    }

    private static func duration(of window: UsageWindow) -> Int? {
        window.windowDurationMinutes.flatMap { $0 > 0 ? $0 : nil }
    }

    private static func budget(series: Series, now: Date, calendar: Calendar) -> UsageInsightBudget? {
        let reset = series.latest.reset
        let startOfToday = calendar.startOfDay(for: now)
        let lastInstant = Date(timeIntervalSinceReferenceDate: reset.timeIntervalSinceReferenceDate.nextDown)
        let lastDay = calendar.startOfDay(for: max(now, lastInstant))
        guard let daysAfterToday = calendar.dateComponents([.day], from: startOfToday, to: lastDay).day,
              daysAfterToday >= 0 else { return nil }
        let cycleStart = max(startOfToday, series.cycleBaselineAt ?? startOfToday)
        let consumption = series.consumption(from: cycleStart, through: min(now, series.latest.date), in: reset)
        let used = Double(consumption?.points ?? 0)
        let remaining = Double(series.latest.remaining)
        let allowance = (remaining + used) / (Double(daysAfterToday) + 1)
        let future = daysAfterToday > 0 ? (remaining - max(0, allowance - used)) / Double(daysAfterToday) : nil
        return UsageInsightBudget(usedInCurrentCycle: consumption?.points, dailyAllowance: allowance, futureAverage: future)
    }

    private static func forecast(rate: Double?, sample: Sample, now: Date) -> UsageInsightForecast {
        guard sample.remaining > 0 else { return .exhausted }
        guard let rate, rate > 0 else { return .insufficient }
        let projection = sample.date.addingTimeInterval(Double(sample.remaining) / rate * 3600)
        return projection < sample.reset ? .early(max(now, projection)) : .reachesReset
    }

    private static func warnings(rate: Double?, forecast: UsageInsightForecast?, budget: UsageInsightBudget?,
                                 configuration: UsageInsightsConfiguration) -> [UsageInsightWarning] {
        var warnings: [UsageInsightWarning] = []
        if configuration.earlyExhaustion, case .early = forecast { warnings.append(.earlyExhaustion) }
        if configuration.overBudget, let budget, let used = budget.usedInCurrentCycle, Double(used) > budget.dailyAllowance {
            warnings.append(.overBudget)
        }
        if configuration.rapidUsage, let rate, let budget, rate >= max(5, 2 * budget.dailyAllowance / 24) {
            warnings.append(.rapidUsage)
        }
        return warnings
    }

    private struct Account: Codable, Equatable {
        let id: String
        let isAnonymous: Bool
    }

    private struct Key: Codable, Equatable {
        let account: Account
        let window: UsageInsightWindow
        let duration: Int?
    }

    private struct Sample: Codable {
        let date: Date
        let reset: Date
        let remaining: Int
    }

    private struct Bucket: Codable {
        let start: Date
        var end: Date
        let reset: Date
        var points: Int
    }

    private struct Series: Codable {
        let key: Key
        var latest: Sample
        var buckets: [Bucket] = []
        var lastNotice: Date?
        var cycleBaselineAt: Date?

        mutating func append(_ sample: Sample, continuous: Bool, cutoff: Date, calendar: Calendar) {
            defer {
                latest = sample
                buckets.removeAll { $0.end < cutoff }
            }
            let gain = sample.remaining - latest.remaining
            if sample.reset != latest.reset ||
                (gain > 0 && (latest.remaining == 0 || sample.remaining == 100 || gain >= 20)) {
                cycleBaselineAt = sample.date
            }
            guard continuous, latest.reset == sample.reset, latest.remaining >= sample.remaining,
                  sample.date.timeIntervalSince(latest.date) <= UsageInsightsStore.maximumSampleGap,
                  calendar.isDate(sample.date, inSameDayAs: latest.date) else { return }
            let points = latest.remaining - sample.remaining
            // Join observations into local hourly buckets to bound the size of the persistent journal.
            if let index = buckets.indices.last, buckets[index].end == latest.date,
               buckets[index].reset == sample.reset,
               calendar.dateInterval(of: .hour, for: buckets[index].start)?.contains(sample.date) == true {
                buckets[index].end = sample.date
                buckets[index].points += points
            } else {
                buckets.append(Bucket(start: latest.date, end: sample.date, reset: sample.reset, points: points))
            }
        }

        func consumption(from start: Date, through end: Date, in reset: Date? = nil) -> UsageInsightConsumption? {
            guard start < end else { return nil }
            var observed: TimeInterval = 0
            var points = 0
            for bucket in buckets where bucket.start >= start && bucket.end <= end && (reset == nil || reset == bucket.reset) {
                observed += bucket.end.timeIntervalSince(bucket.start)
                points += bucket.points
            }
            guard observed > 0 else { return nil }
            return UsageInsightConsumption(points: points, isPartial: observed + 1 < end.timeIntervalSince(start))
        }

        var hourlyRate: Double? {
            var end = latest.date
            var points = 0
            let cutoff = end.addingTimeInterval(-UsageInsightsStore.progressionWindow)
            for bucket in buckets.reversed() {
                guard bucket.end == end, bucket.start >= cutoff, bucket.reset == latest.reset else { break }
                end = bucket.start
                points += bucket.points
            }
            let seconds = latest.date.timeIntervalSince(end)
            guard seconds >= 30 * 60, points >= 2 else { return nil }
            return Double(points) * 3600 / seconds
        }
    }

    private struct History: Codable {
        var activeAccount: Account?
        var activeWindows: [Key] = []
        var latestSnapshot: Date?
        var series: [Series] = []
    }
}
