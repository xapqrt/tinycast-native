import AppKit
import Carbon.HIToolbox
import Combine
import TinycastKit

enum LauncherTab: String, CaseIterable {
    case results, clipboard, quicklinks
    var title: String {
        switch self {
        case .results: return "Search"
        case .clipboard: return "Clipboard"
        case .quicklinks: return "Quicklinks"
        }
    }
}

struct ClosureAction {
    let title: String
    let run: () -> Void
}

enum RowPayload {
    case entry(SearchEntry)
    case command(any Command)
    case calculation(Calculation)
    case clip(ClipItem)
    case snippet(Snippet)
    case process(AppProcess)
    case action(ClosureAction)
}

struct Row: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String?
    let badge: String?
    let payload: RowPayload
}

final class AppModel: ObservableObject {

    @Published var query = "" {
        didSet {
            if query != oldValue {
                let start = CFAbsoluteTimeGetCurrent()
                recompute()
                onSearchTiming?((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
        }
    }
    @Published var tab: LauncherTab = .results { didSet { selected = 0; exitActions(); recompute() } }
    @Published var selected = 0 { didSet { if selected != oldValue { refreshActionsIfOpen() } } }

    @Published private(set) var rows: [Row] = []
    @Published private(set) var actionRows: [Row] = []
    @Published var actionsOpen = false { didSet { if actionsOpen != oldValue { selected = 0 } } }
    @Published private(set) var actionTarget: Row?

    @Published private(set) var pendingLabels: [String] = []
    @Published var error: String?
    @Published var hotKeyHint = "⌥Space"
    @Published var boundChord = Preferences.shared.hotKeyDescription
    @Published var migrationNote: String?
    @Published private(set) var ready = false
    @Published var killMode = false { didSet { if killMode != oldValue { recompute() } } }
    @Published var showHelp = false
    @Published var status: String?

    let launchCenter: LaunchCenter
    let catalog: AppCatalog
    let clipboardStore: ClipboardStore
    let quicklinkStore: QuicklinkStore
    let localStore: LocalStore

    var programmaticChangeCount: Int?
    /// Reason is logged by the delegate: escape, action, clickOutside.
    var onRequestClose: ((String) -> Void)?
    var onAddQuicklink: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    /// Rebinds the global hotkey; returns an error message when the chord could not be used.
    var onHotKeyChange: ((UInt32, UInt32) -> String?)?
    /// Milliseconds for one query → rows pass, reported to the latency log.
    var onSearchTiming: ((Double) -> Void)?
    var onNewSnippet: (() -> Void)?

    private let rankingURL: URL
    private var allClips: [ClipItem] = []
    private var commands: [any Command] = []
    private var aliases: [String: String] = [:]

    init(support: URL, clipboard: ClipboardStore, quicklinks: QuicklinkStore, local: LocalStore) {
        self.clipboardStore = clipboard
        self.quicklinkStore = quicklinks
        self.localStore = local
        self.catalog = AppCatalog(quicklinkStore: quicklinks)
        self.launchCenter = LaunchCenter()
        self.rankingURL = support.appendingPathComponent("launcher-ranking.json")

        launchCenter.onChange = { [weak self] in
            guard let self else { return }
            self.pendingLabels = self.launchCenter.pending.map(\.label)
            if let failure = self.launchCenter.failureMessage, self.error == nil {
                self.error = failure
            }
        }
    }

    // MARK: - Lifecycle

    func start() {
        catalog.loadRanking(from: rankingURL)
        aliases = localStore.aliases()
        reloadClips()
        reloadQuicklinks()
        pruneHistory()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.catalog.reloadApps()
            self.catalog.reloadFiles()
            DispatchQueue.main.async {
                self.ready = true
                self.recompute()
            }
        }
        reloadCommands()
        recompute()
    }

    func reloadClips() {
        allClips = clipboardStore.recent(limit: 2000)
        recompute()
    }

    func reloadQuicklinks() {
        catalog.reloadQuicklinks()
        recompute()
    }

    func reloadCommands() {
        commands = buildCommands()
    }

    func refreshCatalog() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.catalog.reloadApps()
            self.catalog.reloadFiles()
            DispatchQueue.main.async { self.ready = true; self.recompute() }
        }
    }

