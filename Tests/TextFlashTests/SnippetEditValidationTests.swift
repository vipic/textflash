import Foundation
import Testing
@testable import TextFlash

@MainActor @Test func editingAcceptsOwnTriggerButRejectsAnotherGroupsTrigger() throws {
    let db = DatabaseManager(testDatabasePath: ":memory:")
    let manager = SnippetManager(database: db)
    let source = try #require(manager.groups.first?.id)
    manager.addSnippet(abbreviation: "cmd", expandedText: "before", description: "", toGroup: source)
    let snippet = try #require(manager.groups.first?.snippets.first)
    manager.addGroup(name: "target")
    let target = try #require(manager.selectedGroupID)
    manager.addSnippet(abbreviation: "other", expandedText: "other", description: "", toGroup: target)
    manager.selectedGroupID = nil
    manager.updateSnippet(snippet, abbreviation: "cmd", expandedText: "get id{enter}\ngst", description: "", inGroup: source)
    #expect(manager.operationErrorMessage == nil)
    manager.updateSnippet(snippet, abbreviation: "other", expandedText: "bad", description: "", inGroup: target)
    #expect(manager.operationErrorMessage == L10n.t("edit.abbreviation.conflict"))
    let saved = try #require(db.fetchSnippets(forGroup: source).first)
    #expect(saved.abbreviation == "cmd")
    #expect(saved.expandedText == "get id{enter}\ngst")
    #expect(db.fetchSnippets(forGroup: target).count == 1)
}
