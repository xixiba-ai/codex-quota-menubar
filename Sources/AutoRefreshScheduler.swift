import AppKit
import Combine
import Foundation
import os

struct AutoRefreshState: Codable, Equatable {
    var autoRefreshEnabled: Bool
    /// Runtime mode from the latest fresh quota read; never restore an account mode from defaults.
    var hasOnlyLongTermWindow = false
    var longTermWindowDurationMinutes: Int? = nil
    var lastTriggerTime: Date?
    var nextTriggerTime: Date?
    var lastTriggerResult: AutoRefreshTriggerResult?
    var lastTriggerReason: AutoRefreshTriggerReason?
    var lastFailureKind: AutoRefreshFailureKind?
    var missedTriggerCount: Int
    /// A one-off retry scheduled for the exact time Codex says a rate limit resets.
    var pendingQuotaResetRetryTime: Date?

    /// An internal, persisted id that makes a schedule window idempotent across restarts.
    var lastSuccessfulTriggerTime: Date?
    var lastHandledWindowID: String?
    /// Minutes after midnight on Monday through Friday.
    var triggerMinutes: [Int]
    var restDayMode: AutoRefreshRestDayMode
    var restDayTriggerMinutes: [Int]
    var quietHours: AutoRefreshQuietHours?
    var pausedUntil: Date?
    var compensationNotBefore: Date?

    init(
        autoRefreshEnabled: Bool = false,
        lastTriggerTime: Date? = nil,
        nextTriggerTime: Date? = nil,
        lastTriggerResult: AutoRefreshTriggerResult? = nil,
        lastTriggerReason: AutoRefreshTriggerReason? = nil,
        lastFailureKind: AutoRefreshFailureKind? = nil,
        missedTriggerCount: Int = 0,
        pendingQuotaResetRetryTime: Date? = nil,
        lastHandledWindowID: String? = nil,
        lastSuccessfulTriggerTime: Date? = nil,
        triggerMinutes: [Int] = AutoRefreshSchedule.defaultTriggerMinutes,
        restDayMode: AutoRefreshRestDayMode = .sameAsWorkdays,
        restDayTriggerMinutes: [Int]? = nil,
        quietHours: AutoRefreshQuietHours? = nil,
        pausedUntil: Date? = nil,
        compensationNotBefore: Date? = nil
    ) {
        self.autoRefreshEnabled = autoRefreshEnabled
        self.lastTriggerTime = lastTriggerTime
        self.nextTriggerTime = nextTriggerTime
        self.lastTriggerResult = lastTriggerResult
        self.lastTriggerReason = lastTriggerReason
        self.lastFailureKind = lastFailureKind
        self.missedTriggerCount = missedTriggerCount
        self.pendingQuotaResetRetryTime = pendingQuotaResetRetryTime
        self.lastSuccessfulTriggerTime = lastSuccessfulTriggerTime
        self.lastHandledWindowID = lastHandledWindowID
        self.triggerMinutes = AutoRefreshSchedule.normalizedTriggerMinutes(triggerMinutes)
            ?? AutoRefreshSchedule.defaultTriggerMinutes
        self.restDayMode = restDayMode
        self.restDayTriggerMinutes = AutoRefreshSchedule.normalizedTriggerMinutes(restDayTriggerMinutes ?? [])
            ?? self.triggerMinutes
        self.quietHours = quietHours
        self.pausedUntil = pausedUntil
        self.compensationNotBefore = compensationNotBefore
    }

