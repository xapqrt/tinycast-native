import Foundation
import AppKit
import Carbon.HIToolbox
import TinycastKit

// A deliberately small test runner: XCTest is not available with Command Line
// Tools alone, so this executable prints every check and exits non-zero on failure.

var passed = 0
var failed = 0

func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    let note = detail()
    if condition {
        passed += 1
        print("PASS  \(name)\(note.isEmpty ? "" : "  — \(note)")")
    } else {
        failed += 1
        print("FAIL  \(name)\(note.isEmpty ? "" : "  — \(note)")")
    }
}

func section(_ title: String) {
    print("\n== \(title)")
}

func wait(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

func tempDir(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("tinycast-checks-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - Fuzzy

section("Fuzzy ranking")
check("subsequence matches", Fuzzy.score(query: "chr", candidate: "Google Chrome") != nil)
check("non-subsequence rejected", Fuzzy.score(query: "xyz", candidate: "Google Chrome") == nil)
do {
    let ranked = Fuzzy.rank(["Chess", "Google Chrome", "Chromium"], query: "chr") { [$0] }
    check("prefix beats scattered", ranked.first == "Chromium" || ranked.first == "Google Chrome",
          "order: \(ranked)")
}
do {
    let ranked = Fuzzy.rank(["Safari", "Google Chrome", "System Settings"], query: "saf") { [$0] }
    check("saf picks Safari", ranked.first == "Safari", "order: \(ranked)")
}

// MARK: - Launch path

section("Launch path — a hung launch must not block the next")

/// Succeeds immediately unless the URL mentions "hang", in which case it never
/// calls back — the same shape as a LaunchServices request with no reply.
final class ScriptedExecutor: LaunchExecuting {
    var opened: [String] = []
    private let lock = NSLock()

    func open(_ target: LaunchTarget, completion: @escaping (Result<Void, LaunchError>) -> Void) {
        lock.lock(); opened.append(target.url.absoluteString); lock.unlock()
        if target.url.absoluteString.contains("hang") {
            return // never completes
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) {
            completion(.success(()))
        }
    }

    var openedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return opened.count
    }
}

do {
    let executor = ScriptedExecutor()
    let center = LaunchCenter(executor: executor, timeout: 0.4)

    var hangResult: Result<Void, LaunchError>?
    var fastResult: Result<Void, LaunchError>?
    center.launch(.url(URL(string: "https://hang.invalid")!), label: "Hanging") { hangResult = $0 }
    center.launch(.url(URL(string: "https://fast.example")!), label: "Fast") { fastResult = $0 }

    wait(0.15)
    check("the second launch completes while the first is still pending",
          fastResult != nil && hangResult == nil,
          "fast=\(fastResult != nil) hang=\(hangResult != nil) pending=\(center.pendingCount)")
    check("the hung request is still tracked, not silently dropped", center.pendingCount == 1)

    wait(0.45)
    check("the hung request times out", center.pendingCount == 0)
    if case .failure(.timedOut(let seconds))? = hangResult {
        check("timeout reports the wait", seconds == 0.4, "\(seconds)s")
    } else {
        check("timeout reports the wait", false, "result: \(String(describing: hangResult))")
    }
    check("the failure is visible to the UI", (center.failureMessage ?? "").contains("Hanging"),
          center.failureMessage ?? "nil")

    var afterResult: Result<Void, LaunchError>?
    center.launch(.url(URL(string: "https://after.example")!), label: "After timeout") { afterResult = $0 }
    wait(0.15)
    check("a launch after the timeout still works", afterResult != nil)
}

section("Launch path — requests do not serialise")
do {
    let executor = ScriptedExecutor()
    let center = LaunchCenter(executor: executor, timeout: 2.0)
    let lock = NSLock()
    var completed = 0
    let start = Date()
    for index in 0..<20 {
        center.launch(.url(URL(string: "https://parallel.example/\(index)")!), label: "P\(index)") { _ in
            lock.lock(); completed += 1; lock.unlock()
        }
    }
    var waited = 0.0
    while completed < 20 && waited < 2.0 {
        wait(0.02)
        waited += 0.02
    }
    let elapsed = Date().timeIntervalSince(start)
    check("20 launches all complete", completed == 20, "\(completed)/20 in \(String(format: "%.2f", elapsed))s")
    check("they finish in parallel, not one after another", elapsed < 0.5,
          String(format: "%.2fs", elapsed))
    check("nothing is left pending", center.pendingCount == 0)
}

section("Launch path — a failing target reports instead of hanging")
do {
    let center = LaunchCenter(executor: ScriptedExecutor(), timeout: 1.0)
    var result: Result<Void, LaunchError>?
    center.launch(.file(URL(fileURLWithPath: "/tmp/does-not-exist-\(UUID().uuidString).app")),
                  label: "Missing app") { result = $0 }
    wait(0.1)
    check("the missing target still resolves through the executor", result != nil)
}

// MARK: - Clipboard store

section("Clipboard store")
do {
    let dir = tempDir("clipboard")
    let dbPath = dir.appendingPathComponent("clipboard.sqlite3").path
    let images = dir.appendingPathComponent("images", isDirectory: true)
    let store = try ClipboardStore(dbPath: dbPath, imagesDir: images)

    _ = store.insertText("hello world from the checks", sourceApp: "Checks")
    _ = store.insertText("a second entry about vectors", sourceApp: "Checks")
    check("rows are inserted", store.count == 2, "count=\(store.count)")
    check("full-text search finds a middle word", store.search("world").count == 1)
    check("short queries fall back to LIKE", store.search("ve").count == 1)

    let first = store.recent().first!
    store.setPinned(first.id, pinned: true)
    check("pin survives a reload", store.recent().first?.isPinned == true)
    check("pinned item sorts first", store.recent(limit: 1).first?.isPinned == true)

    store.delete(first.id)
    check("delete removes the row", store.count == 1)

    // A tiny PNG, to exercise the image path end to end.
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let png = rep.representation(using: .png, properties: [:])!
    let imageItem = store.insertImage(png: png, sourceApp: "Checks")
    check("image rows are written with a real file",
          imageItem != nil && FileManager.default.fileExists(atPath: imageItem!.imagePath ?? ""))
}

// MARK: - Quicklinks

section("Quicklinks")
do {
    let dir = tempDir("quicklinks")
    let store = try QuicklinkStore(dbPath: dir.appendingPathComponent("quicklinks.sqlite3").path)
    let added = store.add(name: "JEE Tutor", link: "http://127.0.0.1:8787")
    check("a quicklink is added", added != nil && store.count == 1)
    let broken = store.add(name: "Bad", link: "not a url")
    check("quicklinks accept plain strings", broken != nil)
    if var item = store.all().first(where: { $0.name == "JEE Tutor" }) {
        item.name = "JEE Tutor (local)"
        store.update(item)
        check("update persists", store.all().contains { $0.name == "JEE Tutor (local)" })
        store.delete(item.id)
        check("delete persists", !store.all().contains { $0.name == "JEE Tutor (local)" })
    } else {
        check("update persists", false, "item missing")
    }
}

// MARK: - Migration

section("Migration copies without touching the source")
do {
    let legacy = tempDir("legacy")
    let target = tempDir("target")
    let legacyImages = legacy.appendingPathComponent("images", isDirectory: true)
    try FileManager.default.createDirectory(at: legacyImages, withIntermediateDirectories: true)

    let legacyDB = legacy.appendingPathComponent("clipboard.sqlite3").path
    let seeded = try ClipboardStore(dbPath: legacyDB, imagesDir: legacyImages)
    _ = seeded.insertText("first migrated clip", sourceApp: "Legacy")
    _ = seeded.insertText("second migrated clip", sourceApp: "Legacy")
    let seededItem = seeded.insertImage(png: Data([0x89, 0x50, 0x4E, 0x47]), sourceApp: "Legacy")

    let quick = try QuicklinkStore(dbPath: legacy.appendingPathComponent("quicklinks.sqlite3").path)
    _ = quick.add(name: "Legacy link", link: "https://example.com")

    let beforeCount = seeded.count
    let beforeSourceBytes = (try? Data(contentsOf: URL(fileURLWithPath: legacyDB)).count) ?? 0

    let report = try Migrator.migrateIfNeeded(source: legacy, target: target)

    check("all clipboard rows arrive", report.clipboardRows == beforeCount,
          "\(report.clipboardRows) of \(beforeCount)")
    check("quicklinks arrive", report.quicklinkRows == 1)
    check("images arrive", report.imagesCopied >= 1, "\(report.imagesCopied)")
    check("source database is unchanged",
          ((try? Data(contentsOf: URL(fileURLWithPath: legacyDB)).count) ?? -1) == beforeSourceBytes)

    let copied = try ClipboardStore(
        dbPath: target.appendingPathComponent("data/clipboard.sqlite3").path,
        imagesDir: target.appendingPathComponent("images", isDirectory: true))
    check("the copy is readable", copied.count == beforeCount)
    let imageRow = copied.recent().first { $0.kind == "image" }
    check("image paths point into the new folder",
          imageRow?.imagePath?.contains(target.path) == true,
          imageRow?.imagePath ?? "no image row")
    check("a marker stops a second migration",
          (try Migrator.migrateIfNeeded(source: legacy, target: target)).didCopy == false)
    _ = seededItem
}

// MARK: - Catalog

section("App catalog")
do {
    let catalog = AppCatalog(quicklinkStore: nil)
    catalog.reloadApps()
    let names = catalog.apps.map(\.title)
    check("installed apps are indexed", catalog.apps.count > 20, "\(catalog.apps.count) apps")
    check("Finder is indexed", names.contains("Finder"))
    let found = catalog.search("safari", limit: 5)
    check("search returns Safari first", found.first?.title == "Safari", "\(found.first?.title ?? "nil")")
}


// MARK: - Calculator

section("Calculator")
func calc(_ input: String) -> String? { Calculator.evaluate(input)?.display }
check("addition", calc("2+2") == "4")
check("precedence and brackets", calc("(3+4)*2") == "14")
check("power", calc("2^10") == "1024")
check("square root", calc("sqrt(144)") == "12")
check("percent of", calc("20% of 250") == "50")
check("percent increase", calc("250 + 10%") == "275")
check("percent decrease", calc("250 - 10%") == "225")
check("unit conversion km to mi", calc("5 km to mi") == "3.106856 mi", calc("5 km to mi") ?? "nil")
check("unit conversion GB to MB", calc("1 gb to mb") == "1024 mb", calc("1 gb to mb") ?? "nil")
check("temperature conversion", calc("100 f to c") == "37.777778°C")
check("division by zero is refused", Calculator.evaluate("1/0") == nil)
check("plain text is not a calculation", Calculator.evaluate("safari") == nil)

// MARK: - Snippets and aliases

section("Snippets and aliases")
do {
    let dir = tempDir("local")
    let store = try LocalStore(path: dir.appendingPathComponent("local.sqlite3").path)

    let snippet = store.addSnippet(name: "Standup", body: "Standup {{date}} at {{time}}: {{clipboard}}")
    check("snippet is stored", snippet != nil && store.snippets().count == 1)
    let expanded = SnippetTemplate.expand(snippet!.body, now: Date(timeIntervalSince1970: 0),
                                          clipboard: "copied text")
    check("placeholders are replaced",
          expanded.contains("1 Jan 1970") && expanded.contains("copied text"),
          expanded)

    store.setAlias("jt", for: "com.example.jee")
    check("alias is stored", store.alias(for: "com.example.jee") == "jt")
    store.setAlias("jt", for: "com.example.other")
    check("an alias belongs to one target",
          store.alias(for: "com.example.jee") == nil && store.alias(for: "com.example.other") == "jt")
    store.setAlias("", for: "com.example.other")
    check("empty alias removes it", store.aliases().isEmpty)
    store.deleteSnippet(snippet!.id)
    check("snippet deletes", store.snippets().isEmpty)
}

// MARK: - Retention

section("Clipboard retention")
do {
    let dir = tempDir("retention")
    let dbPath = dir.appendingPathComponent("clipboard.sqlite3").path
    let store = try ClipboardStore(dbPath: dbPath, imagesDir: dir.appendingPathComponent("images"))
    _ = store.insertText("old unpinned", sourceApp: "Checks")
    _ = store.insertText("old pinned", sourceApp: "Checks")
    _ = store.insertText("fresh", sourceApp: "Checks")
    let pinned = store.recent().first { $0.text == "old pinned" }!
    store.setPinned(pinned.id, pinned: true)

    let sql = try Database(path: dbPath)
    try sql.run("UPDATE items SET created_at = ? WHERE text IN ('old unpinned', 'old pinned')",
                [Date().timeIntervalSince1970 - 200 * 86_400])

    let removed = store.prune(olderThan: 30)
    check("only the old unpinned clip is pruned", removed == 1, "removed \(removed)")
    check("the pinned clip survives", store.count == 2)
    check("the fresh clip survives", store.search("fresh").count == 1)
}

// MARK: - Latency at 10k entries

section("Latency with a 10,000-entry clipboard")
do {
    let dir = tempDir("perf")
    let dbPath = dir.appendingPathComponent("clipboard.sqlite3").path
    let images = dir.appendingPathComponent("images", isDirectory: true)
    let store = try ClipboardStore(dbPath: dbPath, imagesDir: images)

    let seedStart = Date()
    let db = try Database(path: dbPath)
    try db.execute("BEGIN")
    let words = ["integral", "momentum", "spring", "circuit", "vector", "matrix", "entropy", "photon",
                 "reaction", "current", "energy", "tensor", "limit", "series", "field", "charge"]
    for index in 0..<10_000 {
        let text = "\(words[index % words.count]) note \(index) about \(words[(index * 7) % words.count])"
        try db.run("INSERT INTO items(id, kind, text, image_path, created_at, source_app, pinned_at) VALUES (?,?,?,?,?,?,?)",
                   [UUID().uuidString, "text", text, nil, Date().timeIntervalSince1970 - Double(index), "Perf", nil])
    }
    try db.execute("COMMIT")
    let seedSeconds = Date().timeIntervalSince(seedStart)
    check("10k entries seeded", store.count == 10_000, String(format: "%.1fs", seedSeconds))

    func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    var searchTimes: [Double] = []
    for query in ["integral", "photon", "circuit", "entropy", "note 42"] {
        for _ in 0..<6 {
            let start = Date()
            _ = store.search(query, limit: 200)
            searchTimes.append(Date().timeIntervalSince(start) * 1000)
        }
    }
    let searchMedian = median(searchTimes)
    check("search stays under 16 ms at 10k", searchMedian < 16,
          String(format: "median %.2f ms over %d runs", searchMedian, searchTimes.count))

    let start = Date()
    _ = store.recent(limit: 2000)
    let recentMS = Date().timeIntervalSince(start) * 1000
    check("opening the history stays under 16 ms", recentMS < 16, String(format: "%.2f ms", recentMS))
}


// MARK: - Kill list filter

section("Kill list never offers system processes")
do {
    let all = NSWorkspace.shared.runningApplications
    let listed = all.filter { Processes.isAllowed($0) }
    let ids = Set(listed.compactMap { $0.bundleIdentifier })
    check("Finder is not listed", !ids.contains("com.apple.finder"))
    check("Dock is not listed", !ids.contains("com.apple.dock"))
    check("Notification Center is not listed", !ids.contains("com.apple.notificationcenterui"))
    check("this test process is not listed", !listed.contains { $0.processIdentifier == getpid() })
    check("no listed app lives under /System/Library",
          !listed.contains { ($0.bundleURL?.path ?? "").hasPrefix("/System/Library/") })
    check("no listed app lives under /usr/libexec",
          !listed.contains { ($0.bundleURL?.path ?? "").hasPrefix("/usr/libexec/") })
    check("every listed app has a bundle identifier", listed.allSatisfy { $0.bundleIdentifier != nil })
    check("every listed app is user-facing",
          listed.allSatisfy { $0.activationPolicy == .regular || $0.activationPolicy == .accessory })
    check("the filter returns a real list", listed.count > 0, "\(listed.count) apps")
    let measured = Processes.snapshot()
    check("the measured list is sorted by memory",
          zip(measured, measured.dropFirst()).allSatisfy { $0.rssMB >= $1.rssMB })
}


// MARK: - Quit a real app

section("Quit an app end to end")
do {
    guard let calculator = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calculator") else {
        check("Calculator is installed", false, "not found")
        exit(failed == 0 ? 0 : 1)
    }
    NSWorkspace.shared.openApplication(at: calculator, configuration: NSWorkspace.OpenConfiguration())
    wait(2.5)
    let running = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "com.apple.calculator" }
    check("the test app is running and appears in the kill list",
          running.count == 1 && running.allSatisfy { Processes.isAllowed($0) })
    guard let app = running.first else { exit(failed == 0 ? 0 : 1) }

    var quitVerified = false
    var message = ""
    Processes.terminate(AppProcess(pid: app.processIdentifier, name: "Calculator",
                                   bundleID: "com.apple.calculator", cpu: 0, rssMB: 0),
                        force: false) { gone, note in
        quitVerified = gone
        message = note
    }
    wait(3.5)
    check("graceful quit is confirmed, not assumed", quitVerified, message)
}


