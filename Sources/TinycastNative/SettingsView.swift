import SwiftUI
import AppKit
import ServiceManagement
import TinycastKit

/// Settings state. A plain ObservableObject rather than @State: the SwiftUI macro
/// plugin is not present in a Command Line Tools-only install.
final class SettingsModel: ObservableObject {
    @Published var retention = Preferences.shared.retentionDays
    @Published var capture = Preferences.shared.captureEnabled
    @Published var exclusions = Preferences.shared.excludedBundleIDs
    @Published var launchAtLogin = Preferences.shared.launchAtLogin
    @Published var frecency = Preferences.shared.rankingEnabled
    @Published var running: [String] = []
    @Published var accessibility = WindowManager.trusted
    @Published var loginNote: String?
    @Published var indexFolders = Preferences.shared.indexUserFolders
    @Published var supervisor = Preferences.shared.supervisorEnabled
    @Published var supervisorNote: String?
    @Published var hotkeyLabel = AppServices.shared?.model.boundChord ?? Preferences.shared.hotKeyDescription
    @Published var hotkeySaved = Preferences.shared.hotKeyDescription
    @Published var hotkeyError: String?
    @Published var recording = false
    private var monitor: Any?

    init() { loadRunning() }

    func loadRunning() {
        running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { $0.bundleIdentifier }
            .sorted()
    }

    func setRetention(_ value: Int) {
        retention = value
        Preferences.shared.retentionDays = value
        if value > 0 { _ = AppServices.shared?.model.clipboardStore.prune(olderThan: value) }
        AppServices.shared?.model.reloadClips()
    }

    func setCapture(_ value: Bool) {
        capture = value
        Preferences.shared.captureEnabled = value
    }

    func exclude(_ bundleID: String) {
        guard !bundleID.isEmpty else { return }
        Preferences.shared.addExclusion(bundleID)
        exclusions = Preferences.shared.excludedBundleIDs
    }

    func removeExclusion(_ bundleID: String) {
        Preferences.shared.removeExclusion(bundleID)
        exclusions = Preferences.shared.excludedBundleIDs
    }

    func setFrecency(_ value: Bool) {
        frecency = value
        Preferences.shared.rankingEnabled = value
    }

    // MARK: - Hotkey