    private enum CodingKeys: String, CodingKey {
        case autoRefreshEnabled, lastTriggerTime, nextTriggerTime, lastTriggerResult
        case lastTriggerReason, lastFailureKind
        case missedTriggerCount, pendingQuotaResetRetryTime, lastHandledWindowID, triggerMinutes, lastSuccessfulTriggerTime
        case restDayMode, restDayTriggerMinutes, quietHours, pausedUntil, compensationNotBefore
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            autoRefreshEnabled: try container.decodeIfPresent(Bool.self, forKey: .autoRefreshEnabled) ?? false,
            lastTriggerTime: try container.decodeIfPresent(Date.self, forKey: .lastTriggerTime),
            nextTriggerTime: try container.decodeIfPresent(Date.self, forKey: .nextTriggerTime),
            lastTriggerResult: try container.decodeIfPresent(AutoRefreshTriggerResult.self, forKey: .lastTriggerResult),
            lastTriggerReason: try container.decodeIfPresent(AutoRefreshTriggerReason.self, forKey: .lastTriggerReason),
            lastFailureKind: try container.decodeIfPresent(AutoRefreshFailureKind.self, forKey: .lastFailureKind),
            missedTriggerCount: try container.decodeIfPresent(Int.self, forKey: .missedTriggerCount) ?? 0,
            pendingQuotaResetRetryTime: try container.decodeIfPresent(Date.self, forKey: .pendingQuotaResetRetryTime),
            lastHandledWindowID: try container.decodeIfPresent(String.self, forKey: .lastHandledWindowID),
            lastSuccessfulTriggerTime: try container.decodeIfPresent(Date.self, forKey: .lastSuccessfulTriggerTime),
            triggerMinutes: try container.decodeIfPresent([Int].self, forKey: .triggerMinutes)
                ?? AutoRefreshSchedule.defaultTriggerMinutes,
            restDayMode: (try? container.decodeIfPresent(AutoRefreshRestDayMode.self, forKey: .restDayMode))
                ?? .sameAsWorkdays,
            restDayTriggerMinutes: try? container.decodeIfPresent([Int].self, forKey: .restDayTriggerMinutes),
            quietHours: try? container.decodeIfPresent(AutoRefreshQuietHours.self, forKey: .quietHours),
            pausedUntil: try container.decodeIfPresent(Date.self, forKey: .pausedUntil),
            compensationNotBefore: try container.decodeIfPresent(Date.self, forKey: .compensationNotBefore)
        )
    }
}

enum AutoRefreshRestDayMode: String, CaseIterable, Codable {
    case sameAsWorkdays
    case custom
    case disabled
}

struct AutoRefreshQuietHours: Codable, Equatable {
    let startMinute: Int
    let endMinute: Int

    init?(startMinute: Int, endMinute: Int) {
        guard (0..<1440).contains(startMinute), (0..<1440).contains(endMinute),
              startMinute != endMinute else { return nil }
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    private enum CodingKeys: String, CodingKey {
        case startMinute, endMinute
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let start = try values.decode(Int.self, forKey: .startMinute)
        let end = try values.decode(Int.self, forKey: .endMinute)
        guard let interval = Self(startMinute: start, endMinute: end) else {
            throw DecodingError.dataCorruptedError(forKey: .endMinute, in: values, debugDescription: "Invalid quiet hours")
        }
        self = interval
    }

    func contains(_ minute: Int) -> Bool {
        if startMinute < endMinute { return (startMinute..<endMinute).contains(minute) }
        return minute >= startMinute || minute < endMinute
    }
}

enum AutoRefreshTriggerResult: String, Codable, Equatable {
    case inProgress
    case succeeded
    case failed

    var localizedText: String {
        switch self {
        case .inProgress: L10n.tr("进行中")
        case .succeeded: L10n.tr("成功")
        case .failed: L10n.tr("失败")
        }
    }
}

/// Only this fixed category is persisted. CLI stderr and launch error text stay out of defaults.
enum AutoRefreshFailureKind: String, Codable, Equatable {
    case cliUnavailable
    case launchFailed
    case timedOut
    case quotaLimited
    case commandFailed
    case interrupted
    case unknown

    init(error: Error) {
        switch error {
        case CodexCLIRefreshTriggerError.executableNotFound: self = .cliUnavailable
        case CodexCLIRefreshTriggerError.launchFailed: self = .launchFailed
        case CodexCLIRefreshTriggerError.timedOut: self = .timedOut
        case CodexCLIRefreshTriggerError.usageLimit: self = .quotaLimited
        case CodexCLIRefreshTriggerError.failed: self = .commandFailed
        default: self = .unknown
        }
    }

    var localizedText: String {
        switch self {
        case .cliUnavailable: L10n.tr("未找到 Codex CLI")
        case .launchFailed: L10n.tr("无法启动 Codex CLI")
        case .timedOut: L10n.tr("刷新超时")
        case .quotaLimited: L10n.tr("额度已用尽")
        case .commandFailed: L10n.tr("刷新失败")
        case .interrupted: L10n.tr("上次刷新已中断")
        case .unknown: L10n.tr("未知错误")
        }
    }
}

enum AutoRefreshTriggerReason: String, Codable, Equatable {
    case scheduled = "正常计划"
    case wakeCompensation = "休眠补偿"
    case launchCompensation = "启动补偿"
    case clockChangeCompensation = "时间变更补偿"
    case quotaResetRetry = "额度重置后重试"
    case quotaRecovery = "额度恢复后使用"

