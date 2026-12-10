#if DEBUG
import AppKit
import ApplicationServices
import Carbon.HIToolbox

// 安装场景由测试账户提供定位条件。只发送固定合成文本，禁止保存和发送消息。
struct DesktopScenario: Decodable {
    let bundleID: String
    let windowTitle: String
    let fieldIdentifier: String
    let shortcut: Shortcut?

    struct Shortcut: Decodable {
        let keyCode: UInt16
        let modifiers: [String]

        var flags: CGEventFlags? {
            var flags: CGEventFlags = []
            for modifier in modifiers {
                switch modifier {
                case "command": flags.insert(.maskCommand)
                case "shift": flags.insert(.maskShift)
                case "option": flags.insert(.maskAlternate)
                case "control": flags.insert(.maskControl)
                default: return nil
                }
            }
            return flags
        }

        // 仅允许打开搜索界面常用的空格、斜杠和字母快捷键。
        var isNavigation: Bool {
            let keys: Set<UInt16> = [0, 1, 3, 5, 8, 12, 16, 17, 31, 35, 37, 44, 49]
            return keys.contains(keyCode) && (flags?.contains(.maskCommand) == true ||
                                             flags?.contains(.maskControl) == true)
        }
    }
}

enum DesktopDriver {
    private static let prefix = "tfqax"
    private static let expansion = "TF-E2E-EXPANDED"

