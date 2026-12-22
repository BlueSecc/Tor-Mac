import SwiftUI
import AppKit
import WebKit
import Observation

// MARK: - BLUESECC Code: `.code file` in the Tor shell opens it here
//
// The editor is Monaco, the editor inside VS Code, running in a WKWebView from files in the app
// bundle (Contents/Resources/editor). The page cannot reach the network: it is served from a
// custom scheme, its CSP allows nothing remote and a content rule list blocks http(s) and ws(s).
// Swift owns the tabs and reads / writes the files; the page holds one Monaco model per tab.

enum FloatingWindow { case shell, editor }

struct EditorTab: Identifiable, Equatable {
    let id: Int
    let url: URL
    var dirty = false
    var isNew = false                  // did not exist yet: created on the first save
    var language = ""
    var diskDate: Date?                // modification date when loaded or last saved

    var name: String { url.lastPathComponent }
    var displayPath: String { (url.path as NSString).abbreviatingWithTildeInPath }
    var folderName: String { url.deletingLastPathComponent().lastPathComponent }
}

struct EditorStatus: Equatable {
    var line = 1, col = 1, selected = 0
    var language = ""
    var tabSize = 4
    var spaces = true
    var eol = "LF"
}

@MainActor
@Observable
final class CodeEditorStore {
    static let shared = CodeEditorStore()

    static let maxFileSize = 5 * 1024 * 1024

    var isOpen = false
    var tabs: [EditorTab] = []
    var activeID: Int?
    var status = EditorStatus()
    var banner: String?
    var frame: CGRect?                 // nil = default placement
    var restoreFrame: CGRect?          // set while maximized
    var front: FloatingWindow = .shell
    var focusToken = 0                 // bump to put the keyboard in the editor
    var shellFocusBump = 0             // bump to give the keyboard back to the Tor shell
    var webAttached = false            // web view in the window (only while it is not animating)
    private(set) var ready = false

    var activeTab: EditorTab? { tabs.first { $0.id == activeID } }
    var hasUnsaved: Bool { tabs.contains { $0.dirty } }

    @ObservationIgnored private var web: WKWebView?
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var attachGeneration = 0
    @ObservationIgnored private var pending: [(body: String, args: [String: Any], done: ((Any?) -> Void)?)] = []
    @ObservationIgnored private var bridge: EditorScriptBridge?
    @ObservationIgnored private var navGuard: EditorNavigationGuard?
    @ObservationIgnored var resourceRoot: URL = Bundle.main.resourceURL!.appendingPathComponent("editor")

    private init() {}

    // MARK: opening files

    /// From the Tor shell. `nil` (plain `.code`) just shows the editor when it has tabs.
    func open(path: String?) {
        guard let path else {
            if !tabs.isEmpty { show() }
            return
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let tab = tabs.first(where: { $0.url == url }) {
            activate(tab.id)
            show()
            return
        }
        do {
            let file = try Self.load(url)
            let id = nextID
            nextID += 1
            tabs.append(EditorTab(id: id, url: url, isNew: file.isNew, diskDate: file.date))
            activeID = id
            banner = nil
            js("BC.open(id, path, b64, isNew)",
               ["id": id, "path": url.path, "b64": file.data.base64EncodedString(), "isNew": file.isNew])
        } catch {
            banner = error.localizedDescription
        }
        show()
    }

    private struct LoadedFile { var data: Data; var isNew: Bool; var date: Date? }

    private static func load(_ url: URL) throws -> LoadedFile {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return LoadedFile(data: Data(), isNew: true, date: nil)     // created on save, like VS Code
        }
        if isDir.boolValue { throw EditorError("\(url.lastPathComponent) is a folder: open a file inside it") }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        if size > maxFileSize {
            throw EditorError("\(url.lastPathComponent) is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)): BLUESECC Code opens files up to 5 MB")
        }
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw EditorError("Cannot read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        if data.prefix(8000).contains(0) {
            throw EditorError("\(url.lastPathComponent) looks like a binary file, so it was not opened")
        }
        if String(data: data, encoding: .utf8) == nil {
            throw EditorError("\(url.lastPathComponent) is not UTF-8 text, so it was not opened")
        }
        return LoadedFile(data: data, isNew: false, date: attrs[.modificationDate] as? Date)
    }

    // MARK: tabs