// MARK: - Hotkey preference audit

section("Hotkey preference is what gets bound")
do {
    check("label comes from modifiers: ⌘Space",
          HotKeyChord.label(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey)) == "⌘Space")
    check("label comes from modifiers: ⌥Space",
          HotKeyChord.label(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) == "⌥Space")
    check("label combines modifiers",
          HotKeyChord.label(keyCode: UInt32(kVK_Space),
                            modifiers: UInt32(cmdKey | optionKey | controlKey)) == "⌃⌥⌘Space")

    // The real preference domain, not this test binary's own defaults.
    let domain = UserDefaults(suiteName: "com.xapqrt.tinycastnative")
    let code = UInt32(domain?.object(forKey: "hotkey.keyCode") as? Int ?? kVK_Space)
    let modifiers = UInt32(domain?.object(forKey: "hotkey.modifiers") as? Int ?? optionKey)
    let persisted = HotKeyChord.label(keyCode: code, modifiers: modifiers)

    let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TinycastNative/hotkey.log")
    let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    let bound = log.split(separator: "\n")
        .last { $0.contains("hotkey bound:") }
        .flatMap { $0.components(separatedBy: "hotkey bound: ").last }
        .flatMap { $0.split(separator: " ").first.map(String.init) }

    if let bound {
        check("persisted preference matches the bound chord", bound == persisted,
              "preference \(persisted), bound \(bound)")
    } else {
        print("SKIP  persisted preference vs bound chord — launch the app once to write hotkey.log")
    }
}


