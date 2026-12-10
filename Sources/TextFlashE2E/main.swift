import AppKit
import ApplicationServices
import WebKit

enum FixtureKind: String {
    case native, secure, search, notes, web, panel, witness
}

final class Harness: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    private let kind: FixtureKind
    lazy var window: NSWindow = {
        let frame = NSRect(x: 0, y: 0, width: 460, height: 130)
        if kind == .panel {
            let panel = NSPanel(contentRect: frame, styleMask: [.titled, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            return panel
        }
        return NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    }()
    private let field: NSTextField = NSTextField()
    private let secure = NSSecureTextField()
    private let notes = NSTextView()
    private var firstMatch: TimeInterval?
    let pid = ProcessInfo.processInfo.processIdentifier

    init(kind: FixtureKind) { self.kind = kind }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "TextFlash E2E"
        let editor: NSView
        switch kind {
        case .secure: editor = secure
        case .search:
            let search = NSSearchField()
            window.contentView?.addSubview(search)
            search.frame = NSRect(x: 20, y: 52, width: 420, height: 25)
            show(search)
            observe { search.currentEditor()?.string ?? search.stringValue }
            return
        case .notes: editor = notes
        case .web:
            let web = WKWebView(frame: NSRect(x: 20, y: 10, width: 420, height: 110))
            web.navigationDelegate = self
            window.contentView?.addSubview(web)
            show(web)
            web.loadHTMLString("""
                <meta charset="utf-8">
                <input id="query" aria-label="Search">
                """, baseURL: nil)
            return
        default: editor = field
        }
        window.contentView?.addSubview(editor)
        editor.frame = NSRect(x: 20, y: 42, width: 420, height: kind == .notes ? 55 : 25)
        if kind == .witness {
            field.stringValue = "WATCH"
            field.setAccessibilityIdentifier("textflash.e2e.witness")
        }
        show(editor)
        if kind == .witness { announceFocus(attempt: 0); return }
        if kind == .notes { observe { self.notes.string } }
        else {
            let textField = kind == .secure ? secure : field
            observe { textField.currentEditor()?.string ?? textField.stringValue }
        }
    }

    private func show(_ view: NSView) {
        window.center()
        window.makeKeyAndOrderFront(nil)
        if kind != .panel { NSApp.activate(ignoringOtherApps: true) }
        window.makeFirstResponder(view)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("document.querySelector('#query').focus()") { _, error in
            guard error == nil else { finish(2) }
            self.announceFocus(attempt: 0)
            self.observeWeb(webView, attempt: 0)
        }
    }

    private func announceFocus(attempt: Int) {
        guard let path = ProcessInfo.processInfo.environment["TEXTFLASH_E2E_FIXTURE_RESULT"] else { return }
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownsExpectedFocus = kind == .panel ? foreground != nil && foreground != pid : foreground == pid
        if window.isKeyWindow && ownsExpectedFocus {
            try? String(pid).write(toFile: path + ".ready", atomically: true, encoding: .utf8)
        } else if attempt < 75 {
            // 前一测试窗口关闭后，LaunchServices 可能还在切换激活对象。
            if kind == .witness && [5, 15, 30].contains(attempt) {
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { self.announceFocus(attempt: attempt + 1) }
        }
    }

    private func observe(_ value: @escaping () -> String) {
        announceFocus(attempt: 0)
        check(attempt: 0, value: value)
    }

    private func check(attempt: Int, value: @escaping () -> String) {
        if stableMatch(value()) { finish(0) }
        if attempt >= 80 { finish(window.isKeyWindow ? 1 : 2) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
            self.check(attempt: attempt + 1, value: value)
        }
    }

    private func observeWeb(_ web: WKWebView, attempt: Int) {
        web.evaluateJavaScript("document.querySelector('#query').value") { value, _ in
            if self.stableMatch(value as? String) { finish(0) }
            if attempt >= 80 { finish(self.window.isKeyWindow ? 1 : 2) }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
                self.observeWeb(web, attempt: attempt + 1)
            }
        }
    }

    private func stableMatch(_ actual: String?) -> Bool {
        guard actual == expected else {
            firstMatch = nil
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let firstMatch { return now - firstMatch >= 0.35 }
        firstMatch = now
        return false
    }

    private var expected: String { kind == .secure ? "tfqax" : "TF-E2E-EXPANDED" }
}

private func finish(_ status: Int32) -> Never {
    if let result = ProcessInfo.processInfo.environment["TEXTFLASH_E2E_FIXTURE_RESULT"] {
        do { try String(status).write(toFile: result, atomically: true, encoding: .utf8) }
        catch { exit(2) }
    }
    exit(status)
}

let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.count == 2, arguments[0] == "--installed-pid" {
    let expected = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath()
    if let running = NSWorkspace.shared.runningApplications.first(where: {
        $0.bundleURL?.resolvingSymlinksInPath().path == expected.path && $0.isFinishedLaunching
    }) {
        print(running.processIdentifier)
        exit(0)
    }
    exit(2)
}
if CommandLine.arguments.contains("--other-instance") {
    exit(NSWorkspace.shared.runningApplications.contains {
        $0.bundleIdentifier?.hasPrefix("com.nekutai.textflash") == true
    } ? 2 : 0)
}
let app = NSApplication.shared
let kind = arguments.first.flatMap(FixtureKind.init(rawValue:)) ?? .native
let delegate = Harness(kind: kind)
app.setActivationPolicy(kind == .panel ? .accessory : .regular)
app.delegate = delegate
DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(10)) { finish(2) }
app.run()
