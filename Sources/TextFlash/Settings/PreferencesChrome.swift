import SwiftUI

enum PreferencesPage: String, CaseIterable {
    case general, privacy, version
    var title: String { L10n.t(self == .version ? "settings.version.title" : "settings.page.\(rawValue)") }
    var icon: String {
        switch self { case .general: return "slider.horizontal.3"; case .privacy: return "shield"; case .version: return "arrow.triangle.2.circlepath" }
    }

    func matchesSearch(_ query: String) -> Bool {
        let searchableText = "\(title) \(L10n.t("settings.search.keywords.\(rawValue)"))"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy {
            searchableText.localizedStandardContains(String($0))
        }
    }
}

enum PreferencesTheme: String, CaseIterable {
    static let key = "TextFlashPreferencesTheme"
    case automatic, light, dark
    static var saved: Self {
        AppPreferences.defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .automatic
    }

    @MainActor func apply() {
        // 清除 AppKit 外观覆盖，让已打开的托管窗口立即重新继承系统外观。
        switch self {
        case .automatic: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

struct PreferencesNavigation<Content: View>: View {
    @Binding var page: PreferencesPage
    @ViewBuilder var content: Content
    @State private var expanded = true
    @State private var query = ""
    @State private var editingSearch = false
    @FocusState private var searchFocus: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: expanded ? 196 : 0, alignment: .trailing).clipped()
                .allowsHitTesting(expanded).accessibilityHidden(!expanded)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    glyph(page.icon)
                    Text(page.title).font(.headline).accessibilityAddTraits(.isHeader)
                }.padding(.leading, expanded ? 16 : 118).frame(height: 44)
                ScrollView {
                    content.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 22).padding(.bottom, 18)
                }.scrollIndicators(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(SettingsPalette.window, in: RoundedRectangle(cornerRadius: expanded ? 12 : 0))
            .padding([.vertical, .trailing], expanded ? 6 : 0)
        }
        .overlay(alignment: .topLeading) {
            Button {
                editingSearch = false
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { expanded.toggle() }
            } label: {
                glyph("sidebar.left").frame(width: 28, height: 28).contentShape(Rectangle())
            }.buttonStyle(PreferencesButtonStyle(plain: true))
            .accessibilityLabel(L10n.t(expanded ? "settings.sidebar.hide" : "settings.sidebar.show"))
            .padding(.leading, expanded ? 158 : 80).padding(.top, expanded ? 14 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.sidebar).ignoresSafeArea(.container, edges: .top)
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
            .foregroundStyle(SettingsPalette.secondaryText).frame(width: 18, height: 18).accessibilityHidden(true)
    }

    private var sidebar: some View {
        let pages = PreferencesPage.allCases.filter { $0.matchesSearch(query) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                glyph("magnifyingglass")
                if editingSearch {
                    TextField(L10n.t("settings.search"), text: $query).textFieldStyle(.plain).focused($searchFocus)
                        .accessibilityIdentifier("textflash.settings.search.field")
                        .onAppear { searchFocus = true }.onChange(of: searchFocus) { if !$0 { editingSearch = false } }
                        .onExitCommand { query = ""; editingSearch = false }
                } else {
                    Button { editingSearch = true } label: {
                        Text(query.isEmpty ? L10n.t("settings.search") : query)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(L10n.t("settings.search"))
                        .accessibilityIdentifier("textflash.settings.search.open")
                }
                if !query.isEmpty {
                    Button { query = "" } label: { glyph("xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.t("settings.search.clear"))
                }
            }.padding(.horizontal, 5).frame(height: 28)
            .background(SettingsPalette.hover, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { editingSearch = true })
            if pages.isEmpty {
                Text(L10n.t("settings.search.noResults"))
                    .accessibilityIdentifier("textflash.settings.search.empty")
                    .font(.caption).foregroundStyle(SettingsPalette.secondaryText)
                    .padding(.horizontal, 5)
            }
            ForEach(pages, id: \.self) { item in
                Button { editingSearch = false; query = ""; page = item } label: {
                    HStack(spacing: 7) { glyph(item.icon); Text(item.title); Spacer() }
                        .padding(.horizontal, 5).frame(height: 28)
                        .background(item == page ? SettingsPalette.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }.buttonStyle(PreferencesButtonStyle(plain: true)).accessibilityAddTraits(item == page ? .isSelected : [])
            }
            Spacer()
        }.padding(.horizontal, 10).padding(.top, 52).frame(width: 196)
    }
}

struct PreferencesButtonStyle: ButtonStyle {
    var plain = false
    var prominent = false
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: plain ? 13 : 12, weight: .medium))
            .padding(.horizontal, plain ? 0 : 10).frame(minHeight: plain ? 0 : 24)
            .foregroundStyle(prominent ? SettingsPalette.onAccent : SettingsPalette.primaryText)
            .background(plain ? .clear : prominent ? SettingsPalette.accent : SettingsPalette.selection, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).fill(enabled && (hovered || configuration.isPressed) ? SettingsPalette.hover : .clear).allowsHitTesting(false) }
            .contentShape(Rectangle()).onHover { hovered = $0 }.opacity(enabled ? 1 : 0.55)
    }
}

struct PreferencesSegments<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    @State private var hovered: Value?
    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                Button { selection = option } label: {
                    Text(title(option)).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(selection == option || hovered == option ? SettingsPalette.primaryText : SettingsPalette.secondaryText)
                        .padding(.horizontal, 8).frame(height: 20)
                        .background(option == selection ? SettingsPalette.segment : .clear, in: RoundedRectangle(cornerRadius: 4))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(option == selection ? .isSelected : [])
                .onHover { if $0 { hovered = option } else if hovered == option { hovered = nil } }
            }
        }.padding(2).background(SettingsPalette.selection, in: RoundedRectangle(cornerRadius: 6)).fixedSize()
        .accessibilityElement(children: .contain)
    }
}