    func beginRecording() {
        hotkeyError = nil
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { self.cancelRecording(); return nil }
            guard let modifiers = HotKeyChord.carbonModifiers(from: event.modifierFlags) else {
                self.hotkeyError = "Hold ⌘, ⌥ or ⌃ with the key."
                return nil
            }
            self.stopMonitor()
            self.apply(code: UInt32(event.keyCode), modifiers: modifiers)
            return nil
        }
    }

    func cancelRecording() {
        stopMonitor()
        recording = false
    }

    private func stopMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }

    private func apply(code: UInt32, modifiers: UInt32) {
        let error = AppServices.shared?.model.onHotKeyChange?(code, modifiers)
        hotkeyLabel = AppServices.shared?.model.boundChord ?? "—"
        hotkeySaved = Preferences.shared.hotKeyDescription
        hotkeyError = error
    }

    func setIndexFolders(_ value: Bool) {
        indexFolders = value
        Preferences.shared.indexUserFolders = value
        if value {
            supervisorNote = "macOS will ask for access to Desktop, Documents or Downloads the first time they are read."
        }
        AppServices.shared?.model.refreshCatalog()
    }

    func setSupervisor(_ enabled: Bool) {
        do {
            if enabled {
                try Supervisor.install()
                supervisorNote = "Watchdog installed: it restarts the launcher only when the heartbeat stops."
            } else {
                Supervisor.uninstall()
                supervisorNote = "Watchdog removed."
            }
            supervisor = enabled
        } catch {
            supervisorNote = "Could not install the watchdog: \(error.localizedDescription)"
            supervisor = Preferences.shared.supervisorEnabled
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            Preferences.shared.launchAtLogin = enabled
            launchAtLogin = enabled
            loginNote = nil
        } catch {
            loginNote = "Could not change the login item: \(error.localizedDescription). Move the app to /Applications first."
            launchAtLogin = Preferences.shared.launchAtLogin
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section("Launcher") {
                    HStack {
                        Text("Global hotkey").font(.system(size: 12.5))
                        Spacer()
                        Text(model.recording ? "Press a shortcut…" : model.hotkeyLabel)
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(model.recording ? .orange : .primary)
                        Button(model.recording ? "Cancel" : "Change…") {
                            if model.recording { model.cancelRecording() } else { model.beginRecording() }
                        }
                    }
                    if let error = model.hotkeyError {
                        Text(error).font(.system(size: 11)).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if model.hotkeySaved != model.hotkeyLabel {
                        Text("Saved for the next launch: \(model.hotkeySaved).").font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Text("Applies immediately. If the chord is taken, the previous one stays bound.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Toggle("Rank by what you open most", isOn: Binding(
                        get: { model.frecency }, set: { model.setFrecency($0) }))
                    Toggle("Launch at login", isOn: Binding(
                        get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    if let note = model.loginNote {
                        Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }

                section("Files") {
                    Toggle("Index Desktop, Documents and Downloads", isOn: Binding(
                        get: { model.indexFolders }, set: { model.setIndexFolders($0) }))
                    Text("Off by default: reading those folders makes macOS ask for consent. Apps are always indexed.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section("Supervision") {
                    Toggle("Restart automatically if the launcher hangs", isOn: Binding(
                        get: { model.supervisor }, set: { model.setSupervisor($0) }))
                    Text("Installs a LaunchAgent that checks a heartbeat every 15 s and restarts the app after 30 s without one. It logs each restart and will not restart twice within 60 s.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let note = model.supervisorNote {
                        Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }

                section("Clipboard") {
                    Toggle("Record clipboard history", isOn: Binding(
                        get: { model.capture }, set: { model.setCapture($0) }))
                    Picker("Keep unpinned clips", selection: Binding(
                        get: { model.retention }, set: { model.setRetention($0) })) {
                        Text("Forever").tag(0)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("1 year").tag(365)
                    }
                    .pickerStyle(.menu)
                    Text("Password managers are excluded by default, and secure input is never recorded.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section("Never record from") {
                    if model.exclusions.isEmpty {
                        Text("No exclusions").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    ForEach(model.exclusions, id: \.self) { bundle in
                        HStack {
                            Text(bundle).font(.system(size: 11.5, design: .monospaced))
                            Spacer()
                            Button("Remove") { model.removeExclusion(bundle) }.buttonStyle(.link)
                        }
                    }
                    HStack {
                        Picker("Exclude running app", selection: Binding(
                            get: { "" }, set: { model.exclude($0) })) {
                            Text("Choose…").tag("")
                            ForEach(model.running, id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.menu)
                        Button("Refresh") { model.loadRunning() }.buttonStyle(.link)
                    }
                }

                section("Permissions") {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: model.accessibility ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(model.accessibility ? .green : .orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.accessibility ? "Accessibility granted" : "Accessibility not granted")
                                .font(.system(size: 12, weight: .medium))
                            Text("Needed only for window management and pasting a snippet. Search, clipboard, commands and quicklinks all work without it.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("Open Settings") {
                            WindowManager.openAccessibilitySettings()
                            model.accessibility = WindowManager.trusted
                        }
                    }
                    Text("Automation permission is requested the first time you run Restart, Shut Down or Toggle Dark Mode.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                section("Snippets") {
                    Text("Run “New Snippet”, or find one by name. ⏎ pastes it into the front app; {{date}}, {{time}} and {{clipboard}} are filled in first.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("Tinycast Native 1.0 — replaces Tinycast. Its data was copied, never modified.")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 560, height: 620)
        .onAppear {
            model.loadRunning()
            model.accessibility = WindowManager.trusted
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) { content() }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 12.5))
            Spacer()
            Text(value).font(.system(size: 12.5, weight: .semibold, design: .monospaced))
        }
    }
}

/// A tiny service locator so the settings window can reach the live model without
/// threading it through every view.
final class AppServices {
    static var shared: AppServices?
    let model: AppModel
    init(model: AppModel) { self.model = model }
}
