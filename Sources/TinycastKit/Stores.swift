import Foundation

/// Clipboard history, on top of the migrated (or freshly created) database.
public final class ClipboardStore {

    private let db: Database
    public let imagesDir: URL

    public init(dbPath: String, imagesDir: URL) throws {
        self.db = try Database(path: dbPath)
        self.imagesDir = imagesDir
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try Schema.ensureClipboard(db)
    }

    public var count: Int { (try? db.scalarInt("SELECT COUNT(*) FROM items")) ?? 0 }

    private static let columns = "id, kind, text, image_path, created_at, source_app, pinned_at"
    private static let order = "ORDER BY (pinned_at IS NULL), COALESCE(pinned_at, created_at) DESC"

    private static func item(_ row: Row) -> ClipItem {
        ClipItem(id: row.string(0) ?? UUID().uuidString,
                 kind: row.string(1) ?? "text",
                 text: row.string(2),
                 imagePath: row.string(3),
                 createdAt: Date(timeIntervalSince1970: row.double(4) ?? 0),
                 sourceApp: row.string(5),
                 pinnedAt: row.double(6).map { Date(timeIntervalSince1970: $0) })
    }

    public func recent(limit: Int = 400) -> [ClipItem] {
        (try? db.rows("SELECT \(Self.columns) FROM items \(Self.order) LIMIT ?", [limit], Self.item)) ?? []
    }

    public func search(_ query: String, limit: Int = 200) -> [ClipItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return recent(limit: limit) }

        // The migrated FTS table uses the trigram tokenizer, which needs three
        // characters. Below that, or when the index is unhelpful, fall back to LIKE.
        if q.count >= 3 {
            let quoted = "\"" + q.replacingOccurrences(of: "\"", with: "") + "\""
            if let hits = try? db.rows("""
                SELECT i.id, i.kind, i.text, i.image_path, i.created_at, i.source_app, i.pinned_at
                FROM items_fts f JOIN items i ON i.rowid = f.rowid
                WHERE items_fts MATCH ?
                ORDER BY (i.pinned_at IS NULL), COALESCE(i.pinned_at, i.created_at) DESC
                LIMIT ?
                """, [quoted, limit], Self.item), !hits.isEmpty {
                return hits
            }
        }
        let like = "%\(q)%"
        return (try? db.rows("""
            SELECT \(Self.columns) FROM items
            WHERE text LIKE ? OR source_app LIKE ?
            \(Self.order) LIMIT ?
            """, [like, like, limit], Self.item)) ?? []
    }

    @discardableResult
    public func insertText(_ text: String, sourceApp: String?) -> ClipItem? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let item = ClipItem(id: UUID().uuidString, kind: "text", text: trimmed, imagePath: nil,
                            createdAt: Date(), sourceApp: sourceApp, pinnedAt: nil)
        try? db.run("INSERT OR IGNORE INTO items(id, kind, text, image_path, created_at, source_app, pinned_at) VALUES (?,?,?,?,?,?,?)",
                    [item.id, item.kind, item.text, nil, item.createdAt.timeIntervalSince1970, item.sourceApp, nil])
        return item
    }

    @discardableResult
    public func insertImage(png: Data, sourceApp: String?) -> ClipItem? {
        let id = UUID().uuidString
        let file = imagesDir.appendingPathComponent("\(id).png")
        do { try png.write(to: file) } catch { return nil }
        let item = ClipItem(id: id, kind: "image", text: nil, imagePath: file.path,
                            createdAt: Date(), sourceApp: sourceApp, pinnedAt: nil)
        try? db.run("INSERT OR IGNORE INTO items(id, kind, text, image_path, created_at, source_app, pinned_at) VALUES (?,?,?,?,?,?,?)",
                    [item.id, item.kind, nil, file.path, item.createdAt.timeIntervalSince1970, item.sourceApp, nil])
        return item
    }

    public func setPinned(_ id: String, pinned: Bool) {
        let value: Any? = pinned ? Date().timeIntervalSince1970 : nil
        try? db.run("UPDATE items SET pinned_at = ? WHERE id = ?", [value, id])
    }

    public func delete(_ id: String) {
        if let item = (try? db.rows("SELECT \(Self.columns) FROM items WHERE id = ?", [id], Self.item))?.first,
           let path = item.imagePath, path.hasPrefix(imagesDir.path) {
            try? FileManager.default.removeItem(atPath: path)
        }
        try? db.run("DELETE FROM items WHERE id = ?", [id])
    }

    /// Retention: drop unpinned entries older than `days`. Returns how many went.
    @discardableResult
    public func prune(olderThan days: Int) -> Int {
        guard days > 0 else { return 0 }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        let victims = (try? db.rows("SELECT id, image_path FROM items WHERE pinned_at IS NULL AND created_at < ?",
                                    [cutoff]) { ($0.string(0) ?? "", $0.string(1)) }) ?? []
        for (id, path) in victims {
            if let path, path.hasPrefix(imagesDir.path) {
                try? FileManager.default.removeItem(atPath: path)
            }
            try? db.run("DELETE FROM items WHERE id = ?", [id])
        }
        return victims.count
    }

    /// Images copied from Tinycast may carry a stale absolute path if the source
    /// folder moved; fall back to the file with the same name in our folder.
    public func resolvedImagePath(for item: ClipItem) -> String? {
        guard let path = item.imagePath else { return nil }
        if FileManager.default.fileExists(atPath: path) { return path }
        let candidate = imagesDir.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate.path : nil
    }
}

public final class QuicklinkStore {
    private let db: Database

    public init(dbPath: String) throws {
        self.db = try Database(path: dbPath)
        try Schema.ensureQuicklinks(db)
    }

    private static func link(_ row: Row) -> Quicklink {
        Quicklink(id: row.string(0) ?? UUID().uuidString,
                  name: row.string(1) ?? "",
                  link: row.string(2) ?? "",
                  openWith: row.string(3),
                  icon: row.string(4),
                  inRootSearch: row.int(5) != 0,
                  pinnedAt: row.double(6),
                  createdAt: row.double(7) ?? 0,
                  isEnabled: row.int(8) != 0)
    }

    public func all() -> [Quicklink] {
        (try? db.rows("SELECT id, name, link, open_with, icon, in_root_search, pinned_at, created_at, is_enabled FROM quicklinks ORDER BY (pinned_at IS NULL), COALESCE(pinned_at, created_at) DESC", [], Self.link)) ?? []
    }

    @discardableResult
    public func add(name: String, link: String, openWith: String? = nil) -> Quicklink? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLink = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedLink.isEmpty else { return nil }
        let item = Quicklink(id: UUID().uuidString, name: trimmedName, link: trimmedLink, openWith: openWith)
        try? db.run("INSERT INTO quicklinks(id, name, link, open_with, icon, in_root_search, pinned_at, created_at, is_enabled) VALUES (?,?,?,?,?,?,?,?,?)",
                    [item.id, item.name, item.link, item.openWith, item.icon, 1, nil, item.createdAt, 1])
        return item
    }

    public func update(_ item: Quicklink) {
        try? db.run("UPDATE quicklinks SET name=?, link=?, open_with=?, in_root_search=?, is_enabled=? WHERE id=?",
                    [item.name, item.link, item.openWith, item.inRootSearch ? 1 : 0, item.isEnabled ? 1 : 0, item.id])
    }

    public func delete(_ id: String) {
        try? db.run("DELETE FROM quicklinks WHERE id = ?", [id])
    }

    public var count: Int { (try? db.scalarInt("SELECT COUNT(*) FROM quicklinks")) ?? 0 }
}