    func activate(_ id: Int) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeID = id
        js("BC.activate(id)", ["id": id])
        focusToken += 1
    }

    /// Close button / ⌘W: asks first when the tab has unsaved changes.
    func requestClose(_ id: Int) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        guard tab.dirty else { close(id); return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Do you want to save the changes you made to \(tab.name)?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        present(alert) { [weak self] reply in
            guard let self else { return }
            switch reply {
            case .alertFirstButtonReturn: self.save(id) { ok in if ok { self.close(id) } }
            case .alertSecondButtonReturn: self.close(id)
            default: self.focusToken += 1
            }
        }
    }

    func close(_ id: Int) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: i)
        js("BC.close(id)", ["id": id])
        guard activeID == id else { return }
        if tabs.isEmpty {
            activeID = nil
            banner = nil
            hide()
        } else {
            activate(tabs[min(i, tabs.count - 1)].id)
        }
    }

    // MARK: show / hide / z-order

    func show() {
        if !isOpen {
            webAttached = false
            withAnimation(.linear(duration: 0.52)) { isOpen = true }
        }
        front = .editor
        focusToken += 1
        scheduleAttach()
    }

    func hide() {
        guard isOpen else { return }
        attachGeneration += 1
        webAttached = false                       // leave the window before the power-off squeeze
        front = .shell
        shellFocusBump += 1
        DispatchQueue.main.async { [weak self] in
            withAnimation(.linear(duration: 0.3)) { self?.isOpen = false }
        }
    }

    /// The web view joins the window once the CRT power-on has finished. If the transition's
    /// scaleEffect squeezes a WKWebView, WebKit keeps a stale frame for its content layer and
    /// draws the page shifted up and to the left of the editor (seen 2026-12-21).
    private func scheduleAttach() {
        attachGeneration += 1
        let generation = attachGeneration
        let delay = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.56
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isOpen, self.attachGeneration == generation else { return }
            self.webAttached = true
        }
    }

    func bringToFront(_ window: FloatingWindow) {
        guard front != window else { return }
        front = window
        // reordering the windows can drop the keyboard focus: hand it back to the one in front
        if window == .editor { focusToken += 1 } else { shellFocusBump += 1 }
    }

    // MARK: saving

    func saveActive() {
        if let id = activeID { save(id) }
    }

    /// Asks the page for the text, then writes it.
    func save(_ id: Int, done: ((Bool) -> Void)? = nil) {
        js("return BC.text(id)", ["id": id]) { [weak self] value in
            guard let self, let dict = value as? [String: Any], let text = dict["text"] as? String,
                  let version = (dict["version"] as? NSNumber)?.intValue
            else { done?(false); return }
            self.write(id, text: text, version: version, done: done)
        }
    }

    private func write(_ id: Int, text: String, version: Int, done: ((Bool) -> Void)?) {
        guard let tab = tabs.first(where: { $0.id == id }) else { done?(false); return }
        let fm = FileManager.default
        let onDisk = (try? fm.attributesOfItem(atPath: tab.url.path))?[.modificationDate] as? Date
        let changedOnDisk = onDisk != nil && (tab.isNew || onDisk != tab.diskDate)
        guard !changedOnDisk else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "\(tab.name) was changed on disk after it was opened here."
            alert.informativeText = "Overwrite it with the version in BLUESECC Code?"
            alert.addButton(withTitle: "Overwrite")
            alert.addButton(withTitle: "Cancel")
            present(alert) { [weak self] reply in
                guard let self else { return }
                if reply == .alertFirstButtonReturn {
                    self.commit(id, text: text, version: version, done: done)
                } else {
                    done?(false)
                    self.focusToken += 1
                }
            }
            return
        }
        commit(id, text: text, version: version, done: done)
    }

    private func commit(_ id: Int, text: String, version: Int, done: ((Bool) -> Void)?) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { done?(false); return }
        let url = tabs[i].url
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // written in place (not swapped for a new file), so permissions such as +x stay as they were
            try Data(text.utf8).write(to: url)
            tabs[i].isNew = false
            tabs[i].diskDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if banner?.hasPrefix("Could not save") == true { banner = nil }
            js("BC.saved(id, version)", ["id": id, "version": version])
            done?(true)
        } catch {
            banner = "Could not save \(url.lastPathComponent): \(error.localizedDescription)"
            done?(false)
        }
    }

    private func saveAll(_ ids: [Int], done: @escaping (Bool) -> Void) {
        guard let first = ids.first else { done(true); return }
        save(first) { [weak self] ok in
            guard ok, let self else { done(false); return }
            self.saveAll(Array(ids.dropFirst()), done: done)
        }
    }

    /// Quitting with unsaved files: Save All / Don't Save / Cancel.
    func shouldTerminate() -> NSApplication.TerminateReply {
        let dirty = tabs.filter(\.dirty)
        guard !dirty.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = dirty.count == 1
            ? "Do you want to save the changes you made to \(dirty[0].name)?"
            : "Do you want to save the changes to \(dirty.count) files in BLUESECC Code?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: dirty.count == 1 ? "Save" : "Save All")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            saveAll(dirty.map(\.id)) { ok in NSApp.reply(toApplicationShouldTerminate: ok) }
            return .terminateLater
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    private func present(_ alert: NSAlert, _ handler: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = web?.window ?? NSApp.mainWindow, window.attachedSheet == nil {
            alert.beginSheetModal(for: window) { reply in handler(reply) }
        } else {
            handler(alert.runModal())
        }
    }

    // MARK: messages from the page

    func handle(_ type: String, _ body: [String: Any]) {
        let id = (body["id"] as? NSNumber)?.intValue
        switch type {
        case "ready":
            ready = true
            let queued = pending
            pending.removeAll()
            for call in queued { js(call.body, call.args, done: call.done) }
        case "opened":
            if let id, let i = tabs.firstIndex(where: { $0.id == id }) {
                tabs[i].language = body["language"] as? String ?? ""
            }
        case "dirty":
            if let id, let i = tabs.firstIndex(where: { $0.id == id }) {
                let dirty = body["dirty"] as? Bool ?? false
                if tabs[i].dirty != dirty { tabs[i].dirty = dirty }
            }
        case "status":
            guard id == activeID else { return }
            var s = EditorStatus()
            s.line = (body["line"] as? NSNumber)?.intValue ?? 1
            s.col = (body["col"] as? NSNumber)?.intValue ?? 1
            s.selected = (body["selected"] as? NSNumber)?.intValue ?? 0
            s.language = body["language"] as? String ?? ""
            s.tabSize = (body["tabSize"] as? NSNumber)?.intValue ?? 4
            s.spaces = body["spaces"] as? Bool ?? true
            s.eol = body["eol"] as? String ?? "LF"
            if status != s { status = s }
        case "save":
            if let id, let text = body["text"] as? String, let version = (body["version"] as? NSNumber)?.intValue {
                write(id, text: text, version: version, done: nil)
            }
        case "closeTab":
            if let id = id ?? activeID { requestClose(id) }
        case "focus":
            if front != .editor { front = .editor }
        case "log":
            NSLog("[BLUESECC Code] %@", body["text"] as? String ?? "")
        default:
            break
        }
    }

    /// The page's process died: reload it and reopen every tab from disk.
    func pageCrashed() {
        ready = false
        pending.removeAll()
        let lost = tabs.filter(\.dirty).map(\.name)
        let reopen = tabs
        tabs.removeAll()
        activeID = nil
        web?.load(URLRequest(url: Self.pageURL))
        for tab in reopen { open(path: tab.url.path) }
        if !lost.isEmpty {
            banner = "The editor engine restarted: unsaved changes in \(lost.joined(separator: ", ")) were lost"
        }
    }

    // MARK: the web view

    static let pageURL = URL(string: "\(EditorSchemeHandler.scheme)://app/index.html")!

    var webView: WKWebView {
        if let web { return web }
        let made = makeWebView()
        web = made
        return made
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(EditorSchemeHandler(root: resourceRoot), forURLScheme: EditorSchemeHandler.scheme)
        let bridge = EditorScriptBridge(store: self)
        self.bridge = bridge
        config.userContentController.add(bridge, name: "bluesecc")
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isElementFullscreenEnabled = false

        let view = EditorWebView(frame: .zero, configuration: config)
        let navGuard = EditorNavigationGuard(store: self)
        self.navGuard = navGuard
        view.navigationDelegate = navGuard
        view.uiDelegate = navGuard
        view.allowsBackForwardNavigationGestures = false
        view.allowsMagnification = false
        view.underPageBackgroundColor = .clear      // the page is see-through: the window's glass shows
        // No white page behind Monaco: the editor is see-through glass. Newer WebKit only has the
        // underscored setter, which key-value coding also finds for "drawsBackground".
        if view.responds(to: NSSelectorFromString("setDrawsBackground:"))
            || view.responds(to: NSSelectorFromString("_setDrawsBackground:")) {
            view.setValue(false, forKey: "drawsBackground")
        }
        if #available(macOS 13.3, *) {
            view.isInspectable = ProcessInfo.processInfo.environment["BLUESECC_CODE_INSPECT"] == "1"
        }

        // second lock on the network, next to the page's CSP: block every http(s) / ws(s) request
        let rules = """
        [{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^wss?:"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}}]
        """
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "bluesecc-code-offline", encodedContentRuleList: rules
        ) { [weak view] list, error in
            guard let view else { return }
            if let list { view.configuration.userContentController.add(list) }
            if let error { NSLog("[BLUESECC Code] content rules: %@", error.localizedDescription) }
            view.load(URLRequest(url: Self.pageURL))
        }
        return view
    }

    /// Runs `body` as an async function in the page, with `args` as its local variables.
    func js(_ body: String, _ args: [String: Any] = [:], done: ((Any?) -> Void)? = nil) {
        guard ready else {
            pending.append((body, args, done))
            _ = webView                                       // first use: load the page
            return
        }
        webView.callAsyncJavaScript(body, arguments: args, in: nil, in: .page) { result in
            switch result {
            case .success(let value): done?(value)
            case .failure(let error):
                NSLog("[BLUESECC Code] js: %@", error.localizedDescription)
                done?(nil)
            }
        }
    }
}

