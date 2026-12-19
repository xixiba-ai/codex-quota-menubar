import SwiftUI

struct AutoRefreshScheduleControls: View {
    @ObservedObject var scheduler: AutoRefreshScheduler
    var disabled = false
    @State private var isEditing = false

    var body: some View {
        let state = scheduler.state
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("工作日（周一至周五）：\(AutoRefreshSchedule.formattedTimeList(state.triggerMinutes))"))
            let restDays = state.restDayMode == .custom
                ? AutoRefreshSchedule.formattedTimeList(state.restDayTriggerMinutes) : state.restDayMode.localizedText
            Text(L10n.tr("休息日（周六、周日）：\(restDays)"))
            if let quiet = state.quietHours {
                let start = AutoRefreshSchedule.formattedTime(quiet.startMinute)
                let end = AutoRefreshSchedule.formattedTime(quiet.endMinute)
                Text(L10n.tr("静默时段：\(start)–\(end)"))
            }
            HStack {
                Button(L10n.tr("编辑自动使用计划…")) { isEditing = true }
                if let until = state.pausedUntil {
                    TimelineView(.explicit([Date.now, until].sorted())) { context in
                        if until > context.date {
                            Button(L10n.tr("继续自动使用")) { scheduler.setPausedUntil(nil) }
                        } else {
                            pauseMenu
                        }
                    }
                } else {
                    pauseMenu
                }
            }
            .disabled(disabled)
            if let until = state.pausedUntil {
                TimelineView(.explicit([Date.now, until].sorted())) { context in
                    if until > context.date {
                        let date = until.formatted(.dateTime.month().day().hour().minute().locale(L10n.locale))
                        Text(L10n.tr("自动使用已暂停至 \(date)"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.callout)
        .sheet(isPresented: $isEditing) {
            AutoRefreshScheduleEditor(scheduler: scheduler)
        }
    }

    private var pauseMenu: some View {
        Menu(L10n.tr("临时暂停")) {
            Button(L10n.tr("暂停 1 小时")) { pause(for: 3600) }
            Button(L10n.tr("暂停 4 小时")) { pause(for: 14400) }
            Button(L10n.tr("暂停至明天")) {
                let now = Date.now
                if let tomorrow = Calendar.autoupdatingCurrent.dateInterval(of: .day, for: now)?.end {
                    scheduler.setPausedUntil(tomorrow, at: now)
                }
            }
        }
        .fixedSize()
        .disabled(!scheduler.state.autoRefreshEnabled)
    }

    private func pause(for duration: TimeInterval) {
        let now = Date.now
        scheduler.setPausedUntil(now.addingTimeInterval(duration), at: now)
    }
}

private struct AutoRefreshScheduleEditor: View {
    let scheduler: AutoRefreshScheduler
    @Environment(\.dismiss) private var dismiss
    @State private var workdays: String
    @State private var restDays: String
    @State private var restDayMode: AutoRefreshRestDayMode
    @State private var quietEnabled: Bool
    @State private var quietStart: String
    @State private var quietEnd: String

    @MainActor
    init(scheduler: AutoRefreshScheduler) {
        self.scheduler = scheduler
        let state = scheduler.state
        _workdays = State(initialValue: AutoRefreshSchedule.formattedTimeList(state.triggerMinutes))
        _restDays = State(initialValue: AutoRefreshSchedule.formattedTimeList(state.restDayTriggerMinutes))
        _restDayMode = State(initialValue: state.restDayMode)
        _quietEnabled = State(initialValue: state.quietHours != nil)
        _quietStart = State(initialValue: AutoRefreshSchedule.formattedTime(state.quietHours?.startMinute ?? 22 * 60))
        _quietEnd = State(initialValue: AutoRefreshSchedule.formattedTime(state.quietHours?.endMinute ?? 7 * 60))
    }

    var body: some View {
        let workdayTimes = AutoRefreshSchedule.parseTimeList(workdays)
        let restDayTimes = restDayMode == .custom ? AutoRefreshSchedule.parseTimeList(restDays)
            : scheduler.state.restDayTriggerMinutes
        let quiet = quietEnabled ? quietHours : nil
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("自动使用计划")).font(.headline)
            Text(L10n.tr("使用本机时间，按 HH:mm 输入多个时刻，以英文逗号分隔。")).foregroundStyle(.secondary)
            TextField(L10n.tr("工作日（周一至周五）"), text: $workdays)
                .onSubmit(save)
            Picker(L10n.tr("休息日（周六、周日）"), selection: $restDayMode) {
                ForEach(AutoRefreshRestDayMode.allCases, id: \.self) { mode in
                    Text(mode.localizedText).tag(mode)
                }
            }
            if restDayMode == .custom {
                TextField(L10n.tr("休息日触发时间"), text: $restDays).onSubmit(save)
            }
            Divider()
            Toggle(L10n.tr("启用静默时段"), isOn: $quietEnabled)
            if quietEnabled {
                HStack(spacing: 16) {
                    TextField(L10n.tr("开始"), text: $quietStart).onSubmit(save)
                    TextField(L10n.tr("结束"), text: $quietEnd).onSubmit(save)
                }
                Text(L10n.tr("静默时段可跨午夜，开始和结束时间须不同。"))
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L10n.tr("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.tr("保存"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(workdayTimes == nil || restDayTimes == nil || (quietEnabled && quiet == nil))
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var quietHours: AutoRefreshQuietHours? {
        guard let start = AutoRefreshSchedule.parseTime(quietStart),
              let end = AutoRefreshSchedule.parseTime(quietEnd) else { return nil }
        return AutoRefreshQuietHours(startMinute: start, endMinute: end)
    }

    private func save() {
        guard let workdayTimes = AutoRefreshSchedule.parseTimeList(workdays),
              let restDayTimes = restDayMode == .custom ? AutoRefreshSchedule.parseTimeList(restDays)
                : scheduler.state.restDayTriggerMinutes else { return }
        let quiet = quietEnabled ? quietHours : nil
        guard !quietEnabled || quiet != nil,
              scheduler.setSchedule(triggerMinutes: workdayTimes, restDayMode: restDayMode,
                                    restDayTriggerMinutes: restDayTimes, quietHours: quiet) else { return }
        dismiss()
    }
}

private extension AutoRefreshRestDayMode {
    var localizedText: String {
        switch self {
        case .sameAsWorkdays: L10n.tr("沿用工作日")
        case .custom: L10n.tr("自定义")
        case .disabled: L10n.tr("停用自动使用")
        }
    }
}
