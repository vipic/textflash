import Cocoa
import Carbon.HIToolbox
import CoreGraphics
import OSLog

extension Notification.Name {
    static let textFlashExclusionsDidChange = Notification.Name("TextFlashExclusionsDidChange")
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
    /// 仅供缩写匹配，不进入诊断记录。
    private var inputBuffer = ""
    private var bufferRoute: InputRoute?
    private var panelProbe = PanelProbe()
    /// 是否正在运行（调试用）
    var isRunning = false
    private var injectionInProgress = false
    private var pendingRoute: InputRoute?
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
            Set(AppPreferences.defaults.stringArray(forKey: AppSettingsKeys.excludedBundleIDs) ?? [])
        }
        set {
            AppPreferences.defaults.set(Array(newValue).sorted(), forKey: AppSettingsKeys.excludedBundleIDs)
            NotificationCenter.default.post(name: .textFlashExclusionsDidChange, object: self)
        }
    }

    public var unicodeBundleIDs: Set<String> {
        get {
            Set(AppPreferences.defaults.stringArray(forKey: AppSettingsKeys.unicodeInputBundleIDs) ?? [])
        }
        set {
            AppPreferences.defaults.set(Array(newValue).sorted(), forKey: AppSettingsKeys.unicodeInputBundleIDs)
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
            // 等 WindowServer 标注按键接收进程后再匹配，浮窗背后的应用不是可靠的接收者。
            tap: .cgAnnotatedSessionEventTap,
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
        guard !IsSecureEventInputEnabled() else {
            inputBuffer = ""
            pendingRoute = nil
            recordFocusCheck(.secureInput)
            return false
        }
#if DEBUG
        diagnosticKeyCount &+= 1
#endif
        let receiver = event.getIntegerValueField(.eventTargetUnixProcessID)
        if injectionInProgress {
            if pendingRoute?.accepts(receiver: receiver) != true {
                pendingRoute = nil
                recordFocusCheck(.deliveryCancelled)
            } else {
                recordFocusCheck(.injecting)
            }
            return false
        }
        guard let receiverPID = pid_t(exactly: receiver), receiverPID > 0 else {
            inputBuffer = ""
            recordFocusCheck(.eventTargetUnknown)
            return false
        }
        guard let context = inputContext(receiver: receiverPID) else {
            inputBuffer = ""
            return false
        }
        if bufferRoute != context.route {
            inputBuffer = ""
            bufferRoute = context.route
        }
        lastNonTextFlashApplication = context.application

        // 过滤修饰键组合（Cmd/Ctrl 快捷键不触发展开）
        let flags = event.flags
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            recordFocusCheck(.shortcut)
            inputBuffer = ""
            return false
        }

        let kc = event.getIntegerValueField(.keyboardEventKeycode)

        // 退格键：从缓冲区移除最后一个字符
        if kc == 51 { // kVK_Delete
            recordFocusCheck(.backspace)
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

        guard unicodeLength == 1 else {
            recordFocusCheck(.noSingleCharacter)
            return false
        }

        guard let scalar = UnicodeScalar(unicodeBuffer[0]) else {
            return false
        }
        if panelProbe.shouldProbe(route: context.route, status: context.systemStatus, now: .now()) {
            preparePanelAccessibility(route: context.route, bundleID: context.application.bundleID)
        }
        let char = Character(scalar)
        let matchingChar = normalizedMatchingCharacter(char)

        // 触发字符检查
        if triggerCharacters.contains(matchingChar) {
            defer { inputBuffer = "" }
            guard let match = matcher.match(in: inputBuffer), shouldTrigger(match: match, in: inputBuffer) else {
                recordFocusCheck(.noMatch)
                return false
            }
            guard let target = authorizedInjectionTarget(context, menuCheck: .prefix(match.abbreviation.utf16.count)) else { return false }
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
            recordFocusCheck(.noMatch)
            inputBuffer = matcher.trimKeepingBoundaryContext(inputBuffer)
            return false
        }

        // 即时触发时拦截最后一个按键，只删除已经进入目标应用的前缀。
        guard let target = authorizedInjectionTarget(context, menuCheck: .prefix(match.abbreviation.dropLast().utf16.count)) else {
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
        let rawMode = AppPreferences.defaults.string(forKey: AppSettingsKeys.triggerMatchingMode)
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
        let route: InputRoute
        var pid: pid_t { route.targetPID }
        let bundleID: String
        let element: AXUIElement?
        let windowOnly: Bool
        var menuPrefixLength: Int?
    }

    private func inject(target: InjectionTarget, expansion: String, triggerChar: Character?, deletionCount: Int) {
        injectionInProgress = true
        pendingRoute = target.route
        recordFocusCheck(.matched)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 变量处理、输入法操作和事件投递均不在 event tap 回调执行。
            let (processedText, cursorOffset) = VariableProcessor().process(text: expansion)
            guard self.canContinueInjection(to: target, beforeDeletion: true) else { return self.endInjection() }
            NSTextInputContext.current?.discardMarkedText()
            self.scheduleReplacement(target: target, text: processedText, triggerChar: triggerChar,
                                     cursorOffset: cursorOffset, deletionCount: deletionCount)
        }
    }

    private func scheduleReplacement(target: InjectionTarget, text: String, triggerChar: Character?, cursorOffset: Int, deletionCount: Int) {
        // 在原缩写仍可见时准备内容、读取配置并检查 WebView，缩短退格后的空白。
        let insertionText = text + (triggerChar.map(String.init) ?? "")
        let cursorBack = cursorOffset >= 0 ? text.count + (triggerChar == nil ? 0 : 1) - cursorOffset : 0
        let configuredDelay = AppPreferences.defaults.object(forKey: AppSettingsKeys.deletionDelay) as? Double
        let wait = DeletionDelay.settleMilliseconds(backspaceCount: deletionCount, configuredDelay: configuredDelay)
        let axTarget: AXUIElement?
        if !target.windowOnly, let element = target.element, !unicodeBundleIDs.contains(target.bundleID),
           !isElementInWebView(element) {
            axTarget = element
        } else {
            axTarget = nil
        }

        // 等待输入法清除组合缓冲后，重新确认原目标再发送退格。
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
            guard let self else { return }
            guard self.canContinueInjection(to: target, beforeDeletion: true) else { return self.endInjection() }
            if deletionCount > 0 { self.recordFocusCheck(.deleting) }
            for _ in 0..<deletionCount {
                self.postKeyEvent(keyCode: 51, keyDown: true, to: target.pid)  // kVK_Delete
                self.postKeyEvent(keyCode: 51, keyDown: false, to: target.pid)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(wait)) { [weak self] in
                guard let self else { return }
                self.recordFocusCheck(.writing)
                if let element = axTarget {
                    guard self.canContinueInjection(to: target) else { return self.endInjection() }
                    self.insertWithAccessibilityFallback(insertionText, target: target, element: element, cursorBack: cursorBack)
                } else {
                    guard self.postUnicodeString(insertionText, to: target) else { return self.endInjection() }
                    self.finishInjection(target: target, cursorBack: cursorBack)
                }
            }
        }
    }

    private func endInjection() {
        stateLock.lock(); defer { stateLock.unlock() }
        injectionInProgress = false
        pendingRoute = nil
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
    private func insertWithAccessibilityFallback(_ text: String, target: InjectionTarget, element: AXUIElement, cursorBack: Int) {
        guard !text.isEmpty else { return finishInjection(target: target, cursorBack: cursorBack) }
        let snapshotBefore = axInsertionSnapshot(of: element)
        // 没有可观测的写入结果时直接投递一次，避免 AX 静默失败或重复补写。
        guard snapshotBefore.isObservable else {
            guard postUnicodeString(text, to: target) else { return endInjection() }
            return finishInjection(target: target, cursorBack: cursorBack)
        }
        guard canContinueInjection(to: target) else { return endInjection() }
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else {
            guard postUnicodeString(text, to: target) else { return endInjection() }
            return finishInjection(target: target, cursorBack: cursorBack)
        }

        if axInsertionSnapshot(of: element).confirmsChange(from: snapshotBefore) {
            recordDelivery(.axSnapshotChanged)
            return finishInjection(target: target, cursorBack: cursorBack)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.silentInsertionRecheckDelay)) { [weak self] in
            guard let self else { return }
            guard self.canContinueInjection(to: target) else { return self.endInjection() }
            if !self.axInsertionSnapshot(of: element).confirmsChange(from: snapshotBefore) {
                guard self.postUnicodeString(text, to: target) else { return self.endInjection() }
                self.rememberUnicodeApplication(afterSilentAXFailureFor: target.bundleID)
            } else {
                self.recordDelivery(.axSnapshotChanged)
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
        recordDelivery(.unicodePosted)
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

    private enum FocusCheck: String {
        case eventTargetUnknown, receiverPanel, panelTargetMismatch, deliveryCancelled
        case panelAXRequested, panelAXEnabled, panelAXUnavailable, panelAXFailed
        case menuCaretConfirmed, menuSelectionUnavailable, menuCaretMismatch, menuNotEditable, menuWindowMismatch
        case panelFocusProxy, panelSearchTimeout, panelBranchSkipped, panelWindowMissing, panelSearchLimit, panelFieldMissing, panelFieldFound, panelSearchFailed
        case matched, deleting, writing
        case selfApp, shortcut, backspace, injecting, allowedPanel, panelUnconfirmed
        case noMatch, noSingleCharacter, secureInput, noForegroundApp, excludedApp, noAXApplication, noAXElement, pidMismatch
        case secureField, unknownSecureAttribute, unknownSubrole, noRole, unsupportedRole
        case focusChanged, allowed, allowedDirectLookup, allowedNoAXFocus, allowedAXWindow
    }

    private static func focusRefusal(role: String?, secureInput: Bool, attribute: AXProtection, subrole: AXProtection) -> FocusCheck? {
        if secureInput { return .secureInput }
        if attribute == .secure || subrole == .secure { return .secureField }
        if attribute == .unknown { return .unknownSecureAttribute }
        if subrole == .unknown { return .unknownSubrole }
        guard let role else { return .noRole }
        guard role == kAXTextFieldRole as String || role == kAXTextAreaRole as String else { return .unsupportedRole }
        return nil
    }

    static func permitsInjection(role: String?, secureInput: Bool, attribute: AXProtection, subrole: AXProtection) -> Bool {
        focusRefusal(role: role, secureInput: secureInput, attribute: attribute, subrole: subrole) == nil
    }

    // 自绘编辑区可能只暴露标准窗口。仅用窗口校验焦点，不能对它写 AXSelectedText。
    static func permitsWindowInjection(role: String?, subrole: String?,
                                       secureInput: Bool, attribute: AXProtection) -> Bool {
        role == kAXWindowRole as String
            && subrole == kAXStandardWindowSubrole as String && !secureInput && attribute == .clear
    }

    struct InputRoute: Equatable {
        let frontPID: pid_t
        let targetPID: pid_t
        var isPanel: Bool { frontPID != targetPID }

        func accepts(receiver: Int64) -> Bool {
            frontPID > 0 && targetPID > 0 && receiver == Int64(targetPID)
        }

        // 目标只取自已标注的按键。AX 可以指向接收者或浮窗背后的前台，不能另选第三个进程。
        func acceptsOwner(_ owner: pid_t) -> Bool {
            frontPID > 0 && targetPID > 0 && (owner == targetPID || owner == frontPID)
        }

        func permitsPanel(systemStatus: AXError, elementMatches: Bool, focused: Bool,
                          ownerIsFront: Bool = false) -> Bool {
            isPanel && targetPID > 0 && frontPID > 0 &&
                ((systemStatus == .success && (ownerIsFront ? focused : elementMatches)) ||
                 (systemStatus == .noValue && focused))
        }
    }

    struct PanelProbe {
        private var lastPID: pid_t?
        private var retryAfter = DispatchTime(uptimeNanoseconds: 0)

        mutating func shouldProbe(route: InputRoute, status: AXError, now: DispatchTime) -> Bool {
            guard route.isPanel, status == .noValue, route.targetPID > 0,
                  lastPID != route.targetPID || now >= retryAfter else { return false }
            lastPID = route.targetPID
            retryAfter = now + .seconds(5)
            return true
        }
    }

    // 部分应用按需生成辅助功能树。请求在 tap 外执行，不重放触发过的缩写。
    private func preparePanelAccessibility(route: InputRoute, bundleID: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let active = self.isRunning && self.bufferRoute == route && !self.injectionInProgress
            self.stateLock.unlock()
            guard active, !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == route.frontPID,
                  NSRunningApplication(processIdentifier: route.targetPID)?.bundleIdentifier == bundleID,
                  !self.excludedBundleIDs.contains(bundleID) else { return }
            let app = AXUIElementCreateApplication(route.targetPID)
            let attribute = "AXManualAccessibility" as CFString
            guard AXUIElementSetMessagingTimeout(app, 0.05) == .success else {
                self.recordFocusCheck(.panelAXFailed)
                return
            }
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(app, attribute, &value)
            guard status == .success, let value, CFGetTypeID(value) == CFBooleanGetTypeID(),
                  let enabled = value as? Bool else {
                self.recordFocusCheck(.panelAXUnavailable, directFocusStatus: status)
                return
            }
            if enabled { self.recordFocusCheck(.panelAXEnabled); return }
            var writable = DarwinBoolean(false)
            let access = AXUIElementIsAttributeSettable(app, attribute, &writable)
            guard access == .success, writable.boolValue else {
                self.recordFocusCheck(.panelAXUnavailable, directFocusStatus: access)
                return
            }
            guard !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == route.frontPID else { return }
            let result = AXUIElementSetAttributeValue(app, attribute, kCFBooleanTrue)
            self.recordFocusCheck(result == .success ? .panelAXRequested : .panelAXFailed, directFocusStatus: result)
        }
    }

    private struct InputContext {
        let route: InputRoute
        let application: FocusedApplicationInfo
        let systemElement: AXUIElement?
        let systemStatus: AXError
        let ownerIsFront: Bool
    }

    // 非激活浮窗可以拥有键盘焦点，而 NSWorkspace 仍报告背后的应用。
    private func inputContext(receiver: pid_t) -> InputContext? {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            recordFocusCheck(.noForegroundApp)
            return nil
        }
        let system = AXUIElementCreateSystemWide()
        let (element, status) = axElementAttribute(system, kAXFocusedUIElementAttribute as CFString)
        let route = InputRoute(frontPID: front.processIdentifier, targetPID: receiver)
        var owner = element
        if owner == nil {
            let (app, appStatus) = axElementAttribute(system, kAXFocusedApplicationAttribute as CFString)
            if route.isPanel && appStatus != .success && appStatus != .noValue {
                recordFocusCheck(.panelUnconfirmed, systemFocusStatus: appStatus)
                return nil
            }
            owner = app
        }
        var ownerPID = route.frontPID
        if let owner {
            guard AXUIElementGetPid(owner, &ownerPID) == .success, ownerPID > 0 else {
                recordFocusCheck(.pidMismatch)
                return nil
            }
        }
        guard route.acceptsOwner(ownerPID) else {
            recordFocusCheck(.panelTargetMismatch)
            return nil
        }
        guard let running = route.isPanel ? NSRunningApplication(processIdentifier: receiver) : front,
              let application = FocusedApplicationInfo(runningApp: running) else {
            recordFocusCheck(.noForegroundApp)
            return nil
        }
        guard !application.isTextFlash else { recordFocusCheck(.selfApp); return nil }
        guard !excludedBundleIDs.contains(application.bundleID) else { recordFocusCheck(.excludedApp); return nil }
        let ownerIsFront = ownerPID == route.frontPID
        if route.isPanel && ownerIsFront {
            recordFocusCheck(.receiverPanel, systemFocusStatus: status)
        }
        return InputContext(route: route, application: application, systemElement: element,
                            systemStatus: status, ownerIsFront: ownerIsFront)
    }

    static func panelWindow<Window>(focused: Window?, status: AXError, candidates: [Window]) -> Window? {
        if status == .success { return focused }
        guard status == .noValue || status == .attributeUnsupported, candidates.count == 1 else { return nil }
        return candidates.first
    }

    // 空数组没有第 0 项。仅在范围错误时查询子项数，正常路径不增加 AX 调用。
    static func readPanelChildren(limit: Int, read: (Int) -> AXError, count: (inout Int) -> AXError) -> AXError {
        guard limit > 0 else { return .noValue }
        let result = read(limit)
        guard result == .illegalArgument else { return result }
        var available = 0
        let status = count(&available)
        guard status == .success else { return status }
        guard available > 0 else { return .noValue }
        return read(min(available, limit))
    }

    static func isSearchControl(role: String?) -> Bool {
        role == kAXComboBoxRole as String || role == kAXSearchFieldSubrole as String
    }

    static func permitsSearchControl(role: String?, focused: Bool, selectionWritable: Bool,
                                     secureInput: Bool, attribute: AXProtection, subrole: AXProtection) -> Bool {
        isSearchControl(role: role) && focused && selectionWritable &&
            !secureInput && attribute == .clear && subrole == .clear
    }

    private func hasWritableSelection(_ element: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &writable) == .success
            && writable.boolValue
    }

    private func isAXFocused(_ element: AXUIElement) -> Bool {
        var focused: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &focused) == .success
            && (focused as? Bool) == true
    }

    static func canSearchWindow(isPanel: Bool, role: String?) -> Bool {
        isPanel || role == kAXMenuItemRole as String
    }

    static func skipResultBranch(_ role: String) -> Bool {
        [kAXTableRole, kAXListRole, kAXOutlineRole, kAXMenuRole, kAXMenuItemRole].contains(role)
    }

    // 让网页辅助功能树直接返回文本控件，避免大量搜索结果占满队列。
    private func webTextFields(_ root: AXUIElement) -> [AXUIElement] {
        let predicate: [String: Any] = [
            NSAccessibilitySearchIdentifiersKey: ["AXTextFieldSearchKey"],
            NSAccessibilitySearchResultsLimitKey: 4,
            NSAccessibilitySearchDirectionKey: NSAccessibilitySearchDirectionNext
        ]
        var value: CFTypeRef?
        let result = AXUIElementCopyParameterizedAttributeValue(
            root, "AXUIElementsForSearchPredicate" as CFString, predicate as CFDictionary, &value
        )
        guard result == .success, let fields = value as? [AXUIElement] else {
            if result != .parameterizedAttributeUnsupported && result != .noValue {
                recordFocusCheck(.panelBranchSkipped, role: "AXWebArea", directFocusStatus: result)
            }
            return []
        }
        return Array(fields.prefix(4))
    }

    private enum MenuCheck {
        case prefix(Int)
        case recheck(AXUIElement?)
    }

    static func matchesMenuCaret(snapshot: AXInsertionSnapshot, prefixLength: Int) -> Bool {
        guard prefixLength > 0, let range = snapshot.selectedRange else { return false }
        return range.length == 0 && range.location == prefixLength && snapshot.characterCount == prefixLength
    }

    // 仅在缩写匹配后查找同一窗口的输入框。限制远程查询时间和节点数，不读标题、正文或选区。
    private func focusedPanelField(_ app: AXUIElement, route: InputRoute, requiredWindow: AXUIElement? = nil,
                                   menuCheck: MenuCheck? = nil) -> AXUIElement? {
        let deadline = DispatchTime.now() + .milliseconds(15)
        let limit = 20
        guard AXUIElementSetMessagingTimeout(app, 0.005) == .success else {
            recordFocusCheck(.panelSearchFailed)
            return nil
        }
        let (focusedWindow, status) = axElementAttribute(app, kAXFocusedWindowAttribute as CFString)
        // 未激活应用可能不报告焦点窗口。只接受唯一窗口，不按标题或顺序猜测。
        var windows: CFArray?
        var listStatus: AXError?
        if status == .noValue || status == .attributeUnsupported {
            listStatus = AXUIElementCopyAttributeValues(app, kAXWindowsAttribute as CFString, 0, 2, &windows)
        }
        let candidates = listStatus == .success ? (windows as? [AXUIElement] ?? []) : []
        guard let window = Self.panelWindow(focused: focusedWindow, status: status, candidates: candidates) else {
            recordFocusCheck(.panelWindowMissing, systemFocusStatus: status, directFocusStatus: listStatus)
            return nil
        }

        if let requiredWindow, requiredWindow != window {
            recordFocusCheck(.focusChanged)
            return nil
        }
        var queue = [window]
        var index = 0
        var textFields = 0
        var webAreas = 0
        var menuField: AXUIElement?
        while index < queue.count {
            let timedOut = DispatchTime.now() >= deadline
            guard !timedOut, index < limit else {
                recordFocusCheck(timedOut ? .panelSearchTimeout : .panelSearchLimit,
                                 searchCounts: (index, textFields, webAreas))
                return nil
            }
            let node = queue[index]
            index += 1
            var owner: pid_t = 0
            guard AXUIElementGetPid(node, &owner) == .success, owner == route.targetPID,
                  AXUIElementSetMessagingTimeout(node, 0.005) == .success else {
                recordFocusCheck(.panelSearchFailed)
                return nil
            }
            guard let role = axStringAttribute(node, kAXRoleAttribute as CFString) else {
                recordFocusCheck(.panelSearchFailed)
                return nil
            }
            if role == "AXWebArea" {
                webAreas += 1
                let fields = webTextFields(node).filter { !queue.prefix(index).contains($0) }
                if !fields.isEmpty {
                    queue = Array(queue.prefix(index)) + fields + queue.dropFirst(index).filter { !fields.contains($0) }
                    continue
                }
            }
            let standardText = role == kAXTextFieldRole as String || role == kAXTextAreaRole as String
            if standardText || Self.isSearchControl(role: role) {
                textFields += 1
                if isAXFocused(node) && (standardText || hasWritableSelection(node)) {
                    // 查找用的短超时不能影响后续安全检查和文本写入。
                    guard AXUIElementSetMessagingTimeout(node, 0) == .success else {
                        recordFocusCheck(.panelSearchFailed)
                        return nil
                    }
                    recordFocusCheck(.panelFieldFound, role: role)
                    return node
                }
                if menuCheck != nil { menuField = node }
                if standardText { continue }
            }
            // 不遍历结果列表，也不向应用索取无界的子元素数组。
            if Self.skipResultBranch(role) { continue }
            if queue.count > limit { continue }
            let attribute = kAXChildrenAttribute as CFString
            let remaining = limit + 1 - queue.count
            var children: CFArray?
            let result = Self.readPanelChildren(limit: remaining, read: { amount in
                AXUIElementCopyAttributeValues(node, attribute, 0, amount, &children)
            }, count: { count in
                AXUIElementGetAttributeValueCount(node, attribute, &count)
            })
            if result == .noValue || result == .attributeUnsupported { continue }
            if result == .illegalArgument {
                // 只跳过无法枚举的分支，继续核实已排队的同级控件。
                recordFocusCheck(.panelBranchSkipped, role: role, directFocusStatus: result)
                continue
            }
            guard result == .success, let elements = children as? [AXUIElement] else {
                recordFocusCheck(.panelSearchFailed, role: role, directFocusStatus: result)
                return nil
            }
            // 先查页面内部，避免窗口工具栏和其他同级分支耗尽节点预算。
            if webAreas > 0 {
                queue.insert(contentsOf: elements.filter { !queue.contains($0) }, at: index)
            } else {
                queue.append(contentsOf: elements)
            }
        }
        // 网页可能将当前搜索结果报告为焦点。唯一性只能筛选候选，不能单独授权。
        if let menuCheck, let node = menuField, textFields == 1, webAreas == 1, queue.count <= limit {
            guard axElementAttribute(node, kAXWindowAttribute as CFString).0 == window else {
                recordFocusCheck(.menuWindowMismatch)
                return nil
            }
            guard hasWritableSelection(node) else { recordFocusCheck(.menuNotEditable); return nil }
            switch menuCheck {
            case .prefix(let length):
                let snapshot = axInsertionSnapshot(of: node)
                guard Self.matchesMenuCaret(snapshot: snapshot, prefixLength: length) else {
                    recordFocusCheck(snapshot.selectedRange == nil || snapshot.characterCount == nil
                                     ? .menuSelectionUnavailable : .menuCaretMismatch)
                    return nil
                }
                recordFocusCheck(.menuCaretConfirmed)
            case .recheck(let original):
                guard original == node else { recordFocusCheck(.focusChanged); return nil }
            }
            guard AXUIElementSetMessagingTimeout(node, 0) == .success else {
                recordFocusCheck(.panelSearchFailed)
                return nil
            }
            return node
        }
        recordFocusCheck(queue.count > limit ? .panelSearchLimit : .panelFieldMissing,
                         searchCounts: (index, textFields, webAreas))
        return nil
    }

    private func authorizedInjectionTarget(_ context: InputContext, menuCheck: MenuCheck) -> InjectionTarget? {
        guard !IsSecureEventInputEnabled() else { recordFocusCheck(.secureInput); return nil }
        let route = context.route
        let application = context.application
        let frontPID = route.frontPID
        let focus: FocusLookup
        if route.isPanel {
            // 浮窗必须有可验证的文本元素。禁止退回到背后的应用或无焦点投递。
            let app = AXUIElementCreateApplication(route.targetPID)
            let (directElement, directStatus) = axElementAttribute(app, kAXFocusedUIElementAttribute as CFString)
            if let direct = directElement {
                let confirmed = (context.ownerIsFront || context.systemElement == nil) && isAXFocused(direct)
                guard route.permitsPanel(systemStatus: context.systemStatus,
                                         elementMatches: context.systemElement == direct, focused: confirmed,
                                         ownerIsFront: context.ownerIsFront) else {
                    recordFocusCheck(.panelUnconfirmed, systemFocusStatus: context.systemStatus, directFocusStatus: directStatus)
                    return nil
                }
                focus = .element(direct, true)
            } else if Self.permitsMissingFocus(system: context.systemStatus, direct: directStatus,
                                               secureInput: IsSecureEventInputEnabled()) {
                // 双路无值只允许继续查找，绝不直接授权向浮窗发送按键。
                guard let field = focusedPanelField(app, route: route) else { return nil }
                focus = .element(field, true)
            } else {
                recordFocusCheck(.panelUnconfirmed, systemFocusStatus: context.systemStatus, directFocusStatus: directStatus)
                return nil
            }
        } else if let element = context.systemElement {
            focus = .element(element, false)
        } else {
            guard let resolved = focusedTextElement(frontmostPID: frontPID) else { return nil }
            focus = resolved
        }
        guard case let .element(element, usedDirectLookup) = focus else {
            guard !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == frontPID else {
                recordFocusCheck(.focusChanged)
                return nil
            }
            recordFocusCheck(.allowedNoAXFocus)
            return InjectionTarget(route: route, bundleID: application.bundleID, element: nil, windowOnly: false)
        }
        return checkedTarget(element, context: context, usedDirectLookup: usedDirectLookup, allowPanelSearch: true, menuCheck: menuCheck)
    }

    private func checkedTarget(_ element: AXUIElement, context: InputContext, usedDirectLookup: Bool,
                               allowPanelSearch: Bool, menuCheck: MenuCheck?) -> InjectionTarget? {
        let route = context.route
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0, pid == route.targetPID else {
            recordFocusCheck(.pidMismatch)
            return nil
        }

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
        let secureInput = IsSecureEventInputEnabled()
        let protection = AXProtection(result: attributeResult, indicatesSecure: secureFlag)
        let windowOnly = !route.isPanel && Self.permitsWindowInjection(
            role: role,
            subrole: subroleResult == .success ? subroleValue as? String : nil,
            secureInput: secureInput, attribute: protection
        )
        let subroleProtection = AXProtection(result: subroleResult, indicatesSecure: secureSubrole)
        if !windowOnly, let refusal = Self.focusRefusal(role: role, secureInput: secureInput,
                                                       attribute: protection, subrole: subroleProtection) {
            guard refusal == .unsupportedRole,
                  Self.canSearchWindow(isPanel: route.isPanel, role: role) || Self.isSearchControl(role: role) else {
                recordFocusCheck(refusal, role: role, secureStatus: attributeResult, subroleStatus: subroleResult)
                return nil
            }
            let editable = Self.isSearchControl(role: role) && Self.permitsSearchControl(
                role: role, focused: isAXFocused(element) || (!allowPanelSearch && menuCheck != nil), selectionWritable: hasWritableSelection(element),
                secureInput: secureInput, attribute: protection, subrole: subroleProtection
            )
            if !editable {
                // 结果列表可能报告当前选中项。仅在原窗口内另找明确聚焦的输入框，最多一次。
                guard allowPanelSearch, Self.canSearchWindow(isPanel: route.isPanel, role: role),
                      let window = axElementAttribute(element, kAXWindowAttribute as CFString).0 else {
                    recordFocusCheck(.unsupportedRole, role: role, secureStatus: attributeResult, subroleStatus: subroleResult)
                    return nil
                }
                recordFocusCheck(.panelFocusProxy, role: role)
                let app = AXUIElementCreateApplication(route.targetPID)
                let check = role == kAXMenuItemRole as String ? menuCheck : nil
                guard let field = focusedPanelField(app, route: route, requiredWindow: window, menuCheck: check),
                      field != element else { return nil }
                var target = checkedTarget(field, context: context, usedDirectLookup: true,
                                           allowPanelSearch: false, menuCheck: check)
                if case .prefix(let length) = check { target?.menuPrefixLength = length }
                return target
            }
        }
        guard !IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication?.processIdentifier == route.frontPID else {
            recordFocusCheck(.focusChanged, role: role)
            return nil
        }
        let allowed: FocusCheck = usedDirectLookup ? .allowedDirectLookup : .allowed
        recordFocusCheck(route.isPanel ? .allowedPanel : (windowOnly ? .allowedAXWindow : allowed), role: role)
        return InjectionTarget(route: route, bundleID: context.application.bundleID, element: element, windowOnly: windowOnly)
    }

    private func canContinueInjection(to target: InjectionTarget, beforeDeletion: Bool = false) -> Bool {
        stateLock.lock()
        let active = isRunning && injectionInProgress && pendingRoute == target.route
        stateLock.unlock()
        guard active else { return false }
        guard !IsSecureEventInputEnabled() else { recordFocusCheck(.secureInput); return false }
        guard let context = inputContext(receiver: target.pid) else { return false }
        guard context.route == target.route else { recordFocusCheck(.focusChanged); return false }
        let check: MenuCheck = beforeDeletion ? target.menuPrefixLength.map(MenuCheck.prefix) ?? .recheck(target.element)
                                               : .recheck(target.element)
        guard let current = authorizedInjectionTarget(context, menuCheck: check) else { return false }
        guard current.pid == target.pid, current.bundleID == target.bundleID,
              current.windowOnly == target.windowOnly, current.element == target.element else {
            recordFocusCheck(.focusChanged)
            return false
        }
        return true
    }

