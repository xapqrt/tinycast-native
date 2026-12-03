import Foundation
import Carbon.HIToolbox

/// Preferences that survive a restart. Deliberately tiny: the hotkey and a couple of
/// limits are the only knobs v1 needs.
public struct Preferences {
    public static var shared = Preferences()
    private let defaults = UserDefaults.standard

    private enum Key {
        static let keyCode = "hotkey.keyCode"
        static let modifiers = "hotkey.modifiers"
        static let historyLimit = "history.limit"
    }

    /// Option+Space, the same chord Tinycast used.
    public var hotKeyCode: UInt32 {
        get { UInt32(defaults.object(forKey: Key.keyCode) as? Int ?? kVK_Space) }
        set { defaults.set(Int(newValue), forKey: Key.keyCode) }
    }

    public var hotKeyModifiers: UInt32 {
        get { UInt32(defaults.object(forKey: Key.modifiers) as? Int ?? optionKey) }
        set { defaults.set(Int(newValue), forKey: Key.modifiers) }
    }

    public var historyLimit: Int {
        get { defaults.object(forKey: Key.historyLimit) as? Int ?? 800 }
        set { defaults.set(newValue, forKey: Key.historyLimit) }
    }

    public var hotKeyDescription: String {
        let mods = hotKeyModifiers
        var parts = ""
        if mods & UInt32(controlKey) != 0 { parts += "⌃" }
        if mods & UInt32(optionKey) != 0 { parts += "⌥" }
        if mods & UInt32(shiftKey) != 0 { parts += "⇧" }
        if mods & UInt32(cmdKey) != 0 { parts += "⌘" }
        return parts + "Space"
    }

    // MARK: - Clipboard policy

    /// Days to keep unpinned clips; 0 keeps everything.
    public var retentionDays: Int {
        get { defaults.object(forKey: "clipboard.retentionDays") as? Int ?? 90 }
        set { defaults.set(newValue, forKey: "clipboard.retentionDays") }
    }

    public var captureEnabled: Bool {
        get { defaults.object(forKey: "clipboard.captureEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboard.captureEnabled") }
    }

    private static let defaultExclusions = [
        "com.1password.1password", "com.1password.1password7", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.dashlane.dashlane", "me.proton.pass.electron",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.lastpass.LastPass",
        "org.keepassxc.keepassxc",
    ]

    /// Bundle identifiers whose contents must never enter the history.
    public var excludedBundleIDs: [String] {
        get { (defaults.array(forKey: "clipboard.exclusions") as? [String]) ?? Self.defaultExclusions }
        set { defaults.set(newValue, forKey: "clipboard.exclusions") }
    }

    public func addExclusion(_ bundleID: String) {
        guard !bundleID.isEmpty else { return }
        var list = excludedBundleIDs
        if !list.contains(bundleID) {
            list.append(bundleID)
            defaults.set(list, forKey: "clipboard.exclusions")
        }
    }

    public func removeExclusion(_ bundleID: String) {
        let list = excludedBundleIDs.filter { $0 != bundleID }
        defaults.set(list, forKey: "clipboard.exclusions")
    }

    public var launchAtLogin: Bool {
        get { defaults.bool(forKey: "app.launchAtLogin") }
        set { defaults.set(newValue, forKey: "app.launchAtLogin") }
    }

    /// Off by default: indexing Desktop/Documents/Downloads triggers a macOS
    /// consent prompt, and the app must not ask for permissions just by launching.
    public var indexUserFolders: Bool {
        get { defaults.object(forKey: "files.indexUserFolders") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "files.indexUserFolders") }
    }

    public var supervisorEnabled: Bool {
        get { defaults.object(forKey: "app.supervisor") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "app.supervisor") }
    }

    public var rankingEnabled: Bool {
        get { defaults.object(forKey: "launcher.frecency") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "launcher.frecency") }
    }
}
