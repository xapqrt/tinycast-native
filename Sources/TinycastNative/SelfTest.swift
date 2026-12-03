import AppKit
import TinycastKit

/// Drives the launcher with real key events posted to this process and records what
/// actually happened. This is how keyboard behaviour is verified without a human:
/// `CGEvent.postToPid` bypasses synthetic-focus limits while still going through the
/// normal responder chain, so a missing first responder fails here.
final class SelfTest {

    static let shared = SelfTest()
    private var report: [String: Any] = [:]

    /// Mechanism used for the last steps: CGEvent when the window server accepts it,
    /// otherwise a real NSEvent delivered through the same responder chain.
    private var mechanism = "CGEvent"

    private func post(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .combinedSessionState)
        CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)?.postToPid(getpid())
        CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)?.postToPid(getpid())
    }

    private func sendEvent(_ keyCode: CGKeyCode, _ characters: String) {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first else { return }
        for isDown in [true, false] {
            guard let event = NSEvent.keyEvent(with: isDown ? .keyDown : .keyUp,
                                               location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil,
                                               characters: characters,
                                               charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: keyCode) else { continue }
            NSApp.sendEvent(event)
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

    func run(model: AppModel, show: @escaping (LauncherTab) -> Void, finish: @escaping ([String: Any]) -> Void) {
        report = ["startedAt": ISO8601DateFormatter().string(from: Date())]

        let calculator = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calculator")
        if let calculator {
            NSWorkspace.shared.openApplication(at: calculator, configuration: NSWorkspace.OpenConfiguration())
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            show(.results)
            model.enterKillMode()
            Processes.refreshIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                self.stepFocus(model: model, hasCalculator: calculator != nil, finish: finish)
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
        report["keyWindow"] = NSApp.keyWindow?.title ?? "none"
        report["panelVisible"] = NSApp.windows.first(where: { $0 is LauncherPanel })?.isVisible ?? false
        report["rowTitles"] = model.visibleRows.prefix(20).map(\.title)

        // Down arrow must move the highlight. Try CGEvent first; if the window
        // server drops it, deliver an NSEvent through the same responder chain.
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
        // Highlight the test app explicitly, then quit it with Return.
        if hasCalculator,
           let index = model.visibleRows.firstIndex(where: { $0.title == "Calculator" }) {
            model.selected = index
            report["calculatorIndex"] = index
            report["pidBefore"] = NSWorkspace.shared.runningApplications
                .first { $0.bundleIdentifier == "com.apple.calculator" }?.processIdentifier ?? 0
            press(36, "\r")   // Return
        } else {
            report["calculatorIndex"] = -1
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            let stillRunning = NSWorkspace.shared.runningApplications
                .contains { $0.bundleIdentifier == "com.apple.calculator" }
            self.report["calculatorQuit"] = hasCalculator ? !stillRunning : "not-running-test-skipped"
            self.stepEscape(model: model, finish: finish)
        }
    }

    private func stepEscape(model: AppModel, finish: @escaping ([String: Any]) -> Void) {
        press(53, "\u{1b}")   // Esc
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self.report["queryAfterTyping"] = model.query
                self.report["killModeAfterTyping"] = model.killMode
                // Backspace must stay in kill mode and edit the query.
                self.press(51, "\u{7F}")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    self.report["queryAfterDelete"] = model.query
                    self.report["killModeAfterDelete"] = model.killMode
                    self.report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
                    finish(self.report)
                }
            }
        }
    }
}

enum SelfTestReport {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TinycastNative/selftest.json")
    }

    static func write(_ report: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: report,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url)
    }
}
