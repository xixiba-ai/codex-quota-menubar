import Foundation
import AppKit
#if !CREDIT_REMINDER_CLI_TEST
import XCTest
@testable import Codex_Quota
final class CreditExpirationReminderTests: XCTestCase {
    @MainActor func testPolicyArbitrationAndPersistence() throws {
        XCTAssertGreaterThan(try CreditExpirationReminderChecks.run(), 50)
    }
}
#endif

enum CreditExpirationReminderChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    @MainActor static func run() throws -> Int {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ description: String) throws {
            guard condition() else { throw Failure(description: description) }
            checks += 1
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let initial = CreditExpirationReminderConfiguration()
        let weekly = ResetReminderConfiguration()
        func card(_ seconds: Double?, status: String = "available", id: String = UUID().uuidString) -> RateLimitResetCredit {
            RateLimitResetCredit(id: id, resetType: "rate_limit", status: status, expiresAt: seconds.map { now.addingTimeInterval($0) })
        }
        func summary(_ cards: [RateLimitResetCredit]?, count: Int = 1) -> RateLimitResetCreditsSummary {
            RateLimitResetCreditsSummary(availableCount: count, credits: cards)
        }
        func status(_ value: RateLimitResetCreditsSummary?, config: CreditExpirationReminderConfiguration = CreditExpirationReminderConfiguration(), at date: Date? = nil) -> CreditExpirationReminderStatus {
            CreditExpirationReminderPolicy.status(summary: value, now: date ?? now, configuration: config)
        }
        func deadline(_ seconds: Double) -> Date { now.addingTimeInterval(seconds) }
        try expect(initial.isEnabled && initial.hours == 72, "default on at 72h")
        try expect(initial.color == .purple && initial.color.isValid, "default purple is stable RGB")
        try expect(initial.conflictMode == .nearest, "nearest is default")
        for seconds: Double in [1.0, 72 * 3600 - 1, 72 * 3600] {
            try expect(status(summary([card(seconds)])) == .expiring(deadline(seconds)), "positive deadline through exact 72h triggers")
        }
        try expect(status(summary([card(72 * 3600 + 1)])) == .normal(deadline(72 * 3600 + 1)), "one second after 72h is not active")
        for seconds: Double in [0.0, -1, -100 * 3600] {
            try expect(status(summary([card(seconds)])) == .unknown, "at or after expiration never triggers")
        }
        try expect(status(nil) == .unknown, "no account detail is unknown")
        try expect(status(summary(nil)) == .unknown, "count-only supplies no deadline")
        try expect(status(summary([])) == .unknown, "empty detail supplies no deadline")
        try expect(status(summary([card(nil)])) == .unknown, "no expiration does not invent a deadline")
        for count in [0, -1] {
            try expect(status(summary([card(3600)], count: count)) == .unavailable, "authoritative nonpositive count overrides detail")
        }
        for state in ["used", "expired", "unavailable", "AVAILABLE", ""] {
            try expect(status(summary([card(3600, status: state)])) == .unknown, "nonavailable record never triggers")
        }
        let multiple = summary([card(-3600), card(48 * 3600), card(24 * 3600), card(nil), card(1, status: "used")], count: 3)
        try expect(status(multiple) == .expiring(deadline(24 * 3600)), "multiple cards pick earliest actual future available deadline")
        try expect(status(summary([card(48 * 3600)], count: 100)) == .expiring(deadline(48 * 3600)), "partial details can identify a real known future card")
        try expect(status(summary([card(.infinity)])) == .unknown, "infinite expiration rejected")
        try expect(status(summary([card(.nan)])) == .unknown, "NaN expiration rejected")
        try expect(status(summary([card(1)]), at: Date(timeIntervalSince1970: .nan)) == .unknown, "invalid current time rejected")
        var disabled = initial; disabled.isEnabled = false
        try expect(status(multiple, config: disabled) == .disabled, "disabled reminder has no deadline")
        var custom = initial; custom.hours = 2
        try expect(status(summary([card(2 * 3600)]), config: custom).activeDeadline != nil, "custom inclusive boundary")
        try expect(status(summary([card(2 * 3600 + 1)]), config: custom).activeDeadline == nil, "custom upper boundary")
        let aging = summary([card(73 * 3600)])
        try expect(status(aging).activeDeadline == nil, "outside threshold before time advances")
        try expect(status(aging, at: deadline(2 * 3600)).activeDeadline != nil, "same data enters threshold with time only")
        try expect(status(aging, at: deadline(74 * 3600)).activeDeadline == nil, "same data leaves reminder after expiration")

