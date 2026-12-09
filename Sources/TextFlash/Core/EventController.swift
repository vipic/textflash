import Cocoa
import Carbon.HIToolbox
import CoreGraphics
import OSLog

extension Notification.Name {
    static let textFlashExclusionsDidChange = Notification.Name("TextFlashExclusionsDidChange")
    static let textFlashUnicodeAppsDidChange = Notification.Name("TextFlashUnicodeAppsDidChange")
}

// MARK: - EventController

/// 全系统文本展开控制器——单例模式，通过 CGEvent tap 全局监听键盘事件，
/// 匹配预设缩写并注入展开文本。
///
/// ## 使用方式
/// ```swift
/// // 注册缩写
/// EventController.shared.addSnippet("addr", expansion: "123 Main Street, Springfield, IL 62701")
/// EventController.shared.addSnippet("sig", expansion: "Best regards,\nNekutai")
///
/// // 启动监听
/// EventController.shared.start()
///
/// // 停止监听
/// EventController.shared.stop()
/// ```
///
/// ## 注入流程
/// 1. 用户输入缩写 + 触发字符（空格/回车/Tab/标点）
/// 2. `discardMarkedText()` 清除输入法组合缓冲区
/// 3. 延时 5ms 确保 discard 生效
/// 4. 发送退格事件删除已输入缩写
/// 5. 通过 Accessibility 或 Unicode 事件注入展开文本
/// 6. 必要时注入触发字符，保留后续输入的正常流程
public final class EventController {
    // MARK: - Singleton

    public static let shared = EventController()

    private init() {
        observeApplicationActivation()
        refreshLastNonTextFlashApplication()
    }

    // MARK: - Properties

