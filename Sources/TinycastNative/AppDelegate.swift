import AppKit
import SwiftUI
import Carbon.HIToolbox
import TinycastKit

final class LauncherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {

    private var statusItem: NSStatusItem!
    private var panel: LauncherPanel?
    private var hosting: NSHostingView<LauncherView>?
    private var model: AppModel?
    private var hotKey: GlobalHotKey?
    private var openMenuItem: NSMenuItem?
    private var activeChord = ""
    private var pollTimer: Timer?
    private var heartbeatTimer: Timer?
    private var settingsWindow: NSWindow?
    private var keyMonitor: Any?
    private var hotKeyFiredAt: CFAbsoluteTime?
    private var shownAt = Date.distantPast
    private var supportDir: URL!

    func applicationDidFinishLaunching(_ notification: Notification) {
        supportDir = Migrator.supportDir

        var migrationNote: String?
        do {
            let report = try Migrator.migrateIfNeeded()
            if report.didCopy {
                migrationNote = "Migrated \(report.clipboardRows) clips, \(report.quicklinkRows) quicklinks, \(report.imagesCopied) images"
            }
        } catch {
            NSLog("TinycastNative migration failed: \(error)")
        }

        let dataDir = supportDir.appendingPathComponent("data", isDirectory: true)
        let imagesDir = supportDir.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let clipboard = (try? ClipboardStore(dbPath: dataDir.appendingPathComponent("clipboard.sqlite3").path,
                                             imagesDir: imagesDir))
            ?? (try! ClipboardStore(dbPath: NSTemporaryDirectory() + "tinycast-clipboard.sqlite3", imagesDir: imagesDir))
        let quicklinks = (try? QuicklinkStore(dbPath: dataDir.appendingPathComponent("quicklinks.sqlite3").path))
            ?? (try! QuicklinkStore(dbPath: NSTemporaryDirectory() + "tinycast-quicklinks.sqlite3"))
        let local = (try? LocalStore(path: dataDir.appendingPathComponent("local.sqlite3").path))
            ?? (try! LocalStore(path: NSTemporaryDirectory() + "tinycast-local.sqlite3"))

        let model = AppModel(support: supportDir, clipboard: clipboard, quicklinks: quicklinks, local: local)
        AppServices.shared = AppServices(model: model)
        model.migrationNote = migrationNote
        model.onRequestClose = { [weak self] in self?.hide() }
        model.onAddQuicklink = { [weak self] in self?.promptForQuicklink() }
        model.onOpenSettings = { [weak self] in self?.showSettings() }
        model.onSearchTiming = { [weak self] milliseconds in
            self?.log(String(format: "query to rows: %.2f ms", milliseconds))
        }
        model.onNewSnippet = { [weak self] in self?.promptForSnippet() }
        self.model = model
        model.start()
        installKeyMonitor()

        buildStatusItem()
        buildPanel(model: model)
        registerHotKey()
        startClipboardWatcher()
        startHeartbeat()

        DistributedNotificationCenter.default.addObserver(
            forName: .init("com.xapqrt.tinycastnative.show"), object: nil, queue: .main
        ) { [weak self] note in
            let tab = (note.object as? String).flatMap(LauncherTab.init(rawValue:)) ?? .results
            self?.show(tab: tab)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        heartbeatTimer?.invalidate()
        hotKey?.unregister()
    }

    /// The supervisor watches this file. It is written from the main run loop, so a
    /// hard hang stops the beat and the agent can act on it.
    private func startHeartbeat() {
        Supervisor.beat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Supervisor.beat()
        }
        heartbeatTimer.map { RunLoop.main.add($0, forMode: .common) }
        if Preferences.shared.supervisorEnabled && !Supervisor.installed {
            try? Supervisor.install()
        }
    }

