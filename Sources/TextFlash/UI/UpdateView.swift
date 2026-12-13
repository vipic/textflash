import SwiftUI

private enum Local {
    static let notesHeight: CGFloat = 140
    static let progressSpace: CGFloat = 32
}

enum UpdateState {
    case upToDate(version: String, build: String, lastCheckDate: Date?, lastReleaseNotes: String?)
    case updateAvailable(result: UpdateChecker.UpdateResult)
    case checking
    case downloading(progress: Double)
    case installing
    case error(String)
    case installationFailed(message: String, logURL: URL?)
}

struct UpdateView: View {
    @ObservedObject private var settings = AppSettings.shared
    let state: UpdateState
    let releaseNotes: String?
    let currentVersion: String?
    let latestVersion: String?
    var onUpdate: (() -> Void)?
    var onCancel: (() -> Void)?

    var body: some View {
        ZStack {
            SoftTheme.window
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 68, height: 68)
                    .padding(.top, 30)
                    .padding(.bottom, 14)

                headingRow
                    .padding(.bottom, 5)

                versionRow
                    .padding(.bottom, 8)

                if case .upToDate(_, _, let lastCheck, _) = state, let date = lastCheck {
                    lastCheckedRow(date)
                        .padding(.bottom, 18)
                } else {
                    Color.clear.frame(height: 0)
                        .padding(.bottom, 18)
                }

                if showsReleaseNotes {
                    if let notes = releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                        changelogSection(notes)
                    }
                    if case .upToDate = state {
                        Color.clear.frame(height: 12)
                    } else {
                        progressSlot
                    }
                }

                buttonRow
            }
            .padding(.horizontal, 40)
            .padding(.bottom, 28)
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .preferredColorScheme(.light)
    }

    private var showsReleaseNotes: Bool {
        switch state {
        case .updateAvailable, .downloading, .installing: return true
        case .upToDate: return releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        default: return false
        }
    }

    @ViewBuilder
    private var headingRow: some View {
        HStack(spacing: 8) {
            switch state {
            case .upToDate:
                Text(L10n.t("update.upToDate"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(SoftTheme.primaryText)
                ZStack {
                    Circle()
                        .fill(SoftTheme.success)
                        .frame(width: 18, height: 18)
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                }
            case .updateAvailable, .downloading, .installing:
                Text(L10n.t("update.available"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(SoftTheme.primaryText)
                Circle()
                    .fill(SoftTheme.accent)
                    .frame(width: 8, height: 8)
                    .shadow(color: SoftTheme.accent.opacity(0.28), radius: 6)
            case .checking:
                Text(L10n.t("update.checking"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(SoftTheme.primaryText)
                ProgressView()
                    .scaleEffect(0.7)
                    .frame(width: 18, height: 18)
            case .error, .installationFailed:
                Text(L10n.t(failureTitleKey))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(SoftTheme.primaryText)
            }
        }
    }

    private var failureTitleKey: String {
        if case .installationFailed = state { return "update.installationFailed" }
        return "update.failed"
    }

    private func lastCheckedRow(_ date: Date) -> some View {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = settings.language.localizationCode.map(Locale.init(identifier:)) ?? .current
        let relative = abs(Date().timeIntervalSince(date)) < 3
            ? L10n.t("update.justNow")
            : formatter.localizedString(for: date, relativeTo: Date())

        return Text(String(format: L10n.t("update.lastChecked"), relative))
            .font(.system(size: 12))
            .foregroundColor(SoftTheme.secondaryText)
    }

    @ViewBuilder
    private var versionRow: some View {
        switch state {
        case .upToDate(let version, let build, _, _):
            Text("\(L10n.t("update.current")) v\(UpdateChecker.displayVersion(version)) · Build \(build)")
                .font(.system(size: 13))
                .foregroundColor(SoftTheme.secondaryText)
        case .updateAvailable(let result):
            versionTransition(current: result.currentVersion, latest: result.latestVersion)
        case .checking:
            EmptyView()
        case .downloading:
            if let currentVersion, let latestVersion {
                versionTransition(current: currentVersion, latest: latestVersion)
            } else {
                EmptyView()
            }
        case .installing:
            Text(L10n.t("update.installingMessage"))
                .font(.system(size: 13))
                .foregroundColor(SoftTheme.secondaryText)
        case .error(let message), .installationFailed(let message, _):
            Text(message)
                .font(.system(size: 13))
                .foregroundColor(SoftTheme.secondaryText)
        }
    }

    private func versionTransition(current: String, latest: String) -> some View {
        HStack(spacing: 6) {
            Text("\(L10n.t("update.current")) v\(UpdateChecker.displayVersion(current))")
                .foregroundColor(SoftTheme.secondaryText)
            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(SoftTheme.mutedText)
            Text("\(L10n.t("update.latest")) v\(UpdateChecker.displayVersion(latest))")
                .fontWeight(.medium)
                .foregroundColor(SoftTheme.primaryText)
        }
        .font(.system(size: 13))
    }

    private func changelogSection(_ notes: String) -> some View {
        let items = parseChangelog(notes)

        return VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("update.whatsNew"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(SoftTheme.mutedText)
                .textCase(.uppercase)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 6) {
                    if items.isEmpty {
                        Text(verbatim: notes)
                    } else {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 10) {
                                Circle()
                                    .fill(SoftTheme.accent)
                                    .frame(width: 6, height: 6)
                                    .padding(.top, 5)
                                Text(verbatim: item)
                            }
                        }
                    }
                }
                .font(.system(size: 13))
                .foregroundColor(SoftTheme.secondaryText)
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: Local.notesHeight)
        }
        .padding(.top, 12)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(SoftTheme.border)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private var buttonRow: some View {
        switch state {
        case .upToDate:
            HStack {
                Spacer()
                Button(L10n.t("update.ok")) { onCancel?() }
            }
        case .updateAvailable, .downloading, .installing:
            HStack(spacing: 10) {
                if let progress = downloadProgress {
                    Text("\(L10n.t("update.downloading")) \(Int(progress * 100))%")
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundColor(SoftTheme.secondaryText)
                }
                Spacer()
                Button(L10n.t("update.cancel")) { onCancel?() }
                Button(L10n.t("update.updateButton")) { onUpdate?() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(downloadProgress != nil)
            }
            .disabled(isInstalling)
            .opacity(isInstalling ? 0 : 1)
            .accessibilityHidden(isInstalling)

        case .checking:
            EmptyView()
        case .error, .installationFailed:
            HStack {
                Spacer()
                if case .installationFailed(_, let logURL?) = state {
                    Button(L10n.t("update.showInstallLog")) {
                        NSWorkspace.shared.activateFileViewerSelecting([logURL])
                    }
                }
                Button(L10n.t("update.ok")) { onCancel?() }
            }
        }
    }

    private var downloadProgress: Double? {
        guard case .downloading(let progress) = state else { return nil }
        return min(max(progress, 0), 1)
    }

    private var isInstalling: Bool {
        if case .installing = state { return true }
        return false
    }

    // 间距始终参与布局，进度条只在这段间距的中央绘制。
    private var progressSlot: some View {
        Color.clear
            .frame(height: Local.progressSpace)
            .overlay {
                if let progress = downloadProgress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(SoftTheme.accent)
                        .accessibilityLabel(L10n.t("update.downloading"))
                }
            }
    }

    private func parseChangelog(_ body: String) -> [String] {
        body
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("-") || $0.hasPrefix("*") }
            .map { line -> String in
                guard let index = line.firstIndex(where: { $0 != "-" && $0 != "*" && $0 != " " }) else {
                    return ""
                }
                return String(line[index...]).trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
    }
}