    /// 事件 tap 引用
    private var eventTap: CFMachPort?
    /// RunLoop 事件源
    private var runLoopSource: CFRunLoopSource?
    /// 当前输入缓冲区（调试用）
    var inputBuffer = ""
    /// 是否正在运行（调试用）
    var isRunning = false
    private var injectionInProgress = false
    /// 是否正在注入（调试用）
    var isInjecting: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return injectionInProgress
    }
    /// Event tap 自动恢复次数（调试用）
    var tapRecoveryCount = 0
    private let stateLock = NSRecursiveLock()
    private var lastNonTextFlashApplication: FocusedApplicationInfo?
    private var activationObserver: NSObjectProtocol?
    /// 前缀树
    private let matcher = SnippetMatcher()
    /// 缩写→展开文本字典（用于快速查询完整展开）
    private var snippets: [String: String] = [:]
    /// 触发字符集——当这些字符出现时触发匹配检查
    public let triggerCharacters = AbbreviationRule.delimiters
    /// 注入时的事件源标记值（防止自触发）
    private static let injectionTag: Int64 = 0x53_4E_49_50  // "SNIP" in hex
    /// 注入诊断日志：只记录 bundle id 与策略，不写正文
    private static let log = Logger(subsystem: "com.nekutai.textflash", category: "injection")
    /// AX 写入后复查延迟：等待异步落地的应用更新可观测属性
    private static let silentInsertionRecheckDelay = 60

    public var excludedBundleIDs: Set<String> {
        get {
            Set(UserDefaults.standard.stringArray(forKey: AppSettingsKeys.excludedBundleIDs) ?? [])
        }
        set {
            UserDefaults.standard.set(Array(newValue).sorted(), forKey: AppSettingsKeys.excludedBundleIDs)
            NotificationCenter.default.post(name: .textFlashExclusionsDidChange, object: self)
        }
    }

    public var unicodeBundleIDs: Set<String> {
        get {
            Set(UserDefaults.standard.stringArray(forKey: AppSettingsKeys.unicodeInputBundleIDs) ?? [])
        }
        set {
            UserDefaults.standard.set(Array(newValue).sorted(), forKey: AppSettingsKeys.unicodeInputBundleIDs)
            NotificationCenter.default.post(name: .textFlashUnicodeAppsDidChange, object: self)
        }
    }

    // MARK: - Public API

    /// 启动全局键盘事件监听。返回 false 表示权限不足（静默失败，不弹窗）。
    /// 权限提示在用户交互时懒加载触发（打开片段窗口/添加片段时）。
    @discardableResult
    public func start() -> Bool {
        stateLock.lock()
        if isRunning {
            stateLock.unlock()
            return true
        }
        stateLock.unlock()
        guard checkPermission() else {
            return false
        }
        guard setupEventTap() else {
            stateLock.lock()
            isRunning = false
            stateLock.unlock()
            return false
        }
        stateLock.lock()
        isRunning = true
        stateLock.unlock()
        return true
    }

    /// 尝试验证并启动——权限不足时只触发系统权限提示。
    @discardableResult
    public func startWithPrompt() -> Bool {
        if start() { return true }
        requestPermission()
        return false
    }

    /// 停止监听并释放所有事件源
    public func stop() {
        stateLock.lock(); defer { stateLock.unlock() }
        guard isRunning else { return }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            self.eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            self.runLoopSource = nil
        }
        inputBuffer = ""
        isRunning = false
    }

    /// 重新启动（权限变更后调用）
    public func restart() {
        stop()
        start()
    }

    /// 添加一条文本缩写
    public func addSnippet(_ abbreviation: String, expansion: String) {
        guard !abbreviation.isEmpty, !expansion.isEmpty else { return }
        stateLock.lock(); defer { stateLock.unlock() }
        snippets[abbreviation] = expansion
        matcher.insert(abbreviation: abbreviation, expansion: expansion)
    }

    /// 移除一条文本缩写
    public func removeSnippet(_ abbreviation: String) {
        stateLock.lock(); defer { stateLock.unlock() }
        snippets.removeValue(forKey: abbreviation)
        matcher.remove(abbreviation: abbreviation)
    }

    /// 清除所有缩写
    public func removeAllSnippets() {
        stateLock.lock(); defer { stateLock.unlock() }
        snippets.removeAll()
        matcher.clear()
    }

    /// 已加载的缩写列表（调试用）
    var loadedAbbreviations: [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        return Array(snippets.keys)
    }

    /// 查询缩写的展开文本（调试用）
    func expansionFor(_ abbreviation: String) -> String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return snippets[abbreviation]
    }

    // MARK: - Permission

    /// 检查辅助功能权限
    public func checkPermission() -> Bool {
        return AXIsProcessTrusted()
    }

    /// 请求辅助功能权限——只触发系统授权流程，不叠加应用内提示窗。
    @discardableResult
    public func requestPermission() -> Bool {
        guard !checkPermission() else { return true }

        let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue(): true] as CFDictionary
        let trustedAfterPrompt = AXIsProcessTrustedWithOptions(options)
        return trustedAfterPrompt || AXIsProcessTrusted()
    }

    public static func openAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ]

        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    // MARK: - Event Tap Setup

    @discardableResult
    private func setupEventTap() -> Bool {
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)

        // 使用未管理指针传递 self，回调中还原
        let userInfo = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                let controller = Unmanaged<EventController>.fromOpaque(refcon).takeUnretainedValue()
                return controller.handleKeyboardEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            // tapCreate 返回 nil → 权限不足；不主动弹系统授权框，由界面横幅引导去设置。
            return false
        }

        eventTap = tap

        // 附加到当前 RunLoop（common modes 保证右键菜单、拖拽时不丢事件）
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            eventTap = nil
            return false
        }
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)

        // 启用 tap
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    // MARK: - Keyboard Event Handler

    /// 事件回调——运行在 CGEvent tap 的后台线程，必须极轻量
    private func handleKeyboardEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            handleDisabledEventTap()
            return Unmanaged.passUnretained(event)
        }

        // 过滤自身注入的事件
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if tag == Self.injectionTag {
            return Unmanaged.passUnretained(event)
        }

        stateLock.lock(); defer { stateLock.unlock() }
        let shouldConsume = processKeyboardEvent(event)

        return shouldConsume ? nil : Unmanaged.passUnretained(event)
    }

    private func handleDisabledEventTap() {
        stateLock.lock(); defer { stateLock.unlock() }
        inputBuffer = ""
        guard let tap = eventTap else {
            isRunning = false
            return
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        tapRecoveryCount += 1
    }

    /// Updates the input buffer and returns true when the original keyDown event
    /// must be suppressed because TextFlash will re-inject the trigger itself.
    private func processKeyboardEvent(_ event: CGEvent) -> Bool {
        guard !injectionInProgress else { return false }

        // 本应用窗口输入时完全放行，避免全局 tap / AX 查询干扰粘贴等编辑快捷键。
        if let frontApp = frontmostApplicationInfo(), frontApp.isTextFlash {
            inputBuffer = ""
            return false
        }

        refreshLastNonTextFlashApplication()
        guard !isFocusedApplicationExcluded() else {
            inputBuffer = ""
            return false
        }

        // 过滤修饰键组合（Cmd/Ctrl 快捷键不触发展开）
        let flags = event.flags
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            // 快捷键触发了，重置输入缓冲区
            inputBuffer = ""
            return false
        }

        let kc = event.getIntegerValueField(.keyboardEventKeycode)

        // 退格键：从缓冲区移除最后一个字符
        if kc == 51 { // kVK_Delete
            if !inputBuffer.isEmpty {
                inputBuffer.removeLast()
            }
            return false
        }

        // 获取按键的 Unicode 字符
        var unicodeLength: Int = 0
        var unicodeBuffer = [UniChar](repeating: 0, count: 20)
        event.keyboardGetUnicodeString(
            maxStringLength: 20,
            actualStringLength: &unicodeLength,
            unicodeString: &unicodeBuffer
        )

        // 无 Unicode 字符（如功能键/方向键/输入法组合中）→ 忽略
        guard unicodeLength > 0 else {
            return false
        }

        // 非打印字符跳过（退格除外）
        guard unicodeLength == 1 else {
            return false
        }

        guard let scalar = UnicodeScalar(unicodeBuffer[0]) else {
            return false
        }
        let char = Character(scalar)
        let matchingChar = normalizedMatchingCharacter(char)

        // 触发字符检查
        if triggerCharacters.contains(matchingChar) {
            defer { inputBuffer = "" }
            guard let match = matcher.match(in: inputBuffer), shouldTrigger(match: match, in: inputBuffer) else {
                return false
            }
            guard let target = authorizedInjectionTarget() else { return false }
            inject(
                target: target,
                expansion: match.expansion,
                triggerChar: char,
                deletionCount: match.abbreviation.count
            )
            return true
        }

        // 非触发字符 → 一律加入 buffer，Trie 检查即时匹配
        inputBuffer.append(matchingChar)
        guard let match = matcher.match(in: inputBuffer), shouldTrigger(match: match, in: inputBuffer) else {
            inputBuffer = matcher.trimKeepingBoundaryContext(inputBuffer)
            return false
        }

        // 即时触发时拦截最后一个按键，只删除已经进入目标应用的前缀。
        guard let target = authorizedInjectionTarget() else {
            inputBuffer = ""
            return false
        }
        inject(
            target: target,
            expansion: match.expansion,
            triggerChar: nil,
            deletionCount: max(0, match.abbreviation.count - 1)
        )
        inputBuffer = ""
        return true
    }

    private func shouldTrigger(match: SnippetMatch, in buffer: String) -> Bool {
        let rawMode = UserDefaults.standard.string(forKey: AppSettingsKeys.triggerMatchingMode)
        guard TriggerMatchingMode(rawValue: rawMode ?? "") == .boundary else {
            return true
        }
        return match.startsAtWordBoundary(in: buffer)
    }

    // MARK: - Trigger Handling

    // MARK: - Text Injection

    /// 注入展开文本——核心序列：
    /// 1. 通过 VariableProcessor 处理变量占位符
    /// 2. discardMarkedText（清除输入法缓冲区）
    /// 3. 延时 5ms（等待 discard 生效）
    /// 4. 发送退格删除已经进入目标应用的缩写字符
    /// 5. 优先通过 Accessibility 写入展开文本
    /// 6. 失败时回退到 Unicode 事件注入
    /// 7. 移动光标到 {cursor} 位置
    private struct InjectionTarget {
        let pid: pid_t
        let bundleID: String
        let element: AXUIElement
    }

    private func inject(target: InjectionTarget, expansion: String, triggerChar: Character?, deletionCount: Int) {
        injectionInProgress = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 变量处理、输入法操作和事件投递均不在 event tap 回调执行。
            let (processedText, cursorOffset) = VariableProcessor().process(text: expansion)
            guard self.canContinueInjection(to: target) else { return self.endInjection() }
            NSTextInputContext.current?.discardMarkedText()
            self.scheduleReplacement(target: target, text: processedText, triggerChar: triggerChar,
                                     cursorOffset: cursorOffset, deletionCount: deletionCount)
        }
    }

    private func scheduleReplacement(target: InjectionTarget, text: String, triggerChar: Character?, cursorOffset: Int, deletionCount: Int) {
        // 等待输入法清除组合缓冲后，重新确认原目标再发送退格。
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
            guard let self else { return }
            guard self.canContinueInjection(to: target) else { return self.endInjection() }
            for _ in 0..<deletionCount {
                self.postKeyEvent(keyCode: 51, keyDown: true, to: target.pid)  // kVK_Delete
                self.postKeyEvent(keyCode: 51, keyDown: false, to: target.pid)
            }

            // 等待慢应用处理退格；即使配置来自旧版或外部写入，延迟也必须有界。
            let configuredDelay = UserDefaults.standard.object(forKey: AppSettingsKeys.deletionDelay) as? Double
            let wait = DeletionDelay.settleMilliseconds(backspaceCount: deletionCount, configuredDelay: configuredDelay)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(wait)) { [weak self] in
                guard let self else { return }
                guard self.canContinueInjection(to: target) else { return self.endInjection() }
                let insertionText = text + (triggerChar.map(String.init) ?? "")
                let cursorBack = cursorOffset >= 0 ? text.count + (triggerChar == nil ? 0 : 1) - cursorOffset : 0
                if self.unicodeBundleIDs.contains(target.bundleID) || self.isElementInWebView(target.element) {
                    guard self.postUnicodeString(insertionText, to: target) else { return self.endInjection() }
                    self.finishInjection(target: target, cursorBack: cursorBack)
                } else {
                    self.insertWithAccessibilityFallback(insertionText, target: target, cursorBack: cursorBack)
                }
            }
        }
    }

    private func endInjection() {
        stateLock.lock(); defer { stateLock.unlock() }
        injectionInProgress = false
    }

    /// 发送一个按键事件（使用 privateState 源以避免自触发）
    private func postKeyEvent(keyCode: CGKeyCode, keyDown: Bool, to pid: pid_t) {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.injectionTag)
        event.postToPid(pid)
    }

    /// 优先通过 Accessibility 写入展开文本；AX 返回成功并不代表内容真的落地，
    /// 部分应用（Electron / 自绘输入框等）会静默忽略写入。
    /// 写入前后对比可观测快照，必要时延迟复查，确认失败后回退 Unicode 并记住该应用。
    private func insertWithAccessibilityFallback(_ text: String, target: InjectionTarget, cursorBack: Int) {
        guard !text.isEmpty else { return finishInjection(target: target, cursorBack: cursorBack) }
        let snapshotBefore = axInsertionSnapshot(of: target.element)
        guard canContinueInjection(to: target) else { return endInjection() }
        guard AXUIElementSetAttributeValue(target.element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else {
            guard postUnicodeString(text, to: target) else { return endInjection() }
            return finishInjection(target: target, cursorBack: cursorBack)
        }

        // 不可观测或已落地时不补写，避免重复。
        if !snapshotBefore.isObservable || axInsertionSnapshot(of: target.element).confirmsChange(from: snapshotBefore) {
            return finishInjection(target: target, cursorBack: cursorBack)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.silentInsertionRecheckDelay)) { [weak self] in
            guard let self else { return }
            guard self.canContinueInjection(to: target) else { return self.endInjection() }
            if !self.axInsertionSnapshot(of: target.element).confirmsChange(from: snapshotBefore) {
                guard self.postUnicodeString(text, to: target) else { return self.endInjection() }
                self.rememberUnicodeApplication(afterSilentAXFailureFor: target.bundleID)
            }
            self.finishInjection(target: target, cursorBack: cursorBack)
        }
    }

    private func finishInjection(target: InjectionTarget, cursorBack: Int) {
        ExpansionSound.playIfEnabled()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
            guard let self else { return }
            defer { self.endInjection() }
            if cursorBack > 0, self.canContinueInjection(to: target) {
                self.moveCursorLeft(by: cursorBack, to: target.pid)
            }
        }
    }

    /// AX 写入被静默忽略：把原目标应用加入 Unicode 输入列表。
    private func rememberUnicodeApplication(afterSilentAXFailureFor bundleID: String) {
        var bundleIDs = unicodeBundleIDs
        guard bundleIDs.insert(bundleID).inserted else { return }
        unicodeBundleIDs = bundleIDs
        Self.log.notice("AX 写入未落地，已将应用加入 Unicode 输入列表: \(bundleID, privacy: .public)")
    }

    /// AX 可观测的插入结果快照，用于识别“返回成功但内容未落地”。
    struct AXInsertionSnapshot {
        var characterCount: Int?
        var selectedRange: CFRange?

        var isObservable: Bool {
            characterCount != nil || selectedRange != nil
        }

        /// 任一可观测值发生变化即认为写入生效；读数变得不可用同样按生效处理，避免误判。
        func confirmsChange(from previous: AXInsertionSnapshot) -> Bool {
            if let old = previous.characterCount, let new = characterCount {
                if new != old { return true }
            } else if previous.characterCount != nil || characterCount != nil {
                return true
            }

            if let old = previous.selectedRange, let new = selectedRange {
                if new.location != old.location || new.length != old.length { return true }
            } else if previous.selectedRange != nil || selectedRange != nil {
                return true
            }

            return false
        }
    }

    private func axInsertionSnapshot(of element: AXUIElement) -> AXInsertionSnapshot {
        var snapshot = AXInsertionSnapshot()

        var countValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            element, kAXNumberOfCharactersAttribute as CFString, &countValue
        ) == .success, let number = countValue as? NSNumber {
            snapshot.characterCount = number.intValue
        }

        var rangeValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &rangeValue
        ) == .success, let axValue = rangeValue, CFGetTypeID(axValue) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(axValue as! AXValue, .cfRange, &range) {
                snapshot.selectedRange = range
            }
        }

        return snapshot
    }

    private func normalizedMatchingCharacter(_ character: Character) -> Character {
        switch character {
        case "，":
            return ","
        case "。":
            return "."
        case "？":
            return "?"
        case "、":
            return "\\"
        default:
            return character
        }
    }

    /// WebView 内的已授权元素通过 AXSelectedText 写入不可靠，应走 Unicode 事件注入。
    private func isElementInWebView(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<10 {
            guard let el = current else { break }
            guard let role = axStringAttribute(el, kAXRoleAttribute as CFString) else { break }
            if role == "AXWebArea" {
                return true
            }
            if role == "AXApplication" { break }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parent) == .success,
                  let parentElement = parent,
                  CFGetTypeID(parentElement) == AXUIElementGetTypeID() else { break }
            current = (parentElement as! AXUIElement)
        }
        return false
    }

    private func axStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    /// 通过 Unicode 字符串注入文本——绕过键盘布局映射
    private func postUnicodeString(_ text: String, to target: InjectionTarget) -> Bool {
        let utf16Chars = Array(text.utf16)
        if utf16Chars.isEmpty { return canContinueInjection(to: target) }
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
        down.setIntegerValueField(.eventSourceUserData, value: Self.injectionTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.injectionTag)
        utf16Chars.withUnsafeBufferPointer { ptr in
            down.keyboardSetUnicodeString(stringLength: ptr.count, unicodeString: ptr.baseAddress)
        }

        guard canContinueInjection(to: target) else { return false }
        down.postToPid(target.pid)
        up.postToPid(target.pid)
        return true
    }

    /// 向左移动光标 n 个字符（发送左箭头按键）
    private func moveCursorLeft(by count: Int, to pid: pid_t) {
        for _ in 0..<count {
            postKeyEvent(keyCode: 0x7B, keyDown: true, to: pid)
            postKeyEvent(keyCode: 0x7B, keyDown: false, to: pid)
        }
    }

    // MARK: - Secure Field Detection

    enum AXProtection {
        case clear, secure, unknown

        init(result: AXError, indicatesSecure: Bool?) {
            switch result {
            // 普通文本控件可省略这两个可选属性；仍须另外验证角色。
            case .noValue, .attributeUnsupported: self = .clear
            case .success:
                if let indicatesSecure { self = indicatesSecure ? .secure : .clear }
                else { self = .unknown }
            default: self = .unknown
            }
        }
    }

    static func permitsInjection(role: String?, secureInput: Bool, attribute: AXProtection, subrole: AXProtection) -> Bool {
        guard !secureInput, attribute == .clear, subrole == .clear else { return false }
        return role == kAXTextFieldRole as String || role == kAXTextAreaRole as String
    }

    private func authorizedInjectionTarget() -> InjectionTarget? {
        guard !IsSecureEventInputEnabled(),
              let frontmost = NSWorkspace.shared.frontmostApplication,
              let application = FocusedApplicationInfo(runningApp: frontmost),
              !application.isTextFlash, !excludedBundleIDs.contains(application.bundleID),
              let element = focusedTextElement() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0, pid == frontmost.processIdentifier else { return nil }

        let role = axStringAttribute(element, kAXRoleAttribute as CFString)
        var secureValue: CFTypeRef?
        let attributeResult = AXUIElementCopyAttributeValue(element, "AXIsSecureTextField" as CFString, &secureValue)
        let secureFlag = secureValue.flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0 as? Bool : nil }
        var subroleValue: CFTypeRef?
        let subroleResult = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue)
        let secureSubrole = (subroleValue as? String).flatMap { subrole -> Bool? in
            guard subrole != kAXUnknownSubrole as String else { return nil }
            return subrole == kAXSecureTextFieldSubrole as String
        }
        guard Self.permitsInjection(role: role, secureInput: IsSecureEventInputEnabled(),
                                   attribute: AXProtection(result: attributeResult, indicatesSecure: secureFlag),
                                   subrole: AXProtection(result: subroleResult, indicatesSecure: secureSubrole)),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return InjectionTarget(pid: pid, bundleID: application.bundleID, element: element)
    }

    private func canContinueInjection(to target: InjectionTarget) -> Bool {
        stateLock.lock()
        let active = isRunning && injectionInProgress
        stateLock.unlock()
        guard active, let current = authorizedInjectionTarget() else { return false }
        return current.pid == target.pid && CFEqual(current.element, target.element)
    }

    private func focusedTextElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedApp: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedApplicationAttribute as CFString, &focusedApp
        ) == .success else { return nil }
        guard let app = focusedApp else { return nil }
        guard CFGetTypeID(app) == AXUIElementGetTypeID() else { return nil }
        let axApp = app as! AXUIElement

        var focusedElement: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            axApp,
            kAXFocusedUIElementAttribute as CFString,
            &focusedElement
        ) == .success else { return nil }
        guard let element = focusedElement else { return nil }
        guard CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        return (element as! AXUIElement)
    }

    private func isFocusedApplicationExcluded() -> Bool {
        guard let app = focusedApplicationInfo() else { return false }
        return excludedBundleIDs.contains(app.bundleID)
    }

    public func exclusionTargetApplication() -> FocusedApplicationInfo? {
        stateLock.lock(); defer { stateLock.unlock() }
        refreshLastNonTextFlashApplication()
        return lastNonTextFlashApplication
    }

    private func refreshLastNonTextFlashApplication() {
        stateLock.lock(); defer { stateLock.unlock() }
        guard let app = focusedApplicationInfo() ?? frontmostApplicationInfo(), !app.isTextFlash else { return }
        lastNonTextFlashApplication = app
    }

    private func observeApplicationActivation() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let self,
                let runningApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let app = FocusedApplicationInfo(runningApp: runningApp),
                !app.isTextFlash
            else { return }
            self.stateLock.lock()
            self.lastNonTextFlashApplication = app
            self.stateLock.unlock()
        }
    }

    private func frontmostApplicationInfo() -> FocusedApplicationInfo? {
        guard let runningApp = NSWorkspace.shared.frontmostApplication else { return nil }
        return FocusedApplicationInfo(runningApp: runningApp)
    }

    public func focusedApplicationInfo() -> FocusedApplicationInfo? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedApp: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedApplicationAttribute as CFString, &focusedApp
        ) == .success else { return nil }
        guard let app = focusedApp else { return nil }
        guard CFGetTypeID(app) == AXUIElementGetTypeID() else { return nil }
        let axApp = app as! AXUIElement

        var pidValue: pid_t = 0
        guard AXUIElementGetPid(axApp, &pidValue) == .success,
              let runningApp = NSRunningApplication(processIdentifier: pidValue),
              runningApp.bundleIdentifier != nil
        else { return nil }

        return FocusedApplicationInfo(runningApp: runningApp)
    }
}

public struct FocusedApplicationInfo {
    public let bundleID: String
    public let localizedName: String

    init?(runningApp: NSRunningApplication) {
        guard let bundleID = runningApp.bundleIdentifier else { return nil }
        self.bundleID = bundleID
        self.localizedName = runningApp.localizedName ?? bundleID
    }

    var isTextFlash: Bool {
        bundleID.hasPrefix("com.nekutai.textflash")
    }
}
