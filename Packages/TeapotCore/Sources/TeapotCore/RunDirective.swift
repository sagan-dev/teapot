import Foundation

/// `import` and `run` of the JetBrains HTTP Client ("Import HTTP requests from other .http
/// files", https://www.jetbrains.com/help/idea/http-client-in-product-code-editor.html):
///
/// ```
/// import ./access-srv/device.http
///
/// ### Register and read back
/// run #Register a device (@name=kettle-1)
/// run #Get a device
/// run ./health.http
/// ```
///
/// `run #name` runs the request of that name (`### name` or `# @name name`; names may contain
/// spaces) of this file or of an imported one; `run <path>` runs every request of a file. Paths
/// are relative to the file. `(@var=value, @other=value)` sets variables for that run; they win
/// over the target file's `@variables` and the environment.
public struct RunDirective: Hashable, Sendable {
    /// The method of a `run` line in `HTTPFile.requests`.
    public static let method = "RUN"

    public enum Target: Hashable, Sendable {
        case request(String)
        case file(String)
    }

    public var target: Target
    public var variables: [String: String]

    /// `run #name (@a=1)` → `#name (@a=1)`; nil for other lines.
    static func argument(_ trimmed: Substring) -> String? {
        guard trimmed.hasPrefix("run "), trimmed.count > 4 else { return nil }
        let rest = trimmed.dropFirst(4).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    /// `import ./other.http` → `./other.http`.
    static func importPath(_ trimmed: Substring) -> String? {
        guard trimmed.hasPrefix("import ") else { return nil }
        let path = trimmed.dropFirst(7).trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : path
    }

    /// Parses the argument of a `run` line (`HTTPRequestDefinition.url` of a `RUN` request).
    public static func parse(_ argument: String) -> RunDirective? {
        var text = argument.trimmingCharacters(in: .whitespaces)
        var variables: [String: String] = [:]
        // `(@a=1, @b=2)` at the end; the name is the rest of the line before it.
        if text.hasSuffix(")"), let open = text.range(of: " (@", options: .backwards) ?? (text.hasPrefix("(@") ? text.range(of: "(@") : nil) {
            let inner = text[open.upperBound..<text.index(before: text.endIndex)]
            for pair in ("@" + inner).split(separator: ",") {
                let p = pair.trimmingCharacters(in: .whitespaces)
                guard p.hasPrefix("@"), let eq = p.firstIndex(of: "=") else { continue }
                let name = p[p.index(after: p.startIndex)..<eq].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { variables[name] = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces) }
            }
            text = String(text[..<open.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("#") {
            let name = text.dropFirst().trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : RunDirective(target: .request(name), variables: variables)
        }
        return RunDirective(target: .file(text), variables: variables)
    }

    /// Whether `request` answers to `run #name`: its `### title` or its `# @name`.
    public static func matches(_ request: HTTPRequestDefinition, name: String) -> Bool {
        request.method != method && (request.name == name || request.tags["name"] == name)
    }

    /// The names `run #` can use in `file` and its imports (completion).
    public static func runnableNames(in file: HTTPFile, imported: [HTTPFile]) -> [String] {
        var seen = Set<String>()
        return ([file] + imported).flatMap(\.requests).filter { $0.method != method }
            .flatMap { [$0.name, $0.tags["name"]].compactMap { $0 } }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// Completion after `run ` (`#request names` and `.http` files) and `import ` (files).
public enum RunCompletion {
    /// - Parameters:
    ///   - names: requests `run #` can use (`RunDirective.runnableNames`).
    ///   - files: `.http` files, relative to the edited file (`./device.http`, `api/x.http`).
    public static func complete(text: String, offset: Int, names: [String], files: [String]) -> (items: [GQLCompletionItem], replaceRange: NSRange)? {
        let ns = text as NSString
        guard offset <= ns.length else { return nil }
        var start = offset
        while start > 0, ns.character(at: start - 1) != 10 { start -= 1 }
        let line = ns.substring(with: NSRange(location: start, length: offset - start))
        let lead = line.prefix { $0 == " " || $0 == "\t" }
        let body = line.dropFirst(lead.count)
        let keyword: String
        if body.hasPrefix("run ") { keyword = "run " } else if body.hasPrefix("import ") { keyword = "import " } else { return nil }
        let typed = String(body.dropFirst(keyword.count))
        guard !typed.contains("(") else { return nil }
        let from = start + (String(lead) + keyword as NSString).length
        let range = NSRange(location: from, length: offset - from)
        var items: [GQLCompletionItem] = []
        if keyword == "run " {
            let query = typed.hasPrefix("#") ? String(typed.dropFirst()) : typed
            items += names.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
                .map { GQLCompletionItem("#" + $0, kind: .field, detail: "request") }
        }
        if !typed.hasPrefix("#") {
            items += files.filter { typed.isEmpty || $0.localizedCaseInsensitiveContains(typed) }
                .map { GQLCompletionItem($0, kind: .type, detail: keyword == "run " ? "all requests" : "file") }
        }
        return items.isEmpty ? nil : (items, range)
    }
}
