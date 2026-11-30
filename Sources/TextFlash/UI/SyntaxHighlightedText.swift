import SwiftUI

/// 浏览时将变量显示为同一段文字中的标签，不改变正文换行、缩进或模板本身。
struct SyntaxHighlightedText: View {
    let text: String
    var compact = false

    private var highlighted: AttributedString {
        var value = AttributedString()
        var start = text.startIndex
        VariableProcessor.forEachPlaceholder(in: text) { range, content in
            let key: String
            switch content.trimmingCharacters(in: .whitespaces) {
            case "clipboard": key = "syntax.variable.clipboard"
            case "enter": key = "syntax.variable.enter"
            case "cursor": key = "syntax.variable.cursor"
            case "tab": key = "syntax.variable.tab"
            case let expression where expression.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first?.trimmingCharacters(in: .whitespaces) == "datetime" && expression.contains(":"):
                key = "syntax.variable.datetime"
            default: return
            }
            value += AttributedString(String(text[start..<range.lowerBound]))
            var label = AttributedString(L10n.t(key))
            label.foregroundColor = SoftTheme.accent
            label.backgroundColor = SoftTheme.accentSoft
            value += label
            start = range.upperBound
        }
        value += AttributedString(String(text[start...]))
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
