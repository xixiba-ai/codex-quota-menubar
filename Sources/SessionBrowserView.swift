import SwiftUI
import AppKit

struct SessionBrowserView: View {
    @ObservedObject private var language = AppLanguageStore.shared
    @ObservedObject var store: SessionStore
    @State private var searchText = ""
    @State private var selectedCWD = ""
    @State private var recentOnly = true
    @State private var scope: Scope = .active
    @State private var selectedTag = ""
    @State private var selectedIDs = Set<String>()
    @State private var renameTarget: CodexSession?
    @State private var tagRequest: TagRequest?
    @State private var showingBackups = false
    @State private var cleanupArchiveTargets: [CodexSession]?
    @State private var copied = false
    @State private var resumeError: String?
    @State private var isLaunchingResume = false
    @State private var cleanupDays = 7
    @State private var deletionRequest: DeletionRequest?

    private enum Scope: CaseIterable {
        case active, favorites, archived
        var title: String {
            switch self {
            case .active: SessionText.tr("Sessions", "会话")
            case .favorites: SessionText.tr("Favorites", "收藏")
            case .archived: SessionText.tr("Archived", "已归档")
            }
        }
    }

    private var selectedSessions: [CodexSession] { filteredSessions.filter { selectedIDs.contains($0.id) } }

    private var selectedSession: CodexSession? {
        let selected = selectedSessions
        return selected.count == 1 ? selected.first : nil
    }

    private var projectPaths: [String] {
        Array(Set(store.sessions.map(\.cwd))).sorted()
    }

