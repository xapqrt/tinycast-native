import Foundation

/// Installed apps and a shallow slice of the user's files, kept in memory.
/// Scanning happens off the main thread; search is a pure function over the arrays.
public final class AppCatalog {

    public private(set) var apps: [SearchEntry] = []
    public private(set) var files: [SearchEntry] = []
    public private(set) var quicklinks: [SearchEntry] = []

    public var ranking: [String: Double] = [:]

    private let quicklinkStore: QuicklinkStore?
    private static let appRoots = [
        "/Applications",
        "/System/Applications",
        "/System/Applications/Utilities",
        "/System/Library/CoreServices",
        "/System/Cryptexes/App/System/Applications",
    ]
    private static let fileRoots = ["Desktop", "Documents", "Downloads"]

    public init(quicklinkStore: QuicklinkStore?) {
        self.quicklinkStore = quicklinkStore
    }

    // MARK: - Loading

    public func loadRanking(from url: URL) {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return }
        var out: [String: Double] = [:]
        for (bundle, value) in object {
            out[bundle] = (value["anchor"] as? Double) ?? (value["openedAt"] as? Double) ?? 0
        }
        ranking = out
    }

    public func recordOpen(bundleID: String?, at url: URL) {
        if let bundleID {
            ranking[bundleID] = Date().timeIntervalSince1970
        }
        persistRanking(to: url)
    }

    private func persistRanking(to url: URL) {
        let object = ranking.mapValues { ["anchor": $0] }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        try? data.write(to: url)
    }

    public func reloadApps() {
        let fm = FileManager.default
        var found: [SearchEntry] = []
        var seen = Set<String>()

        // Some system bundles carry an invisible formatting character as their
        // display name (U+200E on the MediaRemote services), which trimmed to ""
        // only after rendering as a blank row.
        func cleaned(_ text: String) -> String {
            let filtered = text.unicodeScalars.filter { scalar in
                let category = scalar.properties.generalCategory
                return category != .format && category != .control && category != .surrogate
            }
            return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func consider(_ item: URL) {
            // System apps are symlinks into a cryptex; the display path stays the
            // friendly one, the bundle is read through the resolved path.
            let resolved = item.resolvingSymlinksInPath()
            guard resolved.pathExtension.lowercased() == "app",
                  let bundle = Bundle(url: resolved),
                  let bundleID = bundle.bundleIdentifier,
                  !seen.contains(bundleID) else { return }
            seen.insert(bundleID)
            let declared = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            let declaredName = cleaned(declared ?? "")
            let fileName = cleaned(item.deletingPathExtension().lastPathComponent)
            let name = declaredName.isEmpty ? fileName : declaredName
            guard !name.isEmpty else { return }
            found.append(SearchEntry(id: bundleID, title: name, subtitle: "Application",
                                     kind: .application, target: .application(item), bundleID: bundleID))
        }

        func children(of directory: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                         options: [.skipsHiddenFiles])) ?? []
        }

        for root in Self.appRoots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            for item in children(of: rootURL) {
                if item.pathExtension.lowercased() == "app" {
                    consider(item)
                    continue
                }
                // one level of grouping folders, e.g. /Applications/Utilities
                let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDirectory {
                    for sub in children(of: item) where sub.pathExtension.lowercased() == "app" {
                        consider(sub)
                    }
                }
            }
        }

        let ranking = self.ranking
        found.sort { a, b in
            let ra = ranking[a.bundleID ?? ""] ?? 0
            let rb = ranking[b.bundleID ?? ""] ?? 0
            if ra != rb { return ra > rb }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        apps = found
    }

    public func reloadFiles() {
        guard Preferences.shared.indexUserFolders else { files = []; return }
        let fm = FileManager.default
        var found: [SearchEntry] = []
        for folder in Self.fileRoots {
            let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(folder, isDirectory: true)
            guard let enumerator = fm.enumerator(at: root,
                                                 includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            var budget = 800
            for case let url as URL in enumerator {
                if budget <= 0 { break }
                let depth = url.pathComponents.count - root.pathComponents.count
                if depth > 2 { enumerator.skipDescendants(); continue }
                if url.pathExtension.lowercased() == "app" { enumerator.skipDescendants(); continue }
                let name = url.lastPathComponent
                if name.hasPrefix(".") { continue }
                budget -= 1
                found.append(SearchEntry(id: url.path, title: name,
                                         subtitle: folder, kind: .file, target: .file(url)))
            }
        }
        files = found
    }

    public func reloadQuicklinks() {
        let links = quicklinkStore?.all() ?? []
        quicklinks = links.filter(\.isEnabled).map { link in
            SearchEntry(id: link.id, title: link.name, subtitle: link.link,
                        kind: .quicklink, target: .url(URL(string: link.link) ?? URL(fileURLWithPath: link.link)))
        }
    }

    // MARK: - Search

    public func search(_ query: String, limit: Int = 12) -> [SearchEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // Recent apps first, then quicklinks, then a few files.
            return Array((quicklinks + apps).prefix(limit))
        }
        let pool = quicklinks + apps + files
        let ranked = Fuzzy.rank(pool, query: trimmed) { entry in
            [entry.title, entry.subtitle, entry.bundleID ?? ""]
        }
        return Array(ranked.prefix(limit))
    }
}
