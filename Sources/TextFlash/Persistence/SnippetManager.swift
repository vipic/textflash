import Foundation
import Combine

// MARK: - 通知名称

extension Notification.Name {
    /// 片段数据变更时广播，后端引擎监听此通知以重载匹配表
    static let textFlashSnippetsDidChange = Notification.Name("TextFlashSnippetsDidChange")
}

// MARK: - SnippetManager

/// 片段管理器的 ViewModel — 负责分组/片段的 CRUD，持久化到 SQLite，以及通知后端引擎
@MainActor
final class SnippetManager: ObservableObject {

    struct SnippetListItem: Identifiable, Hashable {
        let groupID: UUID
        let groupName: String
        let snippet: Snippet

        var id: UUID { snippet.id }
    }

    private struct DeletedSnippet {
        let snippet: Snippet
        let groupID: UUID
        let index: Int
    }

    // MARK: 发布属性

    @Published var groups: [SnippetGroup] = []
    @Published var selectedGroupID: UUID? {
        didSet {
            if selectedGroupID != oldValue {
                selectedSnippetID = nil
            }
        }
    }
    @Published var selectedSnippetID: UUID?
    @Published var operationErrorMessage: String?
    @Published private var lastDeletion: DeletedSnippet?

    var canUndoSnippetDeletion: Bool { lastDeletion != nil }

    // MARK: 搜索

    @Published var searchQuery: String = ""

    /// 当前分组中匹配搜索的片段
    var filteredSnippets: [Snippet] {
        filteredSnippetItems.map(\.snippet)
    }

    var selectedSnippetItems: [SnippetListItem] {
        if let selectedGroupID,
           let group = groups.first(where: { $0.id == selectedGroupID }) {
            return group.snippets.map { SnippetListItem(groupID: group.id, groupName: group.name, snippet: $0) }
        }

        return groups.flatMap { group in
            group.snippets.map { SnippetListItem(groupID: group.id, groupName: group.name, snippet: $0) }
        }
    }

    var filteredSnippetItems: [SnippetListItem] {
        let items = selectedSnippetItems
        let q = searchQuery.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter { item in
            let snippet = item.snippet
            return snippet.abbreviation.localizedCaseInsensitiveContains(q) ||
            snippet.description.localizedCaseInsensitiveContains(q) ||
            snippet.expandedText.localizedCaseInsensitiveContains(q) ||
            item.groupName.localizedCaseInsensitiveContains(q)
        }
    }

    var allSnippetsCount: Int {
        groups.reduce(0) { $0 + $1.snippets.count }
    }

    // MARK: 编辑状态（由 View 驱动）

    @Published var editMode: EditMode = .inactive {
        didSet {
            switch editMode {
            case .new(let groupID):
                editingSnippet = Snippet()
                editingGroupID = groupID
            case .existing(let snippet):
                editingSnippet = snippet
                editingGroupID = groupID(containing: snippet.id)
            case .inactive:
                editingSnippet = nil
                editingGroupID = nil
            }
        }
    }
    @Published var editingSnippet: Snippet?
    @Published var editingGroupID: UUID?

    enum EditMode: Equatable {
        case inactive
        case new(inGroup: UUID)
        case existing(Snippet)
    }

    enum OperationError: LocalizedError {
        case databaseWriteFailed

        var errorDescription: String? {
            switch self {
            case .databaseWriteFailed:
                return L10n.t("db.write")
            }
        }
    }

    // MARK: 计算属性

    var selectedGroup: SnippetGroup? {
        groups.first { $0.id == selectedGroupID }
    }

    var selectedGroupSnippets: [Snippet] {
        selectedGroup?.snippets ?? []
    }

    // MARK: 持久化

    private let db: DatabaseManager

    init(database: DatabaseManager = .shared) {
        db = database
        if let initializationError = db.initializationError {
            operationErrorMessage = L10n.f("db.init", initializationError)
            return
        }

        reload()
        if db.lastReadError != nil { operationErrorMessage = L10n.f("db.init", db.lastReadError ?? ""); return }
        if groups.isEmpty {
            createDefaultGroup()
        }
    }

    // MARK: - 分组操作

    func addGroup(name: String) {
        let group = SnippetGroup(name: name)
        let sortOrder = groups.count
        guard db.insertGroup(id: group.id, name: name, sortOrder: sortOrder) else {
            reportDatabaseWriteFailure()
            return
        }
        groups.append(group)
        selectedGroupID = group.id
        notify()
    }

    func renameGroup(_ group: SnippetGroup, to name: String) {
        guard let idx = groups.firstIndex(where: { $0.id == group.id }) else { return }
        guard db.updateGroupName(id: group.id, name: name) else {
            reportDatabaseWriteFailure()
            return
        }
        groups[idx].name = name
        notify()
    }

    func deleteGroup(_ group: SnippetGroup) {
        guard db.deleteGroup(id: group.id) else {
            reportDatabaseWriteFailure()
            return
        }
        groups.removeAll { $0.id == group.id }
        if lastDeletion?.groupID == group.id { lastDeletion = nil }
        if selectedGroupID == group.id {
            selectedGroupID = nil
        }
        notify()
    }

