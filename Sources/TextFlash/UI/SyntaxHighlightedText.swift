import SwiftUI

/// 高亮只改变字色；变量、缩进和换行仍属于同一段文本，使用同一条基线。
struct SyntaxHighlightedText: View {
    let text: String
    var compact = false

    private static let variables = try! NSRegularExpression(pattern: #"(?<!\\\\)\{\s*(?:clipboard|enter|tab|cursor|datetime\s*:[^{}\r\n]*)\s*\}"#)

    private var highlighted: AttributedString {
        var value = AttributedString(text)
        for match in Self.variables.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let range = Range(match.range, in: text), let start = AttributedString.Index(range.lowerBound, within: value), let end = AttributedString.Index(range.upperBound, within: value) {
                value[start..<end].foregroundColor = SoftTheme.accent
            }
        }
        return value
    }

    var body: some View {
        Text(highlighted)
            .monospaced()
            .lineLimit(compact ? 3 : nil)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
