import Foundation

extension Notification.Name {
    static let textFlashLanguageDidChange = Notification.Name("TextFlashLanguageDidChange")
    static let textFlashTriggerMatchingModeDidChange = Notification.Name("TextFlashTriggerMatchingModeDidChange")
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans
    case en

    var id: String { rawValue }

    var localizationCode: String? {
        switch self {
        case .system:
            return nil
        case .zhHans:
            return "zh-Hans"
        case .en:
            return "en"
        }
    }

    var displayName: String {
        switch self {
        case .system:
            return L10n.t("settings.language.system")
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        }
    }
}

enum TriggerMatchingMode: String, CaseIterable, Identifiable {
    case anywhere
    case boundary

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .anywhere:
            return L10n.t("settings.triggerMode.anywhere")
        case .boundary:
            return L10n.t("settings.triggerMode.boundary")
        }
    }
}

enum DeletionDelay {
    static let allowedRange: ClosedRange<Double> = 0...200
    static let defaultValue: Double = 5

    static func isValid(_ value: Double) -> Bool {
        value.isFinite && allowedRange.contains(value)
    }

    static func effectiveValue(_ value: Double?) -> Double {
        guard let value, isValid(value) else { return defaultValue }
        return value
    }

    static func settleMilliseconds(backspaceCount: Int, configuredDelay: Double?) -> Int {
        let wait = Double(max(0, backspaceCount)) * effectiveValue(configuredDelay)
        return Int(min(wait, 10_000))
    }
}

enum AppPreferences {
    private static let isolatedSuite: String? = {
#if DEBUG
        if let suite = ProcessInfo.processInfo.environment["TEXTFLASH_E2E_DEFAULTS"],
           suite.hasPrefix("com.nekutai.textflash.e2e-prefs.") { return suite }
#endif
        return nil
    }()

    static var isIsolated: Bool { isolatedSuite != nil }
    static var defaults: UserDefaults { isolatedSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }
}

enum AppSettingsKeys {
    static let hasPresentedSnippetWindow = "TextFlashHasPresentedSnippetWindow"
    static let language = "TextFlashAppLanguage"
    static let deletionDelay = "TextFlashDeletionSettleDelayPerCharacter"
    static let triggerMatchingMode = "TextFlashTriggerMatchingMode"
    static let playExpansionSound = "TextFlashPlayExpansionSound"
    static let excludedBundleIDs = "TextFlashExcludedBundleIDs"
    static let pasteBundleIDs = "TextFlashPasteBundleIDs"
    static let unicodeInputBundleIDs = "TextFlashUnicodeBundleIDs"
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var language: AppLanguage {
        didSet {
            AppPreferences.defaults.set(language.rawValue, forKey: AppSettingsKeys.language)
            NotificationCenter.default.post(name: .textFlashLanguageDidChange, object: self)
        }
    }
    @Published var deletionSettleDelayPerCharacter: Double {
        didSet {
            AppPreferences.defaults.set(deletionSettleDelayPerCharacter, forKey: AppSettingsKeys.deletionDelay)
        }
    }
    @Published var triggerMatchingMode: TriggerMatchingMode {
        didSet {
            AppPreferences.defaults.set(triggerMatchingMode.rawValue, forKey: AppSettingsKeys.triggerMatchingMode)
            NotificationCenter.default.post(name: .textFlashTriggerMatchingModeDidChange, object: self)
        }
    }
    @Published var playExpansionSound: Bool {
        didSet {
            AppPreferences.defaults.set(playExpansionSound, forKey: AppSettingsKeys.playExpansionSound)
        }
    }

    private init() {
        let stored = AppPreferences.defaults.string(forKey: AppSettingsKeys.language)
        language = stored.flatMap(AppLanguage.init(rawValue:)) ?? .system
        let storedDelay = AppPreferences.defaults.object(forKey: AppSettingsKeys.deletionDelay) as? Double
        deletionSettleDelayPerCharacter = DeletionDelay.effectiveValue(storedDelay)
        let storedTriggerMode = AppPreferences.defaults.string(forKey: AppSettingsKeys.triggerMatchingMode)
        triggerMatchingMode = storedTriggerMode.flatMap(TriggerMatchingMode.init(rawValue:)) ?? .anywhere
        playExpansionSound = AppPreferences.defaults.object(forKey: AppSettingsKeys.playExpansionSound) as? Bool ?? true
    }
}

enum L10n {
    /// 直接读 UserDefaults，避免 MainActor 依赖，非主线程也能安全调用
    private static var currentLanguageCode: String? {
        let raw = AppPreferences.defaults.string(forKey: AppSettingsKeys.language)
        return raw.flatMap(AppLanguage.init(rawValue:))?.localizationCode
    }

    static func t(_ key: String) -> String {
        let resources = AppResourceBundle.main
        let bundle: Bundle
        if let code = currentLanguageCode,
           let resourcePath = resources.resourcePath {
            // .lproj 是目录，不能用 path(forResource:ofType:)（只查文件）
            let lproj = (resourcePath as NSString).appendingPathComponent("\(code).lproj")
            if let localizedBundle = Bundle(path: lproj) {
                bundle = localizedBundle
            } else {
                bundle = resources
            }
        } else {
            bundle = resources
        }

        return NSLocalizedString(key, bundle: bundle, comment: "")
    }

    static func f(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: t(key), arguments: arguments)
    }

    /// 按界面语言格式化用户可见日期：中文界面输出「2026年11月6日 11:31」，其他语言跟随系统 locale。
    static func formattedDate(_ date: Date) -> String {
        let isChinese: Bool
        if let code = currentLanguageCode {
            isChinese = code.hasPrefix("zh")
        } else {
            isChinese = Locale.current.language.languageCode?.identifier.hasPrefix("zh") ?? false
        }
        guard isChinese else {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "y年M月d日 HH:mm"
        return formatter.string(from: date)
    }
}
