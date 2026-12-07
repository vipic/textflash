import SwiftUI

// MARK: - 片段编辑面板

struct SnippetEditView: View {
    @ObservedObject var manager: SnippetManager

    @State private var abbreviation: String = ""
    @State private var expandedText: String = ""
    @State private var editorActions = TextEditorActions()
    @State private var description: String = ""
    @State private var selectedGroupID: UUID?

    // 弹窗退出动画期间 manager.editMode 已经清空；校验仍应使用本次编辑的身份。
    @State private var session: SnippetManager.EditMode
    @State private var initialGroupID: UUID?
    @State private var saving = false

    init(manager: SnippetManager) {
        self.manager = manager
        _session = State(initialValue: manager.editMode)
        _initialGroupID = State(initialValue: manager.editingGroupID)
    }

    private func closeEditor() {
        manager.editMode = .inactive
    }

    /// 是否为新建模式
    private var isNew: Bool {
        if case .new = session { return true }
        return false
    }

    /// 原始片段（编辑模式下）
    private var originalSnippet: Snippet? {
        if case .existing(let s) = session { return s }
        return nil
    }

    private var trimmedAbbreviation: String {
        abbreviation.trimmingCharacters(in: .whitespaces)
    }

    private var trimmedExpandedText: String {
        expandedText.trimmingLeadingWhitespaceAndNewlines()
    }

    private var trimmedDescription: String {
        description.trimmingCharacters(in: .whitespaces)
    }

    private var hasAbbreviationConflict: Bool {
        !saving && manager.abbreviationExists(trimmedAbbreviation, excluding: originalSnippet?.id)
    }

    private var variablePreview: (text: String, diagnostics: [VariableProcessor.Diagnostic]) {
        let processor = VariableProcessor(
            clipboardProvider: { L10n.t("edit.variable.preview.clipboard") },
            dateProvider: { Date() }
        )
        return (
            processor.process(text: expandedText).processed,
            processor.diagnostics(for: expandedText)
        )
    }

