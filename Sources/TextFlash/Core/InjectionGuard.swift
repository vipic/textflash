import Cocoa
import Carbon.HIToolbox

extension EventController {
    struct InjectionTarget {
        let route: InputRoute
        var pid: pid_t { route.targetPID }
        let bundleID: String
        let element: AXUIElement?
        let windowOnly: Bool
        var menuPrefixLength: Int?
    }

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

    enum FocusCheck: String {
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

    nonisolated static func focusRefusal(role: String?, secureInput: Bool, attribute: AXProtection, subrole: AXProtection) -> FocusCheck? {
        if secureInput { return .secureInput }
        if attribute == .secure || subrole == .secure { return .secureField }
        if attribute == .unknown { return .unknownSecureAttribute }
        if subrole == .unknown { return .unknownSubrole }
        guard let role else { return .noRole }
        guard role == kAXTextFieldRole as String || role == kAXTextAreaRole as String else { return .unsupportedRole }
        return nil
    }

    nonisolated static func permitsInjection(role: String?, secureInput: Bool, attribute: AXProtection, subrole: AXProtection) -> Bool {
        focusRefusal(role: role, secureInput: secureInput, attribute: attribute, subrole: subrole) == nil
    }

    // 自绘编辑区可能只暴露标准窗口。仅用窗口校验焦点，不能对它写 AXSelectedText。
    nonisolated static func permitsWindowInjection(role: String?, subrole: String?,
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

    func canContinueInjection(to target: InjectionTarget, beforeDeletion: Bool = false) -> Bool {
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
}
