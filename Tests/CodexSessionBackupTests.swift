import Foundation
import SQLite3
import XCTest
@testable import Codex_Quota

final class CodexSessionBackupTests: XCTestCase {
    private let parent = "00000000-0000-4000-8000-000000000010"
    private let child = "00000000-0000-4000-8000-000000000011"
    private let grandchild = "00000000-0000-4000-8000-000000000012"
    private let unrelated = "00000000-0000-4000-8000-000000000013"

    func testRecoveryRestoresTreeAndSessionStateWithoutReplacingOtherSessions() throws {
        try withFixture { home, locations, storage in
            let main = try self.rollout(self.parent, in: home)
            let derived = try self.rollout(self.child, in: home, archived: true)
            let nested = try self.rollout(self.grandchild, in: home, parent: self.child)
            let other = try self.rollout(self.unrelated, in: home)
            let originals = try [main, derived, nested, other].map { try Data(contentsOf: $0) }
            let db = locations.sqlite.appendingPathComponent("state_5.sqlite")
            try self.execute(db, """
                INSERT INTO thread_spawn_edges VALUES ('\(self.parent)', '\(self.child)');
                INSERT INTO threads VALUES ('\(self.parent)', '\(main.path)', 'Pinned title');
                INSERT INTO threads VALUES ('\(self.child)', '\(derived.path)', 'Child');
                INSERT INTO threads VALUES ('\(self.grandchild)', '\(nested.path)', 'Nested');
                INSERT INTO threads VALUES ('\(self.unrelated)', '\(other.path)', 'Keep me');
                INSERT INTO thread_dynamic_tools VALUES ('\(self.parent)', 'Existing tool');
                """)
            let index = home.appendingPathComponent("session_index.jsonl")
            let name = Data("{\"id\":\"\(self.parent)\",\"thread_name\":\"Pinned title\"}\n".utf8)
            try name.write(to: index)
            let goals = locations.sqlite.appendingPathComponent("goals_1.sqlite")
            try self.execute(goals, """
                CREATE TABLE thread_goals(thread_id TEXT PRIMARY KEY, objective TEXT);
                INSERT INTO thread_goals VALUES ('\(self.child)', 'Original goal');
                """)
            let organization = CodexSessionOrganization(favorite: true, tags: ["Release"])
            let archive = try storage.create(selections: [.init(id: self.parent, title: "Pinned title"),
                                                          .init(id: self.child, title: "Child")],
                                             locations: locations, organization: [self.parent: organization])
            XCTAssertEqual(Set(archive.files.map(\.id)), [self.parent, self.child, self.grandchild])
            XCTAssertEqual(archive.rootIDs, [self.parent])
            XCTAssertEqual(archive.organization[self.parent], organization)
            XCTAssertEqual(try storage.list().map(\.id), [archive.id])
            for file in [main, derived, nested, index] {
                try FileManager.default.removeItem(at: file)
            }
            try self.execute(db, """
                DELETE FROM thread_dynamic_tools;
                DELETE FROM thread_spawn_edges;
                DELETE FROM threads WHERE id != '\(self.unrelated)';
                UPDATE threads SET name = 'Live change' WHERE id = '\(self.unrelated)';
                """)
            try self.execute(goals, "DELETE FROM thread_goals;")
            try storage.restore(archive, to: locations)
            XCTAssertEqual(try [main, derived, nested, other].map { try Data(contentsOf: $0) }, originals)
            XCTAssertEqual(try Data(contentsOf: index), name)
            XCTAssertEqual(try self.scalar(db, "SELECT name FROM threads WHERE id = '\(self.parent)'"), "Pinned title")
            XCTAssertEqual(try self.scalar(db, "SELECT name FROM threads WHERE id = '\(self.unrelated)'"), "Live change")
            XCTAssertEqual(try self.scalar(db, "SELECT name FROM thread_dynamic_tools"), "Existing tool")
            XCTAssertEqual(try self.scalar(goals, "SELECT objective FROM thread_goals"), "Original goal")
            XCTAssertEqual(try self.scalar(db, "SELECT child_thread_id FROM thread_spawn_edges"), self.child)
            try storage.restore(archive, to: locations)
            XCTAssertEqual(try Data(contentsOf: index), name)
        }
    }

