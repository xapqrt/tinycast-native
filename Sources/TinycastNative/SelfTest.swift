import AppKit
import TinycastKit

/// Drives the launcher with key events and records what actually happened. This is
/// how keyboard behaviour is verified without a human: the app posts events to
/// itself, so a missing responder or a dead binding fails here.
final class SelfTest {

    static let shared = SelfTest()
    private var report: [String: Any] = [:]
    private var mechanism = "CGEvent"
    private var showLauncher: ((LauncherTab) -> Void)?
    private var tabLog: [String] = []

    // MARK: - Events

    private func post(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .combinedSessionState)
        CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)?.postToPid(getpid())
        CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)?.postToPid(getpid())
    }

    private func sendEvent(_ keyCode: CGKeyCode, _ characters: String,
                           flags: NSEvent.ModifierFlags = []) {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first else { return }
        for isDown in [true, false] {
            guard let event = NSEvent.keyEvent(with: isDown ? .keyDown : .keyUp,
                                               location: .zero, modifierFlags: flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil,
                                               characters: characters,
                                               charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: keyCode) else { continue }
            // postEvent enqueues it like a hardware key, so local monitors see it.
            NSApp.postEvent(event, atStart: false)
        }
    }

    private func press(_ keyCode: CGKeyCode, _ characters: String) {
        if mechanism == "CGEvent" { post(keyCode) } else { sendEvent(keyCode, characters) }
    }

    private func type(_ text: String) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        var characters = Array(text.utf16)
        down?.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: &characters)
        down?.postToPid(getpid())
        CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)?.postToPid(getpid())
    }

    /// Command shortcuts go through the same handler the live monitor uses.
    @discardableResult
    private func shortcut(_ key: String) -> Bool {
        guard let delegate = NSApp.delegate as? AppDelegate,
              let window = NSApp.keyWindow ?? NSApp.windows.first,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                           modifierFlags: [.command], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: key, charactersIgnoringModifiers: key,
                                           isARepeat: false, keyCode: 0) else { return false }
        return delegate.handleShortcut(event)
    }

    private func run(_ steps: [() -> Void], gap: TimeInterval = 0.28, done: @escaping () -> Void) {
        guard !steps.isEmpty else { return done() }
        var rest = steps
        let step = rest.removeFirst()
        step()
        DispatchQueue.main.asyncAfter(deadline: .now() + gap) {
            self.run(rest, gap: gap, done: done)
        }
    }

    // MARK: - Sequence

    func run(model: AppModel, show: @escaping (LauncherTab) -> Void, finish: @escaping ([String: Any]) -> Void) {
        report = ["startedAt": ISO8601DateFormatter().string(from: Date())]
        showLauncher = show

        let calculator = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calculator")
        if let calculator {
            NSWorkspace.shared.openApplication(at: calculator, configuration: NSWorkspace.OpenConfiguration())
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            show(.results)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if let delegate = NSApp.delegate as? AppDelegate {
                    let diagnostics = delegate.focusDiagnostics()
                    self.report["focusDiagnostics"] = diagnostics
                    self.report.merge(diagnostics) { _, new in new }
                }
            }
            model.enterKillMode()
            Processes.refreshIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                Processes.refreshIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.stepFocus(model: model, hasCalculator: calculator != nil, finish: finish)
                }
            }
        }
    }

    private func stepFocus(model: AppModel, hasCalculator: Bool, finish: @escaping ([String: Any]) -> Void) {
        report["killModeOpen"] = model.killMode
        report["rows"] = model.visibleRows.count
        report["focusInKillMode"] = SearchFocus.shared.responderDescription
        report["focusIsField"] = SearchFocus.shared.isFocused
        report["selectedBefore"] = model.selected
        report["appActive"] = NSApp.isActive
        report["rowTitles"] = model.visibleRows.prefix(20).map(\.title)
        if let delegate = NSApp.delegate as? AppDelegate {
            report["visibleAfterResign"] = delegate.simulateResignForTest()
        }

        let before = model.selected
        post(125)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if model.selected == before {
                self.mechanism = "NSEvent fallback"
                self.sendEvent(125, "\u{F701}")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.report["mechanism"] = self.mechanism
                self.report["selectedAfterDown"] = model.selected
                self.stepQuit(model: model, hasCalculator: hasCalculator, finish: finish)
            }
        }
    }

    private func stepQuit(model: AppModel, hasCalculator: Bool, finish: @escaping ([String: Any]) -> Void) {
        if hasCalculator,
           let index = model.visibleRows.firstIndex(where: { $0.title == "Calculator" }) {
            model.selected = index
            report["calculatorIndex"] = index
            press(36, "\r")
        } else {
            report["calculatorIndex"] = -1
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            let stillRunning = NSWorkspace.shared.runningApplications
                .contains { $0.bundleIdentifier == "com.apple.calculator" }
            self.report["calculatorQuit"] = hasCalculator ? !stillRunning : "skipped"
            self.stepEscape(model: model, finish: finish)
        }
    }

    private func stepEscape(model: AppModel, finish: @escaping ([String: Any]) -> Void) {
        press(53, "\u{1b}")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.report["killModeAfterEsc"] = model.killMode
            self.report["focusAfterEsc"] = SearchFocus.shared.responderDescription
            self.stepTyping(model: model, finish: finish)
        }
    }

    private func stepTyping(model: AppModel, finish: @escaping ([String: Any]) -> Void) {
        model.enterKillMode()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if self.mechanism == "CGEvent" { self.type("abc") } else {
                self.sendEvent(0, "a"); self.sendEvent(11, "b"); self.sendEvent(8, "c")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.report["queryAfterTyping"] = model.query
                self.press(51, "\u{7F}")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    self.report["queryAfterDelete"] = model.query
                    self.report["killModeAfterDelete"] = model.killMode
                    self.stepTabs(model: model, finish: finish)
                }
            }
        }
    }

    private func stepTabs(model: AppModel, finish: @escaping ([String: Any]) -> Void) {
        tabLog = []
        let steps: [() -> Void] = [
            { self.report["mechanism"] = self.mechanism
              model.showHelp = false
              if model.killMode { model.exitKillMode() }
              model.query = ""
              model.tab = .results
              self.tabLog.append(model.tab.rawValue) },
            { self.press(124, "\u{F703}") },
            { self.tabLog.append(model.tab.rawValue) },
            { self.press(124, "\u{F703}") },
            { self.tabLog.append(model.tab.rawValue) },
            { self.press(124, "\u{F703}") },
            { self.tabLog.append(model.tab.rawValue) },
            { self.press(123, "\u{F702}") },
            { self.tabLog.append(model.tab.rawValue)
              self.report["tabSequence"] = self.tabLog },
            { model.query = "chr" },
            { self.press(124, "\u{F703}") },
            { self.report["tabWithText"] = model.tab.rawValue
              self.report["queryWithText"] = model.query },
            { model.query = "" },
            { _ = self.shortcut("2"); self.report["command2"] = model.tab.rawValue },
            { _ = self.shortcut("3") },
            { self.report["command3"] = model.tab.rawValue },
            { _ = self.shortcut("1") },
            { self.report["command1"] = model.tab.rawValue },
            { self.press(48, "\t") },
            { self.report["tabKey"] = model.tab.rawValue },
            { self.sendEvent(48, "\u{19}") },
            { self.report["shiftTab"] = model.tab.rawValue },
            { model.tab = .clipboard },
            { self.press(53, "\u{1b}") },
            { self.report["tabAfterEsc"] = model.tab.rawValue },
            { self.press(53, "\u{1b}") },
            { self.report["panelVisibleAfterEsc"] =
                NSApp.windows.contains { $0 is LauncherPanel && $0.isVisible } },
            { self.showLauncher?(.results) },
            { self.report["appActiveDuringTest"] = NSApp.isActive },
            { _ = self.shortcut("?") },
            { self.report["helpOpen"] = model.showHelp },
            { self.press(53, "\u{1b}") },
            { self.report["helpAfterEsc"] = model.showHelp },
            { _ = self.shortcut("k") },
            { self.report["actionsOpen"] = model.actionsOpen },
            { self.press(53, "\u{1b}") },
            { self.report["actionsAfterEsc"] = model.actionsOpen },
            { _ = self.shortcut(",") },
            { self.report["settingsWindow"] = NSApp.windows.contains {
                $0.title == "Tinycast Native Settings" && $0.isVisible } },
            { NSApp.windows.first { $0.title == "Tinycast Native Settings" }?.close() },
        ]
        run(steps) {
            self.report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
            finish(self.report)
        }
    }
}

enum SelfTestReport {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TinycastNative/selftest.json")
    }

    @discardableResult
    static func write(_ report: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(report) else { return "report is not valid JSON" }
        do {
            let data = try JSONSerialization.data(withJSONObject: report,
                                                  options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url)
            return nil
        } catch {
            return "write failed: \(error.localizedDescription) → \(url.path)"
        }
    }
}
