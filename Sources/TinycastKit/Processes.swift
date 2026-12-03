import Foundation
import AppKit
import CoreGraphics

public struct AppProcess: Identifiable, Equatable {
    public let pid: pid_t
    public let name: String
    public let bundleID: String?
    public let cpu: Double
    public let rssMB: Double
    public var id: pid_t { pid }

    public init(pid: pid_t, name: String, bundleID: String?, cpu: Double, rssMB: Double) {
        self.pid = pid; self.name = name; self.bundleID = bundleID
        self.cpu = cpu; self.rssMB = rssMB
    }
}

// MARK: - Running processes

public enum Processes {

    /// Never listed, even if macOS reports them as regular apps.
    public static let excludedBundleIDs: Set<String> = [
        "com.apple.finder", "com.apple.dock", "com.apple.SystemUIServer",
        "com.apple.loginwindow", "com.apple.controlcenter",
        "com.apple.notificationcenterui", "com.apple.WindowManager",
        "com.apple.windowserver", "com.apple.CoreServicesUIAgent",
    ]

    private static var cache: [AppProcess] = []
    private static var lastRefresh = Date.distantPast
    private static var refreshing = false
    private static let queue = DispatchQueue(label: "com.xapqrt.tinycastnative.processes")

    public static func snapshot() -> [AppProcess] { cache }

    public static func refreshIfNeeded() {
        guard Date().timeIntervalSince(lastRefresh) > 3, !refreshing else { return }
        refreshing = true
        queue.async {
            let list = measure()
            DispatchQueue.main.async {
                cache = list
                lastRefresh = Date()
                refreshing = false
            }
        }
    }

    /// The only place the list is decided. Excludes this launcher, Finder and the
    /// window server, anything under /System/Library or /usr/libexec, other users'
    /// processes, and every app that is not user-facing (.regular or .accessory).
    public static func isAllowed(_ app: NSRunningApplication) -> Bool {
        guard let bundle = app.bundleURL else { return false }
        let path = bundle.resolvingSymlinksInPath().path
        let banned = ["/System/Library/", "/System/Cryptexes/App/System/Library/",
                      "/Library/Apple/System/Library/", "/usr/libexec/"]
        if banned.contains(where: { path.hasPrefix($0) }) { return false }
        if path.lowercased().contains(".xpc") { return false }
        // XPC/helper bundles live inside another app (…/Foo.app/Contents/…); they are
        // not something a person launches or quits on purpose.
        if path.contains(".app/Contents/") { return false }
        guard app.activationPolicy == .regular || app.activationPolicy == .accessory else { return false }
        guard let bundleID = app.bundleIdentifier,
              !excludedBundleIDs.contains(bundleID),
              bundleID != Bundle.main.bundleIdentifier else { return false }
        return owner(of: app.processIdentifier) == getuid()
    }

    private static func owner(of pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let copied = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return copied == size ? info.pbi_uid : nil
    }

    private static func measure() -> [AppProcess] {
        let apps = NSWorkspace.shared.runningApplications.filter(isAllowed)
        guard !apps.isEmpty else { return [] }

        let result = Shell.run("/bin/ps", ["-axo", "pid=,pcpu=,rss=,comm="])
        var stats: [pid_t: (Double, Double)] = [:]
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 3, let pid = pid_t(parts[0]), let cpu = Double(parts[1]),
                  let rssKB = Double(parts[2]) else { continue }
            stats[pid] = (cpu, rssKB / 1024)
        }
        return apps.map { app in
            let pid = app.processIdentifier
            let (cpu, rss) = stats[pid] ?? (0, 0)
            return AppProcess(pid: pid,
                              name: app.localizedName ?? app.bundleIdentifier ?? "App",
                              bundleID: app.bundleIdentifier,
                              cpu: cpu, rssMB: rss)
        }
        .sorted { $0.rssMB > $1.rssMB }
    }

    /// Graceful first, then verify. Never reports a quit that did not happen.
    public static func terminate(_ process: AppProcess, force: Bool, completion: @escaping (Bool, String) -> Void) {
        guard let app = NSRunningApplication(processIdentifier: process.pid) else {
            completion(true, "\(process.name) was already closed")
            return
        }
        if process.bundleID == Bundle.main.bundleIdentifier {
            completion(false, "Refusing to quit the launcher from inside itself")
            return
        }
        _ = force ? app.forceTerminate() : app.terminate()

        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(force ? 2.0 : 3.0)
            while Date() < deadline {
                if app.isTerminated { break }
                usleep(100_000)
            }
            let gone = app.isTerminated
            DispatchQueue.main.async {
                completion(gone, gone ? "\(process.name) quit"
                                      : "\(process.name) is still running — use Force Quit")
            }
        }
    }

    /// Does the app currently own a visible window? Used only to ask before a
    /// force quit, never to read window contents.
    public static func hasVisibleWindow(pid: pid_t) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int ?? 0) == 0 }
    }
}

