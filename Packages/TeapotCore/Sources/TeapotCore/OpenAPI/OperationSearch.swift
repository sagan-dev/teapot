import Foundation

/// An operation of one collection, as indexed by `OperationSearch`.
public struct OperationSearchItem: Sendable {
    public var collectionID: String
    public var collectionName: String
    public var operation: OpenAPIOperation

    public init(collectionID: String, collectionName: String, operation: OpenAPIOperation) {
        self.collectionID = collectionID
        self.collectionName = collectionName
        self.operation = operation
    }
}

public struct OperationSearchResult: Sendable, Identifiable {
    public var id: String { item.collectionID + " " + item.operation.id }
    public var item: OperationSearchItem
    public var score: Double
    /// Which fields matched (`path`, `summary`, `operationId`, `tag`, …) — shown under results.
    public var matchedFields: [String]
}

/// Token-based operation search across collections.
///
/// Every whitespace-separated token must match some field (AND). An HTTP method token
/// (`post`) filters by method; tokens with `/` match path segments (`{id}` matches any
/// segment, so `/cards/42` finds `/cards/{cardId}`). Other tokens match operationId,
/// summary, path, tags, parameter names, description and collection name — exact and
/// prefix matches score higher than substrings, then a plural-insensitive retry and a
/// subsequence ("fuzzy") match. Qualifiers: `method:`, `tag:`, `collection:`, `deprecated:no`.
public enum OperationSearch {
    public static func search(_ query: String, in items: [OperationSearchItem], limit: Int = 300) -> [OperationSearchResult] {
        let tokens = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        var results: [OperationSearchResult] = []
        for item in items {
            if let r = score(item, tokens: tokens) { results.append(r) }
        }
        results.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.item.operation.path.count != $1.item.operation.path.count { return $0.item.operation.path.count < $1.item.operation.path.count }
            let m0 = methodOrder.firstIndex(of: $0.item.operation.method) ?? 99, m1 = methodOrder.firstIndex(of: $1.item.operation.method) ?? 99
            if m0 != m1 { return m0 < m1 }
            return $0.item.operation.id < $1.item.operation.id
        }
        return Array(results.prefix(limit))
    }

    static let methods = Set(HTTPMethodName.all)
    static let methodOrder = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE"]

    static func score(_ item: OperationSearchItem, tokens: [String]) -> OperationSearchResult? {
        let op = item.operation
        var total = 0.0
        var fields: [String] = []
        func note(_ f: String) { if !fields.contains(f) { fields.append(f) } }

        for token in tokens {
            // Qualifiers.
            if let colon = token.firstIndex(of: ":"), colon != token.startIndex {
                let key = token[..<colon], value = String(token[token.index(after: colon)...])
                switch key {
                case "method":
                    guard op.method.lowercased() == value else { return nil }
                    total += 5; continue
                case "tag":
                    guard op.tags.contains(where: { $0.lowercased().contains(value) }) else { return nil }
                    total += 5; note("tag"); continue
                case "collection":
                    guard item.collectionName.lowercased().contains(value) else { return nil }
                    total += 1; continue
                case "deprecated":
                    let want = ["yes", "true", "only"].contains(value)
                    guard op.deprecated == want else { return nil }
                    continue
                default:
                    break
                }
            }
            if methods.contains(token) {
                guard op.method.lowercased() == token else { return nil }
                total += 10
                note("method")
                continue
            }
            var best = match(token, op: op, collection: item.collectionName)
            if best.score == 0, token.count > 3, token.hasSuffix("s") {
                let singular = match(String(token.dropLast()), op: op, collection: item.collectionName)
                best = (singular.score * 0.8, singular.field)
            }
            guard best.score > 0 else { return nil }
            total += best.score
            if let f = best.field { note(f) }
        }
        if op.deprecated { total -= 3 }
        return OperationSearchResult(item: item, score: total, matchedFields: fields)
    }

    /// Best score for one token over all fields.
    static func match(_ token: String, op: OpenAPIOperation, collection: String) -> (score: Double, field: String?) {
        var best: (Double, String?) = (0, nil)
        func consider(_ s: Double, _ field: String) { if s > best.0 { best = (s, field) } }
        let path = op.path.lowercased()

        if token.contains("/") {
            consider(pathMatch(token, path: path), "path")
            return best
        }
        if let id = op.operationId?.lowercased() {
            if id == token { consider(40, "operationId") }
            else if id.hasPrefix(token) { consider(20, "operationId") }
            else if id.contains(token) { consider(12, "operationId") }
        }
        if let summary = op.summary?.lowercased() {
            let words = summary.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            if words.contains(where: { $0 == token || $0 == token + "s" }) { consider(16, "summary") }
            else if words.contains(where: { $0.hasPrefix(token) }) { consider(14, "summary") }
            else if summary.contains(token) { consider(10, "summary") }
        }
        let segments = path.split(separator: "/").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "{}")) }
        if segments.contains(where: { $0 == token }) { consider(15, "path") }
        else if segments.contains(where: { $0.hasPrefix(token) }) { consider(12, "path") }
        else if path.contains(token) { consider(8, "path") }
        for tag in op.tags.map({ $0.lowercased() }) {
            if tag == token { consider(10, "tag") } else if tag.contains(token) { consider(6, "tag") }
        }
        if op.parameters.contains(where: { $0.name.lowercased().contains(token) }) { consider(4, "parameter") }
        if op.description?.lowercased().contains(token) == true { consider(3, "description") }
        if collection.lowercased().contains(token) { consider(2, "collection") }
        if best.0 == 0, token.count >= 3 {
            for (field, text) in [("operationId", op.operationId ?? ""), ("summary", op.summary ?? "")]
            where isSubsequence(token, of: text.lowercased()) {
                consider(2, field)
            }
        }
        return best
    }

    /// `/cards/{id}/stamps` vs a typed path: segment-wise, `{param}` matches anything and the
    /// last typed segment may be a prefix.
    static func pathMatch(_ token: String, path: String) -> Double {
        let typed = token.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let segs = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !typed.isEmpty else { return path.hasPrefix("/") ? 1 : 0 }
        func segMatch(_ t: String, _ s: String, last: Bool) -> Bool {
            if s.hasPrefix("{") { return true }
            return last ? s.hasPrefix(t) : s == t
        }
        // Anchored at any segment, contiguous.
        var bestScore = 0.0
        if typed.count <= segs.count {
            for start in 0...(segs.count - typed.count) {
                let ok = typed.indices.allSatisfy { segMatch(typed[$0], segs[start + $0], last: $0 == typed.count - 1) }
                if ok {
                    var s = start == 0 ? 25.0 : 18.0
                    if start == 0, typed.count == segs.count { s = 30 }
                    bestScore = max(bestScore, s)
                }
            }
        }
        if bestScore == 0, path.contains(token) { bestScore = 10 }
        return bestScore
    }

    /// `needle` appears in order inside `haystack`, starting at a word start and within a
    /// window of about twice its length (so `plcord` finds `placeOrder` but scattered letters
    /// across a long path do not count).
    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        let n = Array(needle), h = Array(haystack)
        guard let first = n.first else { return true }
        let window = n.count * 2 + 2
        for start in h.indices where h[start] == first && (start == 0 || !h[start - 1].isLetter) {
            var k = 0
            var i = start
            while i < h.count, i - start < window, k < n.count {
                if h[i] == n[k] { k += 1 }
                i += 1
            }
            if k == n.count { return true }
        }
        return false
    }
}
