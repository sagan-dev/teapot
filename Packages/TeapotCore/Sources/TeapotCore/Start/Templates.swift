import Foundation

/// A runnable example shipped with the app (the former Samples): one `.http` file of the
/// templates folder.
public struct TemplateInfo: Hashable, Sendable, Identifiable {
    public var id: String { relativePath }
    public var relativePath: String
    public var title: String
    /// The first comment lines of the file (what the template shows).
    public var summary: String?
    public var requestCount: Int
    public var methods: [String]

    public var fileName: String { (relativePath as NSString).lastPathComponent }
}

public enum TemplateCatalog {
    /// `.http` files below `root` (hidden folders skipped), sorted by path.
    public static func scan(_ root: URL) -> [TemplateInfo] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [TemplateInfo] = []
        let base = root.standardizedFileURL.path
        for case let url as URL in walker where url.pathExtension.lowercased() == "http" {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            let rel = String(path.dropFirst(base.count + 1))
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            out.append(info(text: text, relativePath: rel))
        }
        return out.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    public static func info(text: String, relativePath: String) -> TemplateInfo {
        let parsed = HTTPFileParser().parse(text)
        var comments: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { if comments.isEmpty { continue } else { break } }
            guard line.hasPrefix("#") || line.hasPrefix("//"), !line.hasPrefix("###") else { break }
            let body = line.drop { $0 == "#" || $0 == "/" }.trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("@") { break }
            if !body.isEmpty { comments.append(body) }
        }
        let stem = ((relativePath as NSString).lastPathComponent as NSString).deletingPathExtension
        var methods: [String] = []
        for r in parsed.requests where !methods.contains(r.method) { methods.append(r.method) }
        return TemplateInfo(relativePath: relativePath,
                            title: stem.prefix(1).uppercased() + stem.dropFirst(),
                            summary: comments.isEmpty ? nil : comments.prefix(3).joined(separator: " "),
                            requestCount: parsed.requests.count, methods: methods)
    }

    /// Files a request file reads or writes next to itself: `< ./body.json`, `<@ ./body.json`,
    /// `> ./handler.js`, `>> ./out.json` (not inline `{% … %}` scripts, not URLs or `{{variables}}`).
    public static func references(in text: String) -> [String] {
        var out: [String] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let first = line.first, first == "<" || first == ">" else { continue }
            var rest = Substring(line).drop { $0 == "<" || $0 == ">" || $0 == "@" || $0 == "!" }
            rest = rest.drop { $0 == " " }
            let path = String(rest).trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty, !path.hasPrefix("{%"), !path.hasPrefix("{{"), !path.contains("://"), !path.hasPrefix("/") else { continue }
            if !out.contains(path) { out.append(path) }
        }
        return out
    }
}

/// "Use Template…" / "Copy to Folder…": which files go where, and the environments to merge.
public struct TemplateCopyPlan: Hashable, Sendable {
    public struct Copy: Hashable, Sendable {
        /// Relative to the templates folder.
        public var source: String
        /// Relative to the destination folder.
        public var destination: String
    }
    public var copies: [Copy]
    /// The request file's path in the destination (renamed on a collision: `auth 2.http`).
    public var requestFile: String
    /// Referenced files that already exist in the destination with other contents (kept).
    public var keptExisting: [String]
}

public enum TemplateInstaller {
    /// `auth.http` → `auth 2.http` → `auth 3.http` while `exists` says the name is taken.
    public static func uniqueName(_ relative: String, exists: (String) -> Bool) -> String {
        guard exists(relative) else { return relative }
        let ns = relative as NSString
        let dir = ns.deletingLastPathComponent, ext = ns.pathExtension
        let stem = (ns.lastPathComponent as NSString).deletingPathExtension
        var n = 2
        while true {
            let name = "\(stem) \(n)" + (ext.isEmpty ? "" : ".\(ext)")
            let candidate = dir.isEmpty ? name : dir + "/" + name
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    /// The template file goes to the top of the destination; files it references keep their place
    /// relative to it. Referenced files that exist already are left alone (same contents) or kept
    /// and reported (other contents).
    public static func plan(template: String, text: String, sameContents: (_ source: String, _ destination: String) -> Bool?,
                            exists: (String) -> Bool) -> TemplateCopyPlan {
        let name = (template as NSString).lastPathComponent
        let requestFile = uniqueName(name, exists: exists)
        var copies = [TemplateCopyPlan.Copy(source: template, destination: requestFile)]
        var kept: [String] = []
        let templateDir = (template as NSString).deletingLastPathComponent
        for ref in TemplateCatalog.references(in: text) {
            guard let source = normalize(join(templateDir, ref)), let destination = normalize(ref) else { continue }
            switch sameContents(source, destination) {
            case nil: copies.append(.init(source: source, destination: destination))   // not there yet
            case true?: break
            case false?: kept.append(destination)
            }
        }
        return TemplateCopyPlan(copies: copies, requestFile: requestFile, keptExisting: kept)
    }

    /// Adds the template's environments, variables and auth profiles that the destination lacks
    /// (nothing is overwritten). Only the public file: private values and secrets are never copied.
    public static func mergeEnvironments(_ template: EnvironmentDocument, into target: EnvironmentDocument?) -> (EnvironmentDocument, added: [String]) {
        var doc = target ?? EnvironmentDocument(kind: .publicFile)
        var added: [String] = []
        let names = (template.root.objectPairs ?? []).filter { $0.1.objectPairs != nil }.map(\.0)
        for env in names {
            let had = doc.root[env] != nil
            if !had { doc.addEnvironment(env); added.append(env) }
            for (name, value) in template.root[env]?.objectPairs ?? [] where name != EnvironmentDocument.securityKey {
                if SecretReference.parse(value) != nil { continue }
                if doc.root[env]?[name] == nil {
                    doc.set(value, name: name, in: env)
                    if had { added.append("\(env).\(name)") }
                }
            }
            for (id, entry) in template.authEntries(in: env) where !doc.authEntries(in: env).contains(where: { $0.0 == id }) {
                doc.setAuthEntry(entry, id: id, in: env)
                if had { added.append("\(env).Security.Auth.\(id)") }
            }
        }
        return (doc, added)
    }

    static func join(_ dir: String, _ path: String) -> String { dir.isEmpty ? path : dir + "/" + path }

    /// `a/./b/../c` → `a/c`; nil when it leaves the folder.
    static func normalize(_ path: String) -> String? {
        var parts: [Substring] = []
        for p in path.split(separator: "/") {
            if p == "." || p.isEmpty { continue }
            if p == ".." { if parts.isEmpty { return nil }; parts.removeLast(); continue }
            parts.append(p)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }
}

/// The Samples folder of 1.0 was an editable copy: files the user changed or added there.
public enum SamplesMigration {
    public static func editedFiles(copy: URL, bundled: URL) -> [String] {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: copy, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        let base = copy.standardizedFileURL.path
        var out: [String] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            let rel = String(path.dropFirst(base.count + 1))
            // App-managed state, not the user's work.
            if rel.hasPrefix(".teapot/") || rel == ".DS_Store" || rel.hasSuffix("/.DS_Store") { continue }
            let original = bundled.appendingPathComponent(rel)
            if fm.contentsEqual(atPath: path, andPath: original.path) { continue }
            out.append(rel)
        }
        return out.sorted()
    }
}