struct EditorError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Web plumbing

/// Brings the editor window forward when it is clicked.
final class EditorWebView: WKWebView {
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { DispatchQueue.main.async { CodeEditorStore.shared.bringToFront(.editor) } }
        return ok
    }
}

/// Serves Contents/Resources/editor at bluesecc-code://app/ (nothing outside that folder).
final class EditorSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "bluesecc-code"
    private let root: URL

    init(root: URL) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "app" else { return respond(task, status: 404) }
        var path = url.path
        while path.hasPrefix("/") { path.removeFirst() }
        if path.isEmpty { path = "index.html" }
        let file = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: file) else {
            return respond(task, status: 404)
        }
        respond(task, status: 200, type: Self.mime(file.pathExtension), data: data)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private func respond(_ task: any WKURLSchemeTask, status: Int, type: String = "text/plain", data: Data = Data()) {
        guard let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": type,
                                                            "Content-Length": String(data.count),
                                                            "Cache-Control": "no-store"])
        else { return }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    private static func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json"
        case "ttf": return "font/ttf"
        case "woff2": return "font/woff2"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "wasm": return "application/wasm"
        default: return "application/octet-stream"
        }
    }
}

/// Messages from the page (main frame of bluesecc-code://app only).
final class EditorScriptBridge: NSObject, WKScriptMessageHandler {
    private weak var store: CodeEditorStore?
    init(store: CodeEditorStore) { self.store = store }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == EditorSchemeHandler.scheme,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String
        else { return }
        MainActor.assumeIsolated { store?.handle(type, body) }
    }
}

