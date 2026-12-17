import AppKit
import OSLog

/// 展开成功提示音——播放随应用打包的自制音效，不依赖系统音效名称。
///
/// 只在主线程调用；`EventController` 的写入完成回调已经位于主队列。
@MainActor
enum ExpansionSound {
    private static let resourceName = "ExpansionSuccess"
    private static let resourceExtension = "wav"
    private static let log = Logger(subsystem: "com.nekutai.textflash", category: "sound")
    private static var cachedSound: NSSound?

    /// 是否开启提示音，未写入过该键时默认开启。
    static var isEnabled: Bool {
        AppPreferences.defaults.object(forKey: AppSettingsKeys.playExpansionSound) as? Bool ?? true
    }

    /// 按设置播放提示音。
    static func playIfEnabled() {
        guard isEnabled else { return }
        play()
    }

    static func play() {
        let sound = cachedSound ?? makeSound()
        cachedSound = sound
        guard let sound else { return }
        // 连续快速展开时从头播放，避免第二次播放被系统忽略。
        sound.stop()
        sound.play()
    }

    /// 从资源包加载音效。SwiftPM `.process` 会把子目录内容平铺到 bundle 根目录，
    /// 因此这里不传 `subdirectory`。
    private static func makeSound() -> NSSound? {
        guard let url = AppResourceBundle.main.url(
            forResource: resourceName,
            withExtension: resourceExtension
        ) else {
            log.error("缺少展开提示音资源: \(resourceName, privacy: .public).\(resourceExtension, privacy: .public)")
            return nil
        }
        return NSSound(contentsOf: url, byReference: false)
    }
}
