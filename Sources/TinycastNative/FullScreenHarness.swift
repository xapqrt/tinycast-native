import AppKit
import TinycastKit

/// The only place this app may take the screen, and only when the user picks the
/// menu item. Creates a real full-screen Space, shows the launcher over it, records
/// what happened, then puts everything back. A 20 s watchdog keeps it from stranding
/// anyone on that Space.
final class FullScreenHarness {
    static let shared = FullScreenHarness()

    private var window: NSWindow?
    private var watchdog: DispatchWorkItem?
    private var previousApp: NSRunningApplication?
    private var finished = false

    private var reportURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TinycastNative/fullscreen-test.json")
    }

    func run(app: AppDelegate) {
        guard window == nil, let screen = NSScreen.main else { return }
        finished = false
        previousApp = NSWorkspace.shared.frontmostApplication

        let window = NSWindow(contentRect: screen.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.level = .normal
        window.backgroundColor = .black
        window.isOpaque = true
        window.collectionBehavior = [.fullScreenPrimary]
        window.makeKeyAndOrderFront(nil)
        self.window = window
        app.logHarness("fullscreen-test start")

        let watchdog = DispatchWorkItem { [weak self] in
            self?.teardown(app: app, reason: "watchdog")
        }
        self.watchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: watchdog)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            window.toggleFullScreen(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                app.show(tab: .results, trigger: "harness")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    var report = app.focusDiagnostics()
                    report["panelAboveFullScreen"] = app.panelLevel > Int(window.level.rawValue)
                    report["queryReached"] = app.driveTestKey()
                    report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
                    self.write(report)
                    app.logHarness("fullscreen-test recorded")
                    self.teardown(app: app, reason: "finished")
                }
            }
        }
    }

    private func teardown(app: AppDelegate, reason: String) {
        guard !finished else { return }
        finished = true
        watchdog?.cancel()
        watchdog = nil
        app.hide(reason: "harness")

        guard let window else {
            app.logHarness("fullscreen-test teardown reason=\(reason)")
            return
        }
        if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            window.orderOut(nil)
            self.window = nil
            // Restoring the app the user was in is part of putting things back.
            self.previousApp?.activate(options: [])
            app.logHarness("fullscreen-test teardown reason=\(reason)")
        }
    }

    private func write(_ report: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(report),
              let data = try? JSONSerialization.data(withJSONObject: report,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: reportURL)
    }
}
