import Foundation

/// A file the importer wants to write (path relative to the target folder).
public struct ImportedFile: Hashable, Sendable, Identifiable {
    public var path: String
    public var contents: String
    public var id: String { path }

    public init(path: String, contents: String) {
        self.path = path
        self.contents = contents
    }
}

/// What an import produced and what could not be carried over.
public struct ImportReport: Sendable, Equatable {
    public struct Warning: Hashable, Sendable {
        /// `Folder / Request` or nil for collection-level warnings.
        public var request: String?
        public var message: String
    }

    public var source = ""
    public var requests = 0
    public var folders = 0
    public var files = 0
    public var scripts = 0
    /// Scripts translated without any `TODO(postman)` line.
    public var scriptsFullyTranslated = 0
    public var todoLines = 0
    public var variables = 0
    public var secretVariables = 0
    public var authProfiles = 0
    public var environments: [String] = []
    public var warnings: [Warning] = []

    public init() {}

    public mutating func warn(_ message: String, request: String? = nil) {
        let w = Warning(request: request, message: message)
        if !warnings.contains(w) { warnings.append(w) }
    }

    /// Human-readable summary (import sheet, logs).
    public var summary: String {
        var parts = ["\(requests) request\(requests == 1 ? "" : "s")"]
        if folders > 0 { parts.append("\(folders) folder\(folders == 1 ? "" : "s")") }
        parts.append("\(files) file\(files == 1 ? "" : "s")")
        if scripts > 0 { parts.append("\(scriptsFullyTranslated)/\(scripts) scripts fully translated") }
        if variables > 0 { parts.append("\(variables) variable\(variables == 1 ? "" : "s")" + (secretVariables > 0 ? " (\(secretVariables) secret)" : "")) }
        if authProfiles > 0 { parts.append("\(authProfiles) auth profile\(authProfiles == 1 ? "" : "s")") }
        if !warnings.isEmpty { parts.append("\(warnings.count) warning\(warnings.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }
}

/// Files and environment changes of an import (nothing is written until `apply`).
public struct ImportResult: Sendable {
    public var files: [ImportedFile]
    /// Updated `http-client.env.json` (nil = unchanged).
    public var publicEnvironment: EnvironmentDocument?
    /// Updated `http-client.private.env.json` (nil = unchanged).
    public var privateEnvironment: EnvironmentDocument?
    public var report: ImportReport

    public init(files: [ImportedFile] = [], publicEnvironment: EnvironmentDocument? = nil,
                privateEnvironment: EnvironmentDocument? = nil, report: ImportReport = ImportReport()) {
        self.files = files
        self.publicEnvironment = publicEnvironment
        self.privateEnvironment = privateEnvironment
        self.report = report
    }

    /// Writes the files and env files into `folder`; returns the written URLs.
    @discardableResult
    public func apply(to folder: URL) throws -> [URL] {
        var written: [URL] = []
        let fm = FileManager.default
        for f in files {
            let url = folder.appendingPathComponent(f.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try f.contents.write(to: url, atomically: true, encoding: .utf8)
            written.append(url)
        }
        for doc in [publicEnvironment, privateEnvironment].compactMap({ $0 }) {
            let url = folder.appendingPathComponent(doc.fileName)
            try doc.text.write(to: url, atomically: true, encoding: .utf8)
            written.append(url)
        }
        return written
    }
}

/// Imports Postman Collection v2.0 / v2.1 JSON and Postman environment / globals exports.
public enum PostmanImporter {
    public enum Layout: String, Sendable, CaseIterable, Hashable {
        /// One `.http` file per top-level folder (nested folders become `###` sections).
        case filePerFolder
        /// Everything in one `.http` file.
        case singleFile
    }

    public enum Kind: Sendable, Equatable { case collection, environment, globals }

    public enum ImportError: Error, Equatable, CustomStringConvertible {
        case notJSON
        case notPostman
        case unsupportedVersion(String)

        public var description: String {
            switch self {
            case .notJSON: "The file is not JSON"
            case .notPostman: "Not a Postman collection or environment"
            case .unsupportedVersion(let v): "Unsupported Postman collection format: \(v) (v2.0 and v2.1 are supported; re-export v1 collections from Postman)"
            }
        }
    }

    public static func detect(_ data: Data) -> Kind? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let info = root["info"] as? [String: Any], info["schema"] != nil || root["item"] != nil { return .collection }
        if root["item"] is [Any] { return .collection }
        if let scope = root["_postman_variable_scope"] as? String {
            return scope == "globals" ? .globals : .environment
        }
        if root["values"] is [Any], root["name"] != nil { return .environment }
        return nil
    }

    // MARK: Collections

    public static func importCollection(_ data: Data, layout: Layout = .filePerFolder,
                                        publicEnvironment: EnvironmentDocument? = nil,
                                        privateEnvironment: EnvironmentDocument? = nil) throws -> ImportResult {
        guard let any = try? JSONSerialization.jsonObject(with: data), let root = any as? [String: Any] else { throw ImportError.notJSON }
        if root["requests"] != nil, root["order"] != nil { throw ImportError.unsupportedVersion("v1") }
        guard let items = root["item"] as? [Any] else { throw ImportError.notPostman }
        let info = root["info"] as? [String: Any] ?? [:]
        if let schema = info["schema"] as? String, !schema.contains("v2.0") && !schema.contains("v2.1") && schema.contains("collection") {
            throw ImportError.unsupportedVersion(schema)
        }
        var ctx = Context(layout: layout)
        ctx.collectionName = (info["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Postman Collection"
        ctx.report.source = ctx.collectionName
        ctx.publicDoc = publicEnvironment ?? EnvironmentDocument(kind: .publicFile)
        ctx.privateDoc = privateEnvironment ?? EnvironmentDocument(kind: .privateFile)
        ctx.scriptSetVariables = Self.variablesSetByScripts(in: root)

        let collectionNode = Node(name: ctx.collectionName, json: root, path: [])
        ctx.collectionDescription = description(info["description"])
        ctx.importVariables(root["variable"] as? [Any] ?? [], scope: EnvironmentSet.sharedKey, origin: "collection")
        ctx.walk(items, parents: [collectionNode])
        return ctx.finish()
    }

    /// A Postman environment (or globals) export merged into the workspace's env files.
    public static func importEnvironment(_ data: Data, publicEnvironment: EnvironmentDocument? = nil,
                                         privateEnvironment: EnvironmentDocument? = nil) throws -> ImportResult {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw ImportError.notJSON }
        guard let kind = detect(data), kind != .collection else { throw ImportError.notPostman }
        var ctx = Context(layout: .singleFile)
        ctx.publicDoc = publicEnvironment ?? EnvironmentDocument(kind: .publicFile)
        ctx.privateDoc = privateEnvironment ?? EnvironmentDocument(kind: .privateFile)
        let name = kind == .globals ? EnvironmentSet.sharedKey : ((root["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "postman")
        ctx.report.source = kind == .globals ? "Postman globals" : "Postman environment \"\(name)\""
        if name != EnvironmentSet.sharedKey {
            ctx.publicDoc.addEnvironment(name)
            ctx.report.environments.append(name)
        }
        ctx.importVariables(root["values"] as? [Any] ?? [], scope: name, origin: kind == .globals ? "globals" : "environment")
        return ctx.finish()
    }

    // MARK: Helpers

    struct Node {
        var name: String
        var json: [String: Any]
        var path: [String]
    }

    static func description(_ v: Any?) -> String? {
        if let s = v as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : s }
        if let d = v as? [String: Any], let s = d["content"] as? String { return s.isEmpty ? nil : s }
        return nil
    }

    /// Names passed to `pm.*.set("name", …)` / `postman.set*Variable("name", …)` anywhere in the collection.
    static func variablesSetByScripts(in root: [String: Any]) -> Set<String> {
        var names = Set<String>()
        func scan(_ v: Any) {
            if let d = v as? [String: Any] {
                if let exec = d["exec"] { scanCode(scriptText(exec)) }
                d.values.forEach(scan)
            } else if let a = v as? [Any] {
                a.forEach(scan)
            }
        }
        func scanCode(_ code: String) {
            let pattern = #"(?:pm\.(?:environment|collectionVariables|globals|variables)\.set|postman\.set(?:Environment|Global)Variable)\(\s*["'`]([^"'`]+)["'`]"#
            guard let re = try? NSRegularExpression(pattern: pattern) else { return }
            let ns = code as NSString
            for m in re.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
                names.insert(ns.substring(with: m.range(at: 1)))
            }
        }
        scan(root)
        return names
    }

    static func scriptText(_ exec: Any?) -> String {
        if let lines = exec as? [Any] { return lines.compactMap { $0 as? String }.joined(separator: "\n") }
        return exec as? String ?? ""
    }

    /// `{{$guid}}` and other Postman dynamic variables → JetBrains / Teapot ones.
    static let dynamicVariables: [String: String] = [
        "$guid": "$uuid", "$randomUUID": "$uuid", "$timestamp": "$timestamp", "$isoTimestamp": "$isoTimestamp",
        "$randomInt": "$randomInt", "$randomEmail": "$random.email", "$randomExampleEmail": "$random.email",
        "$randomAlphaNumeric": "$random.alphanumeric(1)", "$randomHexColor": "$random.hexadecimal(6)",
        "$randomHexadecimal": "$random.hexadecimal(1)",
    ]

    /// Approximations for faker-style `{{$random…}}` variables (marked in the report).
    static func approximateDynamic(_ name: String) -> String? {
        guard name.hasPrefix("$random") else { return nil }
        let lower = name.lowercased()
        if lower.contains("number") || lower.contains("price") || lower.contains("int") || lower.contains("count") { return "$random.integer(1, 1000)" }
        if lower.contains("boolean") { return nil }
        if lower.contains("url") || lower.contains("email") { return lower.contains("email") ? "$random.email" : nil }
        return "$random.alphabetic(10)"
    }
}

// MARK: - Import context

private struct Context {
    let layout: PostmanImporter.Layout
    var collectionName = ""
    var collectionDescription: String?
    var report = ImportReport()
    var publicDoc = EnvironmentDocument(kind: .publicFile)
    var privateDoc = EnvironmentDocument(kind: .privateFile)
    var envChanged = (pub: false, priv: false)
    var scriptSetVariables: Set<String> = []
    /// File key (top-level folder name or "" for root requests) → requests in order.
    var fileOrder: [String] = []
    var fileRequests: [String: [ImportedRequest]] = [:]
    var authProfileIDs: [String: String] = [:] // json fingerprint → profile id

    init(layout: PostmanImporter.Layout) { self.layout = layout }

    // MARK: Variables

    mutating func importVariables(_ list: [Any], scope: String, origin: String) {
        for case let v as [String: Any] in list {
            guard let key = v["key"] as? String, !key.isEmpty else { continue }
            if (v["disabled"] as? Bool) == true || (v["enabled"] as? Bool) == false { continue }
            let value = stringValue(v["value"]) ?? ""
            let secret = (v["type"] as? String) == "secret"
            if value.isEmpty, scriptSetVariables.contains(key) {
                report.warn("Variable \"\(key)\" is set by scripts — left out of the env file so the value from client.global is used")
                continue
            }
            if scriptSetVariables.contains(key) {
                report.warn("Variable \"\(key)\" has an initial value and is also set by scripts: the env file value wins over client.global in {{\(key)}} — remove it from the env file if the script value should be used")
            }
            if secret {
                privateDoc.setString(value, name: key, in: scope)
                envChanged.priv = true
                report.secretVariables += 1
            } else {
                publicDoc.setString(value, name: key, in: scope)
                envChanged.pub = true
            }
            report.variables += 1
        }
        if scope != EnvironmentSet.sharedKey { envChanged.pub = true }
    }

    func stringValue(_ v: Any?) -> String? {
        switch v {
        case let s as String: return s
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        case nil, is NSNull: return nil
        default:
            guard let d = try? JSONSerialization.data(withJSONObject: v!, options: [.sortedKeys]) else { return nil }
            return String(data: d, encoding: .utf8)
        }
    }

    // MARK: Walking

    mutating func walk(_ items: [Any], parents: [PostmanImporter.Node]) {
        for case let item as [String: Any] in items {
            let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled"
            if let children = item["item"] as? [Any] {
                report.folders += 1
                let node = PostmanImporter.Node(name: name, json: item, path: parents.last!.path + [name])
                // Folder heading on the first request inside it.
                pendingFolderHeading = (node.path, PostmanImporter.description(item["description"]))
                walk(children, parents: parents + [node])
            } else if item["request"] != nil {
                importRequest(item, name: name, parents: parents)
            }
        }
    }

    var pendingFolderHeading: (path: [String], description: String?)?

    mutating func importRequest(_ item: [String: Any], name: String, parents: [PostmanImporter.Node]) {
        report.requests += 1
        let folderPath = parents.last!.path
        let label = (folderPath + [name]).joined(separator: " / ")
        let req: [String: Any]
        if let r = item["request"] as? [String: Any] {
            req = r
        } else if let s = item["request"] as? String {
            req = ["url": s, "method": "GET"]
        } else {
            req = [:]
        }
        var method = ((req["method"] as? String) ?? "GET").uppercased()
        var url = buildURL(req["url"], label: label)
        var out = ImportedRequest(name: name, method: method, url: url)

        // Comments: folder heading (once), description.
        if let heading = pendingFolderHeading, layout == .singleFile || heading.path.count > 1 {
            out.comments.append("Folder: " + heading.path.joined(separator: " / "))
            if let d = heading.description { out.comments += d.components(separatedBy: "\n") }
            out.comments.append("")
        }
        pendingFolderHeading = nil
        if let d = PostmanImporter.description(req["description"]) { out.comments += d.components(separatedBy: "\n") }

        // Headers.
        var headers: [ImportedRequest.Header] = []
        if let list = req["header"] as? [Any] {
            for case let h as [String: Any] in list {
                guard let key = h["key"] as? String, !key.isEmpty else { continue }
                headers.append(.init(name: key, value: convert(stringValue(h["value"]) ?? "", label: label), disabled: (h["disabled"] as? Bool) == true))
            }
        } else if let text = req["header"] as? String {
            for line in text.split(separator: "\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers.append(.init(name: line[..<colon].trimmingCharacters(in: .whitespaces),
                                     value: convert(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces), label: label)))
            }
        }

        // Body.
        var body: String?
        let headersWithoutBody = headers
        func setContentType(_ value: String) {
            if !headers.contains(where: { !$0.disabled && $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                headers.append(.init(name: "Content-Type", value: value))
            }
        }
        if let b = req["body"] as? [String: Any], (b["disabled"] as? Bool) != true {
            switch b["mode"] as? String {
            case "raw":
                let raw = b["raw"] as? String ?? ""
                if !raw.isEmpty {
                    body = convert(raw, label: label)
                    let language = ((b["options"] as? [String: Any])?["raw"] as? [String: Any])?["language"] as? String
                    switch language {
                    case "json": setContentType("application/json")
                    case "xml": setContentType("application/xml")
                    case "html": setContentType("text/html")
                    case "javascript": setContentType("application/javascript")
                    case "text": setContentType("text/plain")
                    default: break
                    }
                }
            case "urlencoded":
                let pairs = (b["urlencoded"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
                    .filter { ($0["disabled"] as? Bool) != true }
                    .map { p in
                        "\(formEncode(convert(p["key"] as? String ?? "", label: label)))=\(formEncode(convert(stringValue(p["value"]) ?? "", label: label)))"
                    }
                if !pairs.isEmpty {
                    body = pairs.joined(separator: "&")
                    setContentType("application/x-www-form-urlencoded")
                }
            case "formdata":
                let fields = (b["formdata"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter { ($0["disabled"] as? Bool) != true }
                if !fields.isEmpty {
                    let boundary = "WebAppBoundary"
                    var lines: [String] = []
                    for f in fields {
                        let key = convert(f["key"] as? String ?? "", label: label)
                        lines.append("--\(boundary)")
                        if (f["type"] as? String) == "file" {
                            let srcs: [String] = (f["src"] as? [String]) ?? [(f["src"] as? String)].compactMap { $0 }
                            let src = srcs.first ?? ""
                            let fileName = src.isEmpty ? "file" : (src as NSString).lastPathComponent
                            lines.append("Content-Disposition: form-data; name=\"\(key)\"; filename=\"\(fileName)\"")
                            if let ct = f["contentType"] as? String, !ct.isEmpty { lines.append("Content-Type: \(ct)") }
                            lines.append("")
                            lines.append("< ./" + fileName)
                            report.warn("Form file \"\(src.isEmpty ? key : src)\" is referenced as ./\(fileName) — copy the file next to the .http file", request: label)
                            if srcs.count > 1 { report.warn("Only the first of \(srcs.count) files of form field \"\(key)\" is imported", request: label) }
                        } else {
                            lines.append("Content-Disposition: form-data; name=\"\(key)\"")
                            if let ct = f["contentType"] as? String, !ct.isEmpty { lines.append("Content-Type: \(ct)") }
                            lines.append("")
                            lines.append(convert(stringValue(f["value"]) ?? "", label: label))
                        }
                    }
                    lines.append("--\(boundary)--")
                    body = lines.joined(separator: "\n")
                    headers.removeAll { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
                    headers.append(.init(name: "Content-Type", value: "multipart/form-data; boundary=\(boundary)"))
                }
            case "file":
                if let src = (b["file"] as? [String: Any])?["src"] as? String, !src.isEmpty {
                    let fileName = (src as NSString).lastPathComponent
                    body = "< ./" + fileName
                    report.warn("Body file \"\(src)\" is referenced as ./\(fileName) — copy the file next to the .http file", request: label)
                }
            case "graphql":
                let g = b["graphql"] as? [String: Any] ?? [:]
                let query = convert(g["query"] as? String ?? "", label: label)
                let variables = (g["variables"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if method == "POST" {
                    method = "GRAPHQL"
                    headers.removeAll { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
                    body = query + (variables.isEmpty ? "" : "\n\n" + convert(variables, label: label))
                } else {
                    var obj = "{\"query\": \(PostmanJSON.quote(query))"
                    if !variables.isEmpty { obj += ", \"variables\": \(variables)" }
                    body = obj + "}"
                    setContentType("application/json")
                }
            case let mode?:
                report.warn("Body mode \"\(mode)\" is not supported", request: label)
            case nil:
                break
            }
        }

        // Postman prunes bodies of GET/HEAD/COPY/PURGE/UNLOCK unless `disableBodyPruning` is set.
        let pruned = ["GET", "HEAD", "COPY", "PURGE", "UNLOCK"].contains(method.uppercased())
        if body != nil, pruned {
            let keep = ((item["protocolProfileBehavior"] as? [String: Any])?["disableBodyPruning"] as? Bool) == true
            if keep {
                report.warn("\(method) request with a body (disableBodyPruning): URLSession on Apple platforms refuses to send it", request: label)
            } else {
                body = nil
                headers = headersWithoutBody
            }
        }

        // Auth (request → folders → collection).
        applyAuth(effectiveAuth(req: req, parents: parents), headers: &headers, url: &url, tags: &out.tags, method: method, label: label)

        // Settings.
        if let ppb = item["protocolProfileBehavior"] as? [String: Any] {
            if (ppb["followRedirects"] as? Bool) == false { out.tags.append("no-redirect") }
            if (ppb["disableCookies"] as? Bool) == true { out.tags.append("no-cookie-jar") }
        }

        // Scripts (collection → folders → request).
        out.preRequestScript = scripts(listen: "prerequest", item: item, parents: parents, requestName: name, label: label)
        out.responseScript = scripts(listen: "test", item: item, parents: parents, requestName: name, label: label)

        out.method = method
        out.url = url
        out.headers = headers
        out.body = body
        let key = layout == .singleFile ? "" : (folderPath.first ?? "")
        if fileRequests[key] == nil { fileOrder.append(key) }
        fileRequests[key, default: []].append(out)
    }

    // MARK: URL

    mutating func buildURL(_ v: Any?, label: String) -> String {
        var raw: String
        var pathVariables: [String: String] = [:]
        if let s = v as? String {
            raw = s
        } else if let u = v as? [String: Any] {
            if let r = u["raw"] as? String, !r.isEmpty {
                raw = r
            } else {
                let proto = (u["protocol"] as? String).map { $0 + "://" } ?? ""
                let host = (u["host"] as? [Any])?.compactMap { $0 as? String }.joined(separator: ".") ?? (u["host"] as? String ?? "")
                let port = (u["port"] as? String).map { ":" + $0 } ?? ""
                let path = (u["path"] as? [Any])?.compactMap { ($0 as? String) ?? (($0 as? [String: Any])?["value"] as? String) }.joined(separator: "/")
                    ?? (u["path"] as? String ?? "")
                raw = proto + host + port + (path.isEmpty ? "" : "/" + path)
                let query = (u["query"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter { ($0["disabled"] as? Bool) != true }
                    .map { q in "\(q["key"] as? String ?? "")" + ((q["value"] as? String).map { "=" + $0 } ?? "") }
                if !query.isEmpty { raw += "?" + query.joined(separator: "&") }
            }
            for case let pv as [String: Any] in u["variable"] as? [Any] ?? [] {
                if let k = pv["key"] as? String { pathVariables[k] = stringValue(pv["value"]) ?? "" }
            }
        } else {
            raw = ""
            report.warn("Request has no URL", request: label)
        }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // `:name` path variables → their value or `{{name}}`.
        var head = ""
        var rest = raw
        if let r = raw.range(of: "://") {
            head = String(raw[..<r.upperBound])
            rest = String(raw[r.upperBound...])
        }
        let queryStart = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? rest.endIndex
        let pathPart = String(rest[..<queryStart])
        let tail = String(rest[queryStart...])
        let segments = pathPart.components(separatedBy: "/").enumerated().map { i, seg -> String in
            guard i > 0, seg.hasPrefix(":"), seg.count > 1 else { return seg }
            let name = String(seg.dropFirst())
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return seg }
            if let value = pathVariables[name], !value.isEmpty { return value }
            return "{{\(name)}}"
        }
        return convert(head + segments.joined(separator: "/") + tail, label: label)
    }

    // MARK: Variables in text

    /// Converts Postman dynamic variables; other `{{name}}` references are the same in both formats.
    mutating func convert(_ text: String, label: String) -> String {
        guard text.contains("{{$") else { return text }
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{$") {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "}}") else { out += rest[open.lowerBound...]; rest = ""; break }
            let name = "$" + rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if let mapped = PostmanImporter.dynamicVariables[name] {
                out += "{{\(mapped)}}"
            } else if let approx = PostmanImporter.approximateDynamic(name) {
                out += "{{\(approx)}}"
                report.warn("Dynamic variable {{\(name)}} approximated as {{\(approx)}}", request: label)
            } else {
                out += "{{\(name)}}"
                report.warn("Dynamic variable {{\(name)}} has no JetBrains equivalent", request: label)
            }
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    func formEncode(_ s: String) -> String {
        // Keep `{{variables}}` intact, encode everything else like a form value.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~*"))
        var out = ""
        var rest = Substring(s)
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            out += String(rest[..<open.lowerBound]).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            out += rest[open.lowerBound..<close.upperBound]
            rest = rest[close.upperBound...]
        }
        return out + (String(rest).addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }

    // MARK: Auth

    func effectiveAuth(req: [String: Any], parents: [PostmanImporter.Node]) -> [String: Any]? {
        if let a = req["auth"] as? [String: Any], (a["type"] as? String) != "inherit" { return a }
        for p in parents.reversed() {
            if let a = p.json["auth"] as? [String: Any], (a["type"] as? String) != "inherit" { return a }
        }
        return nil
    }

    /// v2.1: `"bearer": [{"key": "token", "value": "…"}]`; v2.0: `"bearer": {"token": "…"}`.
    func authParams(_ auth: [String: Any], _ type: String) -> [String: String] {
        var out: [String: String] = [:]
        if let list = auth[type] as? [Any] {
            for case let p as [String: Any] in list {
                if let k = p["key"] as? String { out[k] = stringValue(p["value"]) ?? "" }
            }
        } else if let dict = auth[type] as? [String: Any] {
            for (k, v) in dict { out[k] = stringValue(v) ?? "" }
        }
        return out
    }

    mutating func applyAuth(_ auth: [String: Any]?, headers: inout [ImportedRequest.Header], url: inout String, tags: inout [String],
                            method requestMethod: String = "GET", label: String) {
        guard let auth, let type = auth["type"] as? String, type != "noauth" else { return }
        let hasAuthorization = headers.contains { !$0.disabled && $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }
        let p = authParams(auth, type).mapValues { convert($0, label: label) }
        switch type {
        case "bearer":
            if !hasAuthorization { headers.append(.init(name: "Authorization", value: "Bearer \(p["token"] ?? "")")) }
        case "basic":
            let user = p["username"] ?? "", pass = p["password"] ?? ""
            guard !hasAuthorization else { return }
            if user.contains(" ") || pass.contains(" ") || user.isEmpty {
                headers.append(.init(name: "Authorization", value: "Basic " + Data("\(user):\(pass)".utf8).base64EncodedString()))
                if user.contains("{{") || pass.contains("{{") {
                    report.warn("Basic auth with variables and spaces was base64-encoded at import time", request: label)
                }
            } else {
                headers.append(.init(name: "Authorization", value: "Basic \(user) \(pass)"))
            }
        case "apikey":
            let key = p["key"] ?? "X-API-Key", value = p["value"] ?? ""
            if (p["in"] ?? "header") == "query" {
                url += (url.contains("?") ? "&" : "?") + "\(key)=\(value)"
            } else if !headers.contains(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame }) {
                headers.append(.init(name: key, value: value))
            }
        case "oauth2":
            guard !hasAuthorization else { return }
            if let id = oauthProfile(p, label: label) {
                headers.append(.init(name: "Authorization", value: "Bearer {{$auth.token(\"\(id)\")}}"))
            } else if let token = p["accessToken"], !token.isEmpty {
                headers.append(.init(name: "Authorization", value: "Bearer \(token)"))
            } else {
                report.warn("OAuth 2.0 auth without token URL could not be converted", request: label)
            }
        case "digest":
            // JetBrains syntax; realm / nonce / qop come from the server's challenge at run time.
            guard !hasAuthorization else { return }
            let user = p["username"] ?? "", pass = p["password"] ?? ""
            if user.isEmpty || user.contains(" ") || pass.contains(" ") {
                report.warn("Digest auth: user names or passwords with spaces cannot be written as `Authorization: Digest user password`", request: label)
            } else {
                headers.append(.init(name: "Authorization", value: "Digest \(user) \(pass)"))
            }
            let algorithm = (p["algorithm"] ?? "MD5").uppercased()
            if !DigestAuth.supportedAlgorithms.contains(algorithm) {
                report.warn("Digest algorithm \(algorithm) is not supported (MD5 and SHA-256 are)", request: label)
            }
        case "oauth1":
            guard !hasAuthorization else { return }
            var pairs: [(String, String)] = [("consumerKey", p["consumerKey"] ?? ""), ("consumerSecret", p["consumerSecret"] ?? "")]
            if let t = p["token"], !t.isEmpty { pairs.append(("token", t)) }
            if let t = p["tokenSecret"], !t.isEmpty { pairs.append(("tokenSecret", t)) }
            let signature = (p["signatureMethod"] ?? "HMAC-SHA1").uppercased()
            if signature != "HMAC-SHA1" { pairs.append(("signatureMethod", signature)) }
            if !OAuth1Signer.supportedMethods.contains(signature) {
                report.warn("OAuth 1.0 signature method \(signature) is not supported (HMAC-SHA1/256/512 and PLAINTEXT are)", request: label)
            }
            if let r = p["realm"], !r.isEmpty { pairs.append(("realm", r)) }
            if let c = p["callback"], !c.isEmpty { pairs.append(("callback", c)) }
            if let v = p["verifier"], !v.isEmpty { pairs.append(("verifier", v)) }
            if let v = p["version"], v.isEmpty { pairs.append(("version", "")) }
            if (p["addParamsToHeader"] ?? "true") == "false" {
                pairs.append(("in", ["GET", "HEAD", "DELETE"].contains(requestMethod.uppercased()) ? "query" : "body"))
            }
            if (p["includeBodyHash"] ?? "false") == "true" {
                report.warn("OAuth 1.0 oauth_body_hash is not supported — the request is signed without it", request: label)
            }
            tags.append("oauth1 " + AuthTagParser.format(pairs))
        case "awsv4":
            var pairs: [(String, String)] = [("accessKey", p["accessKey"] ?? ""), ("secretKey", p["secretKey"] ?? ""),
                                             ("region", (p["region"] ?? "").isEmpty ? "us-east-1" : p["region"]!),
                                             ("service", p["service"] ?? "")]
            if let t = p["sessionToken"], !t.isEmpty { pairs.append(("sessionToken", t)) }
            if (p["service"] ?? "").isEmpty { report.warn("AWS Signature: the service name is empty — set it in the @aws-sigv4 line", request: label) }
            tags.append("aws-sigv4 " + AuthTagParser.format(pairs))
        default:
            report.warn("Auth type \"\(type)\" is not supported — the request is sent without it", request: label)
        }
    }

    /// Creates (once per distinct configuration) a JetBrains `Security.Auth` profile.
    mutating func oauthProfile(_ p: [String: String], label: String) -> String? {
        guard let tokenURL = p["accessTokenUrl"], !tokenURL.isEmpty else { return nil }
        let grant: String
        switch p["grant_type"] ?? "authorization_code" {
        case "client_credentials": grant = "Client Credentials"
        case "password_credentials", "password": grant = "Password"
        case "implicit": grant = "Implicit"
        default: grant = "Authorization Code"
        }
        let fingerprint = [grant, tokenURL, p["authUrl"] ?? "", p["clientId"] ?? "", p["scope"] ?? ""].joined(separator: "|")
        if let id = authProfileIDs[fingerprint] { return id }
        let base = slug(collectionName).isEmpty ? "postman" : slug(collectionName)
        var id = base
        var n = 2
        while authProfileIDs.values.contains(id) { id = "\(base)-\(n)"; n += 1 }
        authProfileIDs[fingerprint] = id

        var pairs: [(String, OrderedJSON)] = [("Type", .string("OAuth2")), ("Grant Type", .string(grant))]
        if let a = p["authUrl"], !a.isEmpty { pairs.append(("Auth URL", .string(a))) }
        pairs.append(("Token URL", .string(tokenURL)))
        if let c = p["clientId"], !c.isEmpty { pairs.append(("Client ID", .string(c))) }
        if let s = p["scope"], !s.isEmpty { pairs.append(("Scope", .string(s))) }
        if let r = p["redirect_uri"] ?? p["callBackUrl"], !r.isEmpty { pairs.append(("Redirect URL", .string(r))) }
        if p["grant_type"] == "authorization_code_with_pkce" { pairs.append(("PKCE", .bool(true))) }
        if grant == "Password" {
            if let u = p["username"] { pairs.append(("Username", .string(u))) }
        }
        if p["client_authentication"] == "body" { pairs.append(("Client Credentials", .string("in body"))) }
        var secretPairs: [(String, OrderedJSON)] = []
        if let s = p["clientSecret"], !s.isEmpty { secretPairs.append(("Client Secret", .string(s))) }
        if grant == "Password", let pw = p["password"], !pw.isEmpty { secretPairs.append(("Password", .string(pw))) }

        // Profiles live per environment: every existing one, or a new "dev".
        var envs = publicDoc.environmentNames
        if envs.isEmpty {
            envs = ["dev"]
            publicDoc.addEnvironment("dev")
            report.environments.append("dev")
        }
        for env in envs {
            publicDoc.setAuthEntry(.object(pairs), id: id, in: env)
            if !secretPairs.isEmpty { privateDoc.setAuthEntry(.object(secretPairs), id: id, in: env); envChanged.priv = true }
        }
        envChanged.pub = true
        report.authProfiles += 1
        if grant == "Implicit" { report.warn("OAuth 2.0 implicit grant is not supported by Teapot yet (profile \"\(id)\")", request: label) }
        return id
    }

    func slug(_ s: String) -> String {
        let lowered = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(lowered).split(separator: "-").joined(separator: "-")
    }

    // MARK: Scripts

    mutating func scripts(listen: String, item: [String: Any], parents: [PostmanImporter.Node], requestName: String, label: String) -> String? {
        var chunks: [(origin: String, code: String)] = []
        for (i, p) in parents.enumerated() {
            let code = eventScript(p.json, listen: listen)
            if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                chunks.append((i == 0 ? "collection \"\(p.name)\"" : "folder \"\(p.name)\"", code))
            }
        }
        let own = eventScript(item, listen: listen)
        if !own.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { chunks.append(("", own)) }
        guard !chunks.isEmpty else { return nil }
        var parts: [String] = []
        let translator = PostmanScriptTranslator(requestName: requestName, kind: listen == "test" ? .test : .preRequest)
        var complete = true
        for chunk in chunks {
            let out = translator.translate(chunk.code)
            report.todoLines += out.todoLines
            if !out.isComplete { complete = false }
            for note in out.notes { report.warn("\(listen == "test" ? "Test" : "Pre-request") script: \(note)", request: label) }
            parts.append((chunk.origin.isEmpty ? "" : "// From the \(chunk.origin) script\n") + out.code)
        }
        report.scripts += 1
        if complete { report.scriptsFullyTranslated += 1 }
        return parts.joined(separator: "\n\n")
    }

    func eventScript(_ json: [String: Any], listen: String) -> String {
        guard let events = json["event"] as? [Any] else { return "" }
        var code: [String] = []
        for case let e as [String: Any] in events where (e["listen"] as? String) == listen && (e["disabled"] as? Bool) != true {
            if let script = e["script"] as? [String: Any] {
                code.append(PostmanImporter.scriptText(script["exec"]))
            }
        }
        return code.joined(separator: "\n")
    }

    // MARK: Output

    mutating func finish() -> ImportResult {
        var files: [ImportedFile] = []
        let dir = PostmanJSON.fileName(collectionName)
        var used = Set<String>()
        for key in fileOrder {
            guard let reqs = fileRequests[key] else { continue }
            var base = key.isEmpty ? dir : PostmanJSON.fileName(key)
            if base.isEmpty { base = "requests" }
            var name = base
            var n = 2
            while used.contains(name.lowercased()) { name = "\(base) \(n)"; n += 1 }
            used.insert(name.lowercased())
            var header = ["Imported from the Postman collection \"\(collectionName)\"" + (key.isEmpty ? "" : ", folder \"\(key)\"") + "."]
            if files.isEmpty, let d = collectionDescription { header.append(""); header += d.components(separatedBy: "\n") }
            let path = layout == .singleFile ? "\(name).http" : "\(dir)/\(name).http"
            files.append(ImportedFile(path: path, contents: HTTPWriter.render(reqs, header: header)))
        }
        report.files = files.count
        return ImportResult(files: files,
                            publicEnvironment: envChanged.pub ? publicDoc : nil,
                            privateEnvironment: envChanged.priv ? privateDoc : nil,
                            report: report)
    }
}

enum PostmanJSON {
    static func quote(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s])
        let arr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    /// A safe file / folder name.
    static func fileName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = s.unicodeScalars.map { bad.contains($0) ? "-" : String($0) }.joined()
        return cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " .")).prefix(80).description
    }
}