/// The page may not navigate anywhere or open windows.
final class EditorNavigationGuard: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var store: CodeEditorStore?
    init(store: CodeEditorStore) { self.store = store }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.scheme == EditorSchemeHandler.scheme ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { store?.pageCrashed() }
    }
}

/// Hosts the store's single web view, so tabs survive hiding the window.
struct EditorHost: NSViewRepresentable {
    let store: CodeEditorStore
    var focusToken: Int

    final class Coordinator { var token = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Keeps the web view exactly its size. (Autoresizing drifts while the window's
    /// power-on animation squeezes the box through tiny sizes.)
    final class Box: NSView {
        override func resizeSubviews(withOldSize oldSize: NSSize) {
            for view in subviews { view.frame = bounds }
        }
        override func layout() {
            super.layout()
            for view in subviews where view.frame != bounds { view.frame = bounds }
        }
    }

    func makeNSView(context: Context) -> Box {
        let box = Box(frame: .zero)
        attach(to: box)
        return box
    }

    func updateNSView(_ box: Box, context: Context) {
        if store.webView.superview !== box { attach(to: box) }
        guard context.coordinator.token != focusToken else { return }
        context.coordinator.token = focusToken
        Self.focus(store: store, box: box, tries: 6)
    }

    /// A window that is just appearing may not be in the view tree yet: try again for a moment.
    private static func focus(store: CodeEditorStore, box: Box, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            let web = store.webView
            guard web.superview === box, let window = box.window else {
                if tries > 0 { focus(store: store, box: box, tries: tries - 1) }
                return
            }
            if window.firstResponder !== web { window.makeFirstResponder(web) }
            store.js("BC.focus()")
        }
    }