    var body: some View {
        ZStack {
            EditPalette.window
                .ignoresSafeArea()

            VStack(spacing: 8) {
                editHeader

                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        formSection {
                            groupPicker
                            abbreviationField
                        }

                        formSection {
                            variableBar
                            expandedTextField
                        }

                        formSection {
                            descriptionField
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 2)
                }

                editFooter
            }
            .padding(.vertical, 16)
        }
        .frame(minWidth: 620, idealWidth: 660, minHeight: 560, idealHeight: 620)
        .scrollIndicators(.hidden)
        .preferencesDropdownLayer(for: SnippetGroup.self, fitsOptionTitles: true)
        .onAppear(perform: populateFields)
        .alert(L10n.t("snippets.operation.failed"), isPresented: Binding(get: { manager.operationErrorMessage != nil }, set: { if !$0 { manager.operationErrorMessage = nil } })) {
            Button(L10n.t("common.confirm"), role: .cancel) { manager.operationErrorMessage = nil }
        } message: { Text(manager.operationErrorMessage ?? "") }
    }

    private var editHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: isNew ? "plus" : "pencil")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(SettingsPalette.onAccent)
                .frame(width: 30, height: 30)
                .background(EditPalette.accent)
                .clipShape(RoundedRectangle(cornerRadius: 9))

            VStack(alignment: .leading, spacing: 2) {
                Text(isNew ? L10n.t("edit.new.title") : L10n.t("edit.existing.title"))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(EditPalette.primaryText)
                Text(trimmedAbbreviation.isEmpty ? L10n.t("window.snippets") : trimmedAbbreviation)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(EditPalette.secondaryText)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                closeEditor()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(EditPalette.secondaryText)
                    .frame(width: 30, height: 30)
                    .background(EditPalette.field)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(EditPalette.border))
            }
            .buttonStyle(PreferencesButtonStyle(plain: true))
            .accessibilityLabel(L10n.t("common.cancel"))
            .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var editFooter: some View {
        HStack(spacing: 10) {
            Spacer()

            Button(L10n.t("common.cancel")) {
                closeEditor()
            }
            .buttonStyle(PreferencesButtonStyle())
            .keyboardShortcut(.cancelAction)

            Button(L10n.t("common.save")) {
                save()
            }
            .buttonStyle(PreferencesButtonStyle(prominent: true))
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!AbbreviationRule.accepts(trimmedAbbreviation) || selectedGroupID == nil
                      || trimmedExpandedText.isEmpty
                      || trimmedDescription.isEmpty
                      || hasAbbreviationConflict)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
    }

    private func formSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EditPalette.field, in: RoundedRectangle(cornerRadius: 10))
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(EditPalette.mutedText)
            .textCase(.uppercase)
    }

    // MARK: - 分组选择

    private var groupPicker: some View {
        HStack(spacing: 10) {
            fieldLabel(L10n.t("edit.group"))

            PreferencesDropdown(label: L10n.t("edit.group"), options: manager.groups,
                                selected: selectedGroupID, title: \.name) { selectedGroupID = $0.id }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: - 缩写输入

    private var abbreviationField: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel(L10n.t("edit.abbreviation"))
            TextField(L10n.t("edit.abbreviation.placeholder"), text: $abbreviation)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .medium, design: .monospaced))
                .foregroundColor(EditPalette.primaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(EditPalette.field)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(hasAbbreviationConflict ? EditPalette.warning.opacity(0.42) : EditPalette.border))
            if !abbreviation.isEmpty && !AbbreviationRule.accepts(trimmedAbbreviation) {
                Text(L10n.t("edit.abbreviation.invalid")).font(.caption).foregroundColor(EditPalette.warning)
            } else if hasAbbreviationConflict {
                Text(L10n.t("edit.abbreviation.conflict"))
                    .font(.caption2)
                    .foregroundColor(EditPalette.warning)
            }
        }
    }

    // MARK: - 变量占位符快捷按钮

    private var variableBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel(L10n.t("edit.variables"))
            VariableButtonLayout {
                VariableButton(L10n.t("edit.variable.cursor"), raw: "{cursor}", append: editorActions.append)
                VariableButton(L10n.t("edit.variable.date"), raw: "{datetime:yyyy-MM-dd}", append: editorActions.append)
                VariableButton(L10n.t("edit.variable.clipboard"), raw: "{clipboard}", append: editorActions.append)
                VariableButton(L10n.t("edit.variable.enter"), raw: "{enter}", append: editorActions.append)
                VariableButton(L10n.t("edit.variable.tab"), raw: "{tab}", append: editorActions.append)
            }
        }
    }

    // MARK: - 展开文本

    private var expandedTextField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                fieldLabel(L10n.t("edit.expandedText"))
                Spacer()
                Text(L10n.f("edit.characterCount", expandedText.count))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(EditPalette.mutedText)
                    .monospacedDigit()
            }
            PlainTextEditor(text: $expandedText, actions: editorActions)
                .frame(maxWidth: .infinity)
                .background(EditPalette.field)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(EditPalette.border, lineWidth: 1)
                )
            variablePreviewBlock
        }
    }

    private var variablePreviewBlock: some View {
        let preview = variablePreview

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "eye")
                    .font(.system(size: 11, weight: .medium))
                Text(L10n.t("edit.variable.preview.title"))
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(EditPalette.mutedText)

            Text(preview.text.isEmpty ? L10n.t("edit.variable.preview.empty") : preview.text)
                .font(.system(size: 12))
                .foregroundColor(preview.text.isEmpty ? EditPalette.mutedText : EditPalette.secondaryText)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(EditPalette.field)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(EditPalette.border))

            ForEach(Array(preview.diagnostics.enumerated()), id: \.offset) { _, diagnostic in
                Text(diagnostic.localizedDescription)
                    .font(.caption2)
                    .foregroundColor(EditPalette.warning)
            }
        }
    }

    // MARK: - 描述

    private var descriptionField: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel(L10n.t("edit.description"))
            TextField(L10n.t("edit.description.placeholder"), text: $description)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(EditPalette.primaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(EditPalette.field)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(trimmedDescription.isEmpty && !description.isEmpty ? EditPalette.warning.opacity(0.42) : EditPalette.border))
            if trimmedDescription.isEmpty {
                Text(L10n.t("edit.description.required"))
                    .font(.caption)
                    .foregroundColor(EditPalette.warning)
            }
        }
    }

    // MARK: - 逻辑

    private func populateFields() {
        switch session {
        case .new(let gid):
            abbreviation = ""
            expandedText = ""
            description = ""
            selectedGroupID = gid
        case .existing(let snippet):
            abbreviation = snippet.abbreviation
            expandedText = snippet.expandedText
            description = snippet.description
            selectedGroupID = initialGroupID
        case .inactive:
            break
        }
    }

    private func save() {
        let abbr = trimmedAbbreviation
        // 只裁剪前导空白（空格/换行），保留尾部格式
        let expanded = trimmedExpandedText
        let desc = trimmedDescription

        guard AbbreviationRule.accepts(abbr),
              !expanded.isEmpty,
              !desc.isEmpty,
              !hasAbbreviationConflict,
              let gid = selectedGroupID
        else { return }

        guard !saving else { return }
        saving = true
        defer { if manager.operationErrorMessage != nil { saving = false } }
        switch session {
        case .new:
            manager.addSnippet(abbreviation: abbr, expandedText: expanded, description: desc, toGroup: gid)
        case .existing(let original):
            manager.updateSnippet(original, abbreviation: abbr, expandedText: expanded, description: desc, inGroup: gid)
        case .inactive:
            break
        }

        if manager.operationErrorMessage == nil { manager.editMode = .inactive }
    }
}

