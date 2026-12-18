import Cocoa
import Carbon.HIToolbox

extension EventController {
    func inject(target: InjectionTarget, expansion: String, triggerChar: Character?, prefix: String) {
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
                                     cursorOffset: cursorOffset, prefix: prefix)
        }
    }

    private func endInjection() {
        stateLock.lock(); defer { stateLock.unlock() }
        injectionInProgress = false
        pendingRoute = nil
    }

    private struct Replacement {
        let target: InjectionTarget
        let prefix: String
        let text: String
        let cursorBack: Int
    }

    private func scheduleReplacement(target: InjectionTarget, text: String, triggerChar: Character?,
                                     cursorOffset: Int, prefix: String) {
        let insertion = text + (triggerChar.map(String.init) ?? "")
        let job = Replacement(target: target, prefix: prefix, text: insertion,
                              cursorBack: cursorOffset < 0 ? 0 : max(0, insertion.count - cursorOffset))
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
            self?.replace(job)
        }
    }

    private enum PrefixStage: Equatable {
        case initial, recheck(PendingComposition?), punctuation(PendingComposition)
    }

    private func replace(_ job: Replacement, stage: PrefixStage = .initial) {
        let target = job.target
        guard canContinueInjection(to: target, beforeDeletion: true) else { return endInjection() }
        guard let field = target.element, !target.windowOnly else {
            if stage != .initial { return endInjection() }
#if DEBUG
            recordInsertionProbe("strategy=unicode · noField")
#endif
            return typeReplacement(job)
        }
        let web = target.menuPrefixLength != nil || isElementInWebView(field)
        let bundle = NSRunningApplication(processIdentifier: target.pid)?.bundleURL.flatMap(Bundle.init(url:))
        let key = CompatibilityStore.Key(
            bundleID: target.bundleID,
            version: bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            role: axStringAttribute(field, kAXRoleAttribute as CFString) ?? "",
            subrole: axStringAttribute(field, kAXSubroleAttribute as CFString) ?? "", web: web)
        let before = axInsertionSnapshot(of: field)
        let check: PrefixCheck = web ? .unavailable : prefixCheck(field, before, job.prefix)
        lazy var selectionWritable = hasWritableSelection(field)
#if DEBUG
        // 仅在匹配后、事件回调外查询。标记范围不可读不代表当前没有组字。
        let phase: ProbePhase = switch stage {
        case .initial: .initial
        case .recheck: .recheck
        case .punctuation: .punctuation
        }
        var marker: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, "AXTextInputMarkedTextMarkerRange" as CFString, &marker)
        recordInsertionProbe(Self.insertionProbe(phase, role: key.role, subrole: key.subrole, web: web,
                                                 snapshot: before, selectionWritable: selectionWritable,
                                                 marked: status, hasMarker: marker != nil, prefix: check))
#endif
        func compositionCandidate() -> PendingComposition? {
            guard check == .mismatch, key.role == kAXTextAreaRole as String,
                  !target.route.isPanel, !selectionWritable, activeInputMethod() != nil else { return nil }
            return PendingComposition(prefix: job.prefix, snapshot: before,
                                      punctuation: prefixCheck(field, before, String(job.prefix.prefix(1))))
        }
        // 输入法组字时 AX 光标可能晚于按键更新。仅在尚未修改控件时异步复核一次，
        // 不允许从已知不匹配退化为不可读时的盲退格。
        switch stage {
        case .punctuation(let candidate):
            guard !selectionWritable, candidate.isUnchanged(before, punctuation: check) else {
                recordDelivery(.prefixMismatch)
                return endInjection()
            }
        case .recheck(let candidate):
            guard case .verified = check else {
                if let candidate, candidate == compositionCandidate() {
                    return clearComposition(job, field: field, candidate: candidate)
                }
                recordDelivery(.prefixMismatch)
                return endInjection()
            }
        case .initial:
            if check == .mismatch, before.selectedRange?.length == 0, !job.prefix.isEmpty {
                let candidate = compositionCandidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(35)) { [weak self] in
                    self?.replace(job, stage: .recheck(candidate))
                }
                return
            }
        }
        var writable = DarwinBoolean(false)
        let canWrite = !web && selectionWritable
            && AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success
            && writable.boolValue
        let strategy = InsertionStrategy.choose(
            hasField: true, pasteEnabled: pasteBundleIDs.contains(target.bundleID),
            forceUnicode: compatibility.prefersUnicode(key),
            web: web, writable: canWrite, prefix: check)
#if DEBUG
        recordInsertionProbe("strategy=\(strategy) · axReplaceWritable=\(canWrite)")
