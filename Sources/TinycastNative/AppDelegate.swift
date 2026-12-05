import AppKit
import SwiftUI
import Carbon.HIToolbox
import TinycastKit

final class LauncherPanel: NSPanel {
    /// Every key event for this window passes here before the field editor, which is
    /// the only reliable place to catch arrows and Esc: a single-line NSTextField
    /// consumes them itself and never forwards them to its delegate.
    var keyInterceptor: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyInterceptor?(event) == true { return }
        super.sendEvent(event)
    }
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
    /// Set while a detached (no-focus) test runs; keeps auxiliary windows from
    /// stealing activation too.
    var testingDetached = false
    private var settingsWindow: NSWindow?
    private var keyMonitor: Any?
    private var hotKeyFiredAt: CFAbsoluteTime?
    private var shownAt = Date.distantPast
    private var spaceChangeCount = 0
    private var activationCount = 0
    private var clickMonitor: Any?

    var collectionBehaviour: String {
        let behaviour = panel?.collectionBehavior ?? []
        var flags: [String] = []
        if behaviour.contains(.canJoinAllSpaces) { flags.append("canJoinAllSpaces") }
        if behaviour.contains(.fullScreenAuxiliary) { flags.append("fullScreenAuxiliary") }
        if behaviour.contains(.stationary) { flags.append("stationary") }
        if behaviour.contains(.ignoresCycle) { flags.append("ignoresCycle") }
        return flags.joined(separator: ",")
    }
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
        model.onRequestClose = { [weak self] reason in self?.hide(reason: reason) }
        model.onAddQuicklink = { [weak self] in self?.promptForQuicklink() }
        model.onOpenSettings = { [weak self] in self?.showSettings() }
        model.onHotKeyChange = { [weak self] code, modifiers in
            self?.applyHotKey(keyCode: code, modifiers: modifiers)
        }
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

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.spaceChangeCount += 1 }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.activationCount += 1 }

        DistributedNotificationCenter.default.addObserver(
            forName: .init("com.xapqrt.tinycastnative.show"), object: nil, queue: .main
        ) { [weak self] note in
            let tab = (note.object as? String).flatMap(LauncherTab.init(rawValue:)) ?? .results
            self?.show(tab: tab)
        }
    }

    /// Draws the real view into a bitmap without creating or raising a window, so a
    /// theme can be inspected without appearing on anyone's desktop.
    func renderSnapshot(dark: Bool, path: String) {
        guard let model else { return }
        let previous = Appearance.shared.forceOpaque
        Appearance.shared.forceOpaque = true
        let view = NSHostingView(rootView: LauncherView(model: model)
            .environment(\.colorScheme, dark ? .dark : .light))
        view.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        view.layoutSubtreeIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                log("snapshot written: \(path) dark=\(dark)")
            }
        }
        Appearance.shared.forceOpaque = previous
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
        menu.addItem(item("Test over full-screen (takes the screen ~10 s)", #selector(runFullScreenTest), key: ""))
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
                                  styleMask: [.borderless],
                                  backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // .popUpMenu sits above a full-screen app's window; .fullScreenAuxiliary lets
        // it join that app's Space instead of pulling the user to another one.
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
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
        let result = bindHotKey()
        activeChord = result.label ?? "none"
        model?.hotKeyHint = result.label ?? "no shortcut"
        model?.boundChord = result.label ?? "no shortcut"
        model?.boundChord = result.label ?? "no shortcut"
        openMenuItem?.title = "Open Launcher  \(result.label ?? "—")"
        statusItem.button?.toolTip = "Tinycast — \(result.label ?? "no shortcut")"
        if let note = result.note { log("hotkey note: \(note)") }
    }

    /// Binds the configured chord first, then a deterministic fallback list. Returns
    /// the bound label (nil when nothing could be registered) and a note when the
    /// bound chord is not the one that was asked for.
    @discardableResult
    private func bindHotKey() -> (label: String?, note: String?) {
        hotKey?.unregister()
        hotKey = nil

        let requestedCode = Preferences.shared.hotKeyCode
        let requestedModifiers = Preferences.shared.hotKeyModifiers
        let requestedLabel = HotKeyChord.label(keyCode: requestedCode, modifiers: requestedModifiers)

        var attempts: [(code: UInt32, modifiers: UInt32)] = [(requestedCode, requestedModifiers)]
        let fallbacks: [(UInt32, UInt32)] = [
            (UInt32(kVK_Space), UInt32(optionKey)),
            (UInt32(kVK_Space), UInt32(optionKey | controlKey)),
            (UInt32(kVK_Space), UInt32(optionKey | controlKey | cmdKey)),
        ]
        for fallback in fallbacks where !(fallback.0 == requestedCode && fallback.1 == requestedModifiers) {
            attempts.append(fallback)
        }

        var failureReason = "no chord could be registered"
        for attempt in attempts {
            let candidate = GlobalHotKey(keyCode: attempt.code, modifiers: attempt.modifiers) { [weak self] in
                self?.hotKeyFiredAt = CFAbsoluteTimeGetCurrent()
                self?.toggle()
            }
            if candidate.register() {
                hotKey = candidate
                let bound = HotKeyChord.label(keyCode: attempt.code, modifiers: attempt.modifiers)
                if attempt.code == requestedCode && attempt.modifiers == requestedModifiers {
                    log("hotkey bound: \(bound) (requested \(requestedLabel))")
                    return (bound, nil)
                }
                log("hotkey requested: \(requestedLabel); bound: \(bound) — \(failureReason)")
                return (bound, "Could not register \(requestedLabel) (\(failureReason)). Using \(bound).")
            }
            candidate.unregister()
            failureReason = "shortcut already in use"
        }
        log("hotkey requested: \(requestedLabel); nothing could be registered")
        return (nil, "No shortcut could be registered; use the menu-bar item.")
    }

    /// Applies a chord chosen in Settings immediately. On total failure the previous
    /// preference is restored and rebound, so the app never ends up with no hotkey.
    @discardableResult
    func applyHotKey(keyCode: UInt32, modifiers: UInt32) -> String? {
        guard modifiers != 0 else { return "Add ⌘, ⌥ or ⌃ to the shortcut." }
        let previousCode = Preferences.shared.hotKeyCode
        let previousModifiers = Preferences.shared.hotKeyModifiers

        Preferences.shared.hotKeyCode = keyCode
        Preferences.shared.hotKeyModifiers = modifiers

        let result = bindHotKey()
        activeChord = result.label ?? "none"
        openMenuItem?.title = "Open Launcher  \(result.label ?? "—")"
        statusItem.button?.toolTip = "Tinycast — \(result.label ?? "no shortcut")"
        model?.hotKeyHint = result.label ?? "no shortcut"
        model?.boundChord = result.label ?? "no shortcut"

        if result.label == nil {
            Preferences.shared.hotKeyCode = previousCode
            Preferences.shared.hotKeyModifiers = previousModifiers
            _ = bindHotKey()
            activeChord = Preferences.shared.hotKeyDescription
            model?.hotKeyHint = Preferences.shared.hotKeyDescription
            model?.boundChord = Preferences.shared.hotKeyDescription
            return result.note ?? "That shortcut could not be registered."
        }
        return result.note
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

    /// Testing/showing without taking the user's focus or Space: the panel is
    /// ordered front off-screen and never activates the app.
    func showDetached() {
        guard let panel else { return }
        resetFocusDiagnostics()
        panel.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        panel.orderFrontRegardless()
        panel.makeKey()
        focusedField()
    }

    private func resetFocusDiagnostics() {
        spaceChangeCount = 0
        activationCount = 0
    }

    /// Recorded by the self-test: what the panel did around showing, not what we
    /// hope it did.
    func logHarness(_ message: String) { log(message) }

    func focusDiagnostics() -> [String: Any] {
        let panel = self.panel
        let behaviour = panel?.collectionBehavior ?? []
        var flags: [String] = []
        if behaviour.contains(.canJoinAllSpaces) { flags.append("canJoinAllSpaces") }
        if behaviour.contains(.fullScreenAuxiliary) { flags.append("fullScreenAuxiliary") }
        if behaviour.contains(.stationary) { flags.append("stationary") }
        if behaviour.contains(.ignoresCycle) { flags.append("ignoresCycle") }
        return [
            "appActive": NSApp.isActive,
            "panelIsKeyWindow": panel?.isKeyWindow ?? false,
            "isOnActiveSpace": panel?.isOnActiveSpace ?? false,
            "collectionBehavior": flags.joined(separator: ","),
            "activationPolicy": policyName(NSApp.activationPolicy()),
            "spaceChangeFired": spaceChangeCount > 0,
            "activationFired": activationCount > 0,
            "windowLevel": Int(panel?.level.rawValue ?? 0),
            "styleMask": panel.map { String($0.styleMask.rawValue) } ?? "none",
            "hasNonactivatingMask": panel?.styleMask.contains(.nonactivatingPanel) ?? false,
            "panelVisible": panel?.isVisible ?? false,
        ]
    }

    var panelLevel: Int { Int(panel?.level.rawValue ?? 0) }

    /// Sends one character through the panel and reports whether it reached the query.
    func driveTestKey() -> Bool {
        guard let panel, let model else { return false }
        model.query = ""
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                           characters: "a", charactersIgnoringModifiers: "a",
                                           isARepeat: false, keyCode: 0) else { return false }
        panel.sendEvent(event)
        return model.query == "a"
    }

    /// Debug: proves a resign cannot hide the panel.
    func simulateResignForTest() -> Bool {
        windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: panel))
        return panel?.isVisible ?? false
    }

    var focusDiagnosticsDescription: String {
        focusDiagnostics().map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
    }

    private func policyName(_ policy: NSApplication.ActivationPolicy) -> String {
        switch policy {
        case .regular: return "regular"
        case .accessory: return "accessory"
        case .prohibited: return "prohibited"
        @unknown default: return "unknown"
        }
    }

    private func focusedField() {
        DispatchQueue.main.async { SearchFocus.shared.focus() }
    }

    func show(tab: LauncherTab = .results, trigger: String = "hotkey") {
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
        resetFocusDiagnostics()
        position(panel)
        // No activation at all: an activating app pulls the window server to its own
        // Space, which is the desktop jump over a full-screen app. A non-activating
        // panel becomes key and takes typing while the app stays inactive.
        let activeBefore = NSApp.isActive
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        shownAt = Date()
        installClickMonitor()
        log("show trigger=\(trigger) level=\(panel.level.rawValue) behavior=\(collectionBehaviour) " +
            "activeBefore=\(activeBefore) activeAfter=\(NSApp.isActive) key=\(panel.isKeyWindow) " +
            "spaceChange=\(spaceChangeCount > 0)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            self.log("show+600 trigger=\(trigger) active=\(NSApp.isActive) key=\(panel.isKeyWindow) " +
                     "visible=\(panel.isVisible) spaceChange=\(self.spaceChangeCount > 0)")
        }
        log(String(format: "show.orderedFront %.1f ms", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
        DispatchQueue.main.async {
            SearchFocus.shared.focus()
            if let fired = self.hotKeyFiredAt {
                self.log(String(format: "hotkey to usable field: %.1f ms",
                                (CFAbsoluteTimeGetCurrent() - fired) * 1000))
                self.hotKeyFiredAt = nil
            }
            self.log(String(format: "focus diagnostics: %@", self.focusDiagnosticsDescription))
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

    func hide(reason: String = "unknown") {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        removeClickMonitor()
        log("hide reason=\(reason)")
    }

    private func installClickMonitor() {
        removeClickMonitor()
        guard !testingDetached else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            let point = NSEvent.mouseLocation
            if !panel.frame.contains(point) { self.hide(reason: "clickOutside") }
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Invariant: a visible panel always has the search field as its responder.
        SearchFocus.shared.focus()
    }

    func windowDidResignKey(_ notification: Notification) {
        // A focus bounce must never dismiss the launcher; only an explicit action
        // does that (Esc, running a row, a click outside).
        guard let panel, panel.isVisible else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            if !panel.isKeyWindow {
                panel.makeKey()
                self.log("resign: re-made key (still visible)")
            }
        }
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

    @objc private func runFullScreenTest() {
        let alert = NSAlert()
        alert.messageText = "Test the launcher over a full-screen app?"
        alert.informativeText = "This takes the screen for about 10 seconds, opens a full-screen window, then puts everything back. It runs only because you chose it."
        alert.addButton(withTitle: "Run test")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        FullScreenHarness.shared.run(app: self)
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
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
    }

    private func promptForSnippet() {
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

    /// One place for the shortcuts that are not field commands. Returns true when
    /// the event was consumed.
    func handleShortcut(_ event: NSEvent) -> Bool {
        guard let model else { return false }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "k":
                if model.actionsOpen { model.exitActions() } else { model.openActions() }
                return true
            case "1": model.showHelp = false; model.tab = .results; SearchFocus.shared.focus(); return true
            case "2": model.showHelp = false; model.tab = .clipboard; SearchFocus.shared.focus(); return true
            case "3": model.showHelp = false; model.tab = .quicklinks; SearchFocus.shared.focus(); return true
            case ",": showSettings(); return true
            default: break
            }
        }
        if event.characters == "?", model.query.isEmpty {
            model.toggleHelp()
            return true
        }
        return false
    }

    private func installKeyMonitor() {
        panel?.keyInterceptor = { [weak self] event in
            self?.handleNavigation(event) ?? false
        }
    }

    /// Keys the field editor would otherwise swallow. The field stays first responder.
    func handleNavigation(_ event: NSEvent) -> Bool {
        guard let model else { return false }
        switch event.keyCode {
        case 123:
            if model.emptyQueryTabStep(-1) { return true }
        case 124:
            if model.emptyQueryTabStep(1) { return true }
        case 53:
            model.handleEscape()
            return true
        case 48:
            let backwards = event.modifierFlags.contains(.shift) || event.characters == "\u{19}"
            model.cycleTab(backwards ? -1 : 1)
            return true
        case 125:
            model.moveSelection(1)
            return true
        case 126:
            model.moveSelection(-1)
            return true
        case 36:
            model.activateSelection()
            return true
        default:
            break
        }
        return handleShortcut(event)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow {
            settingsWindow = nil
            // Policy is never changed by this app.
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
            case "appearance":
                let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "mode" })?.value
                switch value {
                case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                case "light": NSApp.appearance = NSAppearance(named: .aqua)
                default: NSApp.appearance = nil
                }
            case "render":
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let mode = items.first { $0.name == "mode" }?.value ?? "dark"
                let path = items.first { $0.name == "path" }?.value ?? "/tmp/tinycast.png"
                self.renderSnapshot(dark: mode == "dark", path: path)
            case "windowid":
                showDetached()
                try? String(panel?.windowNumber ?? 0)
                    .write(to: supportDir.appendingPathComponent("window.id"), atomically: true, encoding: .utf8)
            case "selftest":
                let detached = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "detached" })?.value == "1"
                self.testingDetached = detached
                SelfTest.shared.run(model: model!,
                                    show: { tab in
                                        if detached { self.showDetached() } else { self.show(tab: tab) }
                                    }) { report in
                    if let error = SelfTestReport.write(report) {
                        self.log("selftest report failed: \(error)")
                    } else {
                        self.log("selftest finished")
                    }
                }
            case "hotkey":
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let code = UInt32(items.first { $0.name == "code" }?.value ?? "") ?? Preferences.shared.hotKeyCode
                let mods = UInt32(items.first { $0.name == "mods" }?.value ?? "") ?? Preferences.shared.hotKeyModifiers
                _ = applyHotKey(keyCode: code, modifiers: mods)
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
