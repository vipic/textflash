import Cocoa
import Carbon.HIToolbox
import CoreGraphics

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
@MainActor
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
    var compatibility = CompatibilityStore()
    private var bufferElement: AXUIElement?
    var injectionInProgress = false
    var pendingRoute: InputRoute?
    /// 是否正在注入（调试用）
    var isInjecting: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return injectionInProgress
    }
    /// Event tap 自动恢复次数（调试用）
    var tapRecoveryCount = 0
    let stateLock = NSRecursiveLock()
    private var lastNonTextFlashApplication: FocusedApplicationInfo?
    private var activationObserver: NSObjectProtocol?
    /// 前缀树
    private let matcher = SnippetMatcher()
    /// 缩写→展开文本字典（用于快速查询完整展开）
    private var snippets: [String: String] = [:]
    /// 触发字符集——当这些字符出现时触发匹配检查
    public let triggerCharacters = AbbreviationRule.delimiters
    /// 注入时的事件源标记值（防止自触发）
    static let injectionTag: Int64 = 0x53_4E_49_50  // "SNIP" in hex
    public var excludedBundleIDs: Set<String> {
        get {
            Set(AppPreferences.defaults.stringArray(forKey: AppSettingsKeys.excludedBundleIDs) ?? [])
        }
        set {
            AppPreferences.defaults.set(Array(newValue).sorted(), forKey: AppSettingsKeys.excludedBundleIDs)
            NotificationCenter.default.post(name: .textFlashExclusionsDidChange, object: self)
        }
    }

    var pasteBundleIDs: Set<String> {
        get { Set(AppPreferences.defaults.stringArray(forKey: AppSettingsKeys.pasteBundleIDs) ?? []) }
        set { AppPreferences.defaults.set(newValue.sorted(), forKey: AppSettingsKeys.pasteBundleIDs) }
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
        resetInput()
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

        let options = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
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
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let eventMask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }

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
                let forward = MainActor.assumeIsolated {
                    controller.handleKeyboardEvent(proxy: proxy, type: type, event: event) != nil
                }
                return forward ? Unmanaged.passUnretained(event) : nil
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
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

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
        guard type == .keyDown else {
            resetInput()
            return Unmanaged.passUnretained(event)
        }
        let shouldConsume = processKeyboardEvent(event)

        return shouldConsume ? nil : Unmanaged.passUnretained(event)
    }

    private func resetInput() {
        inputBuffer = ""
        bufferElement = nil
        bufferRoute = nil
        pendingRoute = nil
    }

    private func handleDisabledEventTap() {
        stateLock.lock(); defer { stateLock.unlock() }
        resetInput()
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
            // 注入期间用户按键也可能改变同一控件内的光标，停止剩余步骤。
            pendingRoute = nil
            recordFocusCheck(.deliveryCancelled)
            return false
        }
        guard let receiverPID = pid_t(exactly: receiver), receiverPID > 0,
              let front = NSWorkspace.shared.frontmostApplication else {
            resetInput()
            recordFocusCheck(.eventTargetUnknown)
            return false
        }
        let route = InputRoute(frontPID: front.processIdentifier, targetPID: receiverPID)
        if bufferRoute != route || inputBuffer.isEmpty {
            resetInput()
            bufferRoute = route
        }
        guard let app = route.isPanel ? NSRunningApplication(processIdentifier: receiverPID) : front,
              let info = FocusedApplicationInfo(runningApp: app), !info.isTextFlash,
              !excludedBundleIDs.contains(info.bundleID) else {
            resetInput()
            return false
        }
        lastNonTextFlashApplication = info

        // 过滤修饰键组合（Cmd/Ctrl 快捷键不触发展开）
        let flags = event.flags
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            recordFocusCheck(.shortcut)
            inputBuffer = ""
            return false
        }

        let kc = event.getIntegerValueField(.keyboardEventKeycode)

        if Self.resetsBuffer(keyCode: kc) {
            resetInput()
            return false
        }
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
            resetInput()
            recordFocusCheck(.noSingleCharacter)
            return false
        }

        guard let scalar = UnicodeScalar(unicodeBuffer[0]) else {
            return false
        }
        if inputBuffer.isEmpty {
            sampleInitialFocus(route: route, bundleID: info.bundleID)
        }
        let char = Character(scalar)
        let matchingChar = Self.normalizedMatchingCharacter(char)

        // 触发字符检查
        if triggerCharacters.contains(matchingChar) {
            defer { inputBuffer = "" }
            guard let match = matcher.match(in: inputBuffer), shouldTrigger(match: match, in: inputBuffer) else {
                recordFocusCheck(.noMatch)
                return false
            }
            guard let target = matchedTarget(route: route, prefixLength: match.abbreviation.utf16.count) else { return false }
            inject(
                target: target,
                expansion: match.expansion,
                triggerChar: char,
                prefix: match.abbreviation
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
        guard let target = matchedTarget(route: route, prefixLength: match.abbreviation.dropLast().utf16.count) else {
            inputBuffer = ""
            return false
        }
        inject(
            target: target,
            expansion: match.expansion,
            triggerChar: nil,
            prefix: String(match.abbreviation.dropLast())
        )
        inputBuffer = ""
        return true
    }

    nonisolated static func resetsBuffer(keyCode: Int64) -> Bool {
        // Esc、前向删除、Home/End、翻页及方向键。Tab/Return 仍可参与触发。
        [53, 115, 116, 117, 119, 121, 123, 124, 125, 126].contains(keyCode)
    }

    // 首字符放行后采样，匹配时必须再次实时授权。菜单项是代理焦点，不能作为输入框身份。
    private func sampleInitialFocus(route: InputRoute, bundleID: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.bufferRoute == route, !self.inputBuffer.isEmpty,
                  !self.injectionInProgress, !IsSecureEventInputEnabled() else { return }
            let system = AXUIElementCreateSystemWide()
            guard AXUIElementSetMessagingTimeout(system, 0.015) == .success else { return }
            let (element, status) = self.axElementAttribute(system, kAXFocusedUIElementAttribute as CFString)
            if self.panelProbe.shouldProbe(route: route, status: status, now: .now()) {
                self.preparePanelAccessibility(route: route, bundleID: bundleID)
            }
            guard let element, AXUIElementSetMessagingTimeout(element, 0.015) == .success,
                  let role = self.axStringAttribute(element, kAXRoleAttribute as CFString),
                  role == "AXTextField" || role == "AXTextArea" || Self.isSearchControl(role: role) else { return }
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success, pid == route.targetPID {
                self.bufferElement = element
            }
        }
    }

    private func matchedTarget(route: InputRoute, prefixLength: Int) -> InjectionTarget? {
        guard let context = inputContext(receiver: route.targetPID), context.route == route,
              let target = authorizedInjectionTarget(context, menuCheck: .prefix(prefixLength)) else { return nil }
        guard bufferElement == nil || bufferElement == target.element else {
            recordFocusCheck(.focusChanged)
            return nil
        }
        return target
    }

    private func shouldTrigger(match: SnippetMatch, in buffer: String) -> Bool {
        let rawMode = AppPreferences.defaults.string(forKey: AppSettingsKeys.triggerMatchingMode)
        guard TriggerMatchingMode(rawValue: rawMode ?? "") == .boundary else {
            return true
        }
        return match.startsAtWordBoundary(in: buffer)
    }

    // MARK: - Trigger Handling
    nonisolated static func normalizedMatchingCharacter(_ character: Character) -> Character {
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

    enum ProbePhase: String { case initial, recheck, punctuation }

    static func insertionProbe(_ phase: ProbePhase, role: String, subrole: String, web: Bool,
                               snapshot: AXInsertionSnapshot, selectionWritable: Bool,
                               marked: AXError, hasMarker: Bool, prefix: PrefixCheck) -> String {
        // 不输出应用提供的任意字符串、组字标记对象或前缀内容。
        func label(_ value: String) -> String {
            value.isEmpty ? "-" : (reportedRoles.contains(value) ? value : "other")
        }
        let selection = snapshot.selectedRange.map { "\($0.location):\($0.length)" } ?? "?"
        let count = snapshot.characterCount.map(String.init) ?? "?"
        let marker: String = switch marked {
        case .success: hasMarker ? "present" : "empty"
        case .noValue: "noValue"
        case .attributeUnsupported: "unsupported"
        default: "error(\(marked.rawValue))"
        }
        let result: String = switch prefix {
        case .verified: "verified"
        case .mismatch: "mismatch"
        case .unavailable: web ? "skipped" : "unavailable"
        }
        return "\(phase.rawValue) · \(label(role))/\(label(subrole)) web=\(web) · selection=\(selection) "
            + "writable=\(selectionWritable) count=\(count) · marked=\(marker) prefix=\(result)"
    }

    func recordInsertionProbe(_ probe: String) {
        stateLock.lock(); defer { stateLock.unlock() }
        history.append(key: diagnosticKeyCount, detail: probe)
    }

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

    enum Delivery: String { case unicodePosted, axSnapshotChanged, axUnconfirmed, prefixMismatch, pastePosted, pasteUnavailable, pasteRestoreFailed, deletionUnconfirmed }

    func recordDelivery(_ delivery: Delivery) {
#if DEBUG
        stateLock.lock(); defer { stateLock.unlock() }
        history.append(key: diagnosticKeyCount, detail: delivery.rawValue)
#endif
    }

    func recordFocusCheck(_ result: FocusCheck, role: String? = nil, secureStatus: AXError? = nil,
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
            // 通知已指定主队列，同步重置以免后续按键先被处理。
            MainActor.assumeIsolated {
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                self.resetInput()
                self.lastNonTextFlashApplication = app
            }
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
