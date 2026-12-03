import AppKit
import ApplicationServices
import Carbon.HIToolbox
import TinycastKit

/// One runnable thing. Everything in the launcher is a Command — the list is data,
/// never a switch over identifiers in the UI.
protocol Command {
    var id: String { get }
    var title: String { get }
    var subtitle: String { get }
    var keywords: [String] { get }
    var symbol: String { get }
    func run() -> CommandResult
}

enum CommandResult {
    case done
    case hide
    case error(String)
    case paste(String)
    case replaceQuery(String)
    case openActions
}

/// A command built from a closure, so registration stays declarative.
struct ClosureCommand: Command {
    let id: String
    let title: String
    let subtitle: String
    let keywords: [String]
    let symbol: String
    let action: () -> CommandResult

    func run() -> CommandResult { action() }
}

// MARK: - Windows (Accessibility)

enum WindowAction: String, CaseIterable {
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeft, topRight, bottomLeft, bottomRight
    case maximise, centre, nextDisplay

    var title: String {
        switch self {
        case .leftHalf: return "Window: Left Half"
        case .rightHalf: return "Window: Right Half"
        case .topHalf: return "Window: Top Half"
        case .bottomHalf: return "Window: Bottom Half"
        case .topLeft: return "Window: Top Left Quarter"
        case .topRight: return "Window: Top Right Quarter"
        case .bottomLeft: return "Window: Bottom Left Quarter"
        case .bottomRight: return "Window: Bottom Right Quarter"
        case .maximise: return "Window: Maximise"
        case .centre: return "Window: Centre"
        case .nextDisplay: return "Window: Next Display"
        }
    }
}

enum WindowManager {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    /// Applies a frame to the focused window of the frontmost app. Frames are given
    /// in Cocoa coordinates and converted to the Accessibility top-left origin.
    static func apply(_ action: WindowAction) -> CommandResult {
        guard trusted else {
            return .error("Window control needs Accessibility permission — System Settings → Privacy & Security → Accessibility. Use “Open Accessibility Settings”.")
        }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return .error("No frontmost app")
        }
        let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
        var windowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowValue) == .success,
              let window = windowValue else {
            return .error("\(frontApp.localizedName ?? "That app") has no focused window")
        }
        let axWindow = window as! AXUIElement

        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &positionValue)
        AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeValue)
        var currentOrigin = CGPoint.zero
        var currentSize = CGSize.zero
        if let positionValue { AXValueGetValue(positionValue as! AXValue, .cgPoint, &currentOrigin) }
        if let sizeValue { AXValueGetValue(sizeValue as! AXValue, .cgSize, &currentSize) }

        let screen = NSScreen.screens.first {
            NSRect(origin: currentOrigin, size: currentSize).intersects(
                NSRect(x: $0.frame.origin.x, y: CGFloat(($0.frame.height)), width: 1, height: 1))
        } ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let mid = NSPoint(x: visible.midX, y: visible.midY)
        let halfW = visible.width / 2, halfH = visible.height / 2

        var frame: NSRect
        switch action {
        case .leftHalf: frame = NSRect(x: visible.minX, y: visible.minY, width: halfW, height: visible.height)
        case .rightHalf: frame = NSRect(x: visible.midX, y: visible.minY, width: halfW, height: visible.height)
        case .topHalf: frame = NSRect(x: visible.minX, y: mid.y, width: visible.width, height: halfH)
        case .bottomHalf: frame = NSRect(x: visible.minX, y: visible.minY, width: visible.width, height: halfH)
        case .topLeft: frame = NSRect(x: visible.minX, y: mid.y, width: halfW, height: halfH)
        case .topRight: frame = NSRect(x: visible.midX, y: mid.y, width: halfW, height: halfH)
        case .bottomLeft: frame = NSRect(x: visible.minX, y: visible.minY, width: halfW, height: halfH)
        case .bottomRight: frame = NSRect(x: visible.midX, y: visible.minY, width: halfW, height: halfH)
        case .maximise: frame = visible
        case .centre:
            let w = min(currentSize.width, visible.width), h = min(currentSize.height, visible.height)
            frame = NSRect(x: mid.x - w / 2, y: mid.y - h / 2, width: w, height: h)
        case .nextDisplay:
            let screens = NSScreen.screens
            guard screens.count > 1, let index = screens.firstIndex(of: screen) else {
                return .error("Only one display is connected")
            }
            let next = screens[(index + 1) % screens.count].visibleFrame
            frame = NSRect(x: next.minX + 40, y: next.minY + 40,
                           width: min(currentSize.width, next.width - 80),
                           height: min(currentSize.height, next.height - 80))
        }

        let screenHeight = screen.frame.height
        let flipped = NSRect(x: frame.minX, y: screenHeight - frame.maxY, width: frame.width, height: frame.height)
        var point = CGPoint(x: flipped.minX, y: flipped.minY)
        var size = CGSize(width: flipped.width, height: flipped.height)
        AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &point)!)
        AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        return .done
    }
}