    var localizedText: String {
        switch self {
        case .scheduled: L10n.tr("正常计划")
        case .wakeCompensation: L10n.tr("休眠补偿")
        case .launchCompensation: L10n.tr("启动补偿")
        case .clockChangeCompensation: L10n.tr("时间变更补偿")
        case .quotaResetRetry: L10n.tr("额度重置后重试")
        case .quotaRecovery: L10n.tr("额度恢复后使用")
        }
    }
}

struct AutoRefreshScheduleWindow: Equatable {
    let date: Date

    var id: String {
        String(Int64(date.timeIntervalSince1970))
    }
}

enum AutoRefreshSchedule {
    static let defaultTriggerMinutes = [5 * 60 + 30, 10 * 60 + 30, 15 * 60 + 30, 20 * 60 + 30]

    static func normalizedTriggerMinutes(_ values: [Int]) -> [Int]? {
        let normalized = Array(Set(values.filter { (0..<24 * 60).contains($0) })).sorted()
        return normalized.isEmpty ? nil : normalized
    }

    static func parseTimeList(_ text: String) -> [Int]? {
        let parts = text.components(separatedBy: ",")
        var minutes: [Int] = []
        for part in parts {
            guard let minute = parseTime(part) else { return nil }
            minutes.append(minute)
        }
        return normalizedTriggerMinutes(minutes)
    }

    static func parseTime(_ text: String) -> Int? {
        let components = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 2,
              components[0].count == 2, components[1].count == 2,
              components.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let hour = Int(components[0]), let minute = Int(components[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    static func formattedTimeList(_ triggerMinutes: [Int]) -> String {
        (normalizedTriggerMinutes(triggerMinutes) ?? defaultTriggerMinutes)
            .map(formattedTime)
            .joined(separator: ", ")
    }

    static func formattedTime(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }

    static func latestWindow(
        onOrBefore date: Date,
        triggerMinutes: [Int] = defaultTriggerMinutes,
        calendar: Calendar = .current
    ) -> AutoRefreshScheduleWindow {
        latestWindow(onOrBefore: date, using: AutoRefreshState(triggerMinutes: triggerMinutes), calendar: calendar)!
    }

    static func nextWindow(
        after date: Date,
        triggerMinutes: [Int] = defaultTriggerMinutes,
        calendar: Calendar = .current
    ) -> AutoRefreshScheduleWindow {
        nextWindow(after: date, using: AutoRefreshState(triggerMinutes: triggerMinutes), calendar: calendar)!
    }

    static func latestWindow(
        onOrBefore date: Date, using state: AutoRefreshState, calendar: Calendar
    ) -> AutoRefreshScheduleWindow? {
        let today = calendar.startOfDay(for: date)
        let days = [calendar.date(byAdding: .day, value: -1, to: today), today].compactMap { $0 }
        guard let latest = days.flatMap({ windows(on: $0, using: state, calendar: calendar) })
            .filter({ $0 <= date }).max(),
              state.compensationNotBefore.map({ latest >= $0 }) ?? true,
              allowsRequest(at: latest, using: state, calendar: calendar) else { return nil }
        return AutoRefreshScheduleWindow(date: latest)
    }

    static func nextWindow(
        after date: Date, using state: AutoRefreshState, calendar: Calendar
    ) -> AutoRefreshScheduleWindow? {
        let firstDay = calendar.startOfDay(for: max(date, state.pausedUntil ?? date, state.compensationNotBefore ?? date))
        // The pattern repeats weekly. Search the following week as well to cover
        // a candidate that moved into quiet hours on a daylight-saving day.
        for offset in 0...14 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: firstDay) else { break }
            if let next = windows(on: day, using: state, calendar: calendar).first(where: { candidate in
                candidate > date && (state.compensationNotBefore.map { candidate >= $0 } ?? true)
                    && allowsRequest(at: candidate, using: state, calendar: calendar)
            }) {
                return AutoRefreshScheduleWindow(date: next)
            }
        }
        return nil
    }

    static func allowsRequest(at date: Date, using state: AutoRefreshState, calendar: Calendar) -> Bool {
        (state.pausedUntil.map { date >= $0 } ?? true)
            && !isDisabledRestDay(date, using: state, calendar: calendar)
            && state.quietHours?.contains(minuteOfDay(date, calendar: calendar)) != true
    }

    static func firstAllowedTime(
        onOrAfter date: Date, using state: AutoRefreshState, calendar: Calendar
    ) -> Date? {
        var candidate = max(date, state.pausedUntil ?? date)
        while !allowsRequest(at: candidate, using: state, calendar: calendar) {
            let day = calendar.startOfDay(for: candidate)
            let minute = minuteOfDay(candidate, calendar: calendar)
            if !isDisabledRestDay(day, using: state, calendar: calendar),
               let quiet = state.quietHours {
                let crossesMidnight = quiet.startMinute > quiet.endMinute && minute >= quiet.startMinute
                let endDay = crossesMidnight ? calendar.date(byAdding: .day, value: 1, to: day) : day
                if let endDay, let end = time(quiet.endMinute, on: endDay, calendar: calendar),
                   end > candidate {
                    candidate = end
                    continue
                }
                if let endDay, let end = time(quiet.endMinute, on: endDay, calendar: calendar, repeatedTimePolicy: .last),
                   end > candidate {
                    candidate = end
                    continue
                }
            }
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: day),
                  tomorrow > candidate else { return nil }
            candidate = calendar.startOfDay(for: tomorrow)
        }
        return candidate
    }