#if DEBUG
    private var diagnosticKeyCount = 0
    struct DiagnosticHistory {
        static let capacity = 80
        private(set) var lines: [String] = []

        mutating func append(key: Int, detail: String) {
            let line = "#\(key) · " + detail
            guard lines.last != line else { return }
            if lines.count == Self.capacity { lines.removeFirst() }
            lines.append(line)
        }
    }

    private var history = DiagnosticHistory()
    private static let reportedRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXGroup", "AXWebArea",
        "AXScrollArea", "AXStaticText", "AXWindow", "AXApplication", "AXUnknown",
        "AXSearchField", "AXList", "AXListItem", "AXRow", "AXCell", "AXTable", "AXOutline",
        "AXButton", "AXMenu", "AXMenuItem", "AXPopUpButton", "AXLink", "AXRadioButton",
        "AXCheckBox", "AXDialog", "AXSheet", "AXBrowser", "AXTabGroup", "AXToolbar"
    ]

    func recordDiagnosticPanel(visible: Bool) {
        stateLock.lock(); defer { stateLock.unlock() }
        history.append(key: diagnosticKeyCount, detail: visible ? "panelOpened" : "panelClosed")
    }

    var focusDiagnostics: [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        return history.lines
    }

    func clearFocusDiagnostics() {
        stateLock.lock(); defer { stateLock.unlock() }
        history = DiagnosticHistory()
        diagnosticKeyCount = 0
    }
