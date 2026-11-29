import Foundation

/// 文本展开片段
struct Snippet: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var abbreviation: String = ""      // 缩写触发词
    var expandedText: String = ""      // 展开文本（含变量占位符）
    var description: String = ""       // 描述/备注
    var updatedAt: Date? = nil

    // 修改时间是本机数据库元数据，不改变既有备份格式。
    enum CodingKeys: String, CodingKey { case id, abbreviation, expandedText, description }
}

enum AbbreviationRule {
    static let delimiters: Set<Character> = [" ", "\t", "\r", "\n", ")", "]", "}", ">"]

    static func accepts(_ value: String) -> Bool {
        value.count >= 2 && value.allSatisfy {
            !$0.isWhitespace && !$0.isNewline && !delimiters.contains($0) && $0.utf16.count == 1 &&
            !"，。？、".contains($0) && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }
}

/// 片段分组
struct SnippetGroup: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var snippets: [Snippet] = []
}

// MARK: - String 扩展

extension String {
    /// 只裁剪前导空白和换行符，保留尾部格式
    func trimmingLeadingWhitespaceAndNewlines() -> String {
        guard let idx = firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) else {
            return ""
        }
        return String(self[idx...])
    }
}