    private func attach(to box: Box) {
        let web = store.webView
        web.removeFromSuperview()
        web.autoresizingMask = []
        web.frame = box.bounds
        box.addSubview(web)
        // WebKit can keep the first size it saw while SwiftUI was still sizing the box (2 pt off):
        // one size change once things are settled makes it lay its content layer out again
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak box, weak web] in
            guard let box, let web, web.superview === box, box.bounds.height > 2 else { return }
            web.setFrameSize(NSSize(width: box.bounds.width, height: box.bounds.height - 1))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak box, weak web] in
                guard let box, let web, web.superview === box else { return }
                web.frame = box.bounds
            }
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        web.alphaValue = 0                        // fades in over the navy editor area
        DispatchQueue.main.async {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                web.animator().alphaValue = 1
            }
        }
    }
}

// MARK: - The editor window: plain VS Code layout in the Tor shell's navy chrome

enum CodeEditorGeometry {
    static func defaultFrame(in size: CGSize) -> CGRect {
        let w = min(size.width - 48, max(760, size.width * 0.70))
        let h = min(size.height - 72, max(440, size.height * 0.74))
        return CGRect(x: (size.width - w) / 2, y: max(36, (size.height - h) / 2 - 12), width: w, height: h)
    }

    static func resolve(_ r: CGRect?, in size: CGSize) -> CGRect {
        TorShellGeometry.clamp(r ?? defaultFrame(in: size), in: size)
    }
}

struct CodeEditorWindow: View {
    @Bindable var store: CodeEditorStore
    let frame: CGRect
    let container: CGSize

    @LocalState private var moveStart: CGRect?
    @LocalState private var resizeStart: CGRect?

    static let radius: CGFloat = 10
    // Glass: the window's navy lets the map show through a little. The tints sit side by side
    // on top of it (never stacked), so the code area and the active tab end up exactly alike:
    // code area ≈ 87 % opaque, tab strip ≈ 90 %, title bar ≈ 98 %, status bar ≈ 94 %.
    static let glass = 0.8
    static let editorBG = Color(hex: 0x071127).opacity(0.35)    // Monaco itself paints no background
    static let stripBG = Color(hex: 0x09142D).opacity(0.5)
    static let tabHoverBG = Color(hex: 0x0E1C3D).opacity(0.6)

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            EditorTabStrip(store: store)
            ZStack(alignment: .top) {
                Self.editorBG
                if !store.tabs.isEmpty { EditorWatermark() }
                if store.webAttached {
                    EditorHost(store: store, focusToken: store.focusToken)
                        .opacity(store.tabs.isEmpty ? 0 : 1)
                }
                if store.tabs.isEmpty { emptyState }
                if let banner = store.banner { bannerView(banner) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            statusBar
        }
        .floatingWindowChrome(radius: Self.radius, watermark: false, glass: Self.glass)
        .contentShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
    }

    // MARK: title bar (drag to move · double-click to maximize)

