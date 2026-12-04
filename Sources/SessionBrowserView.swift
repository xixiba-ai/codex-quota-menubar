import SwiftUI
import AppKit

struct SessionBrowserView: View {
    @ObservedObject private var language = AppLanguageStore.shared
    @ObservedObject var store: SessionStore
    @State private var searchText = ""
    @State private var selectedCWD = ""
    @State private var recentOnly = true
    @State private var selectedID: String?
    @State private var renameTarget: CodexSession?
    private var selectedSession: CodexSession? {
        filteredSessions.first { $0.id == selectedID }
    }
    @State private var copied = false
    @State private var resumeError: String?
    @State private var isLaunchingResume = false
    @State private var cleanupDays = 7
    @State private var deletionRequest: DeletionRequest?

    private var projectPaths: [String] {
        Array(Set(store.sessions.map(\.cwd))).sorted()
    }

    private var filteredSessions: [CodexSession] {
        let threshold = Calendar.current.date(byAdding: .day, value: -7, to: .now) ?? .distantPast
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).localizedLowercase
        return store.sessions.filter { session in
            let matchesProject = selectedCWD.isEmpty || session.cwd == selectedCWD
            let matchesTime = !recentOnly || session.updatedAt >= threshold
            let matchesQuery = query.isEmpty || [session.displayTitle, session.preview, session.cwd, session.id]
                .contains { $0.localizedLowercase.contains(query) }
            return matchesProject && matchesTime && matchesQuery
        }
    }

    private var cleanupCandidates: [CodexSession] {
        let threshold = Calendar.current.date(byAdding: .day, value: -cleanupDays, to: .now) ?? .distantPast
        return store.sessions.filter { $0.updatedAt < threshold && !$0.status.isActive }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.tr("定位 Codex 会话"), systemImage: "bubble.left.and.bubble.right")
                    .font(.headline)
                Spacer()
                if store.isLoading { ProgressView().controlSize(.small) }
                if store.isDeleting { ProgressView().controlSize(.small) }
                Button { Task { await store.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("刷新会话列表"))
            }

            TextField(L10n.tr("搜索标题、任务、项目目录或 Session ID"), text: $searchText)
                .textFieldStyle(.roundedBorder)

            HStack {
                Picker(L10n.tr("项目"), selection: $selectedCWD) {
                    Text(L10n.tr("全部项目")).tag("")
                    ForEach(projectPaths, id: \.self) { path in
                        Text(URL(fileURLWithPath: path).lastPathComponent).tag(path)
                    }
                }
                .id(language.selection)
                .labelsHidden()
                .frame(maxWidth: 260)
                Toggle(L10n.tr("最近 7 天"), isOn: $recentOnly)
                    .toggleStyle(.checkbox)
                Spacer()
                Text(L10n.tr("\(filteredSessions.count) 个会话"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Text(L10n.tr("批量清理"))
                    .font(.caption.weight(.semibold))
                Stepper(value: $cleanupDays, in: 1...365) {
                    Text(L10n.tr("\(cleanupDays) 天前"))
                        .font(.caption)
                }
                Text(L10n.tr("\(cleanupCandidates.count) 个非活跃会话"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.tr("删除"), role: .destructive) {
                    deletionRequest = .batch(days: cleanupDays, sessions: cleanupCandidates)
                }
                .disabled(cleanupCandidates.isEmpty || store.isDeleting)
            }

            if let errorMessage = store.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            List(filteredSessions, selection: $selectedID) { session in
                SessionRow(session: session)
                    .tag(session.id)
            }
            .overlay {
                if !store.isLoading && filteredSessions.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(L10n.tr("未找到会话")).font(.subheadline)
                        Text(L10n.tr("尝试清除搜索条件或关闭“最近 7 天”。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 260)

            if let session = selectedSession {
                SessionDetail(session: session, copied: copied, isLaunchingResume: isLaunchingResume) {
                    isLaunchingResume = true
                    CodexTerminalResumeLauncher().launch(session) { error in
                        DispatchQueue.main.async {
                            isLaunchingResume = false
                            if selectedSession?.id == session.id {
                                resumeError = error?.localizedDescription
                            }
                        }
                    }
                } copyCommand: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.resumeCommand, forType: .string)
                    copied = true
                } openProject: {
                    NSWorkspace.shared.open(URL(fileURLWithPath: session.cwd))
                } renameSession: {
                    renameTarget = session
                } deleteSession: {
                    deletionRequest = .single(session)
                }
                .disabled(store.isLoading || store.isDeleting)
                .alert(L10n.tr("无法续接会话"), isPresented: Binding(
                    get: { resumeError != nil },
                    set: { if !$0 { resumeError = nil } }
                )) {
                    Button(L10n.tr("好")) { resumeError = nil }
                } message: {
                    Text(resumeError ?? "")
                }
            } else {
                Text(L10n.tr("选择一个会话以在终端续接，或打开对应项目。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 7)
            }
        }
        .padding(16)
        .frame(width: 700, height: 620)
        .task { await store.refresh() }
        .sheet(item: $renameTarget) { session in
            RenameSessionView(session: session, store: store)
        }
        .onChange(of: selectedID) { _ in
            copied = false
            resumeError = nil
        }
        .alert(item: $deletionRequest) { request in
            Alert(
                title: Text(request.title),
                message: Text(request.message),
                primaryButton: .destructive(Text(L10n.tr("删除"))) {
                    Task {
                        let didDelete = await store.delete(request.sessions)
                        if didDelete, let selectedSession,
                           request.sessions.contains(where: { $0.id == selectedSession.id }) {
                            self.selectedID = nil
                        }
                    }
                },
                secondaryButton: .cancel(Text(L10n.tr("取消")))
            )
        }
    }
}

private struct RenameSessionView: View {
    @Environment(\.dismiss) private var dismiss
    let session: CodexSession
    let store: SessionStore
    @State private var title: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(session: CodexSession, store: SessionStore) {
        self.session = session
        self.store = store
        _title = State(initialValue: session.displayTitle)
    }

    var body: some View {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("重命名会话")).font(.headline)
            TextField(L10n.tr("会话标题"), text: $title)
                .textFieldStyle(.roundedBorder)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button(L10n.tr("取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.tr("保存")) {
                    saving = true
                    errorMessage = nil
                    Task {
                        do {
                            try await store.rename(session, to: name)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                            saving = false
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || name == session.name)
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(20)
        .frame(width: 400)
    }
}

private struct SessionRow: View {
    @ObservedObject private var language = AppLanguageStore.shared
    let session: CodexSession

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(session.displayTitle).lineLimit(1)
                Spacer()
                Text(session.status.label).font(.caption).foregroundStyle(statusColor)
            }
            Text(session.cwd).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack {
                Text(session.updatedAt.formatted(.dateTime.month().day().hour().minute().locale(L10n.locale)))
                Text("·")
                Text(session.preview).lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    private var statusColor: Color {
        switch session.status {
        case .active: .green
        case .systemError: .red
        default: .secondary
        }
    }
}

private struct SessionDetail: View {
    @ObservedObject private var language = AppLanguageStore.shared
    let session: CodexSession
    let copied: Bool
    let isLaunchingResume: Bool
    let resume: () -> Void
    let copyCommand: () -> Void
    let openProject: () -> Void
    let renameSession: () -> Void
    let deleteSession: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(session.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(session.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Button(L10n.tr("在终端续接"), action: resume)
                    .buttonStyle(.borderedProminent)
                    .disabled(isLaunchingResume)
                Button(action: copyCommand) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .help(copied ? L10n.tr("已复制续接命令") : L10n.tr("复制续接命令"))
                .accessibilityLabel(copied ? L10n.tr("已复制续接命令") : L10n.tr("复制续接命令"))
                Button(L10n.tr("打开项目目录"), action: openProject)
                Button(L10n.tr("重命名…"), action: renameSession)
                Button(L10n.tr("删除会话…"), role: .destructive, action: deleteSession)
            }
            Text(L10n.tr("在终端打开所选会话；复制按钮可手动运行命令。"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct DeletionRequest: Identifiable {
    enum Kind { case single, batch(days: Int) }

    let id = UUID()
    let kind: Kind
    let sessions: [CodexSession]

    static func single(_ session: CodexSession) -> Self {
        Self(kind: .single, sessions: [session])
    }

    static func batch(days: Int, sessions: [CodexSession]) -> Self {
        Self(kind: .batch(days: days), sessions: sessions)
    }

    var title: String {
        switch kind {
        case .single: L10n.tr("删除会话？")
        case .batch(let days): L10n.tr("删除超过 \(days) 天的会话？")
        }
    }

    var message: String {
        switch kind {
        case .single:
            let session = sessions[0]
            return L10n.tr("“\(session.displayTitle.confirmationExcerpt)”及其派生会话将被永久删除，无法恢复。\(L10n.tr("若会话仍被其他客户端占用，请先关闭该会话再删除。"))")
        case .batch(let days):
            return L10n.tr("将永久删除 \(sessions.count) 个最后活跃于 \(days) 天前的非活跃会话及其派生会话，无法恢复。正在运行的会话不会受影响。")
        }
    }
}

private extension String {
    /// Keeps native confirmation alerts compact even when a session title is unusually long.
    var confirmationExcerpt: String {
        let normalized = components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let maximumCharacterCount = 48
        guard normalized.count > maximumCharacterCount else { return normalized }
        return String(normalized.prefix(maximumCharacterCount - 1)) + "…"
    }
}
