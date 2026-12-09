import Foundation
import SQLite3
import Testing
@testable import TextFlash

@Suite struct DatabaseFailureTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func execute(_ path: String, _ sql: String) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var error: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &error)
        if result != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "SQLite error"
            sqlite3_free(error)
            throw NSError(domain: "SQLite", code: Int(result), userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func scalar(_ path: String, _ sql: String) throws -> String {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        return String(cString: sqlite3_column_text(statement, 0))
    }

    @Test func migrationAvoidsExistingGeneratedNameAndCommitsVersionTogether() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("migration.db").path
        try execute(path, """
            CREATE TABLE groups (id TEXT PRIMARY KEY, name TEXT NOT NULL, sort_order INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE snippets (id TEXT PRIMARY KEY, group_id TEXT NOT NULL, abbreviation TEXT NOT NULL, expanded_text TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', sort_order INTEGER NOT NULL DEFAULT 0);
            INSERT INTO snippets (id, group_id, abbreviation, expanded_text) VALUES
              ('1', 'g', 'a', 'one'), ('2', 'g', 'a', 'two'),
              ('3', 'g', '__textflash_migration_duplicate_2_a', 'existing');
            PRAGMA user_version = 0;
        """)

        let database = DatabaseManager(testDatabasePath: path)
        #expect(database.initializationError == nil)
        #expect(try scalar(path, "SELECT count(DISTINCT abbreviation) FROM snippets;") == "3")
        #expect(try scalar(path, "PRAGMA user_version;") == "2")
        #expect(try scalar(path, "SELECT abbreviation FROM snippets WHERE id='3';") == "__textflash_migration_duplicate_2_a")
    }

    @Test func failedMigrationRollsBackVersionBlocksWritesAndCanRetry() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("failure.db").path
        try execute(path, """
            CREATE TABLE groups (id TEXT PRIMARY KEY, name TEXT NOT NULL, sort_order INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE snippets (id TEXT PRIMARY KEY, group_id TEXT NOT NULL, abbreviation TEXT NOT NULL, expanded_text TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', sort_order INTEGER NOT NULL DEFAULT 0);
            INSERT INTO snippets (id, group_id, abbreviation, expanded_text) VALUES ('1', 'g', 'a', 'one'), ('2', 'g', 'a', 'two');
            CREATE TRIGGER stop_migration BEFORE UPDATE OF abbreviation ON snippets BEGIN SELECT RAISE(ABORT, 'injected migration failure'); END;
            PRAGMA user_version = 0;
        """)
        let failed = DatabaseManager(testDatabasePath: path)
        #expect(failed.initializationError != nil)
        #expect(try scalar(path, "PRAGMA user_version;") == "0")
        #expect(!failed.insertGroup(id: UUID(), name: "must-not-write", sortOrder: 0))
        #expect(try scalar(path, "SELECT count(*) FROM groups;") == "0")

        try execute(path, "DROP TRIGGER stop_migration;")
        let retried = DatabaseManager(testDatabasePath: path)
        #expect(retried.initializationError == nil)
        #expect(try scalar(path, "PRAGMA user_version;") == "2")
    }

    @Test func readFailureCreatesNoBackupAndDoesNotPrune() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("read.db").path
        let backups = directory.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let database = DatabaseManager(testDatabasePath: path)
        try execute(path, "DROP TABLE groups;")
        for index in 0...SnippetBackupArchiver.maxBackups {
            try Data("old".utf8).write(to: backups.appendingPathComponent("old-\(index).json"))
        }

        #expect(throws: Error.self) {
            try SnippetBackupArchiver.backupCurrentSnippets(database: database, directory: backups)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path).count == SnippetBackupArchiver.maxBackups + 1)
    }

    @Test func backupPruningPreservesUnrelatedJSON() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DatabaseManager(testDatabasePath: directory.appendingPathComponent("data.db").path)
        let backups = directory.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let unrelated = backups.appendingPathComponent("other.json")
        try Data("keep".utf8).write(to: unrelated)
        for index in 0...SnippetBackupArchiver.maxBackups {
            let file = backups.appendingPathComponent("textflash-snippets-old-\(index).json")
            try Data("old".utf8).write(to: file)
        }
        try SnippetBackupArchiver.backupCurrentSnippets(database: database, directory: backups)
        #expect(try Data(contentsOf: unrelated) == Data("keep".utf8))
        let files = try FileManager.default.contentsOfDirectory(atPath: backups.path)
        #expect(files.filter { $0.hasPrefix("textflash-snippets-") }.count == SnippetBackupArchiver.maxBackups)
    }

    @Test func validEmptyDatabaseExportsNormally() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbURL = directory.appendingPathComponent("empty.db")
        let backups = directory.appendingPathComponent("backups")
        let files = FileManager.default
        try files.createDirectory(at: backups, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        let oldBackup = backups.appendingPathComponent("textflash-snippets-old.json")
        try Data("{}".utf8).write(to: oldBackup)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: oldBackup.path)
        try Data().write(to: dbURL)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dbURL.path)

        let database = DatabaseManager(testDatabasePath: dbURL.path)
        let backup = try SnippetBackupArchiver.backupCurrentSnippets(database: database, directory: backups)
        for url in [dbURL, oldBackup, backup] {
            #expect(try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        }
        #expect(try files.attributesOfItem(atPath: backups.path)[.posixPermissions] as? Int == 0o700)
        for suffix in ["-wal", "-shm"] {
            let path = dbURL.path + suffix
            #expect(try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test @MainActor func undoSingleSnippetDeletionRestoresIdentityContentAndOrder() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DatabaseManager(testDatabasePath: directory.appendingPathComponent("undo.db").path)
        let setup = SnippetManager(database: database)
        let group = try #require(setup.groups.first?.id)
        for abbreviation in ["aa", "bb", "cc"] {
            setup.addSnippet(abbreviation: abbreviation, expandedText: "content", description: "label", toGroup: group)
        }
        let manager = SnippetManager(database: database)
        let original = try #require(manager.groups.first?.snippets)
        let removed = try #require(original.dropFirst().first)

        manager.deleteSnippet(removed, fromGroup: group)
        #expect(manager.canUndoSnippetDeletion)
        #expect(database.fetchSnippets(forGroup: group).map(\.abbreviation) == ["aa", "cc"])

        manager.undoSnippetDeletion()
        #expect(!manager.canUndoSnippetDeletion)
        #expect(database.fetchSnippets(forGroup: group).map(\.id) == original.map(\.id))
        let restored = try #require(database.fetchSnippets(forGroup: group).dropFirst().first)
        #expect(restored == removed)
    }

    @Test @MainActor func undoDeletionDoesNotOverwriteConflictOrPartiallyRestore() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("undo-failure.db").path
        let database = DatabaseManager(testDatabasePath: path)
        let manager = SnippetManager(database: database)
        let group = try #require(manager.groups.first?.id)
        manager.addSnippet(abbreviation: "aa", expandedText: "original", description: "", toGroup: group)
        manager.addSnippet(abbreviation: "bb", expandedText: "other", description: "", toGroup: group)
        let original = try #require(manager.groups.first?.snippets.first)
        manager.deleteSnippet(original, fromGroup: group)
        manager.addSnippet(abbreviation: "aa", expandedText: "new", description: "", toGroup: group)
        let conflict = try #require(manager.groups.first?.snippets.last)

        manager.undoSnippetDeletion()
        #expect(manager.operationErrorMessage == L10n.t("snippets.undo.conflict"))
        #expect(manager.canUndoSnippetDeletion)
        #expect(database.fetchSnippets(forGroup: group).first(where: { $0.abbreviation == "aa" })?.id == conflict.id)

        manager.updateSnippet(conflict, abbreviation: "cc", expandedText: "new", description: "", inGroup: group)
        try execute(path, "CREATE TRIGGER fail_reorder BEFORE UPDATE OF sort_order ON snippets BEGIN SELECT RAISE(ABORT, 'injected reorder failure'); END;")
        manager.undoSnippetDeletion()
        #expect(manager.canUndoSnippetDeletion)
        #expect(!database.fetchSnippets(forGroup: group).contains(where: { $0.id == original.id }))
        #expect(!manager.groups[0].snippets.contains(where: { $0.id == original.id }))

        try execute(path, "DROP TRIGGER fail_reorder;")
        manager.undoSnippetDeletion()
        #expect(!manager.canUndoSnippetDeletion)
        #expect(database.fetchSnippets(forGroup: group).map(\.abbreviation) == ["aa", "bb", "cc"])
    }

    @Test func openingDirectoryAsDatabaseReportsFailure() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DatabaseManager(testDatabasePath: directory.path)
        #expect(database.initializationError != nil)
        #expect(!database.insertGroup(id: UUID(), name: "must-not-write", sortOrder: 0))
    }
}
