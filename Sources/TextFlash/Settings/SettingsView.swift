import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @State private var hasAccessibilityPermission = EventController.shared.checkPermission()
    @State private var launchAtLogin = LoginItemController.isEnabled
    @State private var settingsErrorMessage: String?
    @State private var appList: SettingsAppList?
    @State private var exclusionsCount = EventController.shared.excludedBundleIDs.count
    @State private var unicodeCount = EventController.shared.unicodeBundleIDs.count
    @State private var showsAdvancedCompatibility = false

    @State private var page = PreferencesPage.general
    @AppStorage(PreferencesTheme.key) private var theme = PreferencesTheme.automatic

    var body: some View {
        PreferencesNavigation(page: $page) {
            VStack(alignment: .leading, spacing: 18) {
                switch page {
                case .general:
                    PreferencesGroup(title: L10n.t("settings.group.application")) {
                        SettingsSection(icon: "circle.lefthalf.filled", title: L10n.t("settings.appearance")) {
                            PreferencesSegments(selection: $theme, options: PreferencesTheme.allCases) { L10n.t("settings.theme.\($0.rawValue)") }
                                .accessibilityLabel(L10n.t("settings.appearance"))
                        }
                        PreferencesDivider(); languageSection
                        PreferencesDivider(); launchSection
                    }
                    PreferencesGroup(title: L10n.t("settings.group.expansion")) {
                        triggerModeSection
                        PreferencesDivider(); soundSection
                    }
                case .privacy:
                    PreferencesGroup(title: L10n.t("settings.page.privacy")) {
                        permissionSection
                        PreferencesDivider(); exclusionSection
                    }
                    PreferencesGroup(title: L10n.t("settings.compatibility.title")) {
                        unicodeSection
                        PreferencesDivider(); deletionDelaySection
                    }
                case .version:
                    versionSection.background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .preferencesDropdownLayer(for: AppLanguage.self)
        .buttonStyle(PreferencesButtonStyle())
        .tint(SettingsPalette.accent)
        .onChange(of: theme) { $0.apply() }
        .sheet(item: $appList) { list in
            AppListSettingsView(list: list)
        }
        .onAppear(perform: refreshAccessibilityPermission)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAccessibilityPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: .textFlashExclusionsDidChange)) { _ in
            exclusionsCount = EventController.shared.excludedBundleIDs.count
        }
        .onReceive(NotificationCenter.default.publisher(for: .textFlashUnicodeAppsDidChange)) { _ in
            unicodeCount = EventController.shared.unicodeBundleIDs.count
        }
        .alert(L10n.t("snippets.operation.failed"), isPresented: Binding(
            get: { settingsErrorMessage != nil },
            set: { if !$0 { settingsErrorMessage = nil } }
        )) {
            Button(L10n.t("common.confirm"), role: .cancel) { settingsErrorMessage = nil }
        } message: {
            Text(settingsErrorMessage ?? "")
        }
    }

    private var languageSection: some View {
        SettingsSection(
            icon: "globe",
            title: L10n.t("settings.language.title")
        ) {
            PreferencesDropdown(label: L10n.t("settings.language.title"), options: AppLanguage.allCases,
                                selected: settings.language.id, title: \.displayName) { settings.language = $0 }
        }
    }

    private var permissionSection: some View {
        SettingsSection(
            icon: hasAccessibilityPermission ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
            title: L10n.t("settings.permission.title"),
            subtitle: hasAccessibilityPermission
                ? L10n.t("settings.permission.enabled")
                : L10n.t("settings.permission.disabled"),
            action: openAccessibilitySettingsIfNeeded
        ) {
            Button {
                openAccessibilitySettingsIfNeeded()
            } label: {
                Label(
                    hasAccessibilityPermission
                        ? L10n.t("settings.permission.authorizedButton")
                        : L10n.t("settings.permission.button"),
                    systemImage: hasAccessibilityPermission ? "checkmark.circle" : "lock.open"
                )
            }
        }
    }

    private var launchSection: some View {
        SettingsSection(
            icon: "power",
            title: L10n.t("settings.launch.toggle")
        ) {
            Toggle(L10n.t("settings.launch.toggle"), isOn: Binding(
                get: { launchAtLogin },
                set: { enabled in
                    do {
                        try LoginItemController.setEnabled(enabled)
                        launchAtLogin = LoginItemController.isEnabled
                    } catch {
                        launchAtLogin = LoginItemController.isEnabled
                        settingsErrorMessage = error.localizedDescription
                    }
                }
            ))
            .toggleStyle(PreferencesSwitch())
        }
    }

    private var triggerModeSection: some View {
        SettingsSection(
            icon: "text.word.spacing",
            title: L10n.t("settings.triggerMode.title"),
            subtitle: L10n.t("settings.triggerMode.subtitle")
        ) {
            PreferencesSegments(selection: $settings.triggerMatchingMode, options: TriggerMatchingMode.allCases, title: \.displayName)
                .accessibilityLabel(L10n.t("settings.triggerMode.title"))
        }
    }

    private var soundSection: some View {
        SettingsSection(
            icon: "speaker.wave.2",
            title: L10n.t("settings.sound.title")
        ) {
            Toggle(L10n.t("settings.sound.toggle"), isOn: $settings.playExpansionSound)
                .toggleStyle(PreferencesSwitch())
        }
    }

    private var exclusionSection: some View {
        SettingsSection(
            icon: "nosign.app",
            title: L10n.t("settings.exclusions.title"),
            subtitle: L10n.t("settings.exclusions.subtitle"),
            action: { appList = .exclusions }
        ) {
            HStack(spacing: 8) {
                InfoPopoverButton(
                    title: L10n.t("settings.exclusions.info.title"),
                    message: L10n.t("settings.exclusions.info.message")
                )

                Text("\(exclusionsCount)")
                    .font(.system(.body, design: .rounded))
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.secondary.opacity(0.12)))

                Button(L10n.t("settings.exclusions.manage")) { appList = .exclusions }
            }
        }
    }

    private var unicodeSection: some View {
        SettingsSection(
            icon: "character.cursor.ibeam",
            title: L10n.t("settings.unicode.title"),
            subtitle: L10n.t("settings.unicode.subtitle"),
            action: { appList = .unicode }
        ) {
            HStack(spacing: 8) {
                Text("\(unicodeCount)").monospacedDigit().foregroundStyle(SettingsPalette.secondaryText)
                Button(L10n.t("settings.exclusions.manage")) { appList = .unicode }
            }
        }
    }

    private var deletionDelaySection: some View {
        DisclosureGroup(isExpanded: $showsAdvancedCompatibility) {
            SettingsSection(
                icon: "timer",
                title: L10n.t("settings.deletionDelay.title"),
                subtitle: L10n.t("settings.deletionDelay.subtitle")
            ) {
                HStack(spacing: 8) {
                    Stepper(value: Binding(
                        get: { min(max(settings.deletionSettleDelayPerCharacter, 0), 200) },
                        set: { settings.deletionSettleDelayPerCharacter = $0 }
                    ), in: 0...200, step: 5) {
                        Text(L10n.f("settings.deletionDelay.value", settings.deletionSettleDelayPerCharacter.formatted()))
                            .monospacedDigit()
                    }
                    .accessibilityLabel(L10n.t("settings.deletionDelay.title"))
                    Button(L10n.t("settings.deletionDelay.reset")) { settings.deletionSettleDelayPerCharacter = 20 }
                        .disabled(settings.deletionSettleDelayPerCharacter == 20)
                }
            }
        } label: {
            Text(L10n.t("settings.compatibility.advanced"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var versionSection: some View {
        SettingsSection(
            icon: "arrow.triangle.2.circlepath",
            title: L10n.t("settings.version.title"),
            subtitle: L10n.f(
                "settings.version.subtitle",
                AppVersion.displayCurrent,
                AppVersion.displayBuild
            ),
            action: UpdateChecker.shared.isDevBuild ? nil : { AppDelegate.shared?.showUpdateWindow() }
        ) {
            if UpdateChecker.shared.isDevBuild { Text(L10n.t("update.dev")).font(.caption) } else {
                Button(L10n.t("settings.version.check")) { AppDelegate.shared?.showUpdateWindow() }
            }
        }
    }

    private func openAccessibilitySettingsIfNeeded() {
        guard !hasAccessibilityPermission else { return }
        EventController.openAccessibilitySettings()
    }

    private func refreshAccessibilityPermission() {
        let granted = EventController.shared.checkPermission()
        hasAccessibilityPermission = granted
        if granted {
            EventController.shared.start()
        }
    }
}

private struct InfoPopoverButton: View {
    let title: String
    let message: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
        }
        .buttonStyle(PreferencesButtonStyle(plain: true))
        .foregroundColor(.secondary)
        .accessibilityLabel(title)
        .help(title)
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                Text(message)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 260, alignment: .leading)
            .padding(14)
        }
    }
}

