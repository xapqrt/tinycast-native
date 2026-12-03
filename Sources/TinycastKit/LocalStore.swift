import Foundation

public struct Snippet: Identifiable, Equatable {
    public var id: String
    public var name: String
    public var body: String
    public var createdAt: Date

    public init(id: String, name: String, body: String, createdAt: Date) {
        self.id = id; self.name = name; self.body = body; self.createdAt = createdAt
    }
}

/// Substitution for snippet bodies. Text expansion only happens when you press
/// Enter on a snippet, never by watching what you type.
public enum SnippetTemplate {
    public static func expand(_ body: String, now: Date = Date(), clipboard: String?) -> String {
        var out = body
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy"
        out = out.replacingOccurrences(of: "{{date}}", with: formatter.string(from: now))
        formatter.dateFormat = "HH:mm"
        out = out.replacingOccurrences(of: "{{time}}", with: formatter.string(from: now))
        formatter.dateFormat = "d MMM yyyy HH:mm"
        out = out.replacingOccurrences(of: "{{datetime}}", with: formatter.string(from: now))
        out = out.replacingOccurrences(of: "{{clipboard}}", with: clipboard ?? "")
        return out
    }
}

/// Everything this app adds on top of the migrated Tinycast schema, kept in its own
/// database so the migrated file stays shaped exactly like the original.
public final class LocalStore {
    private let db: Database

    public init(path: String) throws {
        db = try Database(path: path)
        try db.execute("""
        CREATE TABLE IF NOT EXISTS aliases(
          target TEXT PRIMARY KEY,
          alias TEXT NOT NULL UNIQUE COLLATE NOCASE
        );
        CREATE TABLE IF NOT EXISTS snippets(
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          body TEXT NOT NULL,
          created_at REAL NOT NULL
        );
        """)
    }

    // MARK: - Aliases

    public func aliases() -> [String: String] {
        (try? db.rows("SELECT target, alias FROM aliases", []) { row in
            (row.string(0) ?? "", row.string(1) ?? "")
        })?.reduce(into: [:]) { $0[$1.0] = $1.1 } ?? [:]
    }

    public func setAlias(_ alias: String?, for target: String) {
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try? db.run("DELETE FROM aliases WHERE target = ?", [target])
        guard !trimmed.isEmpty else { return }
        // An alias belongs to one item only.
        try? db.run("DELETE FROM aliases WHERE alias = ?", [trimmed])
        try? db.run("INSERT INTO aliases(target, alias) VALUES (?, ?)", [target, trimmed])
    }

    public func alias(for target: String) -> String? {
        (try? db.rows("SELECT alias FROM aliases WHERE target = ?", [target]) { $0.string(0) })?.first ?? nil
    }

    // MARK: - Snippets

    public func snippets() -> [Snippet] {
        (try? db.rows("SELECT id, name, body, created_at FROM snippets ORDER BY created_at DESC", []) { row in
            Snippet(id: row.string(0) ?? UUID().uuidString,
                    name: row.string(1) ?? "",
                    body: row.string(2) ?? "",
                    createdAt: Date(timeIntervalSince1970: row.double(3) ?? 0))
        }) ?? []
    }

    @discardableResult
    public func addSnippet(name: String, body: String) -> Snippet? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !body.isEmpty else { return nil }
        let snippet = Snippet(id: UUID().uuidString, name: trimmedName, body: body, createdAt: Date())
        try? db.run("INSERT INTO snippets(id, name, body, created_at) VALUES (?,?,?,?)",
                    [snippet.id, snippet.name, snippet.body, snippet.createdAt.timeIntervalSince1970])
        return snippet
    }

    public func updateSnippet(_ snippet: Snippet) {
        try? db.run("UPDATE snippets SET name = ?, body = ? WHERE id = ?",
                    [snippet.name, snippet.body, snippet.id])
    }

    public func deleteSnippet(_ id: String) {
        try? db.run("DELETE FROM snippets WHERE id = ?", [id])
    }
}