// MARK: - Paste

enum Pastem {
    /// Types ⌘V into whichever app is frontmost, after this panel has hidden.
    static func paste(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        guard AXIsProcessTrusted() else { return false }
        // Give the panel time to resign and the previous app a moment to focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            let source = CGEventSource(stateID: .combinedSessionState)
            let down = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
            down?.flags = .maskCommand
            up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
        return true
    }
}

// MARK: - Registry

extension AppModel {

    /// Static and dynamic commands for the current state. Cheap enough to rebuild
    /// on every query change (a few dozen entries), so nothing goes stale.
    func buildCommands() -> [any Command] {
        var commands: [any Command] = []

        // System
        commands.append(ClosureCommand(id: "sys.sleep", title: "Sleep", subtitle: "System",
                                       keywords: ["sleep", "suspend"], symbol: "moon") {
            Shell.run("/usr/bin/pmset", ["sleepnow"]); return .hide
        })
        commands.append(ClosureCommand(id: "sys.lock", title: "Lock Screen", subtitle: "System",
                                       keywords: ["lock", "screen"], symbol: "lock") {
            Shell.run("/usr/bin/pmset", ["displaysleepnow"]); return .hide
        })
        commands.append(ClosureCommand(id: "sys.darkmode", title: "Toggle Dark Mode", subtitle: "System",
                                       keywords: ["dark", "appearance", "theme"], symbol: "circle.lefthalf.filled") {
            let script = "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"
            var error: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&error)
            if let error { return .error("Dark mode needs Automation permission for System Events: \(error[NSAppleScript.errorMessage] ?? "")") }
            return .done
        })
        commands.append(ClosureCommand(id: "sys.hidden", title: "Toggle Hidden Files", subtitle: "Finder",
                                       keywords: ["hidden", "files", "invisible"], symbol: "eye.slash") {
            let current = UserDefaults.standard.bool(forKey: "AppleShowAllFiles")
            Shell.run("/usr/bin/defaults", ["write", "com.apple.finder", "AppleShowAllFiles", "-bool", current ? "false" : "true"])
            Shell.run("/usr/bin/killall", ["Finder"])
            return .done
        })
        commands.append(ClosureCommand(id: "sys.dns", title: "Flush DNS Cache", subtitle: "System",
                                       keywords: ["dns", "flush", "cache"], symbol: "network") {
            let result = Shell.run("/usr/bin/dscacheutil", ["-flushcache"])
            if result.status == 0 { return .done }
            return .error(result.output.isEmpty ? "dscacheutil failed" : result.output)
        })
        commands.append(ClosureCommand(id: "sys.emptytash", title: "Empty Trash", subtitle: "Needs confirmation",
                                       keywords: ["trash", "empty", "delete"], symbol: "trash") {
            return self.emptyTrashWithConfirmation()
        })
        commands.append(ClosureCommand(id: "sys.restart", title: "Restart", subtitle: "Needs confirmation",
                                       keywords: ["restart", "reboot"], symbol: "restart") {
            self.confirmAndRun(title: "Restart this Mac?",
                               message: "Every app will be asked to quit. Unsaved work in other apps is at risk.",
                               script: "tell application \"System Events\" to restart")
        })
        commands.append(ClosureCommand(id: "sys.shutdown", title: "Shut Down", subtitle: "Needs confirmation",
                                       keywords: ["shutdown", "power", "off"], symbol: "power") {
            self.confirmAndRun(title: "Shut down this Mac?",
                               message: "Every app will be asked to quit. Unsaved work in other apps is at risk.",
                               script: "tell application \"System Events\" to shut down")
        })
        commands.append(ClosureCommand(id: "sys.axsettings", title: "Open Accessibility Settings", subtitle: "Permission",
                                       keywords: ["accessibility", "permission", "settings"], symbol: "hand.raised") {
            WindowManager.openAccessibilitySettings(); return .hide
        })

