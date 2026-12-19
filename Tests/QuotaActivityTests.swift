import XCTest
@testable import Codex_Quota

@MainActor
final class QuotaActivityTests: XCTestCase {
    func testBoundariesAndPrivacy() async throws {
        let suite = "QuotaActivityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let activity = QuotaActivity(defaults:defaults)
        let now = Date.now
        func sample(_ offset: Double, _ reset: Double, _ percent: Int, _ account: String) {
            let window = UsageWindow(remainingPercent:percent,resetsAt:now.addingTimeInterval(reset),windowDurationMinutes:10080)
            activity.observe(CodexUsageSnapshot(shortTerm:window,longTerm:nil,updatedAt:now.addingTimeInterval(offset),
                                               sourceDescription:"test-source",accountID:account),now:now)
        }
        sample(-50,-30,4,"account-a")
        sample(-20,100,100,"account-a")
        sample(-19,100,100,"account-a")
        XCTAssertEqual(activity.entries.map(\.kind),[.cycle])
        sample(-18,100,7,"account-b")
        sample(-17,100,50,"account-b")
        XCTAssertEqual(activity.entries.map(\.kind),[.recovery,.cycle])
        let state = AutoRefreshState(lastTriggerTime:now,lastTriggerResult:.succeeded)
        activity.observe(state)
        activity.observe(state)
        XCTAssertEqual(QuotaActivity(defaults:defaults).entries.count,3)
        let encoded = try JSONEncoder().encode(activity.entries)
        XCTAssertFalse(String(decoding:encoded,as:UTF8.self).contains("account-"))
        activity.clear()
        activity.observe(state)
        XCTAssertTrue(activity.entries.isEmpty)
    }
}
