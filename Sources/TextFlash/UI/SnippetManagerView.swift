import SwiftUI
import AppKit

// MARK: - 主窗口视图

struct SnippetManagerView: View {
    @ObservedObject var manager: SnippetManager
    @State private var hasAccessibilityPermission = EventController.shared.checkPermission()
    @ObservedObject private var settings = AppSettings.shared
    @State private var editingSearch = false
    @FocusState private var searching: Bool
    @State private var feedback: String?
    @State private var groupNameInput: String = ""
    @State private var showNewGroupSheet = false
    @State private var showRenameGroupAlert = false
    @State private var renameTarget: SnippetGroup?
    @State private var pendingGroupDeletion: SnippetGroup?
    @State private var multipleIDs: Set<UUID> = []
    @State private var confirmBatchDeletion = false
    @State private var pendingImportedGroups: [SnippetGroup]?
    @State private var importExportError: String?
    @State private var isImporting = false
    private let maxImportFileSize = 2 * 1024 * 1024

    private let sidebarWidth: CGFloat = 196

    var body: some View {
        ZStack {
            SettingsPalette.sidebar.ignoresSafeArea()

            VStack(spacing: 8) {
                topGlassBar

                if !hasAccessibilityPermission {
                    permissionBanner
                }

                HStack(spacing: 0) {
                    groupSidebar.frame(width: sidebarWidth)
                    HStack(spacing: 0) {
                        snippetColumn.frame(minWidth: 360, idealWidth: 440)
                        Rectangle().fill(GlassPalette.border).frame(width: 0.5).accessibilityHidden(true)
                        detailPanel.frame(minWidth: 340, idealWidth: 410)
                    }
                    .frame(maxHeight: .infinity)
                    .background(GlassPalette.window, in: RoundedRectangle(cornerRadius: 12))
                }
                .padding([.horizontal, .bottom], 8)
            }
            .padding(.top, 6)
        }
        .frame(minWidth: 960, idealWidth: 1040, minHeight: 560, idealHeight: 640)
        .scrollIndicators(.hidden)
        .onAppear(perform: refreshAccessibilityPermission)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAccessibilityPermission()
        }
        .onChange(of: manager.filteredSnippetItems.map(\.id)) { visible in
            multipleIDs.formIntersection(visible)
        }
        .background {
            Button("") {
                if multipleIDs.count > 1 { confirmBatchDeletion = true }
                else if let item = manager.filteredSnippetItems.first(where: { $0.id == manager.selectedSnippetID }) {
                    manager.deleteSnippet(item.snippet, fromGroup: item.groupID)
                }
            }.keyboardShortcut(.delete, modifiers: .command).hidden().disabled(searching || manager.editMode != .inactive)
        }
        .onChange(of: manager.selectedGroupID) { _ in multipleIDs.removeAll() }
        .alert(L10n.f("snippet.deleteBatch", multipleIDs.count), isPresented: $confirmBatchDeletion) {
            Button(L10n.t("common.cancel"), role: .cancel) {}
            Button(L10n.t("common.delete"), role: .destructive) { manager.deleteSnippets(ids: multipleIDs); multipleIDs.removeAll() }
        }
        .onChange(of: manager.searchQuery) { _ in
            if !manager.filteredSnippetItems.contains(where: { $0.id == manager.selectedSnippetID }) { manager.selectedSnippetID = nil }
        }
        .sheet(isPresented: Binding(
            get: { manager.editMode != .inactive },
            set: { if !$0 { manager.editMode = .inactive } }
        )) {
            SnippetEditView(manager: manager)
        }
        .sheet(isPresented: $showNewGroupSheet) {
            NewGroupSheet(onCreate: manager.addGroup(name:))
        }
        .alert(L10n.t("snippets.group.rename.title"), isPresented: $showRenameGroupAlert) {
            TextField(L10n.t("snippets.group.name"), text: $groupNameInput)
            Button(L10n.t("common.cancel"), role: .cancel) {
                groupNameInput = ""
                renameTarget = nil
            }
            Button(L10n.t("common.confirm")) {
                let name = groupNameInput.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, let target = renameTarget {
                    manager.renameGroup(target, to: name)
                }
                groupNameInput = ""
                renameTarget = nil
            }
        } message: {
            Text(L10n.t("snippets.group.rename.message"))
        }
        .alert(L10n.t("snippets.group.delete.title"), isPresented: Binding(
            get: { pendingGroupDeletion != nil },
            set: { if !$0 { pendingGroupDeletion = nil } }
        )) {
            Button(L10n.t("common.cancel"), role: .cancel) { pendingGroupDeletion = nil }
            Button(L10n.t("common.delete"), role: .destructive) {
                if let group = pendingGroupDeletion {
                    manager.deleteGroup(group)
                }
                pendingGroupDeletion = nil
            }
        } message: {
            Text(L10n.t("snippets.group.delete.message"))
        }
        .alert(L10n.t("snippets.importExport.failed"), isPresented: Binding(
            get: { importExportError != nil },
            set: { if !$0 { importExportError = nil } }
        )) {
            Button(L10n.t("common.confirm"), role: .cancel) { importExportError = nil }
        } message: {
            Text(importExportError ?? "")
        }
        .alert(L10n.t("snippets.import.title"), isPresented: Binding(
            get: { pendingImportedGroups != nil },
            set: { if !$0 { pendingImportedGroups = nil } }
        )) {
            Button(L10n.t("common.cancel"), role: .cancel) { pendingImportedGroups = nil }
            Button(L10n.t("snippets.import.confirm"), role: .destructive) {
                guard let groups = pendingImportedGroups else { return }
                do {
                    // 覆盖前自动备份当前片段，导入失败可恢复
                    try SnippetBackupArchiver.backupCurrentSnippets()
                    try manager.replaceAllGroups(groups)
                    feedback = L10n.t("snippet.imported")
                } catch {
                    importExportError = error.localizedDescription
                }
                pendingImportedGroups = nil
            }
        } message: {
            let count = pendingImportedGroups?.reduce(0) { $0 + $1.snippets.count } ?? 0
            Text(L10n.f("snippets.import.message", pendingImportedGroups?.count ?? 0, count))
        }
        .alert(L10n.t("snippets.operation.failed"), isPresented: Binding(
            get: { manager.editMode == .inactive && manager.operationErrorMessage != nil },
            set: { if !$0 { manager.operationErrorMessage = nil } }
        )) {
            Button(L10n.t("common.confirm"), role: .cancel) { manager.operationErrorMessage = nil }
        } message: {
            Text(manager.operationErrorMessage ?? "")
        }
    }

    // MARK: - Top Bar

    private var topGlassBar: some View {
        HStack(spacing: 8) {
            Text(L10n.t("window.snippets")).font(.headline).foregroundStyle(GlassPalette.primaryText)
                .accessibilityAddTraits(.isHeader)
                .frame(width: sidebarWidth, alignment: .leading)

            searchField
                .frame(minWidth: 280, idealWidth: 420, maxWidth: 520)

            Spacer(minLength: 8)

            if let feedback {
                Text(feedback).font(.caption).foregroundColor(GlassPalette.secondaryText)
                    .task(id: feedback) { do { try await Task.sleep(nanoseconds: 3_000_000_000); self.feedback = nil } catch {} }
            }
            if manager.canUndoSnippetDeletion {
                Button(L10n.t("snippets.undo.delete")) { manager.undoSnippetDeletion() }
                    .buttonStyle(PreferencesButtonStyle())
            }
            HStack(spacing: 6) {
                toolbarIcon("folder", help: L10n.t("backup.open")) {
                    do { try SnippetBackupArchiver.openDirectory() } catch { importExportError = error.localizedDescription }
                }
                toolbarIcon("square.and.arrow.down", help: L10n.t("snippets.toolbar.import")) {
                    importSnippets()
                }
                .disabled(isImporting)
                toolbarIcon("square.and.arrow.up", help: L10n.t("snippets.toolbar.export")) {
                    exportSnippets()
                }
                toolbarIcon("plus", help: L10n.t("snippets.toolbar.newSnippet")) {
                    createSnippet()
                }
                .keyboardShortcut("n")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 36)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Button { editingSearch = true; searching = true } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel(L10n.t("snippets.search.placeholder"))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(GlassPalette.mutedText)

            if editingSearch {
                TextField(L10n.t("snippets.search.placeholder"), text: $manager.searchQuery)
                    .accessibilityIdentifier("textflash.snippets.search.field")
                    .focused($searching).textFieldStyle(.plain)
                    .onAppear { searching = true }
                    .onChange(of: searching) { if !$0 { editingSearch = false } }
                    .onExitCommand { editingSearch = false }
            } else {
                Button { editingSearch = true } label: {
                    Text(manager.searchQuery.isEmpty ? L10n.t("snippets.search.placeholder") : manager.searchQuery)
                        .lineLimit(1).foregroundStyle(manager.searchQuery.isEmpty ? GlassPalette.mutedText : GlassPalette.primaryText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if !manager.searchQuery.isEmpty {
                Button {
                    manager.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(GlassPalette.mutedText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 28)
        .background(SettingsPalette.hover, in: RoundedRectangle(cornerRadius: 6))
        .overlay { SearchTextCursor().accessibilityHidden(true) }
        .background {
            SnippetNavigationEvents(onOutsideClick: {
                if editingSearch {
                    searching = false
                    editingSearch = false
                }
            }, onArrow: selectAdjacentSnippet)
        }
    }

    private func selectAdjacentSnippet(direction: Int) -> Bool {
        guard manager.editMode == .inactive, !showNewGroupSheet else { return false }
        let items = manager.filteredSnippetItems
        guard !items.isEmpty, !searching || direction > 0 else { return false }
        let index: Int
        if searching {
            searching = false
            editingSearch = false
            index = 0
        } else if let current = items.firstIndex(where: { $0.id == manager.selectedSnippetID }) {
            index = min(max(current + direction, 0), items.count - 1)
        } else {
            index = direction > 0 ? 0 : items.count - 1
        }
        multipleIDs.removeAll()
        manager.selectedSnippetID = items[index].id
        return true
    }

    private func toolbarIcon(
        _ symbol: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(GlassPalette.secondaryText)
                .frame(width: 24, height: 24)
                .background(GlassPalette.field, in: RoundedRectangle(cornerRadius: 6))
                .frame(width: 28, height: 28)
        }
        .buttonStyle(PreferencesButtonStyle(plain: true))
        .accessibilityLabel(help).help(help)
    }

    private var permissionBanner: some View {
        HStack(spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundColor(GlassPalette.warning)

            Text(L10n.t("snippets.permission.banner"))
                .font(.system(size: 12))
                .foregroundColor(GlassPalette.secondaryText)

            Spacer()

            Button {
                EventController.openAccessibilitySettings()
            } label: {
                Text(L10n.t("snippets.permission.open"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(GlassPalette.warning)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(GlassPalette.warning.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(GlassPalette.warning.opacity(0.18)))
        .padding(.horizontal, 16)
    }

    // MARK: - Sidebar

    private var groupSidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionLabel(L10n.t("snippets.group.sidebarTitle"))
                Spacer()
                Button {
                    showNewGroupSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(GlassPalette.secondaryText)
                        .frame(width: 24, height: 24)
                        .background(GlassPalette.field)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(GlassPalette.border))
                }
                .buttonStyle(.plain)
                .help(L10n.t("snippets.group.addHelp"))
            }

            ScrollView {
                LazyVStack(spacing: 4) {
                    allGroupsRow

                    ForEach(manager.groups) { group in
                        groupRow(group)
                            .contextMenu { groupContextMenu(group) }
                            .draggable("group:\(group.id)")
                            .dropDestination(for: String.self) { values, _ in
                                guard let source = manager.groups.firstIndex(where: { "group:\($0.id)" == values.first }), let target = manager.groups.firstIndex(where: { $0.id == group.id }), source != target else { return false }
                                manager.moveGroup(from: IndexSet(integer: source), to: target + (source < target ? 1 : 0))
                                return true
                            }
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(14)
    }

    private var allGroupsRow: some View {
        let selected = manager.selectedGroupID == nil

        return Button {
            manager.selectedGroupID = nil
        } label: {
            HStack(spacing: 8) {
                GroupIcon(systemImage: "tray.full", selected: selected)

                Text(L10n.t("snippets.group.all"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(selected ? GlassPalette.primaryText : GlassPalette.secondaryText)
                    .lineLimit(1)

                Spacer()

                CountPill(value: manager.allSnippetsCount, selected: selected)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? GlassPalette.accentSoft : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(PreferencesButtonStyle(plain: true))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func groupRow(_ group: SnippetGroup) -> some View {
        let selected = manager.selectedGroupID == group.id

        return Button {
            manager.selectedGroupID = group.id
        } label: {
            HStack(spacing: 8) {
                GroupIcon(name: group.name, selected: selected)

                Text(group.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(selected ? GlassPalette.primaryText : GlassPalette.secondaryText)
                    .lineLimit(1)

                Spacer()

                CountPill(value: group.snippets.count, selected: selected)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? GlassPalette.accentSoft : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(PreferencesButtonStyle(plain: true))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func groupContextMenu(_ group: SnippetGroup) -> some View {
        if let index = manager.groups.firstIndex(where: { $0.id == group.id }) {
            reorderActions(index: index, count: manager.groups.count) { dest in manager.moveGroup(from: IndexSet(integer: index), to: dest) }
        }
        Button(L10n.t("common.rename")) {
            renameTarget = group
            groupNameInput = group.name
            showRenameGroupAlert = true
        }
        Divider()
        Button(L10n.t("common.delete"), role: .destructive) {
            pendingGroupDeletion = group
        }
        .disabled(manager.groups.count <= 1)
    }

    // MARK: - Snippets

    private var snippetColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !manager.groups.isEmpty {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(selectedGroupTitle)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(GlassPalette.primaryText)
                        Text(L10n.f("snippets.count", manager.filteredSnippetItems.count))
                            .font(.system(size: 12))
                            .foregroundColor(GlassPalette.secondaryText)
                    }

                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                snippetListArea()
            } else {
                emptyState
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func snippetListArea() -> some View {
        let items = manager.filteredSnippetItems
        if items.isEmpty {
            emptySnippetState(hasSearch: !manager.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            let selected = manager.selectedSnippetID == item.snippet.id
                            let nextSelected = index + 1 < items.count && manager.selectedSnippetID == items[index + 1].snippet.id
                            VStack(spacing: 0) {
                                snippetRow(item)
                                    .simultaneousGesture(TapGesture(count: 2).onEnded { manager.editMode = .existing(item.snippet) })
                                    .contextMenu { snippetContextMenu(item.snippet, groupID: item.groupID) }
                                    .draggable("snippet:\(item.id)")
                                    .dropDestination(for: String.self) { values, _ in
                                        guard let group = manager.groups.first(where: { $0.id == item.groupID }), let source = group.snippets.firstIndex(where: { "snippet:\($0.id)" == values.first }), let target = group.snippets.firstIndex(where: { $0.id == item.id }), source != target else { return false }
                                        manager.moveSnippet(from: IndexSet(integer: source), to: target + (source < target ? 1 : 0), inGroup: group.id)
                                        return true
                                    }
                                if index != items.indices.last {
                                    Rectangle().fill(GlassPalette.border).frame(height: 0.5).accessibilityHidden(true)
                                        .padding(.leading, 12)
                                        .padding(.trailing, 12)
                                        .opacity(selected || nextSelected ? 0 : 1)
                                }
                            }
                            .id(item.id)
                        }
                    }
                    .background(GlassPalette.field)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.never)
                .onChange(of: manager.selectedSnippetID) { id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func snippetRow(_ item: SnippetManager.SnippetListItem) -> some View {
        let snippet = item.snippet
        let selected = multipleIDs.isEmpty ? manager.selectedSnippetID == snippet.id : multipleIDs.contains(snippet.id)

        return Button {
            if NSEvent.modifierFlags.contains(.command) {
                if multipleIDs.isEmpty, let first = manager.selectedSnippetID { multipleIDs.insert(first) }
                if !multipleIDs.insert(snippet.id).inserted { multipleIDs.remove(snippet.id) }
                if multipleIDs.count <= 1 { manager.selectedSnippetID = multipleIDs.first; multipleIDs.removeAll() }
            } else {
                multipleIDs.removeAll()
                manager.selectedSnippetID = snippet.id
            }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(snippet.abbreviation)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundColor(GlassPalette.accent)

                    if manager.selectedGroupID == nil {
                        Text(item.groupName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(GlassPalette.mutedText)
                            .lineLimit(1)
                    }

                    if !snippet.description.isEmpty {
                        Text(snippet.description)
                            .font(.system(size: 12))
                            .foregroundColor(selected ? GlassPalette.primaryText.opacity(0.78) : GlassPalette.secondaryText)
                            .lineLimit(1)
                    }

                }

                SyntaxHighlightedText(text: snippet.expandedText, compact: true)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? GlassPalette.accentSoft : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(PreferencesButtonStyle(plain: true))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("textflash.snippets.row.\(snippet.id.uuidString)")
    }

    @ViewBuilder
    private func snippetContextMenu(_ snippet: Snippet, groupID: UUID) -> some View {
        if let group = manager.groups.first(where: { $0.id == groupID }), let index = group.snippets.firstIndex(where: { $0.id == snippet.id }) {
            reorderActions(index: index, count: group.snippets.count) { dest in manager.moveSnippet(from: IndexSet(integer: index), to: dest, inGroup: groupID) }
        }
        Button(L10n.t("common.edit")) {
            manager.editMode = .existing(snippet)
        }
        Divider()
        Button(L10n.t("common.delete"), role: .destructive) {
            if multipleIDs.count > 1 && multipleIDs.contains(snippet.id) { confirmBatchDeletion = true }
            else { manager.deleteSnippet(snippet, fromGroup: groupID) }
        }
    }

    @ViewBuilder private func reorderActions(index: Int, count: Int, move: @escaping (Int) -> Void) -> some View {
        Button(L10n.t("order.up")) { move(index - 1) }.disabled(index == 0)
        Button(L10n.t("order.down")) { move(index + 2) }.disabled(index + 1 == count)
        Divider()
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailPanel: some View {
        if multipleIDs.count > 1 {
            VStack(spacing: 12) {
                Text(L10n.f("snippets.count", multipleIDs.count))
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let sid = manager.selectedSnippetID,
           let snippet = manager.groups.lazy.flatMap(\.snippets).first(where: { $0.id == sid }) {
            snippetDetail(snippet)
        } else {
            detailEmpty
        }
    }

    private func snippetDetail(_ snippet: Snippet) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    sectionLabel(L10n.t("snippets.detail.title"))
                    // 标题优先用描述，帮助用户一眼识别片段用途；没有描述时回退到缩写。
                    if snippet.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(snippet.abbreviation)
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    } else {
                        Text(snippet.description)
                            .font(.system(size: 22, weight: .semibold))
                            .lineLimit(2)
                    }
                }

                Spacer()

                Button {
                    manager.editMode = .existing(snippet)
                } label: {
                    Label(L10n.t("common.edit"), systemImage: "pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(GlassPalette.primaryText)

                }
                .buttonStyle(PreferencesButtonStyle())
                .keyboardShortcut("e")
                .help(L10n.t("snippets.detail.editHelp"))
            }
            .padding(18)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    DetailField(label: L10n.t("edit.abbreviation"), value: snippet.abbreviation)

                    VStack(alignment: .leading, spacing: 9) {
                        sectionLabel(L10n.t("snippets.expandedText"))

                        SyntaxHighlightedText(text: snippet.expandedText)
                            .font(.system(size: 13))
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(GlassPalette.field)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(GlassPalette.border))
                    }

                    if let group = manager.groups.first(where: { $0.snippets.contains(where: { $0.id == snippet.id }) }) {
                        DetailField(label: L10n.t("edit.group"), value: group.name)
                        if let updatedAt = snippet.updatedAt {
                            DetailField(label: L10n.t("snippet.updated"), value: L10n.formattedDate(updatedAt))
                        }
                    }
                }
                .padding(18)
            }
        }
        .padding(.top, 2)
    }

    private var detailEmpty: some View {
        VStack(spacing: 12) {
            Image(systemName: "text.word.spacing")
                .font(.system(size: 30, weight: .light))
                .foregroundColor(GlassPalette.mutedText.opacity(0.55))
            Text(L10n.t("snippets.detail.empty"))
                .font(.system(size: 13))
                .foregroundColor(GlassPalette.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Empty States

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder")
                .font(.system(size: 30))
                .foregroundColor(GlassPalette.mutedText.opacity(0.55))
            Button(L10n.t("snippets.group.new.title")) { showNewGroupSheet = true }
                .font(.system(size: 13))
                .foregroundColor(GlassPalette.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptySnippetState(hasSearch: Bool) -> some View {
        VStack(spacing: 10) {
            Image(systemName: hasSearch ? "magnifyingglass" : "text.word.spacing")
                .font(.system(size: 28))
                .foregroundColor(GlassPalette.mutedText.opacity(0.55))
            Button(hasSearch ? L10n.t("search.clear") : L10n.t("snippets.toolbar.newSnippet")) {
                if hasSearch { manager.searchQuery = "" } else { createSnippet() }
            }
                .font(.system(size: 13))
                .foregroundColor(GlassPalette.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(GlassPalette.mutedText)
            .textCase(.uppercase)
    }

    private func createSnippet() {
        if let gid = manager.selectedGroupID {
            manager.editMode = .new(inGroup: gid)
        } else if let first = manager.groups.first {
            manager.editMode = .new(inGroup: first.id)
        } else { showNewGroupSheet = true }
    }

    private var selectedGroupTitle: String {
        if let group = manager.selectedGroup {
            return group.name
        }
        return L10n.t("snippets.group.all")
    }

    private func refreshAccessibilityPermission() {
        let granted = EventController.shared.checkPermission()
        hasAccessibilityPermission = granted
        if granted {
            EventController.shared.start()
        }
    }

    private func exportSnippets() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "TextFlash-Snippets.json"
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try manager.exportJSONData().write(to: url, options: .atomic)
            feedback = L10n.t("snippet.exported")
        } catch {
            importExportError = error.localizedDescription
        }
    }

    private func importSnippets() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !isImporting else { return }
        isImporting = true
        let maxSize = maxImportFileSize

        Task {
            do {
                let groups = try await Task.detached(priority: .userInitiated) {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey])
                    if let size = values.fileSize, size > maxSize {
                        throw SnippetImportExportError.importFileTooLarge
                    }
                    let data = try Data(contentsOf: url)
                    if data.count > maxSize {
                        throw SnippetImportExportError.importFileTooLarge
                    }
                    return try SnippetBackupValidator.decodeImportData(data)
                }.value
                pendingImportedGroups = groups
            } catch {
                importExportError = error.localizedDescription
            }
            isImporting = false
        }
    }

}

// MARK: - Soft Glass Components

// 只观察当前片段窗口的事件。点击仍照常交还给原控件。
private struct SnippetNavigationEvents: NSViewRepresentable {
    let onOutsideClick: () -> Void
    let onArrow: (Int) -> Bool

    final class BoundaryView: NSView {
        var onOutsideClick: (() -> Void)?
        var onArrow: ((Int) -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.attachedSheet == nil else { return event }
                if event.type == .keyDown {
                    guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                          (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
                    switch event.specialKey {
                    case .downArrow: return self.onArrow?(1) == true ? nil : event
                    case .upArrow: return self.onArrow?(-1) == true ? nil : event
                    default: return event
                    }
                }
                if !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.onOutsideClick?()
                }
                return event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    func makeNSView(context: Context) -> BoundaryView { BoundaryView() }
    func updateNSView(_ view: BoundaryView, context: Context) {
        view.onOutsideClick = onOutsideClick
        view.onArrow = onArrow
    }
    static func dismantleNSView(_ view: BoundaryView, coordinator: ()) { view.stopMonitoring() }
}

// 整条搜索栏共享指针，包括内边距和两端按钮；不拦截输入、清空或选取文本。
private struct SearchTextCursor: NSViewRepresentable {
    final class CursorView: NSView {
        private var hoverArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        }

        override func mouseEntered(with event: NSEvent) { NSCursor.iBeam.set() }
        override func mouseMoved(with event: NSEvent) { NSCursor.iBeam.set() }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(visibleRect, cursor: .iBeam)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {}
}

private typealias GlassPalette = SettingsPalette

private struct CountPill: View {
    let value: Int
    let selected: Bool

    var body: some View {
        Text("\(value)")
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(selected ? GlassPalette.primaryText : GlassPalette.mutedText)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(selected ? GlassPalette.accent.opacity(0.10) : GlassPalette.field)
            .clipShape(Capsule())
    }
}

private struct GroupIcon: View {
    let name: String
    var systemImage: String?
    let selected: Bool

    private var letter: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "#" }
        return String(first).uppercased()
    }

    var body: some View {
        Group {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            } else {
                Text(letter)
                    .font(.system(size: 10, weight: .semibold))
            }
        }
            .foregroundColor(selected ? .white : GlassPalette.accent)
            .frame(width: 18, height: 18)
            .background(selected ? GlassPalette.accent : GlassPalette.accent.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    init(name: String = "", systemImage: String? = nil, selected: Bool) {
        self.name = name
        self.systemImage = systemImage
        self.selected = selected
    }
}

private struct DetailField: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(GlassPalette.mutedText)
                .textCase(.uppercase)
            Text(value)
                .font(.system(size: 13))
                .foregroundColor(GlassPalette.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}


// MARK: - Preview

#if !DISABLE_PREVIEWS
#Preview {
    SnippetManagerView(manager: SnippetManager())
}
#endif