    private var tags: [String] {
        CodexSessionOrganization.normalizedTags(store.organization.values.flatMap(\.tags))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var filteredSessions: [CodexSession] {
        let threshold = Calendar.current.date(byAdding: .day, value: -7, to: .now) ?? .distantPast
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.sessions.filter { session in
            let entry = store.organization[session.id] ?? CodexSessionOrganization()
            let matchesScope: Bool
            switch scope {
            case .active: matchesScope = !session.isArchived
            case .favorites: matchesScope = entry.favorite
            case .archived: matchesScope = session.isArchived
            }
            let matchesProject = selectedCWD.isEmpty || session.cwd == selectedCWD
            let matchesTime = scope != .active || !recentOnly || session.updatedAt >= threshold
            let matchesTag = selectedTag.isEmpty || entry.tags.contains { $0.caseInsensitiveCompare(selectedTag) == .orderedSame }
            let matchesQuery = query.isEmpty || ([session.displayTitle, session.preview, session.cwd, session.id] + entry.tags)
                .contains { $0.localizedCaseInsensitiveContains(query) }
            return matchesScope && matchesProject && matchesTime && matchesTag && matchesQuery
        }
    }

    private var cleanupCandidates: [CodexSession] {
        let threshold = Calendar.current.date(byAdding: .day, value: -cleanupDays, to: .now) ?? .distantPast
        return store.sessions.filter {
            $0.updatedAt < threshold && !$0.isArchived && !$0.status.isActive && store.organization[$0.id]?.favorite != true
        }
    }

    private var unavailable: Bool { store.isLoading || store.isOrganizing }

    private var batchMenu: some View {
        let targets = selectedSessions
        let favorited = !targets.isEmpty && targets.allSatisfy { store.organization[$0.id]?.favorite == true }
        let removableTags = CodexSessionOrganization.normalizedTags(targets.flatMap { store.organization[$0.id]?.tags ?? [] })
        return Menu(SessionText.tr("Organize Selection", "整理所选会话")) {
            Button(favorited ? SessionText.tr("Remove Favorites", "取消收藏") : SessionText.tr("Add to Favorites", "添加收藏")) {
                store.setFavorite(!favorited, for: targets)
            }
            Button(targets.count == 1 ? SessionText.tr("Edit Tags…", "编辑标签…") : SessionText.tr("Add Tags…", "添加标签…")) {
                tagRequest = TagRequest(sessions: targets, append: targets.count > 1)
            }
            if !removableTags.isEmpty && targets.count > 1 {
                Menu(SessionText.tr("Remove Tag", "移除标签")) {
                    ForEach(removableTags, id: \.self) { tag in
                        Button(tag) { store.removeTag(tag, from: targets) }
                    }
                }
            }
            Divider()
            if targets.contains(where: { !$0.isArchived }) {
                Button(SessionText.tr("Archive", "归档")) {
                    Task { await store.setArchived(true, for: targets) }
                }
                .disabled(targets.contains { !$0.isArchived && $0.status.isActive })
            }
            if targets.contains(where: \.isArchived) {
                Button(SessionText.tr("Unarchive", "取消归档")) {
                    Task { await store.setArchived(false, for: targets) }
                }
            }
            Button(L10n.tr("删除会话…"), role: .destructive) {
                deletionRequest = .selection(targets)
            }
            .disabled(targets.contains { $0.status.isActive })
        }
        .fixedSize()
        .disabled(targets.isEmpty || unavailable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.tr("定位 Codex 会话"), systemImage: "bubble.left.and.bubble.right")
                    .font(.headline)
                Spacer()
                if unavailable { ProgressView().controlSize(.small) }
                Button(SessionText.tr("Backups…", "备份…")) { showingBackups = true }
                Button { Task { await store.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("刷新会话列表"))
                .disabled(unavailable)
            }

            HStack {
                Picker(SessionText.tr("Session view", "会话视图"), selection: $scope) {
                    ForEach(Scope.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                TextField(SessionText.tr("Search title, project, tag, or session ID", "搜索标题、项目、标签或会话 ID"), text: $searchText)
                    .textFieldStyle(.roundedBorder)
            }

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
                Picker(SessionText.tr("Tag", "标签"), selection: $selectedTag) {
                    Text(SessionText.tr("All Tags", "全部标签")).tag("")
                    ForEach(tags, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(maxWidth: 150)
                if scope == .active {
                    Toggle(L10n.tr("最近 7 天"), isOn: $recentOnly)
                        .toggleStyle(.checkbox)
                }
                Spacer()
                Text(L10n.tr("\(filteredSessions.count) 个会话"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                batchMenu
                Spacer()
                Text(L10n.tr("批量清理"))
                    .font(.caption.weight(.semibold))
                Stepper(value: $cleanupDays, in: 1...365) {
                    Text(L10n.tr("\(cleanupDays) 天前"))
                        .font(.caption)
                }
                Text(L10n.tr("\(cleanupCandidates.count) 个非活跃会话"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(SessionText.tr("Archive Older…", "归档旧会话…")) {
                    cleanupArchiveTargets = cleanupCandidates
                }
                .disabled(cleanupCandidates.isEmpty || unavailable)
                Button(L10n.tr("删除会话…"), role: .destructive) {
                    deletionRequest = .batch(days: cleanupDays, sessions: cleanupCandidates)
                }
                .disabled(cleanupCandidates.isEmpty || unavailable)
            }

            if let errorMessage = store.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            List(filteredSessions, selection: $selectedIDs) { session in
                SessionRow(session: session, organization: store.organization[session.id] ?? CodexSessionOrganization())
                    .tag(session.id)
            }
            .overlay {
                if !store.isLoading && filteredSessions.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(L10n.tr("未找到会话")).font(.subheadline)
                        Text(SessionText.tr("Try changing the filters.", "试试调整筛选条件。"))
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
                .disabled(unavailable)
                .alert(L10n.tr("无法续接会话"), isPresented: Binding(
                    get: { resumeError != nil },
                    set: { if !$0 { resumeError = nil } }
                )) {
                    Button(L10n.tr("好")) { resumeError = nil }
                } message: {
                    Text(resumeError ?? "")
                }
            } else {
                Text(selectedSessions.isEmpty
                     ? SessionText.tr("Select a session to resume it. Use Command-click to select multiple sessions.", "选择一个会话以续接。按住 Command 点击可选择多个会话。")
                     : SessionText.tr("\(selectedSessions.count) selected", "已选择 \(selectedSessions.count) 个会话"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 7)
            }
        }
        .padding(16)
        .frame(minWidth: 860, minHeight: 620)
        .task { await store.refresh() }
        .sheet(item: $renameTarget) { session in
            RenameSessionView(session: session, store: store)
        }
        .sheet(item: $tagRequest) { request in
            SessionTagView(request: request, store: store)
        }
        .sheet(isPresented: $showingBackups) {
            SessionBackupsView(store: store)
        }
        .onChange(of: filteredSessions.map(\.id)) { ids in
            selectedIDs.formIntersection(ids)
        }
        .onChange(of: tags) { values in
            if !values.contains(selectedTag) { selectedTag = "" }
        }
        .onChange(of: selectedIDs) { _ in
            copied = false
            resumeError = nil
        }
        .alert(SessionText.tr("Archive older sessions?", "归档较早的会话？"),
               isPresented: Binding(get: { cleanupArchiveTargets != nil },
                                    set: { if !$0 { cleanupArchiveTargets = nil } }),
               presenting: cleanupArchiveTargets) { candidates in
            Button(SessionText.tr("Archive", "归档")) {
                Task { await store.setArchived(true, for: candidates) }
            }
            Button(L10n.tr("取消"), role: .cancel) { }
        } message: { candidates in
            Text(SessionText.tr("Archive \(candidates.count) inactive, unfavorited sessions and their spawned sessions.",
                                "归档 \(candidates.count) 个未收藏的非活跃会话及其派生会话。"))
        }
        .alert(item: $deletionRequest) { request in
            Alert(
                title: Text(request.title),
                message: Text(request.message),
                primaryButton: .destructive(Text(L10n.tr("删除"))) {
                    Task { _ = await store.delete(request.sessions) }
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
    let organization: CodexSessionOrganization

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if organization.favorite {
                    Image(systemName: "star.fill")
                        .foregroundStyle(.yellow)
                        .accessibilityLabel(SessionText.tr("Favorite", "已收藏"))
                }
                Text(session.displayTitle).lineLimit(1)
                Spacer()
                if session.isArchived {
                    Image(systemName: "archivebox")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(SessionText.tr("Archived", "已归档"))
                }
                Text(session.status.label).font(.caption).foregroundStyle(statusColor)
            }
            HStack {
                Text(session.cwd)
                if !organization.tags.isEmpty {
                    Text("·")
                    Label(organization.tags.joined(separator: ", "), systemImage: "tag")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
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
                    .disabled(isLaunchingResume || session.isArchived)
                Button(action: copyCommand) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(session.isArchived)
                .help(copied ? L10n.tr("已复制续接命令") : L10n.tr("复制续接命令"))
                .accessibilityLabel(copied ? L10n.tr("已复制续接命令") : L10n.tr("复制续接命令"))
                Button(L10n.tr("打开项目目录"), action: openProject)
                Button(L10n.tr("重命名…"), action: renameSession)
                Button(L10n.tr("删除会话…"), role: .destructive, action: deleteSession)
                    .disabled(session.status.isActive)
            }
            Text(session.isArchived ? SessionText.tr("Unarchive this session to resume it.", "取消归档后即可续接此会话。")
                 : L10n.tr("在终端打开所选会话；复制按钮可手动运行命令。"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct DeletionRequest: Identifiable {
    enum Kind { case single, selection, batch(days: Int) }

    let id = UUID()
    let kind: Kind
    let sessions: [CodexSession]

    static func single(_ session: CodexSession) -> Self {
        Self(kind: .single, sessions: [session])
    }

    static func selection(_ sessions: [CodexSession]) -> Self {
        if sessions.count == 1 { return .single(sessions[0]) }
        return Self(kind: .selection, sessions: sessions)
    }

    static func batch(days: Int, sessions: [CodexSession]) -> Self {
        Self(kind: .batch(days: days), sessions: sessions)
    }

    var title: String {
        switch kind {
        case .single: L10n.tr("删除会话？")
        case .selection: SessionText.tr("Delete selected sessions?", "删除所选会话？")
        case .batch(let days): L10n.tr("删除超过 \(days) 天的会话？")
        }
    }

    var message: String {
        let affected: String
        switch kind {
        case .single:
            let title = sessions[0].displayTitle.confirmationExcerpt
            affected = SessionText.tr("Delete “\(title)” and its spawned sessions?", "删除「\(title)」及其派生会话？")
        case .selection, .batch:
            affected = SessionText.tr("Delete \(sessions.count) selected sessions and their spawned sessions?",
                                      "删除 \(sessions.count) 个会话及其派生会话？")
        }
        let backup = SessionText.tr("A recovery backup is saved before deletion. If backup fails, deletion stops.",
                                    "删除前会创建可恢复的备份。备份失败时将停止删除。")
        return affected + "\n\n" + backup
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

private struct TagRequest: Identifiable {
    let id = UUID()
    let sessions: [CodexSession]
    let append: Bool
}

private struct SessionTagView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SessionStore
    let request: TagRequest
    @State private var text: String

    init(request: TagRequest, store: SessionStore) {
        self.request = request
        self.store = store
        let tags = request.sessions.first.flatMap { store.organization[$0.id]?.tags } ?? []
        _text = State(initialValue: request.append ? "" : tags.joined(separator: ", "))
    }

    var body: some View {
        let tags = CodexSessionOrganization.normalizedTags(text.components(separatedBy: CharacterSet(charactersIn: ",，")))
        VStack(alignment: .leading, spacing: 12) {
            Text(request.append ? SessionText.tr("Add tags to sessions", "向会话添加标签") : SessionText.tr("Edit session tags", "编辑会话标签"))
                .font(.headline)
            TextField(SessionText.tr("Comma-separated tags", "用逗号分隔标签"), text: $text)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(L10n.tr("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.tr("保存")) {
                    store.changeTags(tags, for: request.sessions, append: request.append)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(request.append && tags.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct SessionBackupsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SessionStore
    @State private var pendingRestore: CodexSessionBackup.Archive?
    @State private var restored: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SessionText.tr("Session Backups", "会话备份")).font(.headline)
            if let error = store.errorMessage {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            if store.backups.isEmpty {
                Text(SessionText.tr("No deletion backups yet.", "暂时没有删除备份。"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                List(store.backups) { backup in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(backup.titles.joined(separator: ", ")).lineLimit(1)
                            Text(backup.createdAt.formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(SessionText.tr("\(Set(backup.files.map(\.id)).count) sessions", "\(Set(backup.files.map(\.id)).count) 个会话"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(restored == backup.id ? SessionText.tr("Restored", "已恢复") : SessionText.tr("Restore…", "恢复…")) {
                            pendingRestore = backup
                        }
                        .disabled(store.isOrganizing || store.isLoading || restored == backup.id)
                    }
                    .padding(.vertical, 4)
                }
            }
            HStack {
                if store.isOrganizing { ProgressView().controlSize(.small) }
                Spacer()
                Button(SessionText.tr("Show in Finder", "在访达中显示")) {
                    NSWorkspace.shared.open(store.backupDirectory)
                }
                .disabled(store.backups.isEmpty)
                Button(L10n.tr("好")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.isOrganizing)
            }
        }
        .padding(18)
        .frame(width: 590, height: 380)
        .interactiveDismissDisabled(store.isOrganizing)
        .task { await store.loadBackups() }
        .alert(SessionText.tr("Restore these sessions?", "恢复这些会话？"),
               isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
               presenting: pendingRestore) { backup in
            Button(SessionText.tr("Restore", "恢复")) {
                Task { if await store.restore(backup) { restored = backup.id } }
            }
            Button(L10n.tr("取消"), role: .cancel) { }
        } message: { backup in
            Text(SessionText.tr("Restore \(Set(backup.files.map(\.id)).count) sessions to their original locations. Existing sessions are preserved.",
                                "将 \(Set(backup.files.map(\.id)).count) 个会话恢复至原始位置，保留现有会话。"))
        }
    }
}
