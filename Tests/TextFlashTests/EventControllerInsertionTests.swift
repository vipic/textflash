import ApplicationServices
import Dispatch
import CoreGraphics
import Testing
@testable import TextFlash

@Test(arguments: ["AXTextField", "AXTextArea"])
func injectionAllowsRecognizedNonsecureTextRoles(_ role: String) {
    let missingOptional = EventController.AXProtection(result: .attributeUnsupported, indicatesSecure: nil)
    let absentOptional = EventController.AXProtection(result: .noValue, indicatesSecure: nil)
    #expect(EventController.permitsInjection(role: role, secureInput: false, attribute: missingOptional, subrole: absentOptional))
}

@Test func injectionRejectsSecureOrUnverifiableFocus() {
    let clear = EventController.AXProtection(result: .success, indicatesSecure: false)
    let secure = EventController.AXProtection(result: .success, indicatesSecure: true)
    let failure = EventController.AXProtection(result: .cannotComplete, indicatesSecure: nil)
    let malformed = EventController.AXProtection(result: .success, indicatesSecure: nil)
    #expect(!EventController.permitsInjection(role: nil, secureInput: false, attribute: clear, subrole: clear))
    #expect(!EventController.permitsInjection(role: "AXWebArea", secureInput: false, attribute: clear, subrole: clear))
    #expect(!EventController.permitsInjection(role: "AXTextField", secureInput: true, attribute: clear, subrole: clear))
    #expect(!EventController.permitsInjection(role: "AXTextField", secureInput: false, attribute: secure, subrole: clear))
    #expect(!EventController.permitsInjection(role: "AXTextField", secureInput: false, attribute: clear, subrole: secure))
    #expect(!EventController.permitsInjection(role: "AXTextField", secureInput: false, attribute: failure, subrole: clear))
    #expect(!EventController.permitsInjection(role: "AXTextField", secureInput: false, attribute: clear, subrole: malformed))
}

@Test
func missingFocusRequiresTwoNoValueResultsAndNonsecureInput() {
    func allows(_ system: AXError, _ direct: AXError, secure: Bool = false) -> Bool {
        EventController.permitsMissingFocus(system: system, direct: direct, secureInput: secure)
    }
    #expect(allows(.noValue, .noValue))
    #expect(!allows(.noValue, .noValue, secure: true))
    for status in [AXError.success, .cannotComplete, .apiDisabled, .attributeUnsupported, .failure] {
        #expect(!allows(status, .noValue))
        #expect(!allows(.noValue, status))
    }
}

@Test func windowInjectionRequiresNonsecureStandardWindow() {
    func allows(role: String = "AXWindow",
                subrole: String? = "AXStandardWindow", secure: Bool = false,
                attribute: EventController.AXProtection = .clear) -> Bool {
        EventController.permitsWindowInjection(role: role, subrole: subrole,
                                               secureInput: secure, attribute: attribute)
    }
    #expect(allows(attribute: .init(result: .attributeUnsupported, indicatesSecure: nil)))
    #expect(!allows(role: "AXGroup"))
    #expect(!allows(subrole: "AXDialog"))
    #expect(!allows(subrole: "AXSecureTextField"))
    #expect(!allows(subrole: nil))
    #expect(!allows(secure: true))
    #expect(!allows(attribute: .secure))
    #expect(!allows(attribute: .unknown))
}

@Test func keyboardReceiverMustAgreeWithInjectionTarget() {
    let background = EventController.InputRoute(frontPID: 10, targetPID: 10)
    let panel = EventController.InputRoute(frontPID: 10, targetPID: 20)
    #expect(!background.accepts(receiver: 20))
    #expect(!panel.accepts(receiver: 10))
    #expect(panel.accepts(receiver: 20))
    #expect(background.accepts(receiver: 10))
    for receiver: Int64 in [0, -1, 30, Int64.max] {
        #expect(!background.accepts(receiver: receiver))
        #expect(!panel.accepts(receiver: receiver))
    }
}

#if DEBUG
@MainActor @Test func insertionProbeRedactsCustomRolesAndDistinguishesMissingMarkers() {
    func probe(_ status: AXError, web: Bool = false) -> String {
        EventController.insertionProbe(.initial, role: "private-role", subrole: "private-subrole", web: web,
                                       snapshot: .init(characterCount: 7, selectedRange: CFRange(location: 4, length: 0)),
                                       selectionWritable: true, marked: status, hasMarker: status == .success,
                                       prefix: .unavailable)
    }
    let line = probe(.attributeUnsupported)
    #expect(!line.contains("private"))
    #expect(line.contains("selection=4:0"))
    #expect(line.contains("marked=unsupported prefix=unavailable"))
    #expect(probe(.noValue).contains("marked=noValue"))
    #expect(probe(.success, web: true).contains("marked=present prefix=skipped"))
}

@Test func diagnosticsKeepBoundedOrderedStages() {
    var history = EventController.DiagnosticHistory()
    for key in 1...80 { history.append(key: key, detail: "noMatch") }
    history.append(key: 81, detail: "matched")
    history.append(key: 81, detail: "matched")
    history.append(key: 81, detail: "writing")
    #expect(history.lines.count == 80)
    #expect(history.lines.first == "#3 · noMatch")
    #expect(history.lines.suffix(2) == ["#81 · matched", "#81 · writing"])
}