    private static func windows(on day: Date, using state: AutoRefreshState, calendar: Calendar) -> [Date] {
        let minutes: [Int]
        if isRestDay(day, calendar: calendar) {
            switch state.restDayMode {
            case .sameAsWorkdays: minutes = state.triggerMinutes
            case .custom: minutes = state.restDayTriggerMinutes
            case .disabled: return []
            }
        } else {
            minutes = state.triggerMinutes
        }
        return minutes.compactMap { time($0, on: day, calendar: calendar) }.sorted()
    }

    private static func isRestDay(_ date: Date, calendar: Calendar) -> Bool {
        let weekday = calendar.component(.weekday, from: date)
        return weekday == 1 || weekday == 7
    }

    private static func isDisabledRestDay(_ date: Date, using state: AutoRefreshState, calendar: Calendar) -> Bool {
        state.restDayMode == .disabled && isRestDay(date, calendar: calendar)
    }

    private static func minuteOfDay(_ date: Date, calendar: Calendar) -> Int {
        calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    }

    private static func time(
        _ minute: Int, on day: Date, calendar: Calendar,
        repeatedTimePolicy: Calendar.RepeatedTimePolicy = .first
    ) -> Date? {
        guard let date = calendar.date(
            bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day,
            repeatedTimePolicy: repeatedTimePolicy
        ), calendar.isDate(date, inSameDayAs: day) else { return nil }
        return date
    }
}

protocol CodexRefreshTriggering {
    func trigger() async throws
}

protocol AutoRefreshLogging {
    func record(checkTime: Date, reason: AutoRefreshTriggerReason?, result: AutoRefreshTriggerResult?, error: Error?)
}

struct SystemAutoRefreshLogger: AutoRefreshLogging {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.CodexQuotaMenuBar", category: "AutoRefresh")

    func record(checkTime: Date, reason: AutoRefreshTriggerReason?, result: AutoRefreshTriggerResult?, error: Error?) {
        let timestamp = checkTime.formatted(date: .numeric, time: .standard)
        let reasonText = reason?.rawValue ?? "调度检查"
        let resultText = result?.rawValue ?? "无触发"
        if let error {
            logger.error("\(timestamp, privacy: .public) | \(reasonText, privacy: .public) | \(resultText, privacy: .public) | \(error.localizedDescription, privacy: .private)")
        } else {
            logger.notice("\(timestamp, privacy: .public) | \(reasonText, privacy: .public) | \(resultText, privacy: .public)")
        }
    }
}

final class AutoRefreshStateStore {
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "autoRefreshState") {
        self.defaults = defaults
        self.key = key
    }

    func load() -> AutoRefreshState {
        guard let data = defaults.data(forKey: key),
              var state = try? JSONDecoder().decode(AutoRefreshState.self, from: data) else {
            return AutoRefreshState()
        }
        if state.lastTriggerResult == .inProgress {
            state.lastTriggerResult = .failed
            state.lastFailureKind = .interrupted
            save(state)
        }
        return state
    }