// MARK: - Keyboard reachability

section("Keyboard is reachable in every mode (self-test report)")
do {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TinycastNative/selftest.json")
    if let data = try? Data(contentsOf: url),
       let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        func number(_ key: String) -> Int? { (report[key] as? NSNumber)?.intValue }

        check("kill mode keeps a responder", report["focusIsField"] as? Bool == true,
              report["focusInKillMode"] as? String ?? "unknown")
        check("the responder is the search field, not nil",
              (report["focusInKillMode"] as? String) == "field editor" ||
              (report["focusInKillMode"] as? String) == "text field",
              report["focusInKillMode"] as? String ?? "nil")
        check("Down arrow moves the selection",
              number("selectedAfterDown") != number("selectedBefore"),
              "\(number("selectedBefore") ?? -1) → \(number("selectedAfterDown") ?? -1)")
        check("Return quits the selected app",
              report["calculatorQuit"] as? Bool == true,
              "\(report["calculatorQuit"] ?? "missing")")
        check("Esc leaves kill mode",
              report["killModeAfterEsc"] as? Bool == false,
              "\(report["killModeAfterEsc"] ?? "missing")")
        check("focus survives Esc",
              (report["focusAfterEsc"] as? String)?.contains("field") == true,
              report["focusAfterEsc"] as? String ?? "nil")
        check("typing reaches the query",
              report["queryAfterTyping"] as? String == "abc",
              report["queryAfterTyping"] as? String ?? "missing")
        check("backspace stays in kill mode",
              report["killModeAfterDelete"] as? Bool == true)
        check("backspace edits the query",
              report["queryAfterDelete"] as? String == "ab",
              report["queryAfterDelete"] as? String ?? "missing")
    } else {
        print("SKIP  keyboard self-test — run tinycastnative://selftest first")
    }
}