    private func pruneHistory() {
        let days = Preferences.shared.retentionDays
        guard days > 0 else { return }
        if clipboardStore.prune(olderThan: days) > 0 { reloadClips() }
    }

    // MARK: - Rows

    var rowCount: Int { visibleRows.count }

    private func recompute() {
        if actionsOpen {
            rebuildActions()
            if selected >= actionRows.count { selected = max(0, actionRows.count - 1) }
            return
        }
        switch tab {
        case .clipboard: rows = clipRows()
        case .quicklinks: rows = quicklinkRows()
        case .results: rows = resultRows()
        }
        if selected >= rows.count { selected = max(0, rows.count - 1) }
    }

    private func clipRows() -> [Row] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = allClips
        if !q.isEmpty {
            items = items.filter {
                $0.displayText.localizedCaseInsensitiveContains(q) ||
                ($0.sourceApp ?? "").localizedCaseInsensitiveContains(q)
            }
        }
        // Ranking order already put pinned first and newest first.
        return items.prefix(200).map { clip in
            Row(id: clip.id,
                title: clip.displayText.replacingOccurrences(of: "\n", with: " "),
                subtitle: [clip.sourceApp, relativeTime(clip.createdAt)].compactMap { $0 }.joined(separator: " · "),
                symbol: clip.isPinned ? "pin.fill" : nil,
                badge: clip.kind == "image" ? "Image" : nil,
                payload: .clip(clip))
        }
    }

    private func quicklinkRows() -> [Row] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let links = q.isEmpty ? quicklinkStore.all() : quicklinkStore.all().filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.link.localizedCaseInsensitiveContains(q)
        }
        return links.map { link in
            Row(id: link.id, title: link.name, subtitle: link.link, symbol: "link", badge: nil,
                payload: .entry(SearchEntry(id: link.id, title: link.name, subtitle: link.link,
                                            kind: .quicklink,
                                            target: link.link.hasPrefix("/") ? .file(URL(fileURLWithPath: link.link))
                                                                              : .url(URL(string: link.link) ?? URL(fileURLWithPath: link.link)))))
        }
    }

    private func resultRows() -> [Row] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if killMode {
            Processes.refreshIfNeeded()
            let needle = q.lowercased()
            return Processes.snapshot()
                .filter { needle.isEmpty || $0.name.lowercased().contains(needle) }
                .map { process in
                    Row(id: "proc.\(process.pid)",
                        title: process.name,
                        subtitle: String(format: "pid %d · %.0f MB · %.1f%% CPU", process.pid, process.rssMB, process.cpu),
                        symbol: "bolt.slash", badge: nil, payload: .process(process))
                }
        }

        var out: [Row] = []

        if q.isEmpty {
            // Nothing typed: recent apps, then quicklinks, then a short command shelf.
            let recent = catalog.search("", limit: 8)
            out += recent.map(entryRow)
            for link in quicklinkStore.all().prefix(3) {
                out.append(Row(id: "ql." + link.id, title: link.name, subtitle: link.link,
                               symbol: "link", badge: nil, payload: .entry(SearchEntry(
                                id: link.id, title: link.name, subtitle: link.link, kind: .quicklink,
                                target: link.link.hasPrefix("/") ? .file(URL(fileURLWithPath: link.link))
                                                                  : .url(URL(string: link.link) ?? URL(fileURLWithPath: link.link))))))
            }
            let shelf = ["app.settings", "sys.lock", "sys.sleep", "win.leftHalf", "win.rightHalf"]
            for command in commands where shelf.contains(command.id) {
                out.append(commandRow(command))
            }
            return out
        }

        if let calculation = Calculator.evaluate(q) {
            out.append(Row(id: "calc", title: calculation.display,
                           subtitle: "\(calculation.expression) · ⏎ copies", symbol: "equal",
                           badge: calculation.kind == "conversion" ? "Convert" : "Calc",
                           payload: .calculation(calculation)))
        }

        let aliasBoost = { (id: String) -> Int in
            guard let alias = self.aliases[id], !alias.isEmpty else { return 0 }
            let lowered = q.lowercased()
            if alias.lowercased() == lowered { return 400 }
            if alias.lowercased().hasPrefix(lowered) { return 250 }
            return 0
        }

        let entries = catalog.search(q, limit: 24)
        let rankedEntries = entries
            .map { entry in
                (entry: entry, score: (Fuzzy.score(query: q, candidate: entry.title) ?? 0) + aliasBoost(entry.id))
            }
            .sorted { $0.score > $1.score }
            .map { $0.entry }

        var rankedCommands = commands.compactMap { command -> (any Command, Int)? in
            let fields = [command.title, command.subtitle] + command.keywords
            var best: Int?
            for field in fields {
                if let score = Fuzzy.score(query: q, candidate: field) {
                    best = max(best ?? Int.min, score)
                }
            }
            guard var score = best else { return nil }
            if let alias = self.aliases[command.id] {
                if alias.lowercased() == q.lowercased() { score += 400 }
                else if alias.lowercased().hasPrefix(q.lowercased()) { score += 250 }
            }
            return (command, score)
        }
        rankedCommands.sort { $0.1 > $1.1 }

        out += rankedEntries.prefix(8).map(entryRow)
        out += rankedCommands.prefix(6).map { commandRow($0.0) }

        // Web fallback is always available as a last row; it is also findable by name.
        if !out.isEmpty {
            out.append(Row(id: "web", title: "Search the Web for “\(q)”", subtitle: "DuckDuckGo",
                           symbol: "globe", badge: nil,
                           payload: .action(ClosureAction(title: "Web search") { [weak self] in self?.searchWeb(q) })))
        }
        return out
    }

    private func entryRow(_ entry: SearchEntry) -> Row {
        Row(id: entry.id, title: entry.title, subtitle: entry.subtitle,
            symbol: entry.kind == .quicklink ? "link" : nil,
            badge: entry.kind == .file ? "File" : nil,
            payload: .entry(entry))
    }

    private func commandRow(_ command: any Command) -> Row {
        Row(id: command.id, title: command.title, subtitle: command.subtitle,
            symbol: command.symbol, badge: nil, payload: .command(command))
    }

    // MARK: - Selection

    /// ← / → switch tabs only while the query is empty; otherwise the caret wins.
    func emptyQueryTabStep(_ delta: Int) -> Bool {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard !actionsOpen, !killMode, !showHelp else { return false }
        cycleTab(delta)
        return true
    }

    func cycleTab(_ delta: Int) {
        let all = LauncherTab.allCases
        guard let index = all.firstIndex(of: tab) else { return }
        let next = (index + delta + all.count) % all.count
        tab = all[next]
        SearchFocus.shared.focus()
    }

    func handleEscape() {
        if showHelp { showHelp = false; SearchFocus.shared.focus(); return }
        if actionsOpen { exitActions(); return }
        if killMode { exitKillMode(); return }
        if tab != .results { tab = .results; SearchFocus.shared.focus(); return }
        onRequestClose?("escape")
    }

    func toggleHelp() {
        showHelp.toggle()
        if showHelp { query = "" }
        SearchFocus.shared.focus()
    }

    func moveSelection(_ delta: Int) {
        let list = visibleRows
        guard !list.isEmpty else { return }
        selected = max(0, min(list.count - 1, selected + delta))
    }

    var currentRow: Row? {
        let list = visibleRows
        return list.indices.contains(selected) ? list[selected] : nil
    }

    func activateSelection() {
        guard let row = currentRow else { return }
        activate(row)
    }

    func activate(_ row: Row) {
        switch row.payload {
        case .entry(let entry):
            if row.id == "web" { searchWeb(query); return }
            open(entry)
        case .command(let command):
            run(command)
        case .calculation(let calculation):
            copyText(calculation.display)
        case .clip(let clip):
            copy(clip)
        case .snippet(let snippet):
            pasteSnippet(snippet)
        case .process(let process):
            quit(process, force: NSEvent.modifierFlags.contains(.shift))
        case .action(let action):
            action.run()
        }
    }

    func run(_ command: any Command) {
        error = nil
        let result = command.run()
        switch result {
        case .done:
            reloadCommands()
        case .hide:
            onRequestClose?("action")
        case .error(let message):
            error = message
        case .paste(let text):
            pasteText(text)
        case .replaceQuery(let text):
            query = text
        case .openActions:
            openActions()
        }
    }

    // MARK: - Launching

    func open(_ entry: SearchEntry) {
        error = nil
        launchCenter.launch(entry.target, label: entry.title) { [weak self] result in
            guard let self else { return }
            DispatchQueue.main.async {
                switch result {
                case .success:
                    self.catalog.recordOpen(bundleID: entry.bundleID, at: self.rankingURL)
                    self.onRequestClose?("action")
                case .failure(let failure):
                    self.error = "\(entry.title): \(failure.localizedDescription)"
                }
            }
        }
    }

    func open(_ link: Quicklink) {
        guard let url = URL(string: link.link) else {
            error = "\(link.name): not a valid link"
            return
        }
        let target: LaunchTarget = url.scheme == nil ? .file(URL(fileURLWithPath: link.link)) : .url(url)
        launchCenter.launch(target, label: link.name) { [weak self] result in
            guard let self else { return }
            DispatchQueue.main.async {
                switch result {
                case .success: self.onRequestClose?("action")
                case .failure(let failure): self.error = "\(link.name): \(failure.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Clipboard

    func copy(_ clip: ClipItem) {
        if clip.kind == "image", let path = clipboardStore.resolvedImagePath(for: clip),
           let image = NSImage(contentsOfFile: path) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([image])
        } else {
            copyText(clip.text ?? clip.displayText)
            return
        }
        programmaticChangeCount = NSPasteboard.general.changeCount
        onRequestClose?("action")
    }

    func copyText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        programmaticChangeCount = pasteboard.changeCount
        onRequestClose?("action")
    }

    func togglePin(_ clip: ClipItem) {
        clipboardStore.setPinned(clip.id, pinned: !clip.isPinned)
        reloadClips()
    }

    func delete(_ clip: ClipItem) {
        clipboardStore.delete(clip.id)
        reloadClips()
    }

    func addQuicklink(name: String, link: String) {
        guard quicklinkStore.add(name: name, link: link) != nil else {
            error = "A quicklink needs a name and a link"
            return
        }
        reloadQuicklinks()
    }

    func deleteQuicklink(_ link: Quicklink) {
        quicklinkStore.delete(link.id)
        reloadQuicklinks()
    }

    // MARK: - Snippets

    func pasteSnippet(_ snippet: Snippet) {
        let text = SnippetTemplate.expand(snippet.body,
                                          clipboard: NSPasteboard.general.string(forType: .string))
        pasteText(text)
    }

    func pasteText(_ text: String) {
        onRequestClose?("action")
        if !Pastem.paste(text) {
            // Without Accessibility we can still hand over the text.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            programmaticChangeCount = NSPasteboard.general.changeCount
            error = "Copied instead of pasted: automatic paste needs Accessibility permission."
        }
    }

    // MARK: - Aliases

    func alias(for id: String) -> String? { aliases[id] }

    func setAlias(_ alias: String?, for id: String) {
        localStore.setAlias(alias, for: id)
        aliases = localStore.aliases()
        recompute()
    }

    // MARK: - Actions panel

    func openActions() {
        guard let row = currentRow else { return }
        actionTarget = row
        query = ""
        rebuildActions()
        actionsOpen = true
        selected = 0
        SearchFocus.shared.focus()
    }

    func exitActions() {
        actionsOpen = false
        actionTarget = nil
        actionRows = []
        query = ""
        recompute()
    }

    /// Actions are filtered by the same field, so typing always narrows something.
    private func rebuildActions() {
        guard let target = actionTarget else { actionRows = []; return }
        let all = buildActions(for: target)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            actionRows = all
        } else {
            actionRows = all.filter {
                $0.title.localizedCaseInsensitiveContains(q) || $0.subtitle.localizedCaseInsensitiveContains(q)
            }
        }
    }

    private func refreshActionsIfOpen() {
        guard actionsOpen else { return }
        rebuildActions()
        if selected >= actionRows.count { selected = max(0, actionRows.count - 1) }
    }

    /// When the actions panel is open it owns the list and the selection.
    var visibleRows: [Row] { actionsOpen ? actionRows : rows }

    private func buildActions(for row: Row) -> [Row] {
        var actions: [Row] = []

        func add(_ id: String, _ title: String, _ symbol: String,
                 _ subtitle: String = "", _ run: @escaping () -> Void) {
            actions.append(Row(id: id, title: title, subtitle: subtitle.isEmpty ? "Action" : subtitle,
                               symbol: symbol, badge: "Action", payload: .action(ClosureAction(title: title, run: run))))
        }

        switch row.payload {
        case .entry(let entry):
            add("open", "Open", "arrow.up.forward.app") { [weak self] in self?.open(entry) }
            if entry.kind != .quicklink {
                add("openwith", "Open With…", "square.on.square") { [weak self] in
                    self?.showOpenWith(entry)
                }
                add("reveal", "Reveal in Finder", "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.target.url])
                }
                add("copypath", "Copy Path", "doc.on.doc") { [weak self] in
                    self?.copyText(entry.target.url.path)
                }
            } else {
                add("copylink", "Copy Link", "doc.on.doc") { [weak self] in
                    self?.copyText(entry.target.url.absoluteString)
                }
            }
            add("alias", "Set Alias…", "textformat.abc") { [weak self] in
                self?.promptForAlias(target: entry.id, name: entry.title)
            }
        case .clip(let clip):
            add("copy", "Copy", "doc.on.doc") { [weak self] in self?.copy(clip) }
            add("pin", clip.isPinned ? "Unpin" : "Pin", "pin") { [weak self] in self?.togglePin(clip) }
            add("delete", "Delete", "trash", "", { [weak self] in self?.delete(clip) })
            add("alias", "Set Alias…", "textformat.abc") { [weak self] in
                self?.promptForAlias(target: clip.id, name: clip.displayText)
            }
        case .command(let command):
            add("run", "Run", "play") { [weak self] in self?.run(command) }
            add("alias", "Set Alias…", "textformat.abc") { [weak self] in
                self?.promptForAlias(target: command.id, name: command.title)
            }
        case .snippet(let snippet):
            add("paste", "Paste into Front App", "text.cursor") { [weak self] in self?.pasteSnippet(snippet) }
            add("copybody", "Copy Body", "doc.on.doc") { [weak self] in
                self?.copyText(SnippetTemplate.expand(snippet.body,
                                                      clipboard: NSPasteboard.general.string(forType: .string)))
            }
            add("alias", "Set Alias…", "textformat.abc") { [weak self] in
                self?.promptForAlias(target: "snip.\(snippet.id)", name: snippet.name)
            }
        case .process(let process):
            add("quit", "Quit Gracefully", "xmark.circle") { [weak self] in
                self?.quit(process, force: false)
            }
            add("force", "Force Quit", "bolt.slash") { [weak self] in
                self?.quit(process, force: true)
            }
            add("reveal", "Reveal App in Finder", "folder") {
                if let app = NSRunningApplication(processIdentifier: process.pid), let url = app.bundleURL {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        case .process(let process):
            add("quit", "Quit Gracefully", "xmark.circle") { [weak self] in
                self?.quit(process, force: false)
            }
            add("force", "Force Quit", "bolt.slash") { [weak self] in
                self?.quit(process, force: true)
            }
            add("reveal", "Reveal App in Finder", "folder") {
                if let app = NSRunningApplication(processIdentifier: process.pid), let url = app.bundleURL {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        case .calculation(let calculation):
            add("copy", "Copy Result", "doc.on.doc") { [weak self] in self?.copyText(calculation.display) }
        case .action:
            break
        }
        return actions
    }

    private func showOpenWith(_ entry: SearchEntry) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Open With"
        panel.message = "Choose the app to open \(entry.title)"
        onRequestClose?("action")
        guard panel.runModal() == .OK, let app = panel.url else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([entry.target.url], withApplicationAt: app,
                                configuration: configuration) { _, error in
            if let error { NSLog("open with failed: %@", error.localizedDescription) }
        }
    }

    private func promptForAlias(target: String, name: String) {
        let alert = NSAlert()
        alert.messageText = "Alias for \(name)"
        alert.informativeText = "Type it in the launcher to reach this item first. Leave empty to remove."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = alias(for: target) ?? ""
        alert.accessoryView = field
        if alert.runModal() == .alertFirstButtonReturn {
            setAlias(field.stringValue, for: target)
        }
    }

    // MARK: - Kill and restart

    func enterKillMode() {
        killMode = true
        query = ""
        status = nil
        Processes.refreshIfNeeded()
        recompute()
        SearchFocus.shared.focus()
    }

    func exitKillMode() {
        killMode = false
        query = ""
        recompute()
        SearchFocus.shared.focus()
    }

    func quit(_ process: AppProcess, force: Bool) {
        if force, Processes.hasVisibleWindow(pid: process.pid) {
            let alert = NSAlert()
            alert.messageText = "Force quit \(process.name)?"
            alert.informativeText = "It has an open window. Unsaved work will be lost."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Force Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        error = nil
        Processes.terminate(process, force: force) { [weak self] gone, message in
            guard let self else { return }
            if gone {
                self.status = message
                Processes.refreshIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.recompute() }
            } else {
                // Still present: say so, keep the row, and leave Force Quit one ⌘K away.
                self.error = message
                self.status = "Still running: \(Processes.snapshot().filter { !$0.name.isEmpty }.count) apps in the list"
                self.recompute()
            }
        }
    }

    /// Replaces this process from outside itself, so a busy main thread cannot
    /// stop the relaunch. The helper waits for this pid to disappear before opening.
    func restartLauncher() {
        let pid = getpid()
        let bundle = Bundle.main.bundlePath
        let script = """
        sleep 1
        kill -TERM \(pid) 2>/dev/null
        i=0
        while [ $i -lt 50 ] && kill -0 \(pid) 2>/dev/null; do sleep 0.1; i=$((i+1)); done
        kill -KILL \(pid) 2>/dev/null
        open -g "\(bundle)"
        """
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script]
        try? helper.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
    }

    // MARK: - Clipboard capture

    func captureClipboardIfNeeded() {
        guard Preferences.shared.captureEnabled else { return }
        // Secure input covers password fields; never record those.
        if IsSecureEventInputEnabled() { return }

        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != programmaticChangeCount else { return }
        programmaticChangeCount = pasteboard.changeCount

        let front = NSWorkspace.shared.frontmostApplication
        if let bundle = front?.bundleIdentifier,
           Preferences.shared.excludedBundleIDs.contains(bundle) { return }
        let source = front?.localizedName

        if let text = pasteboard.string(forType: .string) {
            if let newest = allClips.first, newest.kind == "text", newest.text == text { return }
            clipboardStore.insertText(text, sourceApp: source)
            DispatchQueue.main.async { self.reloadClips() }
            return
        }
        if let data = pasteboard.data(forType: .png),
           let rep = NSBitmapImageRep(data: data),
           let png = rep.representation(using: .png, properties: [:]) {
            clipboardStore.insertImage(png: png, sourceApp: source)
            DispatchQueue.main.async { self.reloadClips() }
        }
    }

    func simulateHungLaunch() {
        error = nil
        launchCenter.injectHang(label: "Simulated hung launch")
        error = "Simulated a launch that never answers — the window stays usable; it will time out in \(Int(launchCenter.timeout))s."
    }
}

func relativeTime(_ date: Date) -> String {
    let seconds = Int(Date().timeIntervalSince(date))
    if seconds < 60 { return "now" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    if seconds < 86_400 { return "\(seconds / 3600)h" }
    return "\(seconds / 86_400)d"
}