    func save(_ state: AutoRefreshState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: key)
    }
}

@MainActor
final class AutoRefreshScheduler: ObservableObject {
    @Published private(set) var state: AutoRefreshState

    private let stateStore: AutoRefreshStateStore
    private let trigger: any CodexRefreshTriggering
    private let logger: any AutoRefreshLogging
    private let calendar: Calendar
    private let armsTimers: Bool
    private var scheduledTimer: DispatchSourceTimer?
    private var scheduledTimerID: UUID?
    private var wakeObserver: NSObjectProtocol?
    private var clockChangeObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?
    private var isStarted = false
    private var isStopped = false
    private var isTriggering = false
    private var modeSnapshot: CodexUsageSnapshot?
    private var accountChangedAt: Date?
    private var quotaBaseline: CodexUsageSnapshot?
    private var pendingRecoveryTime: Date?
    private var pendingRecoveryObservedAt: Date?
    private var lifecycleGeneration = 0

    init(
        stateStore: AutoRefreshStateStore = AutoRefreshStateStore(),
        trigger: any CodexRefreshTriggering = CodexCLIRefreshTrigger(),
        logger: any AutoRefreshLogging = SystemAutoRefreshLogger(),
        calendar: Calendar = .autoupdatingCurrent,
        armsTimers: Bool = true
    ) {
        self.stateStore = stateStore
        self.trigger = trigger
        self.logger = logger
        self.calendar = calendar
        self.armsTimers = armsTimers
        state = stateStore.load()
    }

    deinit {
        scheduledTimer?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let clockChangeObserver { NotificationCenter.default.removeObserver(clockChangeObserver) }
        if let timeZoneObserver { NotificationCenter.default.removeObserver(timeZoneObserver) }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        isStopped = false
        observeSystemEvents()
        guard state.autoRefreshEnabled, !isStopped else { return }
        Task { await checkForMissedTrigger(at: .now, reason: .launchCompensation) }
    }

    func stop() {
        isStarted = false
        isStopped = true
        markInterruptedRequest()
        lifecycleGeneration += 1
        quotaBaseline = nil
        modeSnapshot = nil
        pendingRecoveryTime = nil
        pendingRecoveryObservedAt = nil
        scheduledTimer?.cancel()
        scheduledTimer = nil
        scheduledTimerID = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let clockChangeObserver {
            NotificationCenter.default.removeObserver(clockChangeObserver)
            self.clockChangeObserver = nil
        }
        if let timeZoneObserver {
            NotificationCenter.default.removeObserver(timeZoneObserver)
            self.timeZoneObserver = nil
        }
    }

    func setEnabled(_ enabled: Bool, at date: Date = .now) {
        if state.autoRefreshEnabled != enabled {
            markInterruptedRequest()
            lifecycleGeneration += 1
            quotaBaseline = nil
            pendingRecoveryTime = nil
            pendingRecoveryObservedAt = nil
        }
        mutateState {
            $0.autoRefreshEnabled = enabled
            if !enabled { $0.pendingQuotaResetRetryTime = nil }
        }
        armNextTimer(after: date)
    }

    @discardableResult
    func setTriggerMinutes(_ triggerMinutes: [Int], at date: Date = .now) -> Bool {
        setSchedule(triggerMinutes: triggerMinutes, restDayMode: state.restDayMode,
                    restDayTriggerMinutes: state.restDayTriggerMinutes, quietHours: state.quietHours, at: date)
    }

    @discardableResult
    func setSchedule(
        triggerMinutes: [Int],
        restDayMode: AutoRefreshRestDayMode,
        restDayTriggerMinutes: [Int],
        quietHours: AutoRefreshQuietHours?,
        at date: Date = .now
    ) -> Bool {
        let restDays = AutoRefreshSchedule.normalizedTriggerMinutes(restDayTriggerMinutes)
        guard let workdays = AutoRefreshSchedule.normalizedTriggerMinutes(triggerMinutes),
              restDayMode != .custom || restDays != nil else { return false }
        mutateState {
            if $0.quietHours != quietHours || $0.restDayMode != restDayMode {
                $0.compensationNotBefore = date
            }
            $0.triggerMinutes = workdays
            $0.restDayMode = restDayMode
            if let restDays { $0.restDayTriggerMinutes = restDays }
            $0.quietHours = quietHours
        }
        armNextTimer(after: date)
        return true
    }