        // Window management
        for action in WindowAction.allCases {
            commands.append(ClosureCommand(id: "win.\(action.rawValue)", title: action.title, subtitle: "Window",
                                           keywords: ["window", "move", "resize"] + action.rawValue.split(separator: " ").map(String.init),
                                           symbol: "rectangle.split.2x1") {
                WindowManager.apply(action)
            })
        }

        // Kill mode entry point; typing "kill" goes straight to the live list.
        Processes.refreshIfNeeded()
        commands.append(ClosureCommand(id: "app.kill", title: "Kill an App",
                                       subtitle: "Running apps by memory · ⏎ quits · ⇧⏎ forces",
                                       keywords: ["kill", "quit", "force", "running", "apps"],
                                       symbol: "bolt.slash") {
            self.enterKillMode()
            return .done
        })

        commands.append(ClosureCommand(id: "app.restart", title: "Restart Launcher",
                                       subtitle: "Replaces this process; survives a busy main thread",
                                       keywords: ["restart", "relaunch", "reload"],
                                       symbol: "arrow.clockwise") {
            self.restartLauncher()
            return .done
        })

        // Snippets
        for snippet in localStore.snippets() {
            commands.append(ClosureCommand(id: "snip.\(snippet.id)", title: snippet.name,
                                           subtitle: "Snippet · ⏎ pastes into the front app",
                                           keywords: ["snippet", "paste"] + snippet.name.lowercased().split(separator: " ").map(String.init),
                                           symbol: "text.badge.plus") {
                let text = SnippetTemplate.expand(snippet.body,
                                                  clipboard: NSPasteboard.general.string(forType: .string))
                return .paste(text)
            })
        }

        // App-level
        commands.append(ClosureCommand(id: "app.settings", title: "Settings", subtitle: "Tinycast Native",
                                       keywords: ["settings", "preferences"], symbol: "gearshape") {
            self.onOpenSettings?()
            return .hide
        })
        commands.append(ClosureCommand(id: "app.newSnippet", title: "New Snippet", subtitle: "Saved text with placeholders",
                                       keywords: ["new", "snippet", "create"], symbol: "plus.square") {
            self.onNewSnippet?()
            return .hide
        })
        commands.append(ClosureCommand(id: "app.newQuicklink", title: "New Quicklink", subtitle: "Saved URL or path",
                                       keywords: ["new", "quicklink", "url"], symbol: "link.badge.plus") {
            self.onAddQuicklink?()
            return .hide
        })
        commands.append(ClosureCommand(id: "app.web", title: "Search the Web",
                                       subtitle: "DuckDuckGo fallback", keywords: ["web", "search", "google"],
                                       symbol: "globe") {
            self.searchWeb(self.query)
            return .hide
        })
        commands.append(ClosureCommand(id: "app.quit", title: "Quit Tinycast Native", subtitle: "App",
                                       keywords: ["quit", "exit"], symbol: "power") {
            NSApp.terminate(nil); return .done
        })
        return commands
    }

    func confirmAndRun(title: String, message: String, script: String) -> CommandResult {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .done }
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error {
            return .error("macOS refused: \(error[NSAppleScript.errorMessage] ?? "unknown"). Automation permission may be needed.")
        }
        return .hide
    }

    func emptyTrashWithConfirmation() -> CommandResult {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        let items = (try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? []
        guard !items.isEmpty else { return .error("The Trash is already empty") }

        let alert = NSAlert()
        alert.messageText = "Empty the Trash?"
        alert.informativeText = "\(items.count) item\(items.count == 1 ? "" : "s") will be deleted permanently. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Empty Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .done }

        var failed = 0
        for item in items {
            do { try FileManager.default.removeItem(at: item) } catch { failed += 1 }
        }
        return failed == 0 ? .done : .error("\(failed) item(s) could not be removed")
    }

    func searchWeb(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://duckduckgo.com/?q=\(encoded)") else { return }
        NSWorkspace.shared.open(url)
    }
}