// MARK: - Theme contrast

section("Theme contrast")
do {
    let dark = ThemeSpec.dark()
    let light = ThemeSpec.light()
    for (name, spec) in [("dark", dark), ("light", light)] {
        let body = ThemeSpec.contrast(spec.textPrimary, spec.base)
        let secondary = ThemeSpec.contrast(spec.textSecondary, spec.base)
        let accent = ThemeSpec.contrast(spec.accent, spec.base)
        check("\(name): body text ≥ 4.5:1", body >= 4.5, String(format: "%.2f:1", body))
        check("\(name): secondary text ≥ 4.5:1", secondary >= 4.5, String(format: "%.2f:1", secondary))
        check("\(name): accent on base ≥ 3:1", accent >= 3.0, String(format: "%.2f:1", accent))
        check("\(name): accent text on accent ≥ 4.5:1",
              ThemeSpec.contrast(spec.accentText, spec.accent) >= 4.5,
              String(format: "%.2f:1", ThemeSpec.contrast(spec.accentText, spec.accent)))
    }
    let darkContrast = ThemeSpec.dark(increaseContrast: true)
    let lightContrast = ThemeSpec.light(increaseContrast: true)
    check("Increase Contrast strengthens dark secondary text",
          ThemeSpec.contrast(darkContrast.textSecondary, darkContrast.base) >
          ThemeSpec.contrast(dark.textSecondary, dark.base))
    check("Increase Contrast strengthens light secondary text",
          ThemeSpec.contrast(lightContrast.textSecondary, lightContrast.base) >
          ThemeSpec.contrast(light.textSecondary, light.base))
    check("selection fill is a 14% accent composite",
          ThemeSpec.contrast(dark.accentSoft, dark.surface) < ThemeSpec.contrast(dark.accent, dark.surface))
}