    func setPausedUntil(_ end: Date?, at date: Date = .now) {
        let pauseEnd = end.flatMap { $0 > date ? $0 : nil }
        guard pauseEnd != state.pausedUntil else { return }
        mutateState {
            if pauseEnd == nil, $0.pausedUntil.map({ $0 > date }) == true {
                $0.compensationNotBefore = date
            } else if let previousEnd = $0.pausedUntil, pauseEnd == nil {
                $0.compensationNotBefore = max($0.compensationNotBefore ?? previousEnd, previousEnd)
            }
            $0.pausedUntil = pauseEnd
        }
        armNextTimer(after: date)
    }

    func nextQuotaResetRetryTime(at date: Date = .now) -> Date? {
        guard state.autoRefreshEnabled, accountChangedAt == nil, !isStopped,
              let reset = state.pendingQuotaResetRetryTime else { return nil }
        return AutoRefreshSchedule.firstAllowedTime(onOrAfter: max(reset, date), using: state, calendar: calendar)
    }

    func accountChanged(at date: Date = .now) {
        accountChangedAt = date
        modeSnapshot = nil
        resetAccountBaseline(to: nil, at: date)
    }

    /// Called on launch and wake. Only the newest schedule window can be compensated.
    func checkForMissedTrigger(at date: Date = .now, reason: AutoRefreshTriggerReason) async {
        logger.record(checkTime: date, reason: nil, result: nil, error: nil)
        if nextQuotaResetRetryTime(at: date) == date {
            await handleQuotaResetRetryTimer(now: date)
            return
        }
        guard allowsRequest(at: date), !state.hasOnlyLongTermWindow,
              let window = latestWindow(onOrBefore: date), state.lastHandledWindowID != window.id else {
            armNextTimer(after: date)
            return
        }

        await trigger(window: window, reason: reason, isCompensation: true, checkTime: date)
    }

    /// The timer supplies the intended date so a delayed fire after sleep is classified correctly.
    func handleScheduledTimer(for scheduledDate: Date, now: Date = .now) async {
        if nextQuotaResetRetryTime(at: now) == now {
            await handleQuotaResetRetryTimer(now: now)
            return
        }
        guard now >= scheduledDate, allowsRequest(at: now), !state.hasOnlyLongTermWindow,
              let latestWindow = latestWindow(onOrBefore: now), state.lastHandledWindowID != latestWindow.id else {
            armNextTimer(after: now)
            return
        }

        let reason: AutoRefreshTriggerReason = latestWindow.date == scheduledDate ? .scheduled : .wakeCompensation
        await trigger(
            window: latestWindow,
            reason: reason,
            isCompensation: reason != .scheduled,
            checkTime: now
        )
    }