    func moveGroup(from source: IndexSet, to destination: Int) {
        var reordered = groups
        reordered.move(fromOffsets: source, toOffset: destination)
        let orders = reordered.enumerated().map { ($0.element.id, $0.offset) }
        guard db.updateGroupSortOrders(orders) else {
            reportDatabaseWriteFailure()
            return
        }
        groups = reordered
        notify()
    }

    // MARK: - 片段操作

    func addSnippet(abbreviation: String, expandedText: String, description: String, toGroup groupID: UUID) {
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let snippet = Snippet(
            abbreviation: abbreviation,
            expandedText: expandedText,
            description: description,
            updatedAt: Date()
        )
        let sortOrder = groups[idx].snippets.count
        guard db.insertSnippet(
            id: snippet.id,
            groupID: groupID,
            abbreviation: abbreviation,
            expandedText: expandedText,
            description: description,
            sortOrder: sortOrder
        ) else {
            reportDatabaseWriteFailure()
            return
        }
        groups[idx].snippets.append(snippet)
        selectedSnippetID = snippet.id
        notify()
    }

    func updateSnippet(_ snippet: Snippet, abbreviation: String, expandedText: String, description: String, inGroup groupID: UUID) {
        guard !abbreviationExists(abbreviation, excluding: snippet.id) else {
            operationErrorMessage = L10n.t("edit.abbreviation.conflict")
            return
        }
        guard let target = groups.firstIndex(where: { $0.id == groupID }),
              let source = groups.firstIndex(where: { $0.snippets.contains(where: { $0.id == snippet.id }) }),
              let index = groups[source].snippets.firstIndex(where: { $0.id == snippet.id })
        else { reportDatabaseWriteFailure(); return }
        guard db.updateSnippet(id: snippet.id, abbreviation: abbreviation, expandedText: expandedText, description: description, groupID: groupID, newSortOrder: source == target ? nil : groups[target].snippets.count) else {
            reportDatabaseWriteFailure()
            return
        }
        var edited = snippet
        edited.abbreviation = abbreviation
        edited.expandedText = expandedText
        edited.description = description
        edited.updatedAt = Date()
        if source == target { groups[source].snippets[index] = edited }
        else {
            groups[source].snippets.remove(at: index)
            groups[target].snippets.append(edited)
            if selectedGroupID == groups[source].id { selectedGroupID = groupID; selectedSnippetID = edited.id }
        }
        notify()
    }

    func deleteSnippet(_ snippet: Snippet, fromGroup groupID: UUID) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }),
              let index = groups[gIdx].snippets.firstIndex(where: { $0.id == snippet.id }) else { return }
        guard db.deleteSnippet(id: snippet.id) else {
            reportDatabaseWriteFailure()
            return
        }
        let removed = groups[gIdx].snippets.remove(at: index)
        lastDeletion = DeletedSnippet(snippet: removed, groupID: groupID, index: index)
        if selectedSnippetID == snippet.id {
            selectedSnippetID = nil
        }
        notify()
    }

    func undoSnippetDeletion() {
        guard let deletion = lastDeletion,
              let groupIndex = groups.firstIndex(where: { $0.id == deletion.groupID }) else { return }
        let snippet = deletion.snippet
        guard !abbreviationExists(snippet.abbreviation) else {
            operationErrorMessage = L10n.t("snippets.undo.conflict")
            return
        }
        var restored = groups[groupIndex].snippets
        let index = min(deletion.index, restored.count)
        restored.insert(snippet, at: index)
        guard db.restoreSnippet(snippet, groupID: deletion.groupID, orderedIDs: restored.map(\.id)) else {
            reportDatabaseWriteFailure()
            return
        }
        lastDeletion = nil
        groups[groupIndex].snippets = restored
        if filteredSnippetItems.contains(where: { $0.id == snippet.id }) { selectedSnippetID = snippet.id }
        notify()
    }

    func deleteSnippets(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        guard db.deleteSnippets(ids: ids) else {
            reportDatabaseWriteFailure()
            return
        }
        for index in groups.indices { groups[index].snippets.removeAll { ids.contains($0.id) } }
        if let sel = selectedSnippetID, ids.contains(sel) {
            selectedSnippetID = nil
        }
        notify()
    }

    func moveSnippet(from source: IndexSet, to destination: Int, inGroup groupID: UUID) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        var reordered = groups[gIdx].snippets
        reordered.move(fromOffsets: source, toOffset: destination)
        let orders = reordered.enumerated().map { ($0.element.id, $0.offset) }
        guard db.updateSnippetSortOrders(orders) else {
            reportDatabaseWriteFailure()
            return
        }
        groups[gIdx].snippets = reordered
        notify()
    }

    func groupID(containing snippetID: UUID) -> UUID? {
        groups.first { group in
            group.snippets.contains { $0.id == snippetID }
        }?.id
    }

    func abbreviationExists(_ abbreviation: String, excluding excludedSnippetID: UUID? = nil) -> Bool {
        let normalized = abbreviation.trimmingCharacters(in: .whitespaces)
        guard !normalized.isEmpty else { return false }

        return groups.contains { group in
            group.snippets.contains { snippet in
                snippet.id != excludedSnippetID && snippet.abbreviation == normalized
            }
        }
    }

    func exportJSONData() throws -> Data {
        try SnippetBackup.encode(groups: groups)
    }

    func parseImportJSONData(_ data: Data) throws -> [SnippetGroup] {
        try SnippetBackupValidator.decodeImportData(data)
    }

    func replaceAllGroups(_ normalizedGroups: [SnippetGroup]) throws {
        guard db.replaceAllGroups(normalizedGroups) else {
            throw SnippetImportExportError.databaseWriteFailed
        }
        lastDeletion = nil
        groups = normalizedGroups
        selectedGroupID = nil
        selectedSnippetID = nil
        searchQuery = ""
        notify()
    }

    func importJSONData(_ data: Data) throws {
        try replaceAllGroups(parseImportJSONData(data))
    }

    // MARK: - 内部方法

    /// 从数据库重新加载全部数据
    private func reload() {
        groups = db.fetchAllGroups()
    }

    private func createDefaultGroup() {
        let group = SnippetGroup(name: L10n.t("group.default"))
        guard db.insertGroup(id: group.id, name: group.name, sortOrder: 0) else {
            reportDatabaseWriteFailure()
            return
        }
        groups.append(group)
        notify()
    }

    private func notify() {
        NotificationCenter.default.post(name: .textFlashSnippetsDidChange, object: self)
    }

    private func reportDatabaseWriteFailure() {
        operationErrorMessage = OperationError.databaseWriteFailed.localizedDescription
    }

}

