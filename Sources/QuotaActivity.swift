import SwiftUI
import CryptoKit

/// Stores only timestamps, percentages and fixed categories. Account IDs, server
/// messages, command output and project information never enter the journal.
@MainActor
final class QuotaActivity: ObservableObject {
    struct Entry: Codable, Identifiable, Equatable {
        enum Kind: String, Codable { case cycle, recovery, scheduled, announced, automatic }
        let id: String
        let date: Date
        let kind: Kind
        var weekly: Bool?
        var before: Int?
        var after: Int?
        var reason: AutoRefreshTriggerReason?
        var result: AutoRefreshTriggerResult?
        var failure: AutoRefreshFailureKind?

        var label: String {
            switch kind {
            case .cycle: return L10n.tr("新额度周期已确认")
            case .recovery: return L10n.tr("实测额度恢复")
            case .scheduled: return L10n.tr("Codex Reset 报告：已安排全局重置")
            case .announced: return L10n.tr("Codex Reset 报告：全局重置")
            case .automatic: return L10n.tr("自动刷新额度")
            }
        }

        var detail: String {
            if let weekly, let before, let after {
                return (weekly ? L10n.tr("长期") : L10n.tr("短周期")) + "  \(before)% → \(after)%"
            }
            if kind == .automatic {
                return [reason?.localizedText, result?.localizedText, failure?.localizedText].compactMap { $0 }.joined(separator:" · ")
            }
            return L10n.tr("第三方报告，不代表你的账号已到账；请以实际额度为准。")
        }
    }

    private let defaults: UserDefaults
    private let key = "quotaActivity.v1"
    private var previous: CodexUsageSnapshot?
    @Published private(set) var entries: [Entry]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey:key).flatMap { try? JSONDecoder().decode([Entry].self,from:$0) } ?? []
        entries.removeAll { $0.date < Date.now.addingTimeInterval(-90 * 86400) }
    }

    func resetBaseline() { previous = nil }

    func observe(_ snapshot: CodexUsageSnapshot, now: Date = .now) {
        guard (0...180).contains(now.timeIntervalSince(snapshot.updatedAt)) else { return }
        guard let prior = previous, prior.sourceDescription == snapshot.sourceDescription,
              prior.accountID == snapshot.accountID, prior.hasOnlyLongTermWindow == snapshot.hasOnlyLongTermWindow else {
            previous = snapshot
            return
        }
        guard snapshot.updatedAt > prior.updatedAt else { return }
        previous = snapshot
        for weekly in [false,true] {
            if !weekly && snapshot.hasOnlyLongTermWindow { continue }
            guard let old = weekly ? prior.longTermResetWindow : prior.shortTerm,
                  let new = weekly ? snapshot.longTermResetWindow : snapshot.shortTerm,
                  old.windowDurationMinutes == new.windowDurationMinutes else { continue }
            let crossed = prior.updatedAt < old.resetsAt && old.resetsAt <= snapshot.updatedAt && new.resetsAt > snapshot.updatedAt
            let increased = new.clampedPercent > old.clampedPercent
            guard crossed || increased else { continue }
            let kind: Entry.Kind = crossed ? .cycle : .recovery
            let date = crossed ? old.resetsAt : snapshot.updatedAt
            add([Entry(id:"\(kind.rawValue)-\(weekly)-\(date.timeIntervalSince1970)",date:date,kind:kind,
                       weekly:weekly,before:old.clampedPercent,after:new.clampedPercent)])
        }
    }

    func observe(_ state: AutoRefreshState) {
        guard let time = state.lastTriggerTime, let result = state.lastTriggerResult else { return }
        add([Entry(id:"auto-\(time.timeIntervalSince1970)",date:time,kind:.automatic,
                   reason:state.lastTriggerReason,result:result,failure:result == .failed ? state.lastFailureKind : nil)])
    }

    func observe(_ events: [CodexResetEvent]) {
        add(events.filter(\.isGlobalReset).map { event in
            let digest = SHA256.hash(data:Data(event.id.utf8)).prefix(12).map {String(format:"%02x",$0)}.joined()
            return Entry(id:"report-" + digest + event.kind.rawValue,date:event.announcedAt,
                         kind:event.kind == .scheduledReset ? .scheduled : .announced)
        })
    }

    func clear() {
        defaults.set(Date.now,forKey:key + ".cleared")
        defaults.removeObject(forKey:key)
        entries = []
        resetBaseline()
    }

    private func add(_ changes: [Entry]) {
        let cutoff = max(defaults.object(forKey:key + ".cleared") as? Date ?? .distantPast,
                         Date.now.addingTimeInterval(-90 * 86400))
        var byID = Dictionary(entries.filter { $0.date > cutoff }.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        for change in changes where change.date > cutoff { byID[change.id] = change }
        let next = Array(byID.values.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }.prefix(300))
        guard entries != next, let data = try? JSONEncoder().encode(next) else { return }
        entries = next
        defaults.set(data,forKey:key)
    }
}

struct QuotaActivityView: View {
    @ObservedObject var store: QuotaStore
    @ObservedObject var activity: QuotaActivity
    @ObservedObject private var language = AppLanguageStore.shared
    @State private var confirmClear = false

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                TimelineView(.periodic(from:.now,by:60)) { context in
                    UsageInsightsView(store:store.usageInsights,snapshot:store.snapshot,
                                      isCurrent:store.freshness(at:context.date) == .current,now:context.date)
                }
                HStack {
                    Label(L10n.tr("本机重置与请求记录"),systemImage:"clock.arrow.circlepath").font(.headline)
                    Spacer()
                    Button(L10n.tr("清除记录…")) { confirmClear = true }.disabled(activity.entries.isEmpty)
                }
                Text(L10n.tr("保留最近 90 天内的 300 条事件。")).font(.caption).foregroundStyle(.secondary)
                if activity.entries.isEmpty { Text(L10n.tr("暂无重置或自动请求记录")).foregroundStyle(.secondary) }
                LazyVStack(alignment:.leading,spacing:10) {
                    ForEach(activity.entries) { entry in
                        VStack(alignment:.leading,spacing:4) {
                            HStack {
                                Text(entry.label).font(.body.weight(.medium))
                                Spacer()
                                Text(entry.date.formatted(.dateTime.month().day().hour().minute().locale(L10n.locale)))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            Text(entry.detail).font(.callout).foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                }
            }.padding(20).frame(maxWidth:.infinity,alignment:.leading)
        }
        .frame(minWidth:600,minHeight:480)
        .alert(L10n.tr("清除本机重置与请求记录？"),isPresented:$confirmClear) {
            Button(L10n.tr("取消"),role:.cancel) {}
            Button(L10n.tr("清除"),role:.destructive) { activity.clear() }
        }
    }
}
