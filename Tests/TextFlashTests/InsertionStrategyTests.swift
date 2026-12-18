import AppKit
import Testing
@testable import TextFlash

private typealias Snapshot = EventController.AXInsertionSnapshot

@Test func prefixUsesOnlyTheTypedUTF16Suffix() {
    let before = Snapshot(characterCount: 12, selectedRange: CFRange(location: 8, length: 0))
    let expected = NSRange(location: 5, length: 3)
    let result = PrefixCheck.inspect(before, prefix: "a🙂") { range in
        #expect(range == expected)
        return "a🙂"
    }
    #expect(result == .verified(expected))
    #expect(PrefixCheck.inspect(before, prefix: "abc") { _ in "def" } == .mismatch)
    #expect(PrefixCheck.inspect(before, prefix: "abc") { _ in nil } == .unavailable)
    #expect(PrefixCheck.inspect(before, prefix: "") { _ in Issue.record("不应读取正文"); return nil }
            == .verified(NSRange(location: 8, length: 0)))
}

@Test func chinesePunctuationUsesTheSameRulesForMatchingAndReplacement() {
    let before = Snapshot(characterCount: 6, selectedRange: CFRange(location: 6, length: 0))
    for (typed, abbreviation) in [("，e", ",em"), (",e", ",em"), ("。e", ".em"), ("？e", "?em"), ("、e", "\\em")] {
        let matcher = SnippetMatcher()
        matcher.insert(abbreviation: abbreviation, expansion: "example")
        let buffer = String((typed + "m").map(EventController.normalizedMatchingCharacter))
        let match = matcher.match(in: buffer)
        #expect(match?.abbreviation == abbreviation)
        let prefix = String(abbreviation.dropLast())
        let check = PrefixCheck.inspect(before, prefix: prefix) { range in
            #expect(range == NSRange(location: 4, length: 2))
            return typed
        }
        #expect(check == .verified(NSRange(location: 4, length: 2)))
    }
    for different in ["，x", "，Ｅ", "。e", "，em", "，"] {
        #expect(PrefixCheck.inspect(before, prefix: ",e") { _ in different } == .mismatch)
    }
}

@Test func compositionRequiresStableCaretAndVerifiedPunctuation() {
    func sample(_ location: Int, count: Int?, length: Int = 0) -> PendingComposition? {
        let snapshot = Snapshot(characterCount: count, selectedRange: CFRange(location: location, length: length))
        return PendingComposition(prefix: ",e", snapshot: snapshot,
                                   punctuation: PrefixCheck.inspect(snapshot, prefix: ",") { _ in "，" })
    }
    let first = sample(9, count: 10)
    #expect(first != nil)
    #expect(first == sample(9, count: 10))
    #expect(first != sample(8, count: 10))
    #expect(first != sample(9, count: 11))
    #expect(sample(9, count: nil) == nil)
    #expect(sample(9, count: 10, length: 1) == nil)
    #expect(sample(0, count: 10) == nil)
}

@Test func compositionDeletesOnlyVerifiedPunctuation() throws {
    let before = Snapshot(characterCount: 10, selectedRange: CFRange(location: 9, length: 0))
    func expected(_ prefix: String,
                  check: PrefixCheck = .verified(NSRange(location: 8, length: 1))) -> PendingComposition? {
        PendingComposition(prefix: prefix, snapshot: before, punctuation: check)
    }
    #expect(expected(",e")?.pendingLetters == 1)
    let candidate = try #require(expected(",abc"))
    #expect(candidate.pendingLetters == 3)
    #expect(candidate.punctuationRange == NSRange(location: 8, length: 1))
    let check = PrefixCheck.verified(candidate.punctuationRange)
    #expect(candidate.isUnchanged(before, punctuation: check))
    #expect(!candidate.isUnchanged(before, punctuation: .unavailable))
    #expect(!candidate.isUnchanged(before, punctuation: .mismatch))
    let deleted = Snapshot(characterCount: 9, selectedRange: CFRange(location: 8, length: 0))
    #expect(!candidate.isUnchanged(deleted, punctuation: .verified(NSRange(location: 7, length: 1))))
    #expect(deleted.confirmsReplacement(of: candidate.punctuationRange, before: before, insertedLength: 0))
    #expect(!before.confirmsReplacement(of: candidate.punctuationRange, before: before, insertedLength: 0))
    #expect(expected(",e", check: .verified(NSRange(location: 7, length: 1))) == nil)
    #expect(expected(",e", check: .mismatch) == nil)
    #expect(expected(",e", check: .unavailable) == nil)
    for prefix in ["", ",", "e", "ab", ",1", ",E", ",中", ",e "] {
        #expect(expected(prefix) == nil)
    }
}