    static func run(_ scenario: DesktopScenario) -> Int32 {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess(), !IsSecureEventInputEnabled(),
              !scenario.windowTitle.isEmpty, !scenario.fieldIdentifier.isEmpty,
              let target = NSRunningApplication.runningApplications(withBundleIdentifier: scenario.bundleID).first,
              NSRunningApplication.runningApplications(withBundleIdentifier: scenario.bundleID).count == 1 else { return 2 }
        let pid = target.processIdentifier
        let ax = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(ax, 0.08)
        target.activate(options: [])
        guard poll(until: { foreground(pid) }) else { return 2 }
        if let shortcut = scenario.shortcut {
            guard shortcut.isNavigation, let flags = shortcut.flags,
                  key(shortcut.keyCode, flags: flags, pid: pid) else { return 2 }
        }
        var field: AXUIElement?
        guard poll(until: {
            guard let window = windows(ax).first(where: { string($0, kAXTitleAttribute) == scenario.windowTitle }) else { return false }
            field = find(window, pid: pid, identifier: scenario.fieldIdentifier)
            return field != nil
        }), let field,
            safeField(field, pid: pid), string(field, kAXValueAttribute) == "",
            AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return 2 }
        // 即使应用把全局焦点报成菜单项，也必须确认窗口和字段身份保持一致。
        func sameField() -> Bool {
            guard foreground(pid), safeField(field, pid: pid),
                  let owner = element(field, kAXWindowAttribute),
                  string(owner, kAXTitleAttribute) == scenario.windowTitle,
                  let current = find(owner, pid: pid, identifier: scenario.fieldIdentifier) else { return false }
            return CFEqual(field, current)
        }
        guard bool(field, kAXFocusedAttribute) == true, sameField() else { return 2 }
        for unit in prefix.utf16 {
            guard sameField(), type(unit, pid: pid) else { return 2 }
            pause(0.06)
        }
        let passed = poll(1.2) { sameField() && string(field, kAXValueAttribute) == expansion }
        guard sameField(), let final = string(field, kAXValueAttribute),
              [expansion, prefix].contains(final) else { return 1 }
        let cleared = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString) == .success
        return passed && cleared ? 0 : 1
    }

    static func textFlashWindow(pid: pid_t, settings: Bool) -> Int32 {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess(),
              let target = NSRunningApplication(processIdentifier: pid),
              target.bundleIdentifier == "com.nekutai.textflash.dev" else { return 2 }
        let ax = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(ax, 0.08)
        let title = settings ? ["TextFlash — Settings", "TextFlash — 设置"] : ["TextFlash — Snippets", "TextFlash — 片段管理"]
        let menuTitles = settings ? ["Settings…", "设置…"] : ["Open Snippets…", "打开片段管理…"]
        if let menu = element(ax, kAXMenuBarAttribute),
           let item = descendants(menu, pid: pid).first(where: {
               menuTitles.contains(string($0, kAXTitleAttribute) ?? "") &&
                   string($0, kAXRoleAttribute) == kAXMenuItemRole
           }), AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
            // 走应用自己的菜单操作。
        } else if settings {
            target.activate(options: [])
            guard poll(until: { foreground(pid) }), key(43, flags: .maskCommand, pid: pid) else { return 3 }
        } else if let url = target.bundleURL {
            NSWorkspace.shared.open(url)
        }
        var window: AXUIElement?
        guard poll(until: {
            window = windows(ax).first { title.contains(string($0, kAXTitleAttribute) ?? "") }
            return window != nil
        }), let window else { return 3 }
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        target.activate(options: [])
        guard poll(until: { foreground(pid) }) else { return 3 }
        if settings {
            guard let button = find(window, pid: pid, identifier: "textflash.settings.search.open") else { return 4 }
            if AXUIElementPerformAction(button, kAXPressAction as CFString) != .success,
               !click(button, pid: pid) { return 4 }
        } else {
            guard key(3, flags: .maskCommand, pid: pid) else { return 4 }
        }
        let identifier = settings ? "textflash.settings.search.field" : "textflash.snippets.search.field"
        var field: AXUIElement?
        guard poll(until: {
            field = find(window, pid: pid, identifier: identifier)
            guard let field else { return false }
            if bool(field, kAXFocusedAttribute) == true { return true }
            return AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        }), let field else { return 4 }
        let query = settings ? "zztextflashe2emissing" : "tfqax"
        if settings {
            // 系统辅助功能的值写入同样走 SwiftUI 搜索绑定，避免侧栏展开时键盘焦点短暂切换。
            guard foreground(pid),
                  AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString) == .success else { return 5 }
        } else {
            for unit in query.utf16 {
                guard type(unit, pid: pid) else { return 2 }
                pause(0.02)
            }
        }
        guard poll(until: { string(field, kAXValueAttribute) == query }) else { return 5 }
        if settings {
            return poll { find(window, pid: pid, identifier: "textflash.settings.search.empty") != nil } ? 0 : 6
        }
        return poll {
            find(window, pid: pid, identifier: "textflash.snippets.row.22222222-2222-2222-2222-222222222222") != nil
        } ? 0 : 6
    }

    static func driveFixture(pid: pid_t, kind: String, witnessPID: pid_t? = nil) -> Int32 {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess(),
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.nekutai.e2e-fixture" else { return 2 }
        let foregroundPID = witnessPID ?? pid
        if let witnessPID {
            guard NSRunningApplication(processIdentifier: witnessPID)?.bundleIdentifier == "com.nekutai.e2e-witness",
                  witnessIntact(pid: witnessPID) else { return 2 }
        }
        func ready() -> Bool {
            guard foreground(foregroundPID) else { return false }
            if witnessPID != nil {
                let app = AXUIElementCreateApplication(pid)
                guard let field = element(app, kAXFocusedUIElementAttribute),
                      ["AXTextField", "AXTextArea"].contains(string(field, kAXRoleAttribute) ?? "") else { return false }
                return bool(field, kAXFocusedAttribute) == true
            }
            return true
        }
        guard poll(until: ready) else { return 2 }
        pause(0.15)
        for unit in prefix.utf16 {
            guard poll(0.5, until: ready),
                  post(0, flags: [], text: unit, pid: foregroundPID, allowSecureFixture: kind == "secure") else { return 2 }
            pause(0.06)
        }
        if let witnessPID {
            pause(0.35)
            return witnessIntact(pid: witnessPID) ? 0 : 1
        }
        return 0
    }

    private static func witnessIntact(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        return windows(app).contains { window in
            guard let field = find(window, pid: pid, identifier: "textflash.e2e.witness") else { return false }
            return string(field, kAXValueAttribute) == "WATCH"
        }
    }

    private static func safeField(_ field: AXUIElement, pid: pid_t) -> Bool {
        var owner: pid_t = 0
        var writable = DarwinBoolean(false)
        let role = string(field, kAXRoleAttribute)
        return !IsSecureEventInputEnabled() &&
            AXUIElementGetPid(field, &owner) == .success && owner == pid &&
            ["AXTextField", "AXTextArea", "AXComboBox"].contains(role ?? "") &&
            string(field, kAXSubroleAttribute) != "AXSecureTextField" &&
            bool(field, "AXIsSecureTextField") != true &&
            AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &writable) == .success && writable.boolValue
    }

    private static func find(_ root: AXUIElement, pid: pid_t, identifier: String) -> AXUIElement? {
        descendants(root, pid: pid, stopAt: identifier).first {
            string($0, kAXIdentifierAttribute) == identifier
        }
    }

    private static func descendants(_ root: AXUIElement, pid: pid_t, stopAt identifier: String? = nil) -> [AXUIElement] {
        var pending = [root]
        var result: [AXUIElement] = []
        var index = 0
        while index < pending.count && index < 80 {
            let node = pending[index]
            index += 1
            var owner: pid_t = 0
            guard AXUIElementGetPid(node, &owner) == .success, owner == pid else { continue }
            _ = AXUIElementSetMessagingTimeout(node, 0.03)
            result.append(node)
            if let identifier, string(node, kAXIdentifierAttribute) == identifier { return [node] }
            var children: CFArray?
            if pending.count < 80, AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, 80 - pending.count, &children) == .success {
                pending += (children as? [AXUIElement] ?? []).filter { !pending.contains($0) }
            }
        }
        return result
    }

    private static func windows(_ app: AXUIElement) -> [AXUIElement] {
        var list: CFArray?
        guard AXUIElementCopyAttributeValues(app, kAXWindowsAttribute as CFString, 0, 12, &list) == .success else { return [] }
        return list as? [AXUIElement] ?? []
    }

    private static func value(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }
    private static func string(_ node: AXUIElement, _ name: String) -> String? { value(node, name) as? String }
    private static func bool(_ node: AXUIElement, _ name: String) -> Bool? { value(node, name) as? Bool }
    private static func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let found = value(node, name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }

    private static func click(_ node: AXUIElement, pid: pid_t) -> Bool {
        guard foreground(pid), !IsSecureEventInputEnabled(),
              let rawPosition = value(node, kAXPositionAttribute), CFGetTypeID(rawPosition) == AXValueGetTypeID(),
              let rawSize = value(node, kAXSizeAttribute), CFGetTypeID(rawSize) == AXValueGetTypeID() else { return false }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position),
              AXValueGetValue(rawSize as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return false }
        let center = CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: center, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: center, mouseButton: .left),
              foreground(pid) else { return false }
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    private static func foreground(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private static func key(_ code: UInt16, flags: CGEventFlags, pid: pid_t) -> Bool {
        post(code, flags: flags, text: nil, pid: pid)
    }

    private static func type(_ unit: UInt16, pid: pid_t) -> Bool {
        post(0, flags: [], text: unit, pid: pid)
    }

    private static func post(_ code: UInt16, flags: CGEventFlags, text: UInt16?, pid: pid_t, allowSecureFixture: Bool = false) -> Bool {
        guard foreground(pid), allowSecureFixture || !IsSecureEventInputEnabled() else { return false }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return false }
            event.flags = flags
            if var unit = text { event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit) }
            event.post(tap: .cgSessionEventTap)
        }
        return true
    }

    private static func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func poll(_ seconds: TimeInterval = 3, until predicate: () -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if predicate() { return true }
            pause(0.05)
        } while ProcessInfo.processInfo.systemUptime < end
        return false
    }
}

#endif