struct PreferencesSwitch: ToggleStyle {
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule().fill(configuration.isOn ? SettingsPalette.switchOn : SettingsPalette.switchOff)
                    .overlay { Capsule().fill(hovered ? SettingsPalette.hover : .clear) }
                Circle().fill(configuration.isOn ? SettingsPalette.switchThumb : .white).frame(width: 16, height: 16).padding(2)
            }.frame(width: 34, height: 20).animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isOn)
            .frame(width: 46, height: 26, alignment: .trailing).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }
}

struct PreferencesGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).foregroundStyle(SettingsPalette.primaryText).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content }.background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

private struct DropdownMenu<Option: Identifiable> {
    let anchor: Anchor<CGRect>
    let options: [Option]
    let selected: Option.ID?
    let title: (Option) -> String
    let choose: (Option) -> Void
    let dismiss: () -> Void
}

private extension DropdownMenu {
    func contentWidth(limit: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let longestTitle = options.reduce(CGFloat.zero) { width, option in
            max(width, (title(option) as NSString).size(withAttributes: [.font: font]).width)
        }
        // 两侧留白、文字与勾选标记之间的间距，以及标记本身。
        return min(max(0, limit), ceil(longestTitle) + 2 * (4 + 8) + 8 + 16)
    }
}

private enum DropdownMenuKey<Option: Identifiable>: PreferenceKey {
    static var defaultValue: DropdownMenu<Option>? { nil }
    static func reduce(value: inout DropdownMenu<Option>?, nextValue: () -> DropdownMenu<Option>?) { value = nextValue() ?? value }
}

struct PreferencesDropdown<Option: Identifiable>: View {
    let label: String
    let options: [Option]
    let selected: Option.ID?
    let title: (Option) -> String
    let choose: (Option) -> Void
    private var displayName: String { options.first { $0.id == selected }.map(title) ?? label }
    @State private var presented = false
    var body: some View {
        Button { presented.toggle() } label: {
            HStack(spacing: 8) {
                Text(displayName).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(SettingsPalette.secondaryText)
            }
        }.buttonStyle(PreferencesButtonStyle()).disabled(options.isEmpty)
        .accessibilityLabel(label).accessibilityValue(displayName)
        .anchorPreference(key: DropdownMenuKey<Option>.self, value: .bounds) { anchor in
            presented ? DropdownMenu(anchor: anchor, options: options, selected: selected, title: title, choose: choose, dismiss: { presented = false }) : nil
        }
    }
}

private struct DropdownOptions<Option: Identifiable>: View {
    let menu: DropdownMenu<Option>
    @FocusState private var focus: Option.ID?
    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(menu.options) { option in
                let selected = option.id == menu.selected
                Button {
                    menu.dismiss(); menu.choose(option)
                } label: {
                    HStack(spacing: 0) { Text(menu.title(option)).lineLimit(1); Spacer(minLength: 8); Image(systemName: "checkmark").frame(width: 16).opacity(selected ? 1 : 0).accessibilityHidden(true) }
                        .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
                }.buttonStyle(PreferencesButtonStyle(plain: true)).focused($focus, equals: option.id)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(4)
    }

    let scrolls: Bool
    var body: some View {
        Group {
            if scrolls {
                ScrollViewReader { reader in
                    ScrollView { rows }
                        .onChange(of: focus) { if let id = $0 { reader.scrollTo(id) } }
                }
            } else { rows }
        }
        .onAppear { focus = menu.selected ?? menu.options.first?.id }
        .onMoveCommand { direction in
            let options = menu.options
            guard let index = options.firstIndex(where: { $0.id == focus }) else { return }
            if direction == .down { focus = options[min(index + 1, options.count - 1)].id }
            if direction == .up { focus = options[max(index - 1, 0)].id }
        }
        .onExitCommand { menu.dismiss() }
    }
}

extension View {
    func preferencesDropdownLayer<Option: Identifiable>(for _: Option.Type, fitsOptionTitles: Bool = false) -> some View {
        overlayPreferenceValue(DropdownMenuKey<Option>.self) { menu in
            if let menu {
                GeometryReader { proxy in
                    let rect = proxy[menu.anchor]
                    let width = fitsOptionTitles ? menu.contentWidth(limit: rect.maxX) : max(144, rect.width)
                    let contentHeight = CGFloat(menu.options.count) * 28 + 8
                    let available = max(rect.minY, proxy.size.height - rect.maxY) - 4
                    let height = min(contentHeight, 288, max(0, available))
                    let top = rect.maxY + 4 + height <= proxy.size.height ? rect.maxY + 4 : max(0, rect.minY - height - 4)
                    ZStack(alignment: .topTrailing) {
                        Color.clear.contentShape(Rectangle()).onTapGesture { menu.dismiss() }.accessibilityHidden(true)
                        DropdownOptions(menu: menu, scrolls: height < contentHeight)
                            .frame(width: width, height: height)
                            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 10))
                            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(SettingsPalette.border, lineWidth: 0.5).allowsHitTesting(false) }
                            .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                            .padding(.trailing, max(0, proxy.size.width - rect.maxX)).padding(.top, top)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in menu.dismiss() }
                }
            }
        }
    }
}

struct PreferencesDivider: View {
    var body: some View { Rectangle().fill(SettingsPalette.border).frame(height: 0.5).padding(.horizontal, 14).accessibilityHidden(true) }
}
