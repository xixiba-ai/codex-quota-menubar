import CryptoKit
import Darwin
import Foundation
import SQLite3

struct CodexSessionBackup: Sendable {
    struct Locations: Codable, Equatable, Sendable {
        let home: URL
        let sqlite: URL
        let logs: URL
    }

    struct Selection: Sendable {
        let id: String
        let title: String
    }

    struct Archive: Codable, Identifiable, Sendable {
        let id: UUID
        let createdAt: Date
        let titles: [String]
        let locations: Locations
        let rootIDs: [String]
        let files: [Rollout]
        let databases: [Database]
        let organization: [String: CodexSessionOrganization]
        let checksums: [String: String]
    }

    struct Rollout: Codable, Hashable, Sendable {
        let id: String
        let path: String
        let parentID: String?
        let size: Int
        let modified: Date
        let inode: Int
    }

    struct Database: Codable, Sendable {
        let name: String
        let logsDirectory: Bool
        let tables: [String]
    }

    enum Failure: LocalizedError {
        case invalidStore
        case missingRollout(String)
        case unsafePath(String)
        case changed
        case conflict(String)
        case sqlite(String)

        var errorDescription: String? {
            switch self {
            case .invalidStore:
                return SessionText.tr("Codex did not report a supported local session store.", "Codex 未报告受支持的本地会话存储。")
            case .missingRollout(let id):
                return SessionText.tr("The original history for session \(id) is missing.", "缺少会话 \(id) 的原始记录。")
            case .unsafePath(let path):
                return SessionText.tr("Cannot safely use the session data at \(path).", "无法安全使用位于 \(path) 的会话数据。")
            case .changed:
                return SessionText.tr("The session tree changed during backup. Close the affected sessions and try again.", "备份期间会话树发生变化。请关闭相关会话后重试。")
            case .conflict(let path):
                return SessionText.tr("Existing session data differs from the backup at \(path).", "现有会话数据与 \(path) 的备份不同。")
            case .sqlite(let reason):
                return SessionText.tr("Unable to preserve Codex session state. \(reason)", "无法保存 Codex 会话状态。\(reason)")
            }
        }
    }

    let directory: URL
    private let manifest = "manifest.json"
    private let indexName = "session_index.jsonl"
    private let stateName = "session-state.sqlite"

    func location(of archive: Archive) -> URL {
        directory.appendingPathComponent(archive.id.uuidString, isDirectory: true)
    }