@Test func diagnosticPanelMarkersPreserveEarlierAttempts() {
    var history = EventController.DiagnosticHistory()
    for detail in ["panelClosed", "receiverPanel", "panelUnconfirmed", "panelOpened"] {
        history.append(key: 2, detail: detail)
    }
    #expect(history.lines == ["#2 · panelClosed", "#2 · receiverPanel", "#2 · panelUnconfirmed", "#2 · panelOpened"])
}
#endif

@Test func overlayMayConfirmReceiverWhenGlobalFocusStaysBehind() {
    let route = EventController.InputRoute(frontPID: 10, targetPID: 20)
    #expect(route.acceptsOwner(10))
    #expect(route.acceptsOwner(20))
    #expect(!route.acceptsOwner(30))
    #expect(!route.accepts(receiver: 10))
    #expect(!EventController.InputRoute(frontPID: 10, targetPID: 10).acceptsOwner(20))
    for status in [AXError.success, .noValue] {
        #expect(route.permitsPanel(systemStatus: status, elementMatches: false, focused: true, ownerIsFront: true))
        #expect(!route.permitsPanel(systemStatus: status, elementMatches: false, focused: false, ownerIsFront: true))
    }
    for error in [AXError.cannotComplete, .apiDisabled, .attributeUnsupported, .failure] {
        #expect(!route.permitsPanel(systemStatus: error, elementMatches: false, focused: true, ownerIsFront: true))
    }
}

@Test(arguments: ["AXComboBox", "AXSearchField"])
func panelSearchControlRequiresFocusAndWritableSelection(_ role: String) {
    func allows(_ candidate: String, focused: Bool = true, writable: Bool = true, secure: Bool = false,
                attribute: EventController.AXProtection = .clear, subrole: EventController.AXProtection = .clear) -> Bool {
        EventController.permitsSearchControl(role: candidate, focused: focused, selectionWritable: writable,
                                             secureInput: secure, attribute: attribute, subrole: subrole)
    }
    #expect(allows(role))
    #expect(!allows("AXRow"))
    #expect(!allows("AXButton"))
    #expect(!allows(role, focused: false))
    #expect(!allows(role, writable: false))
    #expect(!allows(role, secure: true))
    #expect(!allows(role, attribute: .secure))
    #expect(!allows(role, subrole: .secure))
    #expect(!allows(role, attribute: .unknown))
    #expect(!allows(role, subrole: .unknown))
}

@Test func panelProbeOnlyRunsForMissingOverlayFocusAndThrottlesRetries() {
    var probe = EventController.PanelProbe()
    func check(_ route: EventController.InputRoute, status: AXError, now: DispatchTime) -> Bool {
        probe.shouldProbe(route: route, status: status, now: now)
    }
    let panel = EventController.InputRoute(frontPID: 10, targetPID: 20)
    let ordinary = EventController.InputRoute(frontPID: 20, targetPID: 20)
    let now = DispatchTime.now()
    #expect(!check(ordinary, status: .noValue, now: now))
    for status in [AXError.success, .apiDisabled, .cannotComplete, .attributeUnsupported] {
        #expect(!check(panel, status: status, now: now))
    }
    #expect(check(panel, status: .noValue, now: now))
    #expect(!check(panel, status: .noValue, now: now + .seconds(4)))
    #expect(check(panel, status: .noValue, now: now + .seconds(5)))
    #expect(check(.init(frontPID: 10, targetPID: 30), status: .noValue, now: now))
}

@Test func panelChildrenRecoverFromInvalidRangeWithinBudget() {
    for count in [0, 2, 40] {
        var attempts: [Int] = []
        let result = EventController.readPanelChildren(limit: 6, read: { amount in
            attempts.append(amount)
            return attempts.count == 1 ? .illegalArgument : .success
        }, count: { $0 = count; return .success })
        #expect(attempts == (count == 0 ? [6] : [6, min(count, 6)]))
        #expect(result == (count == 0 ? AXError.noValue : .success))
    }
}

@Test func panelChildrenPreserveQueryErrors() {
    var counted = false
    let timeout = EventController.readPanelChildren(limit: 3, read: { _ in .cannotComplete },
                                                    count: { _ in counted = true; return .success })
    #expect(timeout == .cannotComplete)
    #expect(!counted)
    let denied = EventController.readPanelChildren(limit: 3, read: { _ in .illegalArgument },
                                                   count: { _ in .apiDisabled })
    #expect(denied == .apiDisabled)
}

@Test func menuCaretMustMatchTheWholeTypedPrefix() {
    func matches(_ count: Int?, _ range: CFRange?, prefix: Int = 2) -> Bool {
        EventController.matchesMenuCaret(snapshot: .init(characterCount: count, selectedRange: range),
                                         prefixLength: prefix)
    }
    let end = CFRange(location: 2, length: 0)
    #expect(matches(2, end))
    #expect(!matches(nil, end))
    #expect(!matches(2, nil))
    #expect(!matches(3, end))
    #expect(!matches(2, end, prefix: 1))
    #expect(!matches(2, CFRange(location: 1, length: 0)))
    #expect(!matches(2, CFRange(location: 2, length: 1)))
    #expect(!matches(0, CFRange(location: 0, length: 0), prefix: 0))
}