#endif

    private enum Delivery: String { case unicodePosted, axSnapshotChanged }

    private func recordDelivery(_ delivery: Delivery) {
#if DEBUG
        stateLock.lock(); defer { stateLock.unlock() }
        history.append(key: diagnosticKeyCount, detail: delivery.rawValue)
#endif
    }

    private func recordFocusCheck(_ result: FocusCheck, role: String? = nil, secureStatus: AXError? = nil,
                                  subroleStatus: AXError? = nil, systemFocusStatus: AXError? = nil, directFocusStatus: AXError? = nil,
                                  searchCounts: (nodes: Int, fields: Int, web: Int)? = nil) {
#if DEBUG
        stateLock.lock(); defer { stateLock.unlock() }
        if result == .noMatch || result == .noSingleCharacter {
            history.append(key: diagnosticKeyCount, detail: result.rawValue)
            return
        }
        // 只使用固定原因码、白名单角色和 AX 数字状态；不保留实际输入或应用返回的任意字符串。
        var details = [result.rawValue]
        if let role { details.append(Self.reportedRoles.contains(role) ? role : "otherRole") }
        if let secureStatus { details.append("secure=\(secureStatus.rawValue)") }
        if let subroleStatus { details.append("subrole=\(subroleStatus.rawValue)") }
        if let systemFocusStatus { details.append("systemAX=\(systemFocusStatus.rawValue)") }
        if let directFocusStatus { details.append("directAX=\(directFocusStatus.rawValue)") }
        if let counts = searchCounts {
            details.append("nodes=\(counts.nodes) fields=\(counts.fields) web=\(counts.web)")
        }
        history.append(key: diagnosticKeyCount, detail: details.joined(separator: " · "))
#endif
    }

    private enum FocusLookup {
        case element(AXUIElement, Bool)
        case missing
    }

    static func permitsMissingFocus(system: AXError, direct: AXError, secureInput: Bool) -> Bool {
        system == .noValue && direct == .noValue && !secureInput
    }

    private func focusedTextElement(frontmostPID: pid_t) -> FocusLookup? {
        guard frontmostPID > 0 else { recordFocusCheck(.noForegroundApp); return nil }
        let (axApp, appStatus) = axElementAttribute(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString)
        let systemStatus: AXError
        let failure: FocusCheck
        if let axApp {
            var axAppPID: pid_t = 0
            guard AXUIElementGetPid(axApp, &axAppPID) == .success, axAppPID == frontmostPID else {
                // 两种前台来源明确不一致时，不尝试从别的进程或窗口猜测焦点。
                recordFocusCheck(.pidMismatch)
                return nil
            }
            let (focused, status) = axElementAttribute(axApp, kAXFocusedUIElementAttribute as CFString)
            if let focused { return .element(focused, false) }
            failure = .noAXElement
            systemStatus = status
        } else {
            failure = .noAXApplication
            systemStatus = appStatus
        }

        // 只直接询问仍在前台的同一进程；返回元素随后仍须通过 PID 与安全文本框检查。
        guard !IsSecureEventInputEnabled() else { recordFocusCheck(.secureInput); return nil }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmostPID else {
            recordFocusCheck(.focusChanged)
            return nil
        }
        let (focused, directStatus) = axElementAttribute(AXUIElementCreateApplication(frontmostPID), kAXFocusedUIElementAttribute as CFString)
        if let focused { return .element(focused, true) }
        // 仅兼容明确无值的自绘编辑区。权限错误、超时和属性不支持均不能降级。
        if Self.permitsMissingFocus(system: systemStatus, direct: directStatus,
                                    secureInput: IsSecureEventInputEnabled()) {
            return .missing
        }
        recordFocusCheck(failure, systemFocusStatus: systemStatus, directFocusStatus: directStatus)
        return nil
    }

    private func axElementAttribute(_ element: AXUIElement, _ attribute: CFString) -> (AXUIElement?, AXError) {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success else { return (nil, result) }
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return (nil, .failure) }
        return ((value as! AXUIElement), .success)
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
