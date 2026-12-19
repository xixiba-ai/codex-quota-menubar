import SwiftUI

struct AboutView: View {
    @ObservedObject private var languageStore = AppLanguageStore.shared
    @ObservedObject var updater: AppUpdateCoordinator
    private let currentTag: String

    init(currentTag: String = AppVersion.currentTag(), updater: AppUpdateCoordinator) {
        self.currentTag = currentTag
        self.updater = updater
    }

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Codex Quota").font(.title2.bold())
                Text(L10n.tr("版本：\(currentTag)"))
                    .foregroundStyle(.secondary)
                Text(L10n.tr("开源许可：MIT"))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 16) {
                Link(L10n.tr("查看 GitHub 发布页"), destination: AppUpdateChecker.releasesURL)
                Button(L10n.tr("检查更新")) { updater.check() }
                    .disabled(updater.busy)
            }

            Toggle(L10n.tr("每天自动检查 GitHub 更新"),isOn:$updater.automatic)
            if let last = updater.lastSuccess {
                Text(L10n.tr("上次成功：\(last.formatted(.dateTime.month().day().hour().minute().locale(L10n.locale)))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            switch updater.state {
            case .idle: EmptyView()
            case .checking: ProgressView(L10n.tr("正在检查更新…"))
            case .current: Text(L10n.tr("当前已是最新版本。"))
            case .available: updateActions
            case .downloading(let progress):
                ProgressView(value: progress) { Text(L10n.tr("正在下载更新…")) }
            case .verifying: ProgressView(L10n.tr("正在验证更新…"))
            case .preparingRestart: ProgressView(L10n.tr("正在准备退出并重启…"))
            case .failed(let message):
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                updateActions
            }
            if updater.canCancel {
                Button(L10n.tr("取消")) { updater.cancel() }
            }

            Text(L10n.tr("macOS 仍可能要求确认打开更新。"))
                .font(.caption).foregroundStyle(.secondary)
            Text(L10n.tr("检查更新访问公开 GitHub。点击“更新并重启”后自动下载、校验、安装并重启；设置会保留。关闭窗口不取消下载。"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.body)
        .frame(width: 390, alignment: .leading)
        .padding(24)
        }
        .frame(width: 438, height: 430)
    }

    @ViewBuilder private var updateActions: some View {
        if let release = updater.release {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("发现新版本：\(release.tag)"))
                if let notes = release.notes, !notes.isEmpty {
                    DisclosureGroup(L10n.tr("更新日志")) {
                        Text(verbatim:notes).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    }
                }
                if release.updateAssets != nil {
                    Button(L10n.tr("更新并重启")) { updater.updateAndRestart() }
                        .disabled(updater.busy)
                }
                Link(L10n.tr("查看新版本并手动下载"), destination: release.url)
            }
        }
    }
}