        func snapshot(weekSeconds: Double?, cards: RateLimitResetCreditsSummary? = nil) -> CodexUsageSnapshot {
            CodexUsageSnapshot(shortTerm: UsageWindow(remainingPercent: 80, resetsAt: deadline(3600), windowDurationMinutes: 300),
                longTerm: weekSeconds.map { UsageWindow(remainingPercent: 55, resetsAt: deadline($0), windowDurationMinutes: 10080) },
                updatedAt: now, sourceDescription: "Sample data", rateLimitResetCredits: cards)
        }
        func evaluation(_ snapshot: CodexUsageSnapshot?, config: CreditExpirationReminderConfiguration = CreditExpirationReminderConfiguration(), weekConfig: ResetReminderConfiguration = ResetReminderConfiguration()) -> QuotaReminderEvaluation {
            QuotaReminderPolicy.evaluate(snapshot: snapshot, now: now, week: weekConfig, credit: config)
        }
        let closeCard = summary([card(12 * 3600)])
        let farCard = summary([card(60 * 3600)])
        try expect(evaluation(snapshot(weekSeconds: 48 * 3600, cards: closeCard)).source == .credit, "nearest card wins")
        try expect(evaluation(snapshot(weekSeconds: 24 * 3600, cards: farCard)).source == .week, "nearest week wins")
        try expect(evaluation(snapshot(weekSeconds: 12 * 3600, cards: closeCard)).source == .credit, "exact tie deterministically chooses card")
        let passedWeek = snapshot(weekSeconds: -3600, cards: closeCard)
        try expect(evaluation(passedWeek).source == .credit, "past week cannot permanently suppress future card in nearest")
        try expect(evaluation(passedWeek).weekTier == .awaitingConfirmation, "weekly row keeps awaiting confirmation")
        try expect(evaluation(snapshot(weekSeconds: -3600)).source == .week, "without active card past weekly reminder remains")
        try expect(evaluation(snapshot(weekSeconds: 0, cards: closeCard)).source == .credit, "weekly timestamp exactly now is not a future competitor")
        var fixed = initial; fixed.conflictMode = .fixedPriority; fixed.priority = .week
        try expect(evaluation(snapshot(weekSeconds: 48 * 3600, cards: closeCard), config: fixed).source == .week, "fixed week wins despite nearer card")
        try expect(evaluation(passedWeek, config: fixed).source == .week, "fixed week retains explicit awaiting priority")
        try expect(evaluation(snapshot(weekSeconds: 100 * 3600, cards: closeCard), config: fixed).source == .credit, "inactive preferred week falls back to card")
        fixed.priority = .credit
        try expect(evaluation(snapshot(weekSeconds: 12 * 3600, cards: farCard), config: fixed).source == .credit, "fixed card wins despite nearer week")
        try expect(evaluation(snapshot(weekSeconds: 12 * 3600), config: fixed).source == .week, "missing preferred card falls back to week")
        try expect(evaluation(snapshot(weekSeconds: 12 * 3600, cards: summary([card(-1)])), config: fixed).source == .week, "expired preferred card falls back")
        try expect(evaluation(snapshot(weekSeconds: 12 * 3600, cards: closeCard), config: disabled).source == .week, "disabled card falls back")
        var noWeek = weekly; noWeek.isEnabled = false
        try expect(evaluation(snapshot(weekSeconds: 12 * 3600, cards: farCard), config: fixed, weekConfig: noWeek).source == .credit, "disabled week does not compete")
        try expect(evaluation(snapshot(weekSeconds: 100 * 3600, cards: summary([card(100 * 3600)]))).source == nil, "both outside threshold stay normal")
        try expect(evaluation(nil).source == nil && evaluation(nil).statusBarColor == nil, "clearing data restores normal")
        let bothDisabled = evaluation(snapshot(weekSeconds: 3600, cards: closeCard), config: disabled, weekConfig: noWeek)
        try expect(bothDisabled.source == nil && bothDisabled.statusBarColor == nil, "turning off both removes color")
        let purple = evaluation(snapshot(weekSeconds: 48 * 3600, cards: closeCard))
        try expect(purple.statusBarColor == initial.color.nsColor, "card source uses configured color")
        let weeklyColor = evaluation(snapshot(weekSeconds: 24 * 3600, cards: farCard))
        try expect(weeklyColor.weekDeadline == deadline(24 * 3600), "weekly source retains actual deadline")
        let expectedWeekDate = deadline(24 * 3600).formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale))
        try expect(weeklyColor.sourceText.contains(expectedWeekDate), "weekly source tooltip includes actual deadline")
        try expect(purple.weekTier.color == NSColor.systemOrange, "card source does not recolor weekly row")
        try expect(purple.creditStatus.activeDeadline == deadline(12 * 3600), "card row has its own actual active deadline")
        try expect(purple.sourceText.contains(purple.creditStatus.statusText), "color tooltip identifies actual card deadline")
        let customColor = ReminderRGB(red: 0.1, green: 0.5, blue: 0.9)
        var colored = initial; colored.color = customColor
        try expect(evaluation(snapshot(weekSeconds: nil, cards: closeCard), config: colored).statusBarColor == customColor.nsColor, "custom RGB reaches presentation")
        let roundTrip = ReminderRGB(nsColor: NSColor(srgbRed: 0.1, green: 0.5, blue: 0.9, alpha: 0.2))!
        try expect(abs(roundTrip.red - 0.1) < 0.000001 && roundTrip.nsColor.alphaComponent == 1, "color selection stores opaque RGB")
        for value in [snapshot(weekSeconds: 48 * 3600, cards: closeCard), snapshot(weekSeconds: 48 * 3600), snapshot(weekSeconds: 48 * 3600, cards: multiple)] {
            try expect(QuotaMenuBarPresentation.title(snapshot: value, resetDate: { _ in "Nov 12" }, remaining: { _ in "01:00" }) == "55% Nov 12", "credits do not change compact percentage/date title")
        }
        try expect(QuotaMenuBarPresentation.title(snapshot: snapshot(weekSeconds: nil, cards: closeCard), resetDate: { _ in "date" }, remaining: { _ in "01:00" }) == "80% 01:00", "five-hour-only compact title unchanged")

        let suite = "CreditExpirationReminderChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Literal old schema verifies independent-key compatibility, not the new encoder.
        let legacy = Data(#"{"isEnabled":false,"redHours":17,"orangeHours":61}"#.utf8)
        defaults.set(legacy, forKey: ResetReminderStore.defaultsKey)
        let store = CreditExpirationReminderStore(defaults: defaults)
        try expect(store.configuration == initial, "new independent store defaults")
        colored.hours = 18; colored.conflictMode = .fixedPriority; colored.priority = .week; colored.isEnabled = false
        try expect(store.save(colored), "save all new controls")
        try expect(CreditExpirationReminderStore(defaults: defaults).configuration == colored, "enabled/threshold/color/mode/priority persist")
        try expect(defaults.data(forKey: ResetReminderStore.defaultsKey) == legacy, "saving card settings preserves old weekly bytes")
        let oldWeek = ResetReminderStore(defaults: defaults).configuration
        try expect(!oldWeek.isEnabled && oldWeek.redHours == 17 && oldWeek.orangeHours == 61, "old weekly settings decode unchanged")
        let cardBytes = defaults.data(forKey: CreditExpirationReminderStore.defaultsKey)
        let weekStore = ResetReminderStore(defaults: defaults)
        try expect(weekStore.save(ResetReminderConfiguration(redHours: 5, orangeHours: 9)), "weekly can still save")
        try expect(defaults.data(forKey: CreditExpirationReminderStore.defaultsKey) == cardBytes, "weekly save preserves new card bytes")
        var invalid = colored
        for hours in [0, -1] {
            invalid = colored; invalid.hours = hours
            try expect(!store.save(invalid) && store.configuration == colored, "invalid hours fail without mutation")
        }
        for rgb in [ReminderRGB(red: -.infinity, green: 0, blue: 0), ReminderRGB(red: .nan, green: 0, blue: 0), ReminderRGB(red: -0.1, green: 0, blue: 0), ReminderRGB(red: 0, green: 1.1, blue: 0)] {
            invalid = colored; invalid.color = rgb
            try expect(!store.save(invalid), "invalid RGB rejected")
        }
        defaults.set(Data(#"{"isEnabled":true,"hours":0,"color":{"red":1,"green":0,"blue":0},"conflictMode":"nearest","priority":"credit"}"#.utf8), forKey: CreditExpirationReminderStore.defaultsKey)
        try expect(CreditExpirationReminderStore(defaults: defaults).configuration == initial, "invalid saved config recovers defaults")
        defaults.set(Data("invalid".utf8), forKey: CreditExpirationReminderStore.defaultsKey)
        try expect(CreditExpirationReminderStore(defaults: defaults).configuration == initial, "corrupt new config recovers defaults")
        return checks
    }
}
#if CREDIT_REMINDER_CLI_TEST
@main struct CreditExpirationReminderRunner {
    @MainActor static func main() throws { print("PASS: \(try CreditExpirationReminderChecks.run()) credit expiration reminder checks") }
}
#endif