    func list() throws -> [Archive] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: .skipsHiddenFiles)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .map { url in
                let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: url.appendingPathComponent(manifest)))
                guard url.lastPathComponent == archive.id.uuidString else { throw Failure.invalidStore }
                return archive
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func create(selections: [Selection], locations: Locations,
                organization: [String: CodexSessionOrganization]) throws -> Archive {
        try CodexSessionStorage.createPrivateDirectory(directory)
        let id = UUID()
        let staging = directory.appendingPathComponent(".\(id.uuidString)", isDirectory: true)
        try CodexSessionStorage.createPrivateDirectory(staging)
        defer { try? FileManager.default.removeItem(at: staging) }

        let stateDBs = try databaseFiles(at: locations)
        let requested = Set(selections.map { $0.id.lowercased() })
        let tree = try inventory(requested: requested, locations: locations, databases: stateDBs)
        let ids = Set(tree.files.map(\.id))
        let storedState = try stateDBs.compactMap { source in
            try saveDatabase(source, locations: locations, staging: staging, ids: ids)
        }
        var checksums: [String: String] = [:]
        if !storedState.isEmpty {
            let storedDatabase = staging.appendingPathComponent(stateName)
            try sync(storedDatabase)
            checksums[stateName] = try checksum(storedDatabase)
        }
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("rollouts"), withIntermediateDirectories: true)
        for file in tree.files {
            let source = try rolloutURL(file.path, below: locations.home)
            let destination = try rolloutURL(file.path, below: staging.appendingPathComponent("rollouts"))
            try CodexSessionStorage.createPrivateDirectory(destination.deletingLastPathComponent())
            try FileManager.default.copyItem(at: source, to: destination)
            try sync(destination)
            checksums["rollouts/" + file.path] = try checksum(destination)
        }
        let names = try indexRecords(in: locations.home, ids: ids)
        if !names.isEmpty {
            let copiedIndex = staging.appendingPathComponent(indexName)
            try names.write(to: copiedIndex, options: .atomic)
            try sync(copiedIndex)
            checksums[indexName] = try checksum(copiedIndex)
        }
        guard try inventory(requested: requested, locations: locations, databases: stateDBs).files == tree.files else {
            throw Failure.changed
        }
        let archive = Archive(id: id, createdAt: .now, titles: selections.map(\.title), locations: locations,
                              rootIDs: tree.roots, files: tree.files, databases: storedState,
                              organization: organization.filter { ids.contains($0.key.lowercased()) }, checksums: checksums)
        let metadata = staging.appendingPathComponent(manifest)
        try CodexSessionStorage.save(archive, to: metadata)
        try sync(metadata)
        try syncDirectories(in: staging)
        let final = location(of: archive)
        try FileManager.default.moveItem(at: staging, to: final)
        do {
            try syncDirectory(directory)
        } catch {
            try? FileManager.default.removeItem(at: final)
            throw error
        }
        return archive
    }

    func verify(_ archive: Archive, beforeDeleting root: String) throws -> Set<String> {
        let databases = try databaseFiles(at: archive.locations)
        let live = try inventory(requested: [root], locations: archive.locations, databases: databases)
        guard Set(live.files).isSubset(of: Set(archive.files)) else { throw Failure.changed }
        return Set(live.files.map(\.id))
    }

    func restore(_ archive: Archive, to locations: Locations) throws {
        guard locations == archive.locations else { throw Failure.invalidStore }
        let base = location(of: archive)
        let fm = FileManager.default
        let wanted = Dictionary(grouping: archive.files, by: \.id)
        let live = Dictionary(grouping: try findRollouts(in: locations.home), by: \.id)
        let files = try archive.files.map { file in
            let source = try rolloutURL(file.path, below: base.appendingPathComponent("rollouts"))
            let destination = try rolloutURL(file.path, below: locations.home)
            guard let expected = archive.checksums["rollouts/" + file.path],
                  try checksum(source) == expected else { throw Failure.conflict(source.path) }
            let originalPaths = Set(wanted[file.id, default: []].map(\.path))
            guard live[file.id, default: []].allSatisfy({ originalPaths.contains($0.path) }) else {
                throw Failure.conflict(file.path)
            }
            if fm.fileExists(atPath: destination.path), try checksum(destination) != expected {
                throw Failure.conflict(file.path)
            }
            return (source, destination, expected)
        }
        let savedIndex = base.appendingPathComponent(indexName)
        let index: Data
        if let expected = archive.checksums[indexName] {
            guard try checksum(savedIndex) == expected else { throw Failure.conflict(savedIndex.path) }
            index = try Data(contentsOf: savedIndex)
        } else {
            index = Data()
        }
        let indexAdditions = try missingIndexRecords(index, from: locations.home, ids: Set(wanted.keys))

        // Keep the database changes in a transaction while making the rollout files visible.
        let transaction = try prepareDatabaseRestore(archive, base: base)
        var installed: [(URL, String)] = []
        do {
            for (source, destination, expected) in files {
                if fm.fileExists(atPath: destination.path) {
                    guard try checksum(destination) == expected else { throw Failure.conflict(destination.path) }
                    continue
                }
                let folder = destination.deletingLastPathComponent()
                try CodexSessionStorage.createPrivateDirectory(folder)
                let temp = folder.appendingPathComponent(".\(UUID().uuidString)")
                defer { try? fm.removeItem(at: temp) }
                try fm.copyItem(at: source, to: temp)
                try sync(temp)
                try fm.linkItem(at: temp, to: destination)
                installed.append((destination, expected))
                try syncDirectory(folder)
            }
            try transaction?.execute("COMMIT")
        } catch {
            for (file, expected) in installed where (try? checksum(file)) == expected {
                try? fm.removeItem(at: file)
            }
            throw error
        }
        try appendIndexRecords(indexAdditions, to: locations.home)
    }

    private func inventory(requested: Set<String>, locations: Locations,
                           databases: [Database]) throws -> (roots: [String], files: [Rollout]) {
        guard !requested.isEmpty, requested.allSatisfy({ UUID(uuidString: $0) != nil }),
              let state = databases.first(where: { $0.name.hasPrefix("state_") }) else { throw Failure.invalidStore }
        let database = try Connection(databaseURL(state, locations: locations), readOnly: true)
        var children: [String: Set<String>] = [:]
        if try database.tables().contains("thread_spawn_edges") {
            try database.read("SELECT lower(parent_thread_id), lower(child_thread_id) FROM thread_spawn_edges") { row in
                if let parent = row[0], let child = row[1] {
                    children[parent, default: []].insert(child)
                }
            }
        }
        let allRollouts = try findRollouts(in: locations.home)
        for file in allRollouts {
            if let parent = file.parentID { children[parent, default: []].insert(file.id) }
        }
        func descendants(of roots: Set<String>) -> Set<String> {
            var visited = roots
            var pending = Array(roots)
            while let parent = pending.popLast() {
                for child in children[parent] ?? [] where visited.insert(child).inserted { pending.append(child) }
            }
            return visited
        }
        let ids = descendants(of: requested)
        let files = allRollouts.filter { ids.contains($0.id) }
        if let missing = ids.subtracting(files.map(\.id)).sorted().first { throw Failure.missingRollout(missing) }
        // Codex cascades using persisted spawn edges. Use the persisted graph to skip redundant root RPCs.
        var coveredByParent = Set<String>()
        if try database.tables().contains("thread_spawn_edges") {
            children.removeAll()
            try database.read("SELECT lower(parent_thread_id), lower(child_thread_id) FROM thread_spawn_edges") { row in
                if let parent = row[0], let child = row[1] {
                    children[parent, default: []].insert(child)
                }
            }
            for root in requested { coveredByParent.formUnion(descendants(of: [root]).subtracting([root])) }
        }
        let roots = requested.subtracting(coveredByParent)
        guard !roots.isEmpty else { throw Failure.invalidStore }
        return (roots.sorted(), files)
    }

    private func findRollouts(in home: URL) throws -> [Rollout] {
        let fm = FileManager.default
        var files: [Rollout] = []
        for name in ["sessions", "archived_sessions"] {
            let folder = home.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: folder.path) else { continue }
            guard folder.resolvingSymlinksInPath().path == folder.path else { throw Failure.unsafePath(folder.path) }
            var scanError: Error?
            guard let entries = fm.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
                                               errorHandler: { _, error in scanError = error; return false }) else {
                throw Failure.unsafePath(folder.path)
            }
            for case let url as URL in entries {
                let type = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                if type.isSymbolicLink == true { throw Failure.unsafePath(url.path) }
                guard type.isRegularFile == true, url.lastPathComponent.hasPrefix("rollout-"),
                      url.pathExtension == "jsonl" else { continue }
                let nameID = String(url.deletingPathExtension().lastPathComponent.suffix(36)).lowercased()
                guard UUID(uuidString: nameID) != nil else { continue }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var first = Data()
                while first.count < 1_048_576, let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty {
                    first.append(contentsOf: chunk.prefix { $0 != 10 })
                    if chunk.contains(10) { break }
                }
                guard let line = try? JSONSerialization.jsonObject(with: first) as? [String: Any],
                      line["type"] as? String == "session_meta",
                      let payload = line["payload"] as? [String: Any],
                      (payload["id"] as? String)?.lowercased() == nameID else {
                    // An unfinished rollout cannot establish whether it belongs to the selected tree.
                    throw Failure.unsafePath(url.path)
                }
                let source = payload["source"] as? [String: Any]
                let subagent = (source?["subagent"] ?? source?["subAgent"] ?? source?["sub_agent"]) as? [String: Any]
                let spawn = subagent?["thread_spawn"] as? [String: Any]
                let parent = (spawn?["parent_thread_id"] ?? payload["parent_thread_id"]) as? String
                let attributes = try fm.attributesOfItem(atPath: url.path)
                guard let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date,
                      let inode = attributes[.systemFileNumber] as? Int else { throw Failure.unsafePath(url.path) }
                let resolved = url.resolvingSymlinksInPath().path
                let prefix = home.resolvingSymlinksInPath().path + "/"
                guard resolved.hasPrefix(prefix) else { throw Failure.unsafePath(url.path) }
                files.append(Rollout(id: nameID, path: String(resolved.dropFirst(prefix.count)),
                                     parentID: parent?.lowercased(), size: size, modified: modified, inode: inode))
            }
            if let scanError { throw scanError }
        }
        return files.sorted { $0.path < $1.path }
    }

    private func rolloutURL(_ relative: String, below base: URL) throws -> URL {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count > 1, components[0] == "sessions" || components[0] == "archived_sessions",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              relative.hasSuffix(".jsonl") else { throw Failure.unsafePath(relative) }
        var url = base
        for component in components {
            url.appendPathComponent(String(component))
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw Failure.unsafePath(relative)
            }
        }
        return url
    }

    private func databaseFiles(at locations: Locations) throws -> [Database] {
        var files: [Database] = []
        for (root, prefixes, logs) in [(locations.sqlite, ["state", "goals", "memories", "queue", "thread_history"], false),
                                       (locations.logs, ["logs"], true)] {
            let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for prefix in prefixes {
                let matches = entries.compactMap { url -> (URL, Int)? in
                    let filename = url.deletingPathExtension().lastPathComponent
                    guard url.pathExtension == "sqlite", filename.hasPrefix(prefix + "_"),
                          let version = Int(filename.dropFirst(prefix.count + 1)), version > 0 else { return nil }
                    return (url, version)
                }
                if let url = matches.max(by: { $0.1 < $1.1 })?.0 {
                    files.append(Database(name: url.lastPathComponent, logsDirectory: logs, tables: []))
                }
            }
        }
        return files
    }

    private func databaseURL(_ database: Database, locations: Locations) throws -> URL {
        guard database.name.range(of: #"^(state|goals|memories|queue|thread_history|logs)_[0-9]+\.sqlite$"#,
                                  options: .regularExpression) != nil else { throw Failure.invalidStore }
        let root = database.logsDirectory ? locations.logs : locations.sqlite
        let url = root.appendingPathComponent(database.name)
        guard url.path == url.resolvingSymlinksInPath().path, FileManager.default.fileExists(atPath: url.path) else {
            throw Failure.unsafePath(url.path)
        }
        return url
    }

    private func saveDatabase(_ info: Database, locations: Locations, staging: URL, ids: Set<String>) throws -> Database? {
        let source = try databaseURL(info, locations: locations)
        let db = try Connection(staging.appendingPathComponent(stateName), readOnly: false)
        try db.execute("ATTACH DATABASE \(Connection.literal(source.path)) AS live")
        try db.execute("BEGIN")
        let identifiers = ids.map(Connection.literal).joined(separator: ",")
        let tables = try db.tables(in: "live")
        var stored: [String] = []
        // Keep related rows together, including project and section references needed by the threads table.
        for table in tables {
            let columns = try db.columns(table, in: "live")
            let name = Connection.quote(table)
            let predicate: String
            switch table {
            case "threads":
                predicate = "lower(id) IN (\(identifiers))"
            case "thread_sections" where tables.contains("threads"):
                guard try db.columns("threads", in: "live").contains("thread_section_id") else { continue }
                predicate = "id IN (SELECT thread_section_id FROM live.threads WHERE lower(id) IN (\(identifiers)))"
            case "projects", "project_roots":
                guard tables.contains("threads"), try db.columns("threads", in: "live").contains("project_id") else { continue }
                let key = table == "projects" ? "id" : "project_id"
                predicate = "\(key) IN (SELECT project_id FROM live.threads WHERE lower(id) IN (\(identifiers)))"
            default:
                let keys = ["thread_id", "parent_thread_id", "child_thread_id", "session_id", "assigned_thread_id"]
                    .filter(columns.contains)
                guard !keys.isEmpty else { continue }
                predicate = keys.map { "lower(\(Connection.quote($0))) IN (\(identifiers))" }.joined(separator: " OR ")
            }
            let target = Connection.quote(info.name + ":" + table)
            try db.execute("CREATE TABLE \(target) AS SELECT * FROM live.\(name) WHERE \(predicate)")
            stored.append(table)
        }
        try db.execute("COMMIT")
        return stored.isEmpty ? nil : Database(name: info.name, logsDirectory: info.logsDirectory, tables: stored)
    }

    private func prepareDatabaseRestore(_ archive: Archive, base: URL) throws -> Connection? {
        guard !archive.databases.isEmpty else { return nil }
        let db = try Connection(nil, readOnly: false)
        let backup = base.appendingPathComponent(stateName)
        guard let expected = archive.checksums[stateName], try checksum(backup) == expected else {
            throw Failure.conflict(backup.path)
        }
        try db.execute("ATTACH DATABASE \(Connection.literal(backup.path)) AS snapshot")
        for (index, info) in archive.databases.enumerated() {
            let live = try databaseURL(info, locations: archive.locations)
            try db.execute("ATTACH DATABASE \(Connection.literal(live.path)) AS live\(index)")
        }
        try db.execute("PRAGMA foreign_keys = ON")
        try db.execute("BEGIN IMMEDIATE")
        try db.execute("PRAGMA defer_foreign_keys = ON")
        for (index, info) in archive.databases.enumerated() {
            let schema = "live\(index)"
            let available = try db.tables(in: schema)
            for table in info.tables {
                let from = info.name + ":" + table
                let quotedFrom = Connection.quote(from)
                let columns = try db.columns(from, in: "snapshot")
                guard available.contains(table), !columns.isEmpty,
                      Set(columns).isSubset(of: Set(try db.columns(table, in: schema))) else {
                    throw Failure.sqlite(info.name + " / " + table)
                }
                let quoted = Connection.quote(table)
                let fields = columns.map(Connection.quote).joined(separator: ",")
                try db.execute("""
                    INSERT INTO \(schema).\(quoted) (\(fields))
                    SELECT \(fields) FROM snapshot.\(quotedFrom) WHERE true ON CONFLICT DO NOTHING
                    """)
            }
        }
        return db
    }

    private func indexRecords(in home: URL, ids: Set<String>) throws -> Data {
        let url = home.appendingPathComponent(indexName)
        guard FileManager.default.fileExists(atPath: url.path) else { return Data() }
        guard url.path == url.resolvingSymlinksInPath().path else { throw Failure.unsafePath(url.path) }
        var result = Data()
        for line in try Data(contentsOf: url).split(separator: 10) {
            guard let row = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = row["id"] as? String else { throw Failure.unsafePath(url.path) }
            if ids.contains(id.lowercased()) { result.append(contentsOf: line); result.append(10) }
        }
        return result
    }

    private func missingIndexRecords(_ data: Data, from home: URL, ids: Set<String>) throws -> Data {
        guard !data.isEmpty else { return Data() }
        let existing = try indexRecords(in: home, ids: ids)
        let existingIDs = try Set(existing.split(separator: 10).compactMap { line in
            ((try JSONSerialization.jsonObject(with: line) as? [String: Any])?["id"] as? String)?.lowercased()
        })
        var additions = Data()
        for line in data.split(separator: 10) {
            let row = try JSONSerialization.jsonObject(with: line) as? [String: Any]
            if let id = (row?["id"] as? String)?.lowercased(), !existingIDs.contains(id), ids.contains(id) {
                additions.append(contentsOf: line)
                additions.append(10)
            }
        }
        return additions
    }

    private func appendIndexRecords(_ additions: Data, to home: URL) throws {
        guard !additions.isEmpty else { return }
        let url = home.appendingPathComponent(indexName)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: additions)
        try handle.synchronize()
    }

    private func checksum(_ file: URL) throws -> String {
        guard file.path == file.resolvingSymlinksInPath().path,
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure.unsafePath(file.path)
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty { digest.update(data: bytes) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func syncDirectories(in root: URL) throws {
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        for entry in entries where try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            try syncDirectories(in: entry)
        }
        try syncDirectory(root)
    }

    private func syncDirectory(_ folder: URL) throws {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func sync(_ file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.synchronize()
    }
}

private final class Connection {
    private var database: OpaquePointer?

    init(_ url: URL?, readOnly: Bool) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let code = sqlite3_open_v2(url?.path ?? ":memory:", &database, flags, nil)
        guard code == SQLITE_OK else {
            let error = failure()
            sqlite3_close(database)
            throw error
        }
        sqlite3_busy_timeout(database, 2_000)
    }

    deinit { sqlite3_close(database) }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    func read(_ sql: String, row: ([String?]) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let data = (0..<sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) }
            }
            try row(data)
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw failure() }
    }

    func tables(in schema: String = "main") throws -> [String] {
        var names: [String] = []
        try read("SELECT name FROM \(schema).sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
            if let name = $0[0] { names.append(name) }
        }
        return names
    }

    func columns(_ table: String, in schema: String = "main") throws -> [String] {
        var names: [String] = []
        try read("PRAGMA \(schema).table_info(\(Self.quote(table)))") {
            if let name = $0[1] { names.append(name) }
        }
        return names
    }

    private func failure() -> CodexSessionBackup.Failure {
        .sqlite(String(cString: sqlite3_errmsg(database)))
    }

    static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func literal(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}