    private var titleBar: some View {
        HStack(spacing: 14) {
            BrandGlitchLogo(skull: 17, font: 12.5, amplitude: 3, gap: 5...10)
            Text("//").foregroundStyle(Theme.neon.opacity(0.5))
            Text("CODE")
                .foregroundStyle(Theme.text)
                .tracking(1.6)
            if let tab = store.activeTab {
                Text(tab.displayPath)
                    .font(Theme.mono(11, .medium))
                    .foregroundStyle(Theme.muted)
                    .truncationMode(.middle)
                    .help(tab.displayPath)
            }
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                IconButton(systemName: "square.and.arrow.down", label: "Save (⌘S)") { store.saveActive() }
                    .disabled(store.activeTab?.dirty != true && store.activeTab?.isNew != true)
                    .opacity(store.activeTab?.dirty == true || store.activeTab?.isNew == true ? 1 : 0.4)
                IconButton(systemName: isMaximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           label: isMaximized ? "Restore window size" : "Maximize window") { toggleMaximize() }
                IconButton(systemName: "xmark", label: "Hide editor (tabs stay open · .code shows it again)") { store.hide() }
            }
        }
        .font(Theme.mono(11, .bold))
        .lineLimit(1)
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 38)
        .background {
            ZStack(alignment: .bottom) {
                UnevenRoundedRectangle(topLeadingRadius: Self.radius, topTrailingRadius: Self.radius, style: .continuous)
                    .fill(FloatingChrome.barFill.opacity(0.92))
                Rectangle().fill(Theme.neon.opacity(0.28)).frame(height: 1)
            }
        }
        .contentShape(Rectangle())
        .gesture(moveGesture)
        .onTapGesture(count: 2) { toggleMaximize() }
    }

    // MARK: status bar

    private var statusBar: some View {
        let s = store.status
        let tab = store.activeTab
        return HStack(spacing: 16) {
            if tab != nil {
                item("Ln \(s.line), Col \(s.col)" + (s.selected > 0 ? " (\(s.selected) selected)" : ""))
                item(s.spaces ? "Spaces: \(s.tabSize)" : "Tab Size: \(s.tabSize)")
                item("UTF-8")
                item(s.eol)
                item(s.language.isEmpty ? (tab?.language ?? "") : s.language, highlight: true)
                if tab?.isNew == true {
                    Text("NEW FILE · created on save").foregroundStyle(Theme.amber)
                }
            }
            Spacer(minLength: 8)
            Text("⌘S save · ⌘W close tab").foregroundStyle(Theme.muted)
            ResizeGrip(label: "Resize the editor window")
                .gesture(resizeGesture)
                .resizePointer()
        }
        .font(Theme.mono(10.5, .medium))
        .lineLimit(1)
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(height: 26)
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(bottomLeadingRadius: Self.radius, bottomTrailingRadius: Self.radius, style: .continuous)
                    .fill(FloatingChrome.barFill.opacity(0.7))
                Rectangle().fill(Theme.neon.opacity(0.16)).frame(height: 1)
            }
        }
    }

    private func item(_ text: String, highlight: Bool = false) -> some View {
        HStack(spacing: 5) {
            Text("▸").foregroundStyle(Theme.neon)
            Text(text).foregroundStyle(highlight ? Theme.neonHi : Theme.text.opacity(0.9))
        }
    }

    // MARK: empty state and errors

    private var emptyState: some View {
        VStack(spacing: 14) {
            SkullShape()
                .fill(Theme.neon.opacity(0.10), style: FillStyle(eoFill: true))
                .frame(width: 92, height: 100)
                .accessibilityHidden(true)
            Text("BLUESECC CODE")
                .font(Theme.mono(13, .bold))
                .tracking(2)
                .foregroundStyle(Theme.text)
            Text("Open a file from the Tor shell:  .code nama_script.py")
                .font(Theme.mono(11.5))
                .foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func bannerView(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(Theme.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                store.banner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.muted)
            .help("Dismiss")
            .accessibilityLabel("Dismiss message")
        }
        .font(Theme.mono(11.5, .medium))
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(hex: 0x1A1A2E).opacity(0.96))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Theme.amber.opacity(0.55), lineWidth: 1)
                }
        }
        .padding(10)
        .transition(.opacity)
        .accessibilityElement(children: .combine)
    }

    // MARK: move / resize / maximize

    private var isMaximized: Bool { store.restoreFrame != nil }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(TorShellGeometry.space))
            .onChanged { v in
                if moveStart == nil {
                    moveStart = frame
                    store.bringToFront(.editor)
                }
                let start = moveStart ?? frame
                store.frame = TorShellGeometry.clamp(
                    start.offsetBy(dx: v.translation.width, dy: v.translation.height), in: container)
            }
            .onEnded { _ in moveStart = nil }
    }

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(TorShellGeometry.space))
            .onChanged { v in
                let start = resizeStart ?? frame
                if resizeStart == nil { resizeStart = frame }
                let m = TorShellGeometry.margin, minS = TorShellGeometry.minSize
                var r = start
                r.size.width = min(max(start.width + v.translation.width, minS.width), container.width - start.minX - m)
                r.size.height = min(max(start.height + v.translation.height, minS.height), container.height - start.minY - m)
                store.frame = r
                store.restoreFrame = nil
            }
            .onEnded { _ in resizeStart = nil }
    }

    private func toggleMaximize() {
        withAnimation(.snappy(duration: 0.28)) {
            if let restore = store.restoreFrame {
                store.frame = restore
                store.restoreFrame = nil
            } else {
                store.restoreFrame = frame
                store.frame = TorShellGeometry.maximized(in: container)
            }
        }
        store.front = .editor
        store.focusToken += 1
    }
}

// MARK: - VS Code style tabs

struct EditorTabStrip: View {
    @Bindable var store: CodeEditorStore

