import SwiftUI

/// 浏览时将变量显示为同一段文字中的标签，不改变正文换行、缩进或模板本身。
struct SyntaxHighlightedText: View {
    let text: String
    var compact = false

    private var highlighted: AttributedString {
        var value = AttributedString()
        var start = text.startIndex
        VariableProcessor.forEachPlaceholder(in: text) { range, content in
            let title: String
            switch content.trimmingCharacters(in: .whitespaces) {
            case "clipboard": title = L10n.t("syntax.variable.clipboard")
            case "enter": title = L10n.t("syntax.variable.enter")
            case "cursor": title = L10n.t("syntax.variable.cursor")
            case "tab": title = L10n.t("syntax.variable.tab")
            default:
                guard let format = VariableProcessor.dateTimeFormat(in: content) else { return }
                title = format.isEmpty ? L10n.t("syntax.variable.datetime") : L10n.f("syntax.variable.datetime.format", format)
            }
            value += AttributedString(String(text[start..<range.lowerBound]))
            var label = AttributedString(title)
            label.foregroundColor = SettingsPalette.accent
            label.backgroundColor = SettingsPalette.accentSoft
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
