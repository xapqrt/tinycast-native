import Foundation

/// Subsequence scoring for the launcher. Behaviour is deliberately close to what
/// Raycast-style launchers do: a prefix match beats a word-boundary match, which
/// beats a scattered match, and shorter candidates win ties.
public enum Fuzzy {

    public static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// Returns nil when `query` is not a subsequence of `candidate`.
    public static func score(query: String, candidate: String) -> Int? {
        let q = Array(normalize(query))
        let c = Array(normalize(candidate))
        if q.isEmpty { return 0 }
        if q.count > c.count { return nil }

        var score = 0
        var qi = 0
        var ci = 0
        var lastMatch = -2
        var consecutive = 0

        while qi < q.count && ci < c.count {
            if q[qi] == c[ci] {
                score += 10
                if ci == 0 {
                    score += 40                      // matches the very first character
                } else if isBoundary(c, ci) {
                    score += 25                      // start of a word
                }
                if ci == lastMatch + 1 {
                    consecutive += 1
                    score += min(consecutive, 6) * 6 // reward runs
                } else {
                    consecutive = 0
                    if lastMatch >= 0 { score -= min(ci - lastMatch - 1, 10) }
                }
                if qi == 0 && ci == 0 { score += 20 }
                lastMatch = ci
                qi += 1
                ci += 1
            } else {
                ci += 1
                if lastMatch >= 0 { score -= 1 }
            }
        }

        guard qi == q.count else { return nil }
        score -= (c.count - q.count) / 4          // prefer compact candidates
        if q.count == c.count { score += 60 }     // exact hit
        if normalize(candidate).hasPrefix(normalize(query)) { score += 50 }
        return score
    }

    private static func isBoundary(_ c: [Character], _ i: Int) -> Bool {
        guard i > 0 else { return true }
        let prev = c[i - 1]
        if prev == " " || prev == "-" || prev == "_" || prev == "." || prev == "/" { return true }
        // camelCase boundary
        return prev.isLowercase && c[i].isUppercase
    }

    /// Rank items by the best score over a set of fields. `title` weighs most.
    public static func rank<T>(_ items: [T], query: String, fields: (T) -> [String]) -> [T] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return items }
        return items
            .compactMap { item -> (T, Int)? in
                var best: Int?
                for (index, field) in fields(item).enumerated() {
                    let weight = index == 0 ? 6 : (index == 1 ? 2 : 1)
                    if let s = score(query: trimmed, candidate: field) {
                        let weighted = s * weight
                        if best == nil || weighted > best! { best = weighted }
                    }
                }
                guard let b = best else { return nil }
                return (item, b)
            }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
    }
}