    var body: some View {
        // Tabs paint their own backgrounds (the window is glass: a strip fill under the active
        // tab would make it denser than the code area it joins). When they fit, a filler paints
        // the rest of the strip; when they don't, they scroll and there is no rest.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                tabs
                StripFill().frame(minWidth: 0, maxWidth: .infinity)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) { tabs }
                }
                .scrollIndicators(.never)
                .onChange(of: store.activeID) { _, id in
                    if let id { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id) } }
                }
            }
        }
        .frame(height: 34)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tabs: some View {
        ForEach(store.tabs) { tab in
            EditorTabView(tab: tab,
                          active: tab.id == store.activeID,
                          detail: duplicateName(tab) ? tab.folderName : nil,
                          select: { store.activate(tab.id) },
                          close: { store.requestClose(tab.id) })
                .id(tab.id)
        }
    }

    private func duplicateName(_ tab: EditorTab) -> Bool {
        store.tabs.contains { $0.id != tab.id && $0.name == tab.name }
    }
}

/// BLUESECC skull and wordmark behind the code (the page above it is see-through). Faint, so the
/// map still shows and code stays readable; a short glitch burst every few seconds, never a
/// constant flicker, and static with Reduce Motion (GlitchView handles that).
struct EditorWatermark: View {
    static let strength = 0.11