private enum SettingsAppList: String, Identifiable {
    case exclusions, unicode

    var id: Self { self }
    var icon: String { self == .exclusions ? "nosign.app" : "character.cursor.ibeam" }
    var changeNotification: Notification.Name { self == .exclusions ? .textFlashExclusionsDidChange : .textFlashUnicodeAppsDidChange }
    var bundleIDs: Set<String> {
        get { self == .exclusions ? EventController.shared.excludedBundleIDs : EventController.shared.unicodeBundleIDs }
        nonmutating set {
            if self == .exclusions { EventController.shared.excludedBundleIDs = newValue }
            else { EventController.shared.unicodeBundleIDs = newValue }
        }
    }

    func label(_ suffix: String) -> String { L10n.t("\(rawValue).\(suffix)") }
}

private struct AppListSettingsView: View {
    let list: SettingsAppList
    @Environment(\.dismiss) private var dismiss
    @State private var bundleIDs: [String]
    @State private var errorMessage: String?

    init(list: SettingsAppList) {
        self.list = list
        _bundleIDs = State(initialValue: list.bundleIDs.sorted())
    }

    var body: some View {
        ZStack {
            SettingsPalette.window
                .ignoresSafeArea()

            VStack(spacing: 14) {
                header

                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(16)
        }
        .frame(width: 520, height: 420)
        .scrollIndicators(.hidden)
        .onReceive(NotificationCenter.default.publisher(for: list.changeNotification)) { _ in
            refresh()
        }
        .alert(L10n.t("exclusions.addFailed.title"), isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(L10n.t("common.confirm"), role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: list.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(SettingsPalette.accent)
                .frame(width: 30, height: 30)
                .background(SettingsPalette.accent.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(list.label("title"))
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(SettingsPalette.primaryText)

            Spacer()

            HStack(spacing: 6) {
                sheetIconButton("scope", help: L10n.t("exclusions.addCurrent")) {
                    addCurrentApplication()
                }

                sheetIconButton("plus", help: L10n.t("exclusions.choose")) {
                    chooseApplication()
                }

                sheetIconButton("trash", help: list.label("clear"), disabled: bundleIDs.isEmpty) {
                    clearAll()
                }

                Button(L10n.t("common.done")) {
                    dismiss()
                }
                .buttonStyle(PreferencesButtonStyle())
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var content: some View {
        if bundleIDs.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundColor(SettingsPalette.mutedText.opacity(0.55))
                Text(list.label("empty"))
                    .font(.system(size: 13))
                    .foregroundColor(SettingsPalette.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(bundleIDs, id: \.self) { bundleID in
                        appRow(bundleID)
                        if bundleID != bundleIDs.last { PreferencesDivider() }
                    }
                }
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func appRow(_ bundleID: String) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: appIcon(for: bundleID))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)
                .frame(width: 28, height: 28)
                .background(SettingsPalette.field)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(SettingsPalette.border))

            VStack(alignment: .leading, spacing: 2) {
                Text(appName(for: bundleID))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(SettingsPalette.primaryText)
                Text(bundleID)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(SettingsPalette.mutedText)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                remove(bundleID)
            } label: {
                Image(systemName: "minus.circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(SettingsPalette.warning)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(PreferencesButtonStyle(plain: true))
            .accessibilityLabel("\(list.label("remove")) \(appName(for: bundleID))")
            .help(list.label("remove"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func sheetIconButton(
        _ symbol: String,
        help: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(disabled ? SettingsPalette.mutedText.opacity(0.55) : SettingsPalette.secondaryText)
                .frame(width: 30, height: 30)
                .background(SettingsPalette.field)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(SettingsPalette.border))
        }
        .buttonStyle(PreferencesButtonStyle(plain: true))
        .disabled(disabled)
        .accessibilityLabel(help)
        .help(help)
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("exclusions.choose")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.applicationBundle]

        guard panel.runModal() == .OK else { return }
        let ids = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        if !ids.isEmpty { list.bundleIDs.formUnion(ids); refresh() }
        let skippedCount = panel.urls.count - ids.count
        if skippedCount > 0 { errorMessage = L10n.f("settings.apps.skipped", skippedCount) }
    }

    private func addCurrentApplication() {
        guard let app = EventController.shared.exclusionTargetApplication() else {
            errorMessage = L10n.t("exclusions.addFailed.message")
            return
        }
        list.bundleIDs.insert(app.bundleID)
        refresh()
    }

    private func remove(_ bundleID: String) {
        list.bundleIDs.remove(bundleID)
        refresh()
    }

    private func clearAll() {
        list.bundleIDs = []
        refresh()
    }

    private func refresh() {
        bundleIDs = list.bundleIDs.sorted()
    }

    private func appName(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              let bundle = Bundle(url: url) else {
            return bundleID
        }
        return bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
    }

    private func appIcon(for bundleID: String) -> NSImage {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return NSWorkspace.shared.icon(for: .application)
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 32, height: 32)
        return icon
    }
}

private struct SettingsSection<Accessory: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    var action: (() -> Void)?
    @ViewBuilder var accessory: Accessory

    init(
        icon: String,
        title: String,
        subtitle: String = "",
        action: (() -> Void)? = nil,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.action = action
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if let action {
                Button(action: action) {
                    labelContent
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                labelContent
            }

            Spacer(minLength: 16)
            accessory
        }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 46)
    }

    private var labelContent: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(SettingsPalette.secondaryText)
                .frame(width: 18).accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(SettingsPalette.primaryText)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11)).foregroundColor(SettingsPalette.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if !DISABLE_PREVIEWS
#Preview {
    SettingsView()
}
#endif