struct SnippetBackup: Codable {
    let groups: [SnippetGroup]

    /// GUI 与 CLI 共用的导出编码：prettyPrinted + sortedKeys，保证两侧 JSON 格式完全一致
    static func encode(groups: [SnippetGroup]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(SnippetBackup(groups: groups))
    }
}

enum SnippetBackupValidator {
    static func decodeImportData(_ data: Data, decoder: JSONDecoder = JSONDecoder()) throws -> [SnippetGroup] {
        if let backup = try? decoder.decode(SnippetBackup.self, from: data) {
            return try normalizedGroups(from: backup)
        }

        if let groups = try? decoder.decode([SnippetGroup].self, from: data) {
            return try normalize(groups)
        }

        if let group = try? decoder.decode(SnippetGroup.self, from: data) {
            return try normalize([group])
        }

        throw SnippetImportExportError.invalidBackup(L10n.t("import.format"))
    }

    static func normalizedGroups(from backup: SnippetBackup) throws -> [SnippetGroup] {
        let groups = backup.groups.isEmpty ? [SnippetGroup(name: L10n.t("group.default"))] : backup.groups
        return try normalize(groups)
    }

    static func normalize(_ groups: [SnippetGroup]) throws -> [SnippetGroup] {
        try validate(groups)
        return groups.map { group in
            SnippetGroup(
                id: group.id,
                name: group.name.trimmingCharacters(in: .whitespacesAndNewlines),
                snippets: group.snippets.map { snippet in
                    Snippet(
                        id: snippet.id,
                        abbreviation: snippet.abbreviation.trimmingCharacters(in: .whitespacesAndNewlines),
                        expandedText: snippet.expandedText.trimmingLeadingWhitespaceAndNewlines(),
                        description: snippet.description.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                }
            )
        }
    }

    static func validate(_ groups: [SnippetGroup]) throws {
        var seenAbbreviations: Set<String> = []

        for group in groups {
            if group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SnippetImportExportError.invalidBackup(L10n.t("import.group"))
            }

            for snippet in group.snippets {
                let abbreviation = snippet.abbreviation.trimmingCharacters(in: .whitespacesAndNewlines)
                let expansion = snippet.expandedText.trimmingLeadingWhitespaceAndNewlines()

                if !AbbreviationRule.accepts(abbreviation) {
                    throw SnippetImportExportError.invalidBackup(L10n.t("edit.abbreviation.invalid"))
                }
                if expansion.isEmpty {
                    throw SnippetImportExportError.invalidBackup(L10n.t("import.text"))
                }
                if seenAbbreviations.contains(abbreviation) {
                    throw SnippetImportExportError.invalidBackup(L10n.t("import.duplicate"))
                }
                seenAbbreviations.insert(abbreviation)
            }
        }
    }
}

enum SnippetImportExportError: LocalizedError {
    case databaseWriteFailed
    case invalidBackup(String)
    case importFileTooLarge

    var errorDescription: String? {
        switch self {
        case .databaseWriteFailed:
            return L10n.t("db.write")
        case .invalidBackup(let message):
            return L10n.f("import.invalid", message)
        case .importFileTooLarge:
            return L10n.t("snippets.import.error.tooLarge")
        }
    }
}
