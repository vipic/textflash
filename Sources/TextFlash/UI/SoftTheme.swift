import SwiftUI

/// 设置、片段管理与编辑窗口共享的自适应面板配色。
enum SettingsPalette {
    private static func adaptive(_ light: Color, _ dark: Color) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)
        })
    }
    static let window = adaptive(.white, Color(white: 0.11))
    static let sidebar = adaptive(Color(white: 0.95), Color(white: 0.14))
    static let field = adaptive(Color(white: 0.965), Color(white: 0.17))
    static let glass = field
    static let primaryText = adaptive(SoftTheme.primaryText, Color(white: 0.94))
    static let secondaryText = adaptive(SoftTheme.secondaryText, Color(white: 0.75))
    static let mutedText = adaptive(Color(white: 0.42), Color(white: 0.68))
    static let border = primaryText.opacity(0.12)
    static let hover = primaryText.opacity(0.06)
    static let selection = primaryText.opacity(0.1)
    static let segment = adaptive(.white, .black)
    static let accent = adaptive(SoftTheme.accent, Color(red: 0.70, green: 0.66, blue: 0.98))
    static let accentSoft = accent.opacity(0.13)
    static let onAccent = adaptive(.white, Color(white: 0.12))
    static let warning = Color(nsColor: .systemRed)
    static let switchOn = adaptive(SoftTheme.accent, Color(white: 0.80))
    static let switchOff = adaptive(Color(white: 0.78), Color(white: 0.37))
    static let switchThumb = adaptive(.white, Color(white: 0.18))
}

enum SoftTheme {
    static let window = Color(red: 0.965, green: 0.960, blue: 0.985)
    static let glass = Color.white.opacity(0.68)
    static let field = Color.white.opacity(0.74)
    static let border = Color(red: 0.60, green: 0.56, blue: 0.72).opacity(0.20)
    static let accent = Color(red: 0.42, green: 0.38, blue: 0.82)
    static let accentSoft = Color(red: 0.58, green: 0.52, blue: 0.92).opacity(0.16)
    static let warning = Color(red: 0.78, green: 0.48, blue: 0.16)
    static let success = Color(red: 0.18, green: 0.58, blue: 0.43)
    static let primaryText = Color(red: 0.12, green: 0.115, blue: 0.16)
    static let secondaryText = Color(red: 0.39, green: 0.37, blue: 0.47)
    static let mutedText = Color(red: 0.56, green: 0.53, blue: 0.62)
    static let shadow = Color(red: 0.42, green: 0.36, blue: 0.62).opacity(0.08)
}
