import SwiftUI

struct UsageInsightsView: View {
    static var title: String { L10n.tr("用量洞察") }

    @ObservedObject var store: UsageInsightsStore
    let snapshot: CodexUsageSnapshot?
    let isCurrent: Bool
    let now: Date
    @State private var selectedWindow: UsageInsightWindow?

    var body: some View {
        let reports = store.reports(snapshot: snapshot, isCurrent: isCurrent, now: now)
        VStack(alignment: .leading, spacing: 14) {
            if let report = reports.first(where: { $0.window == selectedWindow }) ?? reports.first {
                if reports.count > 1 {
                    Picker(L10n.tr("额度周期"), selection: Binding(
                        get: { report.window }, set: { selectedWindow = $0 }
                    )) {
                        ForEach(reports) { Text($0.window.title).tag($0.window) }
                    }
                    .pickerStyle(.segmented)
                } else {
                    Text(report.window.title).font(.headline)
                }
                if !isCurrent {
                    Label(L10n.tr("额度数据过期，暂不更新预算和预测。"), systemImage: "clock.badge.exclamationmark")
                        .font(.callout).foregroundStyle(Color.orange)
                }
                summary(report)
                history(report.history)
            } else if snapshot != nil, !store.hasAccount(for: snapshot) {
                Label(L10n.tr("未识别额度账号。可在设置中启用本次运行的匿名分析。"),
                      systemImage: "person.crop.circle.badge.questionmark")
                    .foregroundStyle(.secondary)
            } else {
                Label(L10n.tr("等待新鲜的额度读数。"), systemImage: "clock")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ report: UsageInsightReport) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                metric(L10n.tr("今日已用"), consumption(report.today))
                metric(L10n.tr("近 24 小时已用"), consumption(report.last24Hours))
                if let budget = report.budget {
                    metric(L10n.tr("今日预算（当前周期）"), UsageInsightsStore.pointsText(budget.dailyAllowance))
                    metric(L10n.tr("未来日均可用"), budget.futureAverage.map(UsageInsightsStore.pointsText)
                           ?? L10n.tr("本周期今日重置"))
                }
                if let forecast = report.forecast {
                    metric(L10n.tr("按近期速度预测"), forecastText(forecast))
                } else if isCurrent {
                    Text(L10n.tr("等待额度周期更新。")).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(report.warnings, id: \.self) { warning in
                    Label(warning.title, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Color.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func history(_ days: [UsageInsightDay]) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                UsageInsightBarChart(days: days)
                Text(L10n.tr("只统计可连续比较的读数。浅色表示记录不完整，横线表示没有可比较的读数。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } label: {
            Label(L10n.tr("最近 7 天用量"), systemImage: "chart.bar")
        }
    }

    private func metric(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private func consumption(_ value: UsageInsightConsumption?) -> String {
        value.map(UsageInsightsStore.consumptionText) ?? L10n.tr("采样不足")
    }

    private func forecastText(_ forecast: UsageInsightForecast) -> String {
        switch forecast {
        case .insufficient: L10n.tr("采样不足")
        case .reachesReset: L10n.tr("预计可用到重置")
        case .exhausted: L10n.tr("本周期额度已耗尽")
        case .early(let date):
            L10n.tr("\(date.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(L10n.locale))) 左右耗尽")
        }
    }
}

private struct UsageInsightBarChart: View {
    let days: [UsageInsightDay]

    var body: some View {
        let maximum = max(1, days.compactMap { $0.consumption?.points }.max() ?? 0)
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(days) { day in
                let date = day.date.formatted(.dateTime.month(.abbreviated).day().locale(L10n.locale))
                VStack(spacing: 5) {
                    let value = day.consumption
                    Text(value.map { String($0.points) } ?? "–")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let value {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.accentColor.opacity(value.isPartial ? 0.42 : 0.85))
                            .frame(maxWidth: 32)
                            .frame(height: max(3, 66 * Double(value.points) / Double(maximum)))
                    } else {
                        Capsule()
                            .fill(.quaternary)
                            .frame(width: 16, height: 2)
                    }
                    Text(date).font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity)
                .help(date + " · " + (day.consumption.map(UsageInsightsStore.consumptionText) ?? L10n.tr("采样不足")))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(date + " · " + (day.consumption.map(UsageInsightsStore.consumptionText) ?? L10n.tr("采样不足")))
            }
        }
    }
}

struct UsageInsightsSettingsView: View {
    @ObservedObject var store: UsageInsightsStore

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(L10n.tr("提醒近期消耗过快"), isOn: binding(\.rapidUsage))
                Toggle(L10n.tr("提醒今日预算超支"), isOn: binding(\.overBudget))
                Toggle(L10n.tr("提醒预计在重置前耗尽"), isOn: binding(\.earlyExhaustion))
                Toggle(L10n.tr("发送 macOS 用量通知"), isOn: Binding(
                    get: { store.configuration.systemNotifications },
                    set: { enabled in Task { await store.setSystemNotifications(enabled) } }
                ))
                .disabled(store.isRequestingNotificationPermission)
                if store.notificationPermissionDenied {
                    Text(L10n.tr("macOS 未授权通知。请在系统设置中允许 Codex Quota 通知。"))
                        .font(.caption).foregroundStyle(Color.orange)
                }
                Text(L10n.tr("每个额度周期每天最多发送一条通知。通知不含账号信息和用量数值。"))
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                Toggle(L10n.tr("未识别账号时启用匿名分析"), isOn: binding(\.anonymousAnalysis))
                Text(L10n.tr("匿名数据仅保留在本次运行中。切换账号或数据源后，可开始新的匿名记录。"))
                    .font(.caption).foregroundStyle(.secondary)
                if store.configuration.anonymousAnalysis {
                    Button(L10n.tr("开始新的匿名记录"), action: store.resetAnonymousHistory)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } label: {
            Label(L10n.tr("智能用量提醒"), systemImage: "bell.badge")
        }
    }

    private func binding(_ key: WritableKeyPath<UsageInsightsConfiguration, Bool>) -> Binding<Bool> {
        Binding(get: { store.configuration[keyPath: key] }, set: { enabled in
            store.update { $0[keyPath: key] = enabled }
        })
    }
}