@Test func invalidSelectionNeverReadsPrefix() {
    for range in [CFRange(location: 1, length: 0), CFRange(location: 3, length: 1), CFRange(location: 5, length: 0)] {
        let before = Snapshot(characterCount: 4, selectedRange: range)
        #expect(PrefixCheck.inspect(before, prefix: "abc") { _ in Issue.record("无效选区"); return nil } == .mismatch)
    }
}

@Test func replacementNeedsExpectedCaretAndCount() {
    let before = Snapshot(characterCount: 5, selectedRange: CFRange(location: 4, length: 0))
    func confirms(_ count: Int?, _ caret: Int, _ inserted: Int = 6) -> Bool {
        Snapshot(characterCount: count, selectedRange: CFRange(location: caret, length: 0))
            .confirmsReplacement(of: NSRange(location: 2, length: 2), before: before, insertedLength: inserted)
    }
    #expect(confirms(9, 8))
    #expect(confirms(3, 2, 0))
    #expect(!confirms(9, 7))
    #expect(!confirms(7, 8))
    #expect(!confirms(nil, 8))
}

@Test func selectionStrategyHonorsCapabilitiesAndOptIn() {
    func choose(field: Bool = true, paste: Bool = false, unicode: Bool = false,
                web: Bool = false, writable: Bool = true,
                prefix: PrefixCheck = .verified(NSRange(location: 0, length: 2))) -> InsertionStrategy {
        .choose(hasField: field, pasteEnabled: paste, forceUnicode: unicode,
                web: web, writable: writable, prefix: prefix)
    }
    #expect(choose() == .replace)
    #expect(choose(web: true) == .unicode)
    #expect(choose(writable: false) == .unicode)
    #expect(choose(unicode: true) == .unicode)
    #expect(choose(prefix: .unavailable) == .unicode)
    #expect(choose(paste: true, prefix: .mismatch) == .cancel)
    #expect(choose(field: false, paste: true) == .unicode)
    #expect(choose(paste: true, web: true) == .paste)
}

@Test func temporaryCompatibilityExpiresAndDoesNotLeakBetweenControls() {
    var store = CompatibilityStore()
    func key(_ version: String = "1", role: String = "AXTextField", web: Bool = false) -> CompatibilityStore.Key {
        .init(bundleID: "test.app", version: version, role: role, subrole: "", web: web)
    }
    store.avoidAX(key(), now: 1)
    #expect(store.prefersUnicode(key(), now: 1800))
    #expect(!store.prefersUnicode(key(), now: 1801))
    #expect(!store.prefersUnicode(key("2"), now: 2))
    #expect(!store.prefersUnicode(key(role: "AXTextArea"), now: 2))
    #expect(!store.prefersUnicode(key(web: true), now: 2))
}

@Test func navigationInvalidatesTypedPrefix() {
    for key in [53, 115, 116, 117, 119, 121, 123, 124, 125, 126] {
        #expect(EventController.resetsBuffer(keyCode: Int64(key)))
    }
    for key in [36, 48, 49, 51] { #expect(!EventController.resetsBuffer(keyCode: Int64(key))) }
}

@MainActor @Test func isolatedClipboardRestoresTypesAndPreservesNewCopies() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let item = NSPasteboardItem()
    let custom = NSPasteboard.PasteboardType("com.example.test")
    #expect(item.setString("old", forType: .string))
    #expect(item.setData(Data([1, 2]), forType: custom))
    #expect(board.writeObjects([item]))
    let backup = try #require(PasteboardBackup(board))
    #expect(backup.paste("new", on: board, send: { false }, onRestoreFailure: {}) == .unavailable)
    #expect(board.string(forType: .string) == "old")
    #expect(board.data(forType: custom) == Data([1, 2]))
    for interrupt in [false, true] {
        let current = try #require(PasteboardBackup(board))
        let result = current.paste("new", on: board, send: { true }, onRestoreFailure: { Issue.record("恢复失败") })
        #expect(result == .posted)
        #expect(board.string(forType: .string) == "new")
        #expect(PasteboardBackup(board) == nil)
        if interrupt {
            board.clearContents()
            #expect(board.setString("other", forType: .string))
        }
        try await Task.sleep(for: .milliseconds(450))
        #expect(board.string(forType: .string) == (interrupt ? "other" : "old"))
    }
}