// MARK: - Supervisor

/// Opt-in watchdog. The heartbeat is written from the main run loop, so a hard
/// hang stops it; the LaunchAgent then restarts the app. It uses a lock directory
/// and a cooldown so it cannot fork-bomb.
public enum Supervisor {
    public static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TinycastNative", isDirectory: true)
    }
    public static var heartbeatURL: URL { supportDir.appendingPathComponent("heartbeat") }
    public static var pidURL: URL { supportDir.appendingPathComponent("app.pid") }
    public static var scriptURL: URL { supportDir.appendingPathComponent("supervisor.sh") }
    public static var lockURL: URL { supportDir.appendingPathComponent("supervisor.lock", isDirectory: true) }
    public static var logURL: URL { supportDir.appendingPathComponent("supervisor.log") }
    public static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.xapqrt.tinycastnative.supervisor.plist")
    }

    public static func beat() {
        let stamp = String(Date().timeIntervalSince1970)
        try? stamp.write(to: heartbeatURL, atomically: true, encoding: .utf8)
        try? String(getpid()).write(to: pidURL, atomically: true, encoding: .utf8)
    }

    public static func install() throws {
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let bundle = Bundle.main.bundlePath
        let script = """
        #!/bin/sh
        # Restarts Tinycast Native only when its main loop has stopped beating.
        # Owned by the app; never touches Tinycast's own watchdog.
        SUP="$HOME/Library/Application Support/TinycastNative"
        HB="$SUP/heartbeat"; PIDF="$SUP/app.pid"; LOG="$SUP/supervisor.log"; LOCK="$SUP/supervisor.lock"
        [ -f "$HB" ] || exit 0
        now=$(date +%s)
        last=$(cut -d. -f1 "$HB" 2>/dev/null | head -1)
        [ -n "$last" ] || exit 0
        age=$((now - last))
        [ "$age" -lt 30 ] && exit 0
        if [ -f "$LOG" ]; then
          previous=$(tail -1 "$LOG" | cut -d' ' -f1)
          case "$previous" in
            ''|*[!0-9]*) previous=0 ;;
          esac
          [ $((now - previous)) -lt 60 ] && exit 0
        fi
        mkdir "$LOCK" 2>/dev/null || exit 0
        trap 'rm -rf "$LOCK"' EXIT
        pid=$(cat "$PIDF" 2>/dev/null)
        echo "$now restart pid=${pid:-none} reason=heartbeat-stale-${age}s" >> "$LOG"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
          kill -TERM "$pid" 2>/dev/null
          i=0; while [ $i -lt 20 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i+1)); done
          kill -KILL "$pid" 2>/dev/null
        fi
        open -g "\(bundle)"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>com.xapqrt.tinycastnative.supervisor</string>
          <key>ProgramArguments</key><array><string>\(scriptURL.path)</string></array>
          <key>StartInterval</key><integer>15</integer>
          <key>RunAtLoad</key><false/>
          <key>StandardErrorPath</key><string>\(logURL.path).err</string>
          <key>StandardOutPath</key><string>\(logURL.path).out</string>
        </dict></plist>
        """
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try plist.write(to: plistURL, atomically: true, encoding: .utf8)
        Shell.run("/bin/launchctl", ["unload", plistURL.path])
        let loaded = Shell.run("/bin/launchctl", ["load", plistURL.path])
        guard loaded.status == 0 else { throw NSError(domain: "Supervisor", code: Int(loaded.status),
                                                      userInfo: [NSLocalizedDescriptionKey: loaded.output]) }
        Preferences.shared.supervisorEnabled = true
    }

    public static func uninstall() {
        Shell.run("/bin/launchctl", ["unload", plistURL.path])
        try? FileManager.default.removeItem(at: plistURL)
        try? FileManager.default.removeItem(at: scriptURL)
        Preferences.shared.supervisorEnabled = false
    }

    public static var installed: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }
}

// MARK: - Shell

public enum Shell {
    public struct Result { public let status: Int32; public let output: String }

    @discardableResult
    public static func run(_ path: String, _ arguments: [String], timeout: TimeInterval = 8) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return Result(status: -1, output: error.localizedDescription) }

        // Drain while it runs: a child that fills the 64 KB pipe buffer blocks on
        // write and never exits, which is how a 30 ms `ps` became an 8 s stall.
        var data = Data()
        let reader = pipe.fileHandleForReading
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            data = reader.readDataToEndOfFile()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning {
            process.terminate()
            _ = group.wait(timeout: .now() + 1)
            return Result(status: -2, output: "Timed out after \(Int(timeout))s")
        }
        _ = group.wait(timeout: .now() + 1)
        return Result(status: process.terminationStatus,
                      output: String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }
}