    var body: some View {
        GeometryReader { g in
            let skull = max(56, min(g.size.height * 0.34, g.size.width * 0.24))
            BrandGlitchLogo(skull: skull, font: skull * 0.22, vertical: true,
                            amplitude: skull * 0.055, gap: 1.5...3.5)
                .compositingGroup()                       // RGB-split copies blend first, then fade
                .opacity(Self.strength)
                .frame(width: g.size.width, height: g.size.height)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Tab-strip background with its bottom edge; the active tab has neither, so it opens into the code.
struct StripFill: View {
    var fill: Color = CodeEditorWindow.stripBG

    var body: some View {
        ZStack(alignment: .bottom) {
            fill
            Rectangle().fill(Theme.border.opacity(0.7)).frame(height: 1)
        }
    }
}

struct EditorTabView: View {
    let tab: EditorTab
    let active: Bool
    let detail: String?
    let select: () -> Void
    let close: () -> Void

    @LocalState private var hover = false
    @LocalState private var closeHover = false

    var body: some View {
        let badge = FileBadge.for(tab.url.pathExtension)
        HStack(spacing: 7) {
            Text(badge.text)
                .font(Theme.mono(9.5, .heavy))
                .foregroundStyle(badge.color)
                .frame(minWidth: 18)
                .accessibilityHidden(true)
            Text(tab.name)
                .font(Theme.mono(11.5, active ? .semibold : .regular))
                .foregroundStyle(active ? Theme.text : Theme.muted)
            if let detail {
                Text(detail)
                    .font(Theme.mono(10.5))
                    .foregroundStyle(Theme.muted.opacity(0.8))
            }
            closeButton
        }
        .lineLimit(1)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 34)
        .background {
            ZStack(alignment: .top) {
                if active {
                    CodeEditorWindow.editorBG
                    Rectangle().fill(Theme.neon).frame(height: 2).neonGlow(radius: 4)
                } else {
                    StripFill(fill: hover ? CodeEditorWindow.tabHoverBG : CodeEditorWindow.stripBG)
                }
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(Theme.border.opacity(0.6)).frame(width: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hover = $0 }
        .help(tab.displayPath)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(tab.name)\(tab.dirty ? ", unsaved changes" : "")")
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Close") { close() }
        .accessibilityAction { select() }
    }

    // VS Code: a dot while there are unsaved changes, × on hover
    private var closeButton: some View {
        Button(action: close) {
            ZStack {
                if tab.dirty && !hover {
                    Circle().fill(Theme.text.opacity(0.85)).frame(width: 8, height: 8)
                } else {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(closeHover ? Theme.text : Theme.muted)
                        .opacity(active || hover ? 1 : 0)
                }
            }
            .frame(width: 20, height: 20)
            .background(RoundedRectangle(cornerRadius: 4).fill(closeHover ? Theme.neon.opacity(0.16) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { closeHover = $0 }
        .help("Close (⌘W)")
    }
}

/// Small colored file-type mark, like VS Code's file icons.
struct FileBadge {
    let text: String
    let color: Color

    static func `for`(_ ext: String) -> FileBadge {
        switch ext.lowercased() {
        case "html", "htm", "xhtml": FileBadge(text: "<>", color: Color(hex: 0xFB923C))
        case "css", "scss", "sass", "less": FileBadge(text: "#", color: Color(hex: 0x60A5FA))
        case "js", "mjs", "cjs", "jsx": FileBadge(text: "JS", color: Color(hex: 0xFACC15))
        case "ts", "tsx", "mts": FileBadge(text: "TS", color: Theme.neon)
        case "py", "pyw": FileBadge(text: "PY", color: Color(hex: 0x4ADE80))
        case "json", "jsonc": FileBadge(text: "{}", color: Color(hex: 0xFDE68A))
        case "sh", "zsh", "bash": FileBadge(text: "$_", color: Color(hex: 0x86EFAC))
        case "md", "markdown": FileBadge(text: "M↓", color: Color(hex: 0x93C5FD))
        case "go": FileBadge(text: "GO", color: Color(hex: 0x67E8F9))
        case "rb": FileBadge(text: "RB", color: Theme.danger)
        case "php": FileBadge(text: "PHP", color: Color(hex: 0xC084FC))
        case "c", "h", "cpp", "cc", "hpp", "m": FileBadge(text: "C", color: Color(hex: 0x93C5FD))
        case "swift": FileBadge(text: "SW", color: Color(hex: 0xFB923C))
        case "rs": FileBadge(text: "RS", color: Color(hex: 0xFDBA74))
        case "java", "kt": FileBadge(text: "JV", color: Color(hex: 0xF87171))
        case "xml", "svg": FileBadge(text: "<>", color: Color(hex: 0xC084FC))
        case "yml", "yaml", "toml", "ini", "conf", "env": FileBadge(text: "≡", color: Color(hex: 0xC084FC))
        case "sql": FileBadge(text: "DB", color: Color(hex: 0xFDE68A))
        default: FileBadge(text: "≡", color: Theme.muted)
        }
    }
}

// MARK: - Shared navy window chrome (Tor shell and editor)

enum FloatingChrome {
    static let navyTop = Color(hex: 0x0B1733)
    static let navyBottom = Color(hex: 0x030A1C)
    static let barFill = Color(hex: 0x0D1A3A)
}

extension View {
    /// Navy gradient, scanlines, optional skull watermark, thin cyan frame with HUD corner brackets
    /// and a glitch flash when the window appears.
    /// `glass` < 1 makes the navy fill see-through; its drop shadow is then drawn only outside the
    /// window, since under a see-through fill it would darken the map showing through.
    func floatingWindowChrome(radius: CGFloat, watermark: Bool, glass: Double = 1) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let solid = glass >= 1
        return self
            .background {
                ZStack {
                    if !solid { OuterShadow(radius: radius) }
                    ZStack {
                        shape.fill(LinearGradient(colors: [FloatingChrome.navyTop, FloatingChrome.navyBottom],
                                                  startPoint: .top, endPoint: .bottom))
                            .opacity(glass)
                        Scanlines(spacing: 3, color: Theme.neon.opacity(0.028))
                            .clipShape(shape)
                        if watermark {
                            SkullShape()
                                .fill(Theme.neon.opacity(0.045), style: FillStyle(eoFill: true))
                                .frame(width: 150, height: 162)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                .padding(.trailing, 26)
                                .padding(.bottom, 36)
                                .clipShape(shape)
                                .accessibilityHidden(true)
                        }
                    }
                    .shadow(color: solid ? .black.opacity(0.65) : .clear, radius: 28, y: 14)
                    .shadow(color: solid ? Theme.neon.opacity(0.16) : .clear, radius: 18)
                }
            }
            .overlay {
                ZStack {
                    shape.strokeBorder(LinearGradient(colors: [Theme.neon.opacity(0.55), Theme.deepBlue.opacity(0.45)],
                                                      startPoint: .top, endPoint: .bottom),
                                       lineWidth: 1)
                    CornerBrackets(radius: radius, arm: 22)
                        .stroke(Theme.neon, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                        .neonGlow(radius: 5)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay { GlitchBars(delay: 0.34) }
    }
}

/// The floating window's drop shadow and glow, cut away inside the window.
private struct OuterShadow: View {
    let radius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(Color.black)
            .shadow(color: .black.opacity(0.65), radius: 28, y: 14)
            .shadow(color: Theme.neon.opacity(0.16), radius: 18)
            .mask {
                Rectangle()
                    .padding(-90)
                    .overlay { shape.blendMode(.destinationOut) }
                    .compositingGroup()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