// MARK: - 变量插入按钮

private struct VariableButtonLayout: Layout {
    private let spacing: CGFloat = 6

    private func arrange(width: CGFloat?, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if let width, x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            usedWidth = max(usedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        let layoutWidth = width.flatMap { $0.isFinite ? $0 : nil } ?? usedWidth
        return (frames, CGSize(width: layoutWidth, height: y + rowHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews).frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

private struct VariableButton: View {
    let label: String
    let raw: String
    let append: (String) -> Void

    init(_ label: String, raw: String, append: @escaping (String) -> Void) {
        self.label = label
        self.raw = raw
        self.append = append
    }

    var body: some View {
        Button {
            append(raw)
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                Text(raw)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(EditPalette.mutedText)
                    .lineLimit(1)
            }
            .foregroundColor(EditPalette.secondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(EditPalette.field)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(EditPalette.border))
        }
        .buttonStyle(.plain)
        .help(raw)
    }
}

// MARK: - 编辑面板视觉组件

private typealias EditPalette = SettingsPalette

// MARK: - 禁用智能引号的文本编辑器

@MainActor
final class TextEditorActions {
    weak var view: NSTextView?

    func append(_ variable: String) {
        guard let view else { return }
        view.window?.makeFirstResponder(view)
        let end = NSRange(location: view.string.utf16.count, length: 0)
        view.setSelectedRange(end)
        view.insertText(variable, replacementRange: end)
        view.scrollRangeToVisible(view.selectedRange())
    }
}

/// 封装 NSTextView，禁用自动引号/破折号替换。
/// 在展开文本编辑区域使用，确保 `'` / `"` 保持原样不被转为弯引号。
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var actions: TextEditorActions? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.textContainer?.lineFragmentPadding = 0
        actions?.view = textView
        textView.delegate = context.coordinator
        textView.allowsUndo = true
        textView.textColor = .textColor
        textView.insertionPointColor = .textColor
        textView.drawsBackground = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        context.coordinator.lastBoundText = text
        textView.string = text
        return scrollView
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scrollView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let view = scrollView.documentView as? NSTextView, let font = view.font else { return nil }
        let inset = view.textContainerInset
        let padding = view.textContainer?.lineFragmentPadding ?? 5
        let usable = max(1, width - 2 * (inset.width + padding))
        let measured = ((text + "\u{200B}") as NSString).boundingRect(with: NSSize(width: usable, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return CGSize(width: width, height: min(220, max(44, ceil(measured.height) + 2 * inset.height + 4)))
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        // 只同步外部写入（如载入已有片段）。粘贴时 textView 已先变、binding 尚未跟上，
        // 若直接 textView.string = text 会把刚粘贴的内容冲掉。
        if text != context.coordinator.lastBoundText {
            let selectedRanges = textView.selectedRanges
            textView.string = text
            textView.selectedRanges = selectedRanges
            context.coordinator.lastBoundText = text
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var lastBoundText: String = ""

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            lastBoundText = textView.string
            text.wrappedValue = textView.string
        }
    }
}
