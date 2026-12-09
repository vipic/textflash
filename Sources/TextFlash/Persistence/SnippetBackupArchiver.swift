import AppKit

/// 片段导入覆盖前的自动备份：把当前全部片段写成 JSON 快照，
/// 保留最近 `maxBackups` 份。JSON 格式与 GUI/CLI 导入完全兼容，可直接恢复。
enum SnippetBackupArchiver {
    static let maxBackups = 20

    /// ~/Library/Application Support/TextFlash/Backups
    static var backupsDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("TextFlash/Backups", isDirectory: true)
    }

    @MainActor static func openDirectory() throws {
        guard let directory = backupsDirectory else { throw CocoaError(.fileNoSuchFile) }
        try prepareDirectory(directory)
        guard NSWorkspace.shared.open(directory) else { throw CocoaError(.fileReadUnknown) }
    }

    /// 将当前数据库中的全部片段备份为 JSON 快照并清理旧备份。
    /// 返回写入的快照 URL。
    @discardableResult
    static func backupCurrentSnippets(
        database: DatabaseManager = .shared,
        directory requestedDirectory: URL? = backupsDirectory
    ) throws -> URL {
        guard let directory = requestedDirectory else {
            throw SnippetImportExportError.databaseWriteFailed
        }
        let fileManager = FileManager.default
        try prepareDirectory(directory)

        guard database.initializationError == nil else {
            throw SnippetImportExportError.databaseWriteFailed
        }
        let groups = database.fetchAllGroups()
        guard database.lastReadError == nil else {
            throw SnippetImportExportError.databaseWriteFailed
        }
        let data = try SnippetBackup.encode(groups: groups)

        let id = UUID().uuidString
        let url = directory.appendingPathComponent("textflash-snippets-\(Self.timestamp())-\(id).json")
        let staging = directory.appendingPathComponent(".\(id).tmp")
        let handle = try PrivateStorage.createFile(staging)
        defer { try? fileManager.removeItem(at: staging) }
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try fileManager.moveItem(at: staging, to: url)
        prune(in: directory)
        return url
    }

    private static func prepareDirectory(_ directory: URL) throws {
        try PrivateStorage.ensureDirectory(directory)
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.pathExtension == "json" && url.lastPathComponent.hasPrefix("textflash-snippets-") {
            try PrivateStorage.ensureFile(url)
        }
    }

    /// 删除最旧的备份，只保留最近 `maxBackups` 份
    private static func prune(in directory: URL) {
        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let sorted = contents
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("textflash-snippets-") }
            .sorted { lhs, rhs in
                let lhsDate = try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let rhsDate = try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                return (lhsDate ?? .distantPast) > (rhsDate ?? .distantPast)
            }

        if sorted.count > maxBackups {
            for url in sorted.dropFirst(maxBackups) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
