import Combine
import Foundation

@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [CodexSession] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isOrganizing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var organization: [String: CodexSessionOrganization] = [:]
    @Published private(set) var backups: [CodexSessionBackup.Archive] = []

    private let dataSource = CodexSessionDataSource()
    private let root: URL
    private var organizationError: Error?
    private var organizationFile: URL { root.appendingPathComponent("session-organization.json") }
    var backupDirectory: URL { root.appendingPathComponent("Session Backups", isDirectory: true) }
    private var backupStorage: CodexSessionBackup { .init(directory: backupDirectory) }

    init(root: URL = CodexSessionStorage.applicationDirectory) {
        self.root = root
        loadOrganization()
    }

    func refresh() async {
        guard !isLoading, !isOrganizing else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            sessions = try await dataSource.listSessions()
            errorMessage = organizationError?.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rename(_ session: CodexSession, to name: String) async throws {
        try await dataSource.renameSession(id: session.id, name: name)
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index].name = name
        }
    }

    func stop() { dataSource.stop() }

    func setFavorite(_ favorite: Bool, for targets: [CodexSession]) {
        changeOrganization(for: targets) { $0.favorite = favorite }
    }

    func changeTags(_ tags: [String], for targets: [CodexSession], append: Bool) {
        changeOrganization(for: targets) { entry in
            entry.tags = CodexSessionOrganization.normalizedTags(append ? entry.tags + tags : tags)
        }
    }

    func removeTag(_ tag: String, from targets: [CodexSession]) {
        changeOrganization(for: targets) { entry in
            entry.tags.removeAll { $0.caseInsensitiveCompare(tag) == .orderedSame }
        }
    }

    func setArchived(_ archived: Bool, for targets: [CodexSession]) async {
        guard !isLoading, !isOrganizing else { return }
        isOrganizing = true
        defer { isOrganizing = false }
        var error: Error?
        do {
            for session in targets where session.isArchived != archived {
                try await dataSource.setArchived(archived, id: session.id)
            }
        } catch let failure {
            error = failure
        }
        await updateAfterMutation(error)
    }

    func delete(_ targets: [CodexSession]) async -> Bool {
        guard !targets.isEmpty, !isLoading, !isOrganizing else { return false }
        isOrganizing = true
        defer { isOrganizing = false }
        let backup: CodexSessionBackup.Archive
        let storage = backupStorage
        do {
            if let organizationError { throw organizationError }
            let locations = try await dataSource.backupLocations()
            let selections = targets.map { CodexSessionBackup.Selection(id: $0.id, title: $0.displayTitle) }
            let metadata = organization
            backup = try await Task.detached {
                try storage.create(selections: selections, locations: locations, organization: metadata)
            }.value
            backups.insert(backup, at: 0)
        } catch {
            errorMessage = SessionText.tr("Backup failed. No deletion was started. \(error.localizedDescription)",
                                          "备份失败，未开始删除。\(error.localizedDescription)")
            return false
        }

        do {
            var deleted = Set<String>()
            for root in backup.rootIDs {
                let affected = try await Task.detached { try storage.verify(backup, beforeDeleting: root) }.value
                try await dataSource.deleteSession(id: root)
                deleted.formUnion(affected)
            }
            sessions.removeAll { deleted.contains($0.id.lowercased()) }
            errorMessage = nil
            return true
        } catch {
            await updateAfterMutation(error)
            errorMessage = SessionText.tr("Deletion stopped. A recovery backup is available. \(error.localizedDescription)",
                                          "删除已停止，可以从备份恢复。\(error.localizedDescription)")
            return false
        }
    }

    func loadBackups() async {
        guard !isOrganizing else { return }
        let storage = backupStorage
        do {
            let entries = try await Task.detached { try storage.list() }.value
            guard !isOrganizing else { return }
            backups = entries
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func restore(_ backup: CodexSessionBackup.Archive) async -> Bool {
        guard !isLoading, !isOrganizing else { return false }
        isOrganizing = true
        defer { isOrganizing = false }
        let storage = backupStorage
        do {
            if let organizationError { throw organizationError }
            let locations = try await dataSource.backupLocations()
            try await Task.detached { try storage.restore(backup, to: locations) }.value
            let restored = organization.merging(backup.organization) { current, _ in current }
            try saveOrganization(restored)
            await updateAfterMutation(nil)
            return true
        } catch {
            await updateAfterMutation(error)
            return false
        }
    }

    private func updateAfterMutation(_ error: Error?) async {
        do {
            sessions = try await dataSource.listSessions()
            errorMessage = error?.localizedDescription
        } catch let refreshError {
            errorMessage = (error ?? refreshError).localizedDescription
        }
    }

    private func loadOrganization() {
        guard FileManager.default.fileExists(atPath: organizationFile.path) else { return }
        do {
            organization = try JSONDecoder().decode([String: CodexSessionOrganization].self,
                                                     from: Data(contentsOf: organizationFile))
        } catch {
            organizationError = error
        }
    }

    private func changeOrganization(for targets: [CodexSession], change: (inout CodexSessionOrganization) -> Void) {
        guard !isOrganizing else { return }
        do {
            if let organizationError { throw organizationError }
            var revised = organization
            for session in targets {
                var entry = revised[session.id] ?? CodexSessionOrganization()
                change(&entry)
                revised[session.id] = entry.isEmpty ? nil : entry
            }
            try saveOrganization(revised)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveOrganization(_ values: [String: CodexSessionOrganization]) throws {
        try CodexSessionStorage.createPrivateDirectory(root)
        try CodexSessionStorage.save(values, to: organizationFile)
        organization = values
    }
}
