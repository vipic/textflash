import Cocoa

enum InsertionStrategy: Equatable {
    case replace, unicode, paste, cancel

    static func choose(hasField: Bool, pasteEnabled: Bool, forceUnicode: Bool,
                       web: Bool, writable: Bool, prefix: PrefixCheck) -> Self {
        guard hasField else { return .unicode }
        guard prefix != .mismatch else { return .cancel }
        if pasteEnabled { return .paste }
        guard !forceUnicode, !web, writable, case .verified = prefix else { return .unicode }
        return .replace
    }
}

enum PrefixCheck: Equatable {
    case unavailable, mismatch, verified(NSRange)

    static func inspect(_ snapshot: EventController.AXInsertionSnapshot, prefix: String,
                        read: (NSRange) -> String?) -> Self {
        guard let selection = snapshot.selectedRange else { return .unavailable }
        let length = prefix.utf16.count
        guard selection.length == 0, selection.location >= length,
              selection.location <= (snapshot.characterCount ?? Int.max) else { return .mismatch }
        let range = NSRange(location: selection.location - length, length: length)
        if length > 0 {
            guard let value = read(range) else { return .unavailable }
            // 匹配缓冲已归一化中文标点，但输入法写入控件的可能仍是全角标点。
            // 只接受相同 UTF-16 长度与匹配器已有的映射，不能扩大删除范围。
            guard value.utf16.count == length else { return .mismatch }
            if !value.utf16.elementsEqual(prefix.utf16) {
                let normalized = String(value.map(EventController.normalizedMatchingCharacter))
                guard normalized.utf16.elementsEqual(prefix.utf16) else { return .mismatch }
            }
        }
        return .verified(range)
    }
}

// AX 可能看不到预编辑串。两次采样都只能核实同一位置的起始标点时，才尝试提交。
struct SquirrelComposition: Equatable {
    static let sourceID = "im.rime.inputmethod.Squirrel.Hans"
    let expectedRange: NSRange
    private let characterCount: Int?

    init?(prefix: String, snapshot: EventController.AXInsertionSnapshot,
          inputSource: @autoclosure () -> String?, punctuation: @autoclosure () -> PrefixCheck) {
        guard let caret = snapshot.selectedRange, caret.length == 0, caret.location > 0,
              let first = prefix.first, ",.?\\".contains(first), prefix.count > 1,
              prefix.dropFirst().utf8.allSatisfy({ (97...122).contains($0) }),
              inputSource() == Self.sourceID,
              punctuation() == .verified(NSRange(location: caret.location - 1, length: 1)) else { return nil }
        expectedRange = NSRange(location: caret.location - 1, length: prefix.utf16.count)
        characterCount = snapshot.characterCount
    }
}

extension EventController.AXInsertionSnapshot {
    func matches(_ range: NSRange) -> Bool {
        selectedRange?.location == range.location && selectedRange?.length == range.length
    }

    func confirmsReplacement(of range: NSRange, before: Self, insertedLength: Int) -> Bool {
        let (end, overflow) = range.location.addingReportingOverflow(insertedLength)
        guard !overflow, matches(NSRange(location: end, length: 0)) else { return false }
        if let old = before.characterCount {
            guard let count = characterCount, old >= range.length, count >= insertedLength,
                  count - insertedLength == old - range.length else { return false }
        }
        return true
    }
}