#endif
        switch strategy {
        case .cancel:
            recordDelivery(.prefixMismatch)
            endInjection()
        case .replace:
            guard case let .verified(range) = check else { return endInjection() }
            replaceSelection(job, field: field, key: key, range: range, before: before)
        case .unicode, .paste:
            let backup = strategy == .paste && !job.text.isEmpty ? PasteboardBackup(.general) : nil
            if strategy == .paste && backup == nil { recordDelivery(.pasteUnavailable) }
            typeReplacement(job, backup: backup, verify: web ? nil : before, stage: stage)
        }
    }

    // 只区分输入法与普通键盘布局，不依赖品牌或具体输入源 ID。
    private func activeInputMethod() -> TISInputSource? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return nil }
        let type = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue()
        guard type == kTISTypeKeyboardInputMode || type == kTISTypeKeyboardInputMethodWithoutModes ||
              type == kTISTypeKeyboardInputMethodModeEnabled else { return nil }
        return source
    }

    private func clearComposition(_ job: Replacement, field: AXUIElement, candidate: PendingComposition) {
        guard let source = activeInputMethod() else { return endInjection() }
        let punctuation = String(job.prefix.prefix(1))
        let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        func step(remaining: Int, settling: Bool = false) {
            guard canContinueInjection(to: job.target, beforeDeletion: true),
                  let current = activeInputMethod(), CFEqual(current, source),
                  CGEventSource.flagsState(.combinedSessionState).intersection(modifiers).isEmpty else {
                return endInjection()
            }
            let snapshot = axInsertionSnapshot(of: field)
            let check = prefixCheck(field, snapshot, punctuation)
            guard candidate.isUnchanged(snapshot, punctuation: check) else {
                recordDelivery(.prefixMismatch)
                return endInjection()
            }
            // 一次只发一个退格。若退格触及已上屏文本，立即停止，不再补删或补写。
            if remaining > 0 {
                guard postKey(51, to: job.target.pid) else { return endInjection() }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { step(remaining: remaining - 1) }
            } else if !settling {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { step(remaining: 0, settling: true) }
            } else {
                let tail = Replacement(target: job.target, prefix: punctuation, text: job.text, cursorBack: job.cursorBack)
                replace(tail, stage: .punctuation(candidate))
            }
        }
        step(remaining: candidate.pendingLetters)
    }

    // 只请求光标前缩写所占的 UTF-16 区间，不读取整个 AXValue。
    private func prefixCheck(_ field: AXUIElement, _ snapshot: AXInsertionSnapshot, _ prefix: String) -> PrefixCheck {
        PrefixCheck.inspect(snapshot, prefix: prefix) { range in
            var span = CFRange(location: range.location, length: range.length)
            var value: CFTypeRef?
            guard let parameter = AXValueCreate(.cfRange, &span),
                  AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                            parameter, &value) == .success else { return nil }
            return value as? String
        }
    }

    private func select(_ range: NSRange, in element: AXUIElement) -> AXError {
        var span = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &span) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
    }

    private func replaceSelection(_ job: Replacement, field: AXUIElement, key: CompatibilityStore.Key,
                                  range: NSRange, before: AXInsertionSnapshot) {
        let caret = NSRange(location: NSMaxRange(range), length: 0)
        guard canContinueInjection(to: job.target, beforeDeletion: true),
              prefixCheck(field, axInsertionSnapshot(of: field), job.prefix) == .verified(range) else {
            recordDelivery(.prefixMismatch)
            return endInjection()
        }
        if range.length > 0 {
            let status = select(range, in: field)
            guard canContinueInjection(to: job.target) else { return endInjection() }
            let selected = axInsertionSnapshot(of: field)
            guard selected.matches(range), selected.characterCount == before.characterCount else {
                compatibility.avoidAX(key)
                if status == .attributeUnsupported, selected.matches(caret) {
                    return typeReplacement(job, verify: before)
                }
                recordDelivery(.axUnconfirmed)
                return endInjection()
            }
        }
        guard canContinueInjection(to: job.target), axInsertionSnapshot(of: field).matches(range) else {
            return endInjection()
        }
        recordFocusCheck(.writing)
        let status = AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, job.text as CFString)
        // 明确拒绝且原选区仍在时，可直接覆盖选区，无需再退格。超时或假成功绝不补发。
        if status == .attributeUnsupported || status == .notImplemented {
            compatibility.avoidAX(key)
            guard canContinueInjection(to: job.target), axInsertionSnapshot(of: field).matches(range),
                  !job.text.isEmpty, postUnicodeString(job.text, to: job.target) else { return endInjection() }
            return finishInjection(target: job.target, cursorBack: job.cursorBack)
        }
        func verify(retry: Bool) {
            guard canContinueInjection(to: job.target) else { return endInjection() }
            let after = axInsertionSnapshot(of: field)
            if after.confirmsReplacement(of: range, before: before, insertedLength: job.text.utf16.count) {
                recordDelivery(.axSnapshotChanged)
                if job.cursorBack > 0, canContinueInjection(to: job.target) {
                    let offset = range.location + job.text.dropLast(job.cursorBack).utf16.count
                    let result = select(NSRange(location: offset, length: 0), in: field)
                    if result == .attributeUnsupported {
                        return finishInjection(target: job.target, cursorBack: job.cursorBack)
                    }
                }
                return finishInjection(target: job.target, cursorBack: 0)
            }
            if retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) { verify(retry: false) }
                return
            }
            recordDelivery(.axUnconfirmed)
            compatibility.avoidAX(key)
            if range.length > 0, after.matches(range), after.characterCount == before.characterCount,
               canContinueInjection(to: job.target) {
                _ = select(caret, in: field)
            }
            endInjection()
        }
        verify(retry: true)
    }

    private func typeReplacement(_ job: Replacement, backup: PasteboardBackup? = nil,
                                 verify before: AXInsertionSnapshot? = nil, stage: PrefixStage = .initial) {
        let target = job.target
        guard canContinueInjection(to: target, beforeDeletion: true) else { return endInjection() }
        var deletion: NSRange?
        if let field = target.element, let before, let caret = before.selectedRange {
            let current = axInsertionSnapshot(of: field)
            guard current.matches(NSRange(location: caret.location, length: 0)),
                  current.characterCount == before.characterCount else {
                recordDelivery(.prefixMismatch)
                return endInjection()
            }
            let check = prefixCheck(field, current, job.prefix)
            if case .punctuation(let candidate) = stage, !candidate.isUnchanged(current, punctuation: check) {
                recordDelivery(.prefixMismatch)
                return endInjection()
            }
            guard check != .mismatch else {
                recordDelivery(.prefixMismatch)
                return endInjection()
            }
            deletion = NSRange(location: caret.location - job.prefix.utf16.count, length: job.prefix.utf16.count)
        }
        let delay = AppPreferences.defaults.object(forKey: AppSettingsKeys.deletionDelay) as? Double
        let wait = DeletionDelay.settleMilliseconds(backspaceCount: job.prefix.count, configuredDelay: delay)
        if !job.prefix.isEmpty { recordFocusCheck(.deleting) }
        for _ in job.prefix {
            guard postKey(51, to: target.pid) else { return endInjection() }
        }
        func deliver(retry: Bool) {
            guard canContinueInjection(to: target) else { return endInjection() }
            if let field = target.element, let before, let deletion, deletion.length > 0,
               !axInsertionSnapshot(of: field).confirmsReplacement(of: deletion, before: before, insertedLength: 0) {
                if retry {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) { deliver(retry: false) }
                    return
                }
                recordDelivery(.deletionUnconfirmed)
                return endInjection()
            }
            recordFocusCheck(.writing)
            if let backup, pasteBundleIDs.contains(target.bundleID) {
                let result = backup.paste(job.text, on: .general) {
                    canContinueInjection(to: target) && postKey(9, to: target.pid, flags: .maskCommand)
                } onRestoreFailure: { [weak self] in self?.recordDelivery(.pasteRestoreFailed) }
                switch result {
                case .posted:
                    recordDelivery(.pastePosted)
                    return finishInjection(target: target, cursorBack: job.cursorBack)
                case .restoreFailed: recordDelivery(.pasteRestoreFailed)
                case .unavailable: recordDelivery(.pasteUnavailable)
                }
            }
            guard postUnicodeString(job.text, to: target) else { return endInjection() }
            finishInjection(target: target, cursorBack: job.cursorBack)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(wait)) { deliver(retry: true) }
    }

    private func postKey(_ code: CGKeyCode, to pid: pid_t, flags: CGEventFlags = []) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: Self.injectionTag)
            event.postToPid(pid)
        }
        return true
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

    /// AX 可观测的插入结果快照，用于识别“返回成功但内容未落地”。
    struct AXInsertionSnapshot {
        var characterCount: Int?
        var selectedRange: CFRange?

        var isObservable: Bool {
            characterCount != nil || selectedRange != nil
        }

        /// 仅比较两次均可读的信号。变化本身不足以证明写入正确。
        func confirmsChange(from previous: AXInsertionSnapshot) -> Bool {
            if let old = previous.characterCount, let new = characterCount {
                if new != old { return true }
            }

            if let old = previous.selectedRange, let new = selectedRange {
                if new.location != old.location || new.length != old.length { return true }
            }

            return false
        }
    }

    func axInsertionSnapshot(of element: AXUIElement) -> AXInsertionSnapshot {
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
            guard postKey(0x7B, to: pid) else { return }
        }
    }
}