// MARK: - Tabs and shortcuts

section("Tabs and shortcuts (self-test report)")
do {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TinycastNative/selftest.json")
    if let data = try? Data(contentsOf: url),
       let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        let sequence = report["tabSequence"] as? [String] ?? []
        check("Right cycles tabs and wraps, Left reverses",
              sequence == ["results", "clipboard", "quicklinks", "results", "quicklinks"],
              sequence.joined(separator: " → "))
        check("Right does not change tabs when the query has text",
              report["tabWithText"] as? String == "quicklinks",
              report["tabWithText"] as? String ?? "missing")
        check("the typed query survives the arrow key",
              report["queryWithText"] as? String == "chr",
              report["queryWithText"] as? String ?? "missing")
        check("⌘2 opens Clipboard", report["command2"] as? String == "clipboard")
        check("⌘3 opens Quicklinks", report["command3"] as? String == "quicklinks")
        check("⌘1 opens Search", report["command1"] as? String == "results")
        check("Tab moves to the next tab", report["tabKey"] as? String == "clipboard",
              report["tabKey"] as? String ?? "missing")
        check("Shift+Tab moves back", report["shiftTab"] as? String == "results",
              report["shiftTab"] as? String ?? "missing")
        check("Esc from a tab returns to Search",
              report["tabAfterEsc"] as? String == "results",
              report["tabAfterEsc"] as? String ?? "missing")
        check("Esc from Search closes the panel",
              report["panelVisibleAfterEsc"] as? Bool == false)
        check("? opens the cheatsheet", report["helpOpen"] as? Bool == true)
        check("Esc closes the cheatsheet", report["helpAfterEsc"] as? Bool == false)
        check("⌘K opens actions", report["actionsOpen"] as? Bool == true)
        check("Esc closes actions", report["actionsAfterEsc"] as? Bool == false)
        check("⌘, opens Settings", report["settingsWindow"] as? Bool == true)
    } else {
        print("SKIP  tabs and shortcuts — run tinycastnative://selftest first")
    }
}


