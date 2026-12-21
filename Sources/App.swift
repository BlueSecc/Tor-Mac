import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var autoFullScreenDone = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // Open straight into full screen, once per launch. It waits until the app is frontmost, so a
    // background launch (`open -g`) never switches Spaces by itself: it goes full screen the first
    // time the app is brought forward.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(appOrWindowActivated),
                       name: NSApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(appOrWindowActivated),
                       name: NSWindow.didBecomeMainNotification, object: nil)
        nc.addObserver(self, selector: #selector(fullScreenAlreadyStarting),
                       name: NSWindow.willEnterFullScreenNotification, object: nil)
        appOrWindowActivated()
    }

    /// Unsaved files in BLUESECC Code: Save All / Don't Save / Cancel.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        CodeEditorStore.shared.shouldTerminate()
    }

    func applicationWillTerminate(_ notification: Notification) {
        TorShellSession.shared.terminate()      // hang up the Tor shell and its jobs
    }

    @objc private func appOrWindowActivated() {
        guard !autoFullScreenDone else { return }
        Task { @MainActor [weak self] in
            // a beat later, so a window macOS restores in full screen is already on its way there
            try? await Task.sleep(for: .milliseconds(300))
            self?.enterFullScreenIfNeeded()
        }
    }

    /// Restored in full screen, or the user pressed the green button first: nothing left to do.
    @objc private func fullScreenAlreadyStarting() { finishAutoFullScreen() }

    private func enterFullScreenIfNeeded() {
        guard !autoFullScreenDone, NSApp.isActive,
              let window = NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0.styleMask.contains(.titled) })
        else { return }
        finishAutoFullScreen()
        guard !window.styleMask.contains(.fullScreen) else { return }
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.toggleFullScreen(nil)
    }

    private func finishAutoFullScreen() {
        autoFullScreenDone = true
        NotificationCenter.default.removeObserver(self)
    }
}

@main
struct BluesecTorMapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @LocalState private var model = TorMapModel()

    var body: some Scene {
        WindowGroup("BLUESECC Tor Map") {
            ContentView(model: model)
                .frame(minWidth: 1000, minHeight: 680)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 840)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Rotate Identity") { model.requestRotate() }
                    .keyboardShortcut("r", modifiers: .command)
                Button(model.hudHidden ? "Show HUD" : "Hide HUD") {
                    withAnimation(.snappy(duration: 0.3)) { model.hudHidden.toggle() }
                }
                .keyboardShortcut("b", modifiers: .command)
                Button(model.shellOpen ? "Hide Tor Shell" : "Open Tor Shell") { model.toggleShell() }
                    .keyboardShortcut("t", modifiers: .command)
                Button("Show Code Editor") { CodeEditorStore.shared.show() }
                    .disabled(CodeEditorStore.shared.tabs.isEmpty)
            }
        }
    }
}
