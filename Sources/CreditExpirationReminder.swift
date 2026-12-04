import Foundation
import Combine

/// Fixed sRGB components keep a user-selected opaque color stable across launches.
struct ReminderRGB: Codable, Equatable {
    var red: Double
    var green: Double
    var blue: Double
    static let purple = ReminderRGB(red: 175.0 / 255, green: 82.0 / 255, blue: 222.0 / 255)
    var isValid: Bool { [red, green, blue].allSatisfy { $0.isFinite && (0...1).contains($0) } }
}

enum ReminderConflictMode: String, Codable, CaseIterable { case nearest, fixedPriority }
enum ReminderPriority: String, Codable, CaseIterable { case credit, week }

/// A separate key preserves all pre-existing weekly thresholds and their schema.
struct CreditExpirationReminderConfiguration: Codable, Equatable {
    var isEnabled = true
    var hours = 72
    var color = ReminderRGB.purple
    var conflictMode = ReminderConflictMode.nearest
    var priority = ReminderPriority.credit
    var isValid: Bool { hours > 0 && color.isValid }
}

@MainActor
final class CreditExpirationReminderStore: ObservableObject {
    static let defaultsKey = "resetCreditExpirationReminder.v1"
    @Published private(set) var configuration: CreditExpirationReminderConfiguration
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode(CreditExpirationReminderConfiguration.self, from: data), saved.isValid {
            configuration = saved
        } else { configuration = CreditExpirationReminderConfiguration() }
    }
    @discardableResult func save(_ value: CreditExpirationReminderConfiguration) -> Bool {
        guard value.isValid, let data = try? JSONEncoder().encode(value) else { return false }
        defaults.set(data, forKey: Self.defaultsKey)
        configuration = value
        return true
    }
    @discardableResult func update(_ change: (inout CreditExpirationReminderConfiguration) -> Void) -> Bool {
        var value = configuration
        change(&value)
        return save(value)
    }
}

enum CreditExpirationReminderStatus: Equatable {
    case disabled, unavailable, unknown
    case normal(Date)
    case expiring(Date)
    var activeDeadline: Date? {
        if case .expiring(let deadline) = self { return deadline }
        return nil
    }
}

enum CreditExpirationReminderPolicy {
    static func status(summary: RateLimitResetCreditsSummary?, now: Date,
                       configuration: CreditExpirationReminderConfiguration) -> CreditExpirationReminderStatus {
        guard configuration.isEnabled else { return .disabled }
        guard configuration.isValid, now.timeIntervalSince1970.isFinite else { return .unknown }
        guard let summary else { return .unknown }
        guard summary.availableCount > 0 else { return .unavailable }
        // The count is authoritative; only actual available, future, finite detail
        // records supply a deadline. Capped details may still supply a known card.
        guard let deadline = summary.credits?
            .filter({ $0.status == "available" })
            .compactMap(\.expiresAt)
            .filter({ $0.timeIntervalSince1970.isFinite && $0 > now })
            .min() else { return .unknown }
        return deadline.timeIntervalSince(now) <= Double(configuration.hours) * 3600
            ? .expiring(deadline) : .normal(deadline)
    }
}

struct QuotaReminderEvaluation: Equatable {
    let weekTier: ResetReminderTier
    let weekDeadline: Date?
    let creditStatus: CreditExpirationReminderStatus
    let source: ReminderPriority?
    let creditColor: ReminderRGB
}

/// Arbitration affects only the status-bar foreground, never either detail row.
enum QuotaReminderPolicy {
    static func evaluate(snapshot: CodexUsageSnapshot?, now: Date,
                         week: ResetReminderConfiguration,
                         credit: CreditExpirationReminderConfiguration) -> QuotaReminderEvaluation {
        let weekDeadline = snapshot?.longTermResetWindow?.resetsAt
        let weekTier = ResetReminderPolicy.tier(resetAt: weekDeadline, now: now, configuration: week)
        let creditStatus = CreditExpirationReminderPolicy.status(summary: snapshot?.rateLimitResetCredits, now: now, configuration: credit)
        let weekActive = weekTier == .red || weekTier == .orange || weekTier == .awaitingConfirmation
        let source: ReminderPriority?
        switch (creditStatus.activeDeadline, weekActive) {
        case (nil, false): source = nil
        case (.some, false): source = .credit
        case (nil, true): source = .week
        case (.some(let cardDeadline), true):
            if credit.conflictMode == .fixedPriority { source = credit.priority }
            // Awaiting confirmation keeps its weekly row red, but a past weekly
            // timestamp must not outrank an actual future expiring card in nearest.
            else if let weekDeadline, weekDeadline > now { source = cardDeadline <= weekDeadline ? .credit : .week }
            else { source = .credit }
        }
        return QuotaReminderEvaluation(weekTier: weekTier, weekDeadline: weekDeadline, creditStatus: creditStatus,
                                       source: source, creditColor: credit.color)
    }
}