    private func observeSystemEvents() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForMissedTrigger(at: .now, reason: .wakeCompensation)
            }
        }
        clockChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForMissedTrigger(at: .now, reason: .clockChangeCompensation)
            }
        }
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.checkForMissedTrigger(at: .now, reason: .clockChangeCompensation)
            }
        }
    }

    /// Accept only newly read, successful quota snapshots from the data source.
    func receiveQuotaSnapshot(_ snapshot: CodexUsageSnapshot, now: Date = .now) async {
        guard !isStopped, now.timeIntervalSince(snapshot.updatedAt) >= 0,
              now.timeIntervalSince(snapshot.updatedAt) <= 180,
              accountChangedAt.map({ snapshot.updatedAt >= $0 }) ?? true else { return }
        guard modeSnapshot.map({ snapshot.updatedAt >= $0.updatedAt }) ?? true else { return }
        modeSnapshot = snapshot
        if accountChangedAt != nil || state.hasOnlyLongTermWindow != snapshot.hasOnlyLongTermWindow
            || state.longTermWindowDurationMinutes != snapshot.shortTerm.windowDurationMinutes {
            accountChangedAt = nil
            mutateState {
                $0.hasOnlyLongTermWindow = snapshot.hasOnlyLongTermWindow
                $0.longTermWindowDurationMinutes = snapshot.shortTerm.windowDurationMinutes
            }
            armNextTimer(after: now)
        }
        guard state.autoRefreshEnabled else { return }
        guard let previous = quotaBaseline else {
            quotaBaseline = snapshot
            mutateState { $0.lastSuccessfulTriggerTime = nil }
            return
        }
        guard snapshot.updatedAt > previous.updatedAt else { return }
        guard previous.sourceDescription == snapshot.sourceDescription,
              previous.accountID == snapshot.accountID else {
            resetAccountBaseline(to: snapshot, at: now)
            return
        }
        quotaBaseline = snapshot
        guard (previous.longTerm == nil) == (snapshot.longTerm == nil) else { return }
        func recovered(_ old: UsageWindow, _ new: UsageWindow) -> Bool {
            guard old.windowDurationMinutes == new.windowDurationMinutes else { return false }
            let gain = new.clampedPercent - old.clampedPercent
            return gain > 0 && (old.clampedPercent == 0 || new.clampedPercent == 100 ||
                (old.resetsAt <= snapshot.updatedAt && new.resetsAt.timeIntervalSince(old.resetsAt) >= 60))
        }
        func boundary(_ old: UsageWindow, _ new: UsageWindow) -> Date? {
            // Weekly-only plans can remain at 100% across a reset. Crossing their
            // reported reset time is sufficient even when the percentage is unchanged.
            let crossedLongTermReset = previous.hasOnlyLongTermWindow && snapshot.hasOnlyLongTermWindow
                && old.windowDurationMinutes == new.windowDurationMinutes
                && old.resetsAt > previous.updatedAt && old.resetsAt <= snapshot.updatedAt
            guard recovered(old, new) || crossedLongTermReset else { return nil }
            var boundaries: [Date] = []
            if old.resetsAt > previous.updatedAt && old.resetsAt <= snapshot.updatedAt {
                boundaries.append(old.resetsAt)
            }
            if new.resetsAt > old.resetsAt, let duration = new.windowDurationMinutes {
                let start = new.resetsAt.addingTimeInterval(-Double(duration) * 60)
                if start > previous.updatedAt && start <= snapshot.updatedAt { boundaries.append(start) }
            }
            return boundaries.max() ?? snapshot.updatedAt
        }
        let boundaries = [boundary(previous.shortTerm, snapshot.shortTerm),
            previous.longTerm.flatMap { old in snapshot.longTerm.flatMap { boundary(old, $0) } }].compactMap { $0 }
        if let recoveryBoundary = boundaries.max() {
            if state.lastSuccessfulTriggerTime.map({ $0 >= recoveryBoundary }) != true {
                pendingRecoveryTime = max(pendingRecoveryTime ?? recoveryBoundary, recoveryBoundary)
            }
        }
        if pendingRecoveryTime != nil { pendingRecoveryObservedAt = now }
        await drainPendingRecovery(at: now)
    }

    private func resetAccountBaseline(to snapshot: CodexUsageSnapshot?, at date: Date) {
        quotaBaseline = snapshot
        pendingRecoveryTime = nil
        pendingRecoveryObservedAt = nil
        markInterruptedRequest()
        lifecycleGeneration += 1
        mutateState {
            $0.lastSuccessfulTriggerTime = nil
            $0.pendingQuotaResetRetryTime = nil
        }
        armNextTimer(after: date)
    }

    private func drainPendingRecovery(at date: Date) async {
        guard !isTriggering, let time = pendingRecoveryTime,
              let baseline = quotaBaseline, baseline.ordinaryUsageAllowed != false,
              baseline.shortTerm.clampedPercent > 0,
              baseline.longTerm.map({ $0.clampedPercent > 0 }) ?? true else { return }
        let requestTime = max(date, time, pendingRecoveryObservedAt ?? baseline.updatedAt)
        guard allowsRequest(at: requestTime), requestTime.timeIntervalSince(baseline.updatedAt) <= 180 else { return }
        pendingRecoveryTime = nil
        pendingRecoveryObservedAt = nil
        await trigger(window: latestWindow(onOrBefore: requestTime), reason: .quotaRecovery,
                      isCompensation: false, checkTime: requestTime)
    }

    private func trigger(
        window: AutoRefreshScheduleWindow?,
        reason: AutoRefreshTriggerReason,
        isCompensation: Bool,
        checkTime: Date
    ) async {
        guard allowsRequest(at: checkTime), !isTriggering else { return }
        isTriggering = true
        let generation = lifecycleGeneration
        scheduledTimer?.cancel()
        scheduledTimer = nil
        scheduledTimerID = nil
        mutateState {
            if let window { $0.lastHandledWindowID = window.id }
            $0.pendingQuotaResetRetryTime = nil
            $0.lastTriggerTime = checkTime
            $0.lastTriggerResult = .inProgress
            $0.lastTriggerReason = reason
            $0.lastFailureKind = nil
            if isCompensation { $0.missedTriggerCount += 1 }
        }
        logger.record(checkTime: checkTime, reason: reason, result: .inProgress, error: nil)
        do {
            try await trigger.trigger()
            if generation == lifecycleGeneration {
                mutateState {
                    $0.lastTriggerResult = .succeeded
                    $0.lastSuccessfulTriggerTime = checkTime
                }
                if let recoveryTime = pendingRecoveryTime, recoveryTime <= checkTime {
                    pendingRecoveryTime = nil
                }
                logger.record(checkTime: Date.now, reason: reason, result: .succeeded, error: nil)
            }
        } catch {
            if generation == lifecycleGeneration {
                mutateState {
                    $0.lastTriggerResult = .failed
                    $0.lastFailureKind = AutoRefreshFailureKind(error: error)
                }
                logger.record(checkTime: Date.now, reason: reason, result: .failed, error: error)
                scheduleQuotaResetRetry(after: error, currentTime: checkTime)
            }
        }
        isTriggering = false
        let completionTime = armsTimers ? Date.now : checkTime
        armNextTimer(after: completionTime)
        await drainPendingRecovery(at: completionTime)
    }

    /// Invoked by the one-off timer created from Codex's "try again at …" response.
    func handleQuotaResetRetryTimer(now: Date = .now) async {
        guard nextQuotaResetRetryTime(at: now) == now else {
            armNextTimer(after: now)
            return
        }
        await trigger(window: latestWindow(onOrBefore: now), reason: .quotaResetRetry,
                      isCompensation: false, checkTime: now)
    }

    private func scheduleQuotaResetRetry(after error: Error, currentTime: Date) {
        guard case let CodexCLIRefreshTriggerError.usageLimit(resetAt, _) = error,
              let resetAt else { return }

        // The CLI reports minute precision. Leave a short grace period for the server-side
        // reset to propagate if the request itself lands within that minute.
        let retryTime = max(resetAt, currentTime.addingTimeInterval(5))
        mutateState { $0.pendingQuotaResetRetryTime = retryTime }
    }

    private func armNextTimer(after date: Date) {
        scheduledTimer?.cancel()
        scheduledTimer = nil
        scheduledTimerID = nil
        let scheduled = state.autoRefreshEnabled && !isStopped && accountChangedAt == nil && !state.hasOnlyLongTermWindow
            ? AutoRefreshSchedule.nextWindow(after: date, using: state, calendar: calendar)?.date : nil
        let retry = nextQuotaResetRetryTime(at: date)
        let next = [scheduled, retry].compactMap { $0 }.min()
        if state.nextTriggerTime != next {
            mutateState { $0.nextTriggerTime = next }
        }
        guard armsTimers, !isTriggering, let next else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        let timerID = UUID()
        scheduledTimerID = timerID
        timer.schedule(wallDeadline: .now() + max(0, next.timeIntervalSinceNow), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self, self.scheduledTimerID == timerID else { return }
                if retry == next {
                    await self.handleQuotaResetRetryTimer()
                } else {
                    await self.handleScheduledTimer(for: next)
                }
            }
        }
        scheduledTimer = timer
        timer.resume()
    }

    private func allowsRequest(at date: Date) -> Bool {
        state.autoRefreshEnabled && !isStopped && accountChangedAt == nil
            && AutoRefreshSchedule.allowsRequest(at: date, using: state, calendar: calendar)
    }

    private func latestWindow(onOrBefore date: Date) -> AutoRefreshScheduleWindow? {
        AutoRefreshSchedule.latestWindow(onOrBefore: date, using: state, calendar: calendar)
    }

    private func markInterruptedRequest() {
        guard state.lastTriggerResult == .inProgress else { return }
        mutateState {
            $0.lastTriggerResult = .failed
            $0.lastFailureKind = .interrupted
        }
    }

    private func mutateState(_ mutation: (inout AutoRefreshState) -> Void) {
        mutation(&state)
        stateStore.save(state)
    }
}