    // MARK: - UI

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "magnifyingglass.circle", accessibilityDescription: "Tinycast")
            button.image?.isTemplate = true
            button.toolTip = "Tinycast — \(Preferences.shared.hotKeyDescription)"
        }
        let menu = NSMenu()
        let open = item("Open Launcher", #selector(showLauncher), key: "")
        openMenuItem = open
        menu.addItem(open)
        menu.addItem(item("Clipboard History", #selector(showClipboard), key: ""))
        menu.addItem(item("Quicklinks", #selector(showQuicklinks), key: ""))
        menu.addItem(.separator())
        menu.addItem(item("Refresh Apps & Files", #selector(refreshCatalog), key: ""))
        menu.addItem(item("Simulate Hung Launch (test)", #selector(simulateHung), key: ""))
        menu.addItem(item("Reveal Data Folder", #selector(revealData), key: ""))
        menu.addItem(.separator())
        menu.addItem(item("Quit Tinycast Native", #selector(quit), key: "q"))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func buildPanel(model: AppModel) {
        let panel = LauncherPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.delegate = self

        let host = NSHostingView(rootView: LauncherView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        panel.contentView = host
        self.panel = panel
        self.hosting = host
    }

    private func registerHotKey() {
        // Tinycast still owns ⌥Space while it runs, so fall back to a nearby chord
        // and say which one is live instead of failing silently.
        let candidates: [(UInt32, String)] = [
            (UInt32(optionKey), "⌥Space"),
            (UInt32(optionKey | controlKey), "⌃⌥Space"),
            (UInt32(optionKey | controlKey | cmdKey), "⌃⌥⌘Space"),
        ]
        for (modifiers, label) in candidates {
            let candidate = GlobalHotKey(keyCode: UInt32(kVK_Space), modifiers: modifiers) { [weak self] in
                self?.hotKeyFiredAt = CFAbsoluteTimeGetCurrent()
                self?.toggle()
            }
            if candidate.register() {
                hotKey = candidate
                activeChord = label
                openMenuItem?.title = "Open Launcher  \(label)"
                model?.hotKeyHint = label
                statusItem.button?.toolTip = "Tinycast — \(label)"
                log("hotkey bound: \(label)")
                return
            }
            candidate.unregister()
        }
        activeChord = "none"
        openMenuItem?.title = "Open Launcher  (no hotkey — use this menu)"
        log("hotkey: no chord could be registered")
    }

    private func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date()))  \(message)\n"
        let url = supportDir.appendingPathComponent("hotkey.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
        NSLog("TinycastNative: %@", message)
    }

    private func startClipboardWatcher() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.model?.captureClipboardIfNeeded()
        }
        pollTimer.map { RunLoop.main.add($0, forMode: .common) }
    }

    // MARK: - Showing

    func toggle() {
        if let panel, panel.isVisible { hide() } else { show() }
    }

    func show(tab: LauncherTab = .results) {
        guard let model else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        model.tab = tab
        model.error = nil
        if tab == .results { model.query = "" }
        model.reloadClips()
        log(String(format: "show.clips %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        model.reloadQuicklinks()
        model.reloadCommands()
        log(String(format: "show.commands %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))

        guard let panel else { return }
        position(panel)
        // A background (accessory) app is refused activation on current macOS, and a
        // visible-but-inactive launcher swallows what you type. Become .regular for as
        // long as the panel is up, then drop back — same approach as upstream Tinycast.
        NSApp.setActivationPolicy(.regular)
        log(String(format: "show.policy %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        log(String(format: "show.orderFront %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        panel.makeKey()
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.activate(ignoringOtherApps: true)
        shownAt = Date()
        log(String(format: "show.activate %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        if let host = hosting {
            DispatchQueue.main.async {
                host.window?.makeFirstResponder(host.window?.contentView)
                if let fired = self.hotKeyFiredAt {
                    self.log(String(format: "hotkey to usable field: %.1f ms",
                                    (CFAbsoluteTimeGetCurrent() - fired) * 1000))
                    self.hotKeyFiredAt = nil
                }
                // One bounded retry: a single activation bounce should not leave a
                // visible launcher that cannot be typed into.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard let panel = self.panel, panel.isVisible, !NSApp.isActive else { return }
                    NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
                    panel.makeKey()
                    self.log("reactivated after focus bounce")
                }
            }
        }
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        let y = visible.minY + visible.height * 0.68 - size.height * 0.5
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }

    func hide() {
        panel?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    func windowDidResignKey(_ notification: Notification) {
        // A focus bounce right after showing (another process grabbing activation)
        // must not close the launcher before you can type in it.
        guard Date().timeIntervalSince(shownAt) > 0.45 else { return }
        hide()
    }

    // MARK: - Menu actions

    @objc private func showLauncher() { show() }
    @objc private func showClipboard() { show(tab: .clipboard) }
    @objc private func showQuicklinks() { show(tab: .quicklinks) }
    @objc private func refreshCatalog() { model?.refreshCatalog() }

    @objc private func simulateHung() {
        show()
        model?.simulateHungLaunch()
    }

    @objc private func revealData() {
        NSWorkspace.shared.open(supportDir)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func promptForQuicklink() {
        let alert = NSAlert()
        alert.messageText = "New quicklink"
        alert.informativeText = "Name and destination, for example “JEE Tutor” and http://127.0.0.1:8787."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 54))
        let name = NSTextField(frame: NSRect(x: 0, y: 28, width: 320, height: 24))
        name.placeholderString = "Name"
        let link = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        link.placeholderString = "https://… or /path/to/file"
        container.addSubview(name)
        container.addSubview(link)
        alert.accessoryView = container

        if alert.runModal() == .alertFirstButtonReturn {
            model?.addQuicklink(name: name.stringValue, link: link.stringValue)
        }
        show(tab: .quicklinks)
    }

    // MARK: - Settings and snippets

    private func showSettings() {
        if let existing = settingsWindow {
            // Rebuild the content so toggles reflect changes made elsewhere (a URL
            // command, the supervisor being removed) instead of a stale snapshot.
            existing.contentView = NSHostingView(rootView: SettingsView(model: SettingsModel()))
            NSApp.setActivationPolicy(.regular)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Tinycast Native Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: SettingsView(model: SettingsModel()))
        window.center()
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
    }

    private func promptForSnippet() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "New snippet"
        alert.informativeText = "Saved text. {{date}}, {{time}}, {{datetime}} and {{clipboard}} are filled in when you paste it."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 150))
        let name = NSTextField(frame: NSRect(x: 0, y: 120, width: 360, height: 24))
        name.placeholderString = "Name"
        let body = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 108))
        body.isRichText = false
        body.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 108))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = body
        container.addSubview(name)
        container.addSubview(scroll)
        alert.accessoryView = container
        alert.window.initialFirstResponder = name

        if alert.runModal() == .alertFirstButtonReturn {
            _ = model?.localStore.addSnippet(name: name.stringValue, body: body.string)
            model?.reloadCommands()
        }
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }
            if event.modifierFlags.contains(.command),
               event.charactersIgnoringModifiers?.lowercased() == "k" {
                if self.model?.actionsOpen == true {
                    self.model?.exitActions()
                } else {
                    self.model?.openActions()
                }
                return nil
            }
            if event.keyCode == 53, self.model?.actionsOpen == true {
                self.model?.exitActions()
                return nil
            }
            return event
        }
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow {
            settingsWindow = nil
            if panel?.isVisible != true { NSApp.setActivationPolicy(.accessory) }
        }
    }

    // MARK: - URL scheme

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "tinycastnative" {
            let host = url.host ?? "show"
            switch host {
            case "query":
                show()
                if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                   let value = components.queryItems?.first(where: { $0.name == "q" })?.value {
                    model?.query = value
                }
            case "restart":
                model?.restartLauncher()
            case "settings":
                showSettings()
            case "supervisor":
                let on = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "on" })?.value == "1"
                do {
                    if on { try Supervisor.install() } else { Supervisor.uninstall() }
                    self.log("supervisor \(on ? "installed" : "removed")")
                } catch {
                    self.log("supervisor failed: \(error.localizedDescription)")
                }
            case "hang":
                // Debug only: block the main thread so the supervisor can be tested.
                DispatchQueue.main.async { Thread.sleep(forTimeInterval: 60) }
            case "kill":
                show()
                model?.enterKillMode()
            case "actions":
                show()
                model?.openActions()
            case "hung":
                show()
                model?.simulateHungLaunch()
            case "clipboard":
                show(tab: .clipboard)
            case "quicklinks":
                show(tab: .quicklinks)
            case "hide":
                hide()
            default:
                show(tab: .results)
            }
        }
    }
}