    func testMissingChildPreventsCommittingAnyBackupInBatch() throws {
        try withFixture { home, locations, storage in
            _ = try self.rollout(self.parent, in: home)
            _ = try self.rollout(self.unrelated, in: home)
            let db = locations.sqlite.appendingPathComponent("state_5.sqlite")
            try self.execute(db, "INSERT INTO thread_spawn_edges VALUES ('\(self.parent)', '\(self.child)')")
            XCTAssertThrowsError(try storage.create(selections: [.init(id: self.unrelated, title: "First"),
                                                                 .init(id: self.parent, title: "Broken tree")],
                                                    locations: locations, organization: [:])) {
                guard case CodexSessionBackup.Failure.missingRollout(self.child) = $0 else {
                    return XCTFail("Expected failure for missing child, got \($0)")
                }
            }
            XCTAssertTrue(try storage.list().isEmpty)
        }
    }

    func testRejectsChangedTreeAndCorruptedFilesBeforeRecovery() throws {
        try withFixture { home, locations, storage in
            let main = try self.rollout(self.parent, in: home)
            let archive = try storage.create(selections: [.init(id: self.parent, title: "Parent")],
                                             locations: locations, organization: [:])
            XCTAssertEqual(try storage.verify(archive, beforeDeleting: self.parent), [self.parent])
            _ = try self.rollout(self.child, in: home, parent: self.parent)
            XCTAssertThrowsError(try storage.verify(archive, beforeDeleting: self.parent))
            let copied = try XCTUnwrap(archive.files.first)
            let payload = storage.location(of: archive).appendingPathComponent("rollouts/" + copied.path)
            let bytes = try Data(contentsOf: payload)
            try Data(repeating: 0, count: bytes.count).write(to: payload)
            try FileManager.default.removeItem(at: main)
            XCTAssertThrowsError(try storage.restore(archive, to: locations))
            XCTAssertFalse(FileManager.default.fileExists(atPath: main.path))
        }
    }

    func testRecoveryRejectsMovedSessionAndRollsBackWhenDatabaseIsIncompatible() throws {
        try withFixture { home, locations, storage in
            let main = try self.rollout(self.parent, in: home)
            let archive = try storage.create(selections: [.init(id: self.parent, title: "Parent")],
                                             locations: locations, organization: [:])
            try FileManager.default.removeItem(at: main)
            let moved = try self.rollout(self.parent, in: home, archived: true)
            XCTAssertThrowsError(try storage.restore(archive, to: locations))
            XCTAssertFalse(FileManager.default.fileExists(atPath: main.path))
            try FileManager.default.removeItem(at: moved)
            try self.execute(locations.sqlite.appendingPathComponent("state_5.sqlite"), "DROP TABLE threads;")
            XCTAssertThrowsError(try storage.restore(archive, to: locations))
            XCTAssertFalse(FileManager.default.fileExists(atPath: main.path))
        }
    }

    func testTagNormalization() {
        XCTAssertEqual(CodexSessionOrganization.normalizedTags([" Work ", "work", "中文", "  ", "Review"]),
                       ["Work", "中文", "Review"])
    }

    private func withFixture(_ run: (URL, CodexSessionBackup.Locations, CodexSessionBackup) throws -> Void) throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: fixture) }
        let home = fixture.appendingPathComponent("codex")
        let sqlite = fixture.appendingPathComponent("sqlite")
        let logs = fixture.appendingPathComponent("logs")
        for url in [home, sqlite, logs] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try execute(sqlite.appendingPathComponent("state_5.sqlite"), """
            CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT, name TEXT);
            CREATE TABLE thread_spawn_edges(parent_thread_id TEXT, child_thread_id TEXT PRIMARY KEY);
            CREATE TABLE thread_dynamic_tools(thread_id TEXT PRIMARY KEY REFERENCES threads(id), name TEXT);
            """)
        try run(home, .init(home: home, sqlite: sqlite, logs: logs),
                .init(directory: fixture.appendingPathComponent("backups")))
    }

    private func rollout(_ id: String, in home: URL, parent: String? = nil, archived: Bool = false) throws -> URL {
        let folder = home.appendingPathComponent(archived ? "archived_sessions" : "sessions/2026/01/01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2026-01-01T01-00-00-\(id).jsonl")
        let source: Any = parent.map { ["subagent": ["thread_spawn": ["parent_thread_id": $0]]] } as Any? ?? "cli"
        let metadata: [String: Any] = ["type": "session_meta", "payload": ["id": id, "source": source]]
        let data = try JSONSerialization.data(withJSONObject: metadata)
        try (data + Data("\n{\"type\":\"test\",\"payload\":\"full history\"}\n".utf8)).write(to: file)
        return file
    }

    private func execute(_ url: URL, _ sql: String) throws {
        try withDatabase(url) { db in
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }
    }

    private func scalar(_ url: URL, _ sql: String) throws -> String? {
        try withDatabase(url) { db in
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
            return String(cString: text)
        }
    }

    private func withDatabase<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        return try body(handle)
    }
}
