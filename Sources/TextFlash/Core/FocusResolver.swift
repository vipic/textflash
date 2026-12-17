import Cocoa
import Carbon.HIToolbox

extension EventController {
    struct InputContext {
        let route: InputRoute
        let application: FocusedApplicationInfo
        let systemElement: AXUIElement?
        let systemStatus: AXError
        let ownerIsFront: Bool
    }

    // 非激活浮窗可以拥有键盘焦点，而 NSWorkspace 仍报告背后的应用。
    func inputContext(receiver: pid_t) -> InputContext? {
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

    nonisolated static func panelWindow<Window>(focused: Window?, status: AXError, candidates: [Window]) -> Window? {
        if status == .success { return focused }
        guard status == .noValue || status == .attributeUnsupported, candidates.count == 1 else { return nil }
        return candidates.first
    }

    // 空数组没有第 0 项。仅在范围错误时查询子项数，正常路径不增加 AX 调用。
    nonisolated static func readPanelChildren(limit: Int, read: (Int) -> AXError, count: (inout Int) -> AXError) -> AXError {
        guard limit > 0 else { return .noValue }
        let result = read(limit)
        guard result == .illegalArgument else { return result }
        var available = 0
        let status = count(&available)
        guard status == .success else { return status }
        guard available > 0 else { return .noValue }
        return read(min(available, limit))
    }

    nonisolated static func isSearchControl(role: String?) -> Bool {
        role == kAXComboBoxRole as String || role == kAXSearchFieldSubrole as String
    }

    nonisolated static func permitsSearchControl(role: String?, focused: Bool, selectionWritable: Bool,
                                     secureInput: Bool, attribute: AXProtection, subrole: AXProtection) -> Bool {
        isSearchControl(role: role) && focused && selectionWritable &&
            !secureInput && attribute == .clear && subrole == .clear
    }

    func hasWritableSelection(_ element: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &writable) == .success
            && writable.boolValue
    }

    private func isAXFocused(_ element: AXUIElement) -> Bool {
        var focused: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &focused) == .success
            && (focused as? Bool) == true
    }

    nonisolated static func canSearchWindow(isPanel: Bool, role: String?) -> Bool {
        isPanel || role == kAXMenuItemRole as String
    }

    nonisolated static func skipResultBranch(_ role: String) -> Bool {
        [kAXTableRole, kAXListRole, kAXOutlineRole, kAXMenuRole, kAXMenuItemRole].contains(role)
    }

    // 让网页辅助功能树直接返回文本控件，避免大量搜索结果占满队列。
    private func webTextFields(_ root: AXUIElement) -> [AXUIElement] {
        // 旧 SDK 未公开这些 AppKit 常量，直接使用相同的 AX 字符串值。
        let predicate: [String: Any] = [
            "AXSearchKey": ["AXTextFieldSearchKey"],
            "AXResultsLimit": 4,
            "AXDirection": "AXDirectionNext"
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

    enum MenuCheck {
        case prefix(Int)
        case recheck(AXUIElement?)
    }

    nonisolated static func matchesMenuCaret(snapshot: AXInsertionSnapshot, prefixLength: Int) -> Bool {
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

    func authorizedInjectionTarget(_ context: InputContext, menuCheck: MenuCheck) -> InjectionTarget? {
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

    private enum FocusLookup {
        case element(AXUIElement, Bool)
        case missing
    }

    nonisolated static func permitsMissingFocus(system: AXError, direct: AXError, secureInput: Bool) -> Bool {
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

    func axElementAttribute(_ element: AXUIElement, _ attribute: CFString) -> (AXUIElement?, AXError) {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success else { return (nil, result) }
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return (nil, .failure) }
        return ((value as! AXUIElement), .success)
    }

    func axStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }
}
