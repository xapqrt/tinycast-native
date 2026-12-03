import Foundation

public struct MigrationReport {
    public let sourceDir: URL
    public let targetDir: URL
    public let clipboardRows: Int
    public let quicklinkRows: Int
    public let imagesCopied: Int
    public let didCopy: Bool
}

/// Copies Tinycast's data into this app's own directory. The source is only ever
/// read: databases are copied through SQLite's online backup API (safe while
/// Tinycast is running and holding the WAL), images are copied file by file.
public enum Migrator {

    public static var legacyDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.abueammar.tinycast", isDirectory: true)
    }

    public static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TinycastNative", isDirectory: true)
    }

    public static var dataDir: URL { supportDir.appendingPathComponent("data", isDirectory: true) }
    public static var imagesDir: URL { supportDir.appendingPathComponent("images", isDirectory: true) }
    static let markerName = "migrated-from-tinycast.json"

    public static func migrateIfNeeded(source: URL = legacyDir, target: URL = supportDir) throws -> MigrationReport {
        let fm = FileManager.default
        let data = target.appendingPathComponent("data", isDirectory: true)
        let images = target.appendingPathComponent("images", isDirectory: true)
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        try fm.createDirectory(at: images, withIntermediateDirectories: true)

        let marker = target.appendingPathComponent(markerName)
        let clipboardPath = data.appendingPathComponent("clipboard.sqlite3").path
        let quicklinkPath = data.appendingPathComponent("quicklinks.sqlite3").path
        let rankingPath = data.appendingPathComponent("launcher-ranking.json").path

        let alreadyDone = fm.fileExists(atPath: marker.path) && fm.fileExists(atPath: clipboardPath)

        if !alreadyDone {
            let legacyClipboard = source.appendingPathComponent("clipboard.sqlite3")
            if fm.fileExists(atPath: legacyClipboard.path) {
                try? fm.removeItem(atPath: clipboardPath)
                try Database.backup(from: legacyClipboard.path, to: clipboardPath)
            }
            let legacyQuicklinks = source.appendingPathComponent("quicklinks.sqlite3")
            if fm.fileExists(atPath: legacyQuicklinks.path) {
                try? fm.removeItem(atPath: quicklinkPath)
                try Database.backup(from: legacyQuicklinks.path, to: quicklinkPath)
            }
            let legacyRanking = source.appendingPathComponent("launcher-ranking.json")
            if fm.fileExists(atPath: legacyRanking.path) {
                try? fm.removeItem(atPath: rankingPath)
                try? fm.copyItem(at: legacyRanking, to: URL(fileURLWithPath: rankingPath))
            }

            let legacyImages = source.appendingPathComponent("images", isDirectory: true)
            if let files = try? fm.contentsOfDirectory(at: legacyImages, includingPropertiesForKeys: nil) {
                for file in files where !file.hasDirectoryPath {
                    let destination = images.appendingPathComponent(file.lastPathComponent)
                    if !fm.fileExists(atPath: destination.path) {
                        try? fm.copyItem(at: file, to: destination)
                    }
                }
            }

            // The copied rows still name the old absolute image folder. Point them at
            // our copy so deleting Tinycast later does not break images.
            if fm.fileExists(atPath: clipboardPath) {
                let db = try Database(path: clipboardPath)
                try? db.run("UPDATE items SET image_path = replace(image_path, ?, ?) WHERE image_path LIKE ?",
                            [source.appendingPathComponent("images").path, images.path, "%/images/%"])
            }

            let meta = """
            {"migratedAt": \(Date().timeIntervalSince1970), "source": "\(source.path)"}
            """
            try meta.write(to: marker, atomically: true, encoding: .utf8)
        }

        let clipboardRows = (try? Database(path: clipboardPath)
            .scalarInt("SELECT COUNT(*) FROM items")) ?? 0
        let quicklinkRows = (try? Database(path: quicklinkPath)
            .scalarInt("SELECT COUNT(*) FROM quicklinks")) ?? 0
        let imagesCopied = (try? fm.contentsOfDirectory(at: images, includingPropertiesForKeys: nil).count) ?? 0

        return MigrationReport(sourceDir: source, targetDir: target,
                               clipboardRows: clipboardRows, quicklinkRows: quicklinkRows,
                               imagesCopied: imagesCopied, didCopy: !alreadyDone)
    }
}

/// Fixed small schema for a fresh install, so the same code works with or without
/// a Tinycast history.
public enum Schema {
    public static func ensureClipboard(_ db: Database) throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS items(
          id TEXT NOT NULL UNIQUE,
          kind TEXT NOT NULL,
          text TEXT,
          image_path TEXT,
          created_at REAL NOT NULL,
          source_app TEXT,
          pinned_at REAL
        );
        CREATE INDEX IF NOT EXISTS items_created_at ON items(created_at);
        CREATE INDEX IF NOT EXISTS items_pinned_at ON items(pinned_at) WHERE pinned_at IS NOT NULL;
        """)
        if (try? db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name='items_fts'")) == 0 {
            try db.execute("""
            CREATE VIRTUAL TABLE items_fts USING fts5(
              text, content='items', content_rowid='rowid', tokenize='trigram'
            );
            CREATE TRIGGER IF NOT EXISTS items_ai AFTER INSERT ON items BEGIN
              INSERT INTO items_fts(rowid, text) VALUES(new.rowid, new.text);
            END;
            CREATE TRIGGER IF NOT EXISTS items_ad AFTER DELETE ON items BEGIN
              INSERT INTO items_fts(items_fts, rowid, text) VALUES('delete', old.rowid, old.text);
            END;
            CREATE TRIGGER IF NOT EXISTS items_au AFTER UPDATE OF rowid, text ON items BEGIN
              INSERT INTO items_fts(items_fts, rowid, text) VALUES('delete', old.rowid, old.text);
              INSERT INTO items_fts(rowid, text) VALUES(new.rowid, new.text);
            END;
            """)
        }
    }

    public static func ensureQuicklinks(_ db: Database) throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS quicklinks(
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          link TEXT NOT NULL,
          open_with TEXT,
          icon TEXT,
          in_root_search INTEGER NOT NULL DEFAULT 1,
          pinned_at REAL,
          created_at REAL NOT NULL,
          is_enabled INTEGER NOT NULL DEFAULT 1
        );
        """)
    }
}