@Test func menuItemTriggersSameWindowLookupWithoutAuthorizingMenuInput() {
    for panel in [false, true] {
        #expect(EventController.canSearchWindow(isPanel: panel, role: "AXMenuItem"))
    }
    #expect(!EventController.canSearchWindow(isPanel: false, role: "AXButton"))
    #expect(!EventController.permitsInjection(role: "AXMenuItem", secureInput: false, attribute: .clear, subrole: .clear))
    #expect(EventController.skipResultBranch("AXMenu"))
    #expect(EventController.skipResultBranch("AXMenuItem"))
    #expect(!EventController.skipResultBranch("AXWebArea"))
    #expect(!EventController.skipResultBranch("AXGroup"))
}

@Test func panelSearchNeverGuessesBetweenWindows() {
    #expect(EventController.panelWindow(focused: 2, status: .success, candidates: [1, 2]) == 2)
    for status in [AXError.noValue, .attributeUnsupported] {
        #expect(EventController.panelWindow(focused: nil, status: status, candidates: [3]) == 3)
        #expect(EventController.panelWindow(focused: nil, status: status, candidates: [1, 2]) == nil)
        #expect(EventController.panelWindow(focused: nil, status: status, candidates: [Int]()) == nil)
    }
    for status in [AXError.success, .apiDisabled, .cannotComplete, .failure] {
        #expect(EventController.panelWindow(focused: nil, status: status, candidates: [3]) == nil)
    }
}

@Test func panelRequiresIndependentFocusConfirmation() {
    let panel = EventController.InputRoute(frontPID: 10, targetPID: 20)
    #expect(panel.permitsPanel(systemStatus: .success, elementMatches: true, focused: false))
    #expect(panel.permitsPanel(systemStatus: .noValue, elementMatches: false, focused: true))
    #expect(!panel.permitsPanel(systemStatus: .success, elementMatches: false, focused: true))
    #expect(!panel.permitsPanel(systemStatus: .noValue, elementMatches: false, focused: false))
    for error in [AXError.cannotComplete, .apiDisabled, .attributeUnsupported, .failure] {
        #expect(!panel.permitsPanel(systemStatus: error, elementMatches: false, focused: true))
    }
    #expect(panel != EventController.InputRoute(frontPID: 11, targetPID: 20))
    #expect(panel != EventController.InputRoute(frontPID: 10, targetPID: 21))
    let sameApp = EventController.InputRoute(frontPID: 10, targetPID: 10)
    #expect(!sameApp.permitsPanel(systemStatus: .success, elementMatches: true, focused: true))
}

// MARK: - AX 写入结果快照
// 覆盖“AX 返回成功但内容未落地”的判定逻辑，避免误判导致重复写入。

@Test func snapshotConfirmsChangeWhenCharacterCountGrows() {
    let before = EventController.AXInsertionSnapshot(characterCount: 10, selectedRange: CFRange(location: 10, length: 0))
    let after = EventController.AXInsertionSnapshot(characterCount: 16, selectedRange: CFRange(location: 16, length: 0))

    #expect(after.confirmsChange(from: before))
}

@Test func snapshotConfirmsChangeWhenSelectedRangeMoves() {
    let before = EventController.AXInsertionSnapshot(characterCount: 12, selectedRange: CFRange(location: 9, length: 3))
    let after = EventController.AXInsertionSnapshot(characterCount: 12, selectedRange: CFRange(location: 9, length: 0))

    #expect(after.confirmsChange(from: before))
}

@Test func snapshotDoesNotConfirmChangeWhenNothingMoved() {
    let before = EventController.AXInsertionSnapshot(characterCount: 12, selectedRange: CFRange(location: 9, length: 3))
    let after = EventController.AXInsertionSnapshot(characterCount: 12, selectedRange: CFRange(location: 9, length: 3))

    #expect(!after.confirmsChange(from: before))
}

@Test func snapshotOnlyObservesAvailableSignals() {
    let countOnly = EventController.AXInsertionSnapshot(characterCount: 4, selectedRange: nil)
    let rangeOnly = EventController.AXInsertionSnapshot(characterCount: nil, selectedRange: CFRange(location: 2, length: 0))
    let empty = EventController.AXInsertionSnapshot(characterCount: nil, selectedRange: nil)

    #expect(countOnly.isObservable)
    #expect(rangeOnly.isObservable)
    #expect(!empty.isObservable)

    // 同一种信号保持不变时不认为写入生效
    #expect(!countOnly.confirmsChange(from: EventController.AXInsertionSnapshot(characterCount: 4, selectedRange: nil)))

    // 信号消失或无法比较时，不能判定已写入。
    #expect(!empty.confirmsChange(from: countOnly))
    #expect(!countOnly.confirmsChange(from: rangeOnly))
}