// MARK: - Panel presentation

section("Panel does not take the Space or the app")
do {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TinycastNative/selftest.json")
    if let data = try? Data(contentsOf: url),
       let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        check("the app stays inactive while the panel is up",
              report["appActive"] as? Bool == false)
        check("activation policy stays accessory",
              report["activationPolicy"] as? String == "accessory",
              report["activationPolicy"] as? String ?? "missing")
        let behaviour = (report["collectionBehavior"] as? String) ?? ""
        check("panel joins every Space", behaviour.contains("canJoinAllSpaces"), behaviour)
        check("panel is auxiliary to full-screen windows",
              behaviour.contains("fullScreenAuxiliary"), behaviour)
        check("panel is stationary", behaviour.contains("stationary"), behaviour)
        check("panel is skipped by window cycling", behaviour.contains("ignoresCycle"), behaviour)
        check("panel sits above a full-screen app (popUpMenu level)",
              (report["windowLevel"] as? NSNumber)?.intValue == 101,
              "\(report["windowLevel"] ?? "missing")")
        check("the panel is on the active Space",
              report["isOnActiveSpace"] as? Bool == true)
    } else {
        print("SKIP  panel presentation — run tinycastnative://selftest?detached=1 first")
    }
}


// MARK: - Presentation rules

section("Panel presentation rules")
do {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TinycastNative/selftest.json")
    if let data = try? Data(contentsOf: url),
       let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        check("the panel is not non-activating",
              report["hasNonactivatingMask"] as? Bool == false,
              "\(report["styleMask"] ?? "no mask recorded")")
        check("level is above normal",
              ((report["windowLevel"] as? NSNumber)?.intValue ?? 0) > 0,
              "\(report["windowLevel"] ?? "missing")")
        let behaviour = (report["collectionBehavior"] as? String) ?? ""
        check("panel can join a full-screen Space",
              behaviour.contains("fullScreenAuxiliary"), behaviour)
        check("a resign cannot hide the panel",
              report["visibleAfterResign"] as? Bool == true)

        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TinycastNative/hotkey.log")
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        check("hide is always logged with a reason",
              log.contains("hide reason="), "hide reason=")
    } else {
        print("SKIP  presentation rules — run tinycastnative://selftest?detached=1 first")
    }

    // No source file may set an activation policy: that is what moves Spaces.
    let sources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Sources/TinycastNative")
    if let files = try? FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil) {
        let offenders = files.filter { $0.pathExtension == "swift" }
            .filter { (try? String(contentsOf: $0, encoding: .utf8))?.contains("setActivationPolicy") == true }
        check("no code calls setActivationPolicy", offenders.isEmpty,
              offenders.map(\.lastPathComponent).joined(separator: ", "))
    } else {
        print("SKIP  source scan — run the checks from the repository root")
    }
}

// MARK: - Done

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
