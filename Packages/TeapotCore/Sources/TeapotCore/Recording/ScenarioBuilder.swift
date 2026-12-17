import Foundation

/// How a recorded flow is written as a `.http` scenario.
public struct ScenarioOptions: Hashable, Sendable {
    public enum Goal: Hashable, Sendable {
        case none
        case lastStep
        /// 0-based step.
        case step(Int)
    }

    /// File name without `.http`.
    public var fileName = "recorded-flow"
    /// Environment that receives the base URLs and constants.
    public var environment = "recorded"
    public var keepUserAgent = false
    /// `<> ./responses/…` references with the recorded bodies (JetBrains response files).
    public var saveResponseExamples = false
    /// `client.test` per step: the status class of the recording (2xx, 3xx, …).
    public var addStatusTests = true
    public var goal: Goal = .lastStep
    /// `# @scenario stop-on-failure` (+ `fresh-cookies`) in the file header.
    public var stopOnFailure = true
    public var freshCookieJar = true

    public init() {}

    func goalStep(count: Int) -> Int? {
        switch goal {
        case .none: nil
        case .lastStep: count > 0 ? count - 1 : nil
        case .step(let i): (0..<count).contains(i) ? i : nil
        }
    }
}

/// `scheme://host[:port]` of the recording → `{{name}}` in the environment.
public struct HostVariable: Hashable, Sendable, Identifiable {
    public var host: String
    public var origin: String
    public var name: String
    public var id: String { host }
}

public struct ScenarioBuildResult: Sendable {
    public var importResult: ImportResult
    /// The scenario `.http` text (also the first file of `importResult`).
    public var httpText: String
    public var report: ImportReport
    /// One-line summary for the import sheet.
    public var summary: String
    /// Environment variables written, with the secret flag (for a Keychain move).
    public var variables: [(name: String, isSecret: Bool)]
}

/// Writes filtered, correlated exchanges as one JetBrains `.http` file plus env entries.
public enum ScenarioBuilder {
    public static let multipartBoundary = "WebAppBoundary"

    /// Base URL variables for the hosts of `steps` in order of appearance: `baseUrl`, then
    /// names from the host (`apiUrl`, `authUrl`), never clashing with `taken`.
    public static func hostVariables(for steps: [RecordedExchange], taken: Set<String> = [],
                                     existing: (String) -> String? = { _ in nil }) -> [HostVariable] {
        var out: [HostVariable] = []
        var used = Set<String>()
        for e in steps {
            guard let host = e.hostKey, let origin = e.originURL, !out.contains(where: { $0.host == host }) else { continue }
            var candidates = ["baseUrl"]
            let label = host.split(separator: ":")[0].split(separator: ".").first.map(String.init) ?? ""
            if let n = CorrelationEngine.variableName(fromKey: label), !label.allSatisfy(\.isNumber), !["www", "localhost"].contains(label) {
                candidates.append(n + "Url")
            }
            var chosen: String?
            for c in candidates where !used.contains(c) {
                // An env variable with the same name is fine when it holds the same origin.
                if taken.contains(c), existing(c) != origin { continue }
                chosen = c
                break
            }
            if chosen == nil {
                var n = 2
                while used.contains("baseUrl\(n)") || (taken.contains("baseUrl\(n)") && existing("baseUrl\(n)") != origin) { n += 1 }
                chosen = "baseUrl\(n)"
            }
            used.insert(chosen!)
            out.append(HostVariable(host: host, origin: origin, name: chosen!))
        }
        return out
    }

    public static func build(steps: [RecordedExchange], analysis: CorrelationAnalysis, accepted: Set<String>,
                             hosts: [HostVariable], options: ScenarioOptions, sourceName: String,
                             publicEnvironment: EnvironmentDocument? = nil,
                             privateEnvironment: EnvironmentDocument? = nil) -> ScenarioBuildResult {
        var report = ImportReport()
        report.source = sourceName
        let correlations = analysis.correlations.filter { accepted.contains($0.id) }

        // Location → variable name per step.
        var replacements: [Int: [RequestValueLocation: String]] = [:]
        for c in correlations {
            for use in c.uses { replacements[use.step, default: [:]][use.location] = c.name }
        }
        for k in analysis.constants {
            for use in k.uses where replacements[use.step]?[use.location] == nil {
                replacements[use.step, default: [:]][use.location] = k.name
            }
        }
        var producers: [Int: [Correlation]] = [:]
        for c in correlations { producers[c.producerStep, default: []].append(c) }

        let goalStep = options.goalStep(count: steps.count)
        var requests: [ImportedRequest] = []
        var extraFiles: [ImportedFile] = []
        for (step, e) in steps.enumerated() {
            var label = "\(step + 1). \(e.method) \(displayPath(e.url))"
            var r = writeRequest(e, step: step, replacements: replacements[step] ?? [:], hosts: hosts, options: options,
                                 report: &report, label: label)
            label = "\(step + 1). \(e.method) \(writtenPath(r.url))"
            var script: [String] = []
            if let response = e.response, response.status > 0 {
                if step == goalStep {
                    let known = Dictionary(correlations.filter { $0.producerStep < step }.map { ($0.value, $0.name) }) { a, _ in a }
                    script += goalTest(response: response, title: "Goal: \(e.method) \(writtenPath(r.url)) → \(response.status)",
                                       known: known)
                } else if options.addStatusTests {
                    script += statusTest(response.status)
                }
            }
            for c in producers[step] ?? [] {
                script.append("client.global.set(\(OrderedJSON.quote(c.name)), \(extraction(c.source, response: e.response)));")
            }
            if !script.isEmpty { r.responseScript = script.joined(separator: "\n") }
            if (300..<400).contains(e.response?.status ?? 0) { r.tags.append("no-redirect") }
            if let response = e.response {
                r.comments.append("Recorded: \(response.status)\(response.statusText.isEmpty ? "" : " " + response.statusText)"
                                  + (response.mimeType.map { " · " + MimeType.essence($0) } ?? ""))
                if options.saveResponseExamples, let body = response.body, !body.isEmpty {
                    let ext = response.isJSON ? "json" : (MimeType.essence(response.mimeType).contains("html") ? "html" : "txt")
                    let slug = PostmanJSON.fileName(displayPath(e.url).replacingOccurrences(of: "/", with: "-"))
                        .replacingOccurrences(of: " ", with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                    let file = "responses/\(options.fileName)/\(String(format: "%02d", step + 1))-\(e.method.lowercased())-\(slug.prefix(40)).\(response.status).\(ext)"
                    r.responseReferences.append("./" + file)
                    extraFiles.append(ImportedFile(path: file, contents: response.isJSON ? (JSONFormatter.prettyPrint(body) ?? body) : body))
                }
            }
            r.name = label
            requests.append(r)
        }

        var header = ["Recorded flow: \(sourceName) — \(steps.count) request\(steps.count == 1 ? "" : "s"), "
                      + "\(correlations.count) correlated value\(correlations.count == 1 ? "" : "s"), "
                      + "\(analysis.constants.count) environment variable\(analysis.constants.count == 1 ? "" : "s")."]
        header.append("Environment \"\(options.environment)\": " + hosts.map { "{{\($0.name)}} = \($0.origin)" }.joined(separator: ", "))
        header.append("Values created by the server (tokens, ids, CSRF) are read from responses with client.global.set and")
        header.append("sent as {{variables}}; credentials live in http-client.private.env.json (or the Keychain).")
        header.append("")
        header.append("WARNING: running this flow again repeats its side effects. A scheduled \"place order\" creates real")
        header.append("orders: point it at staging / test payments, or add a cleanup step at the end.")
        if options.stopOnFailure || options.freshCookieJar {
            header.append("")
            header.append("Teapot runs the file as a scenario (Run All stops at the first failing step; ijhttp ignores this comment):")
            var words = ["@scenario"]
            if options.stopOnFailure { words.append("stop-on-failure") }
            if options.freshCookieJar { words.append("fresh-cookies") }
            header.append(words.joined(separator: " "))
        }
        let httpText = HTTPWriter.render(requests, header: header)

        // Environment files.
        var publicDoc = publicEnvironment ?? EnvironmentDocument(kind: .publicFile)
        var privateDoc = privateEnvironment ?? EnvironmentDocument(kind: .privateFile)
        var privateChanged = false
        publicDoc.addEnvironment(options.environment)
        for h in hosts { publicDoc.setString(h.origin, name: h.name, in: options.environment) }
        var variables: [(String, Bool)] = hosts.map { ($0.name, false) }
        for k in analysis.constants {
            if k.isSecret {
                privateDoc.setString(k.value, name: k.name, in: options.environment)
                privateChanged = true
                report.secretVariables += 1
            } else {
                publicDoc.setString(k.value, name: k.name, in: options.environment)
            }
            variables.append((k.name, k.isSecret))
        }
        report.variables = variables.count
        report.requests = steps.count
        report.environments = [options.environment]
        let fileName = options.fileName.hasSuffix(".http") ? options.fileName : options.fileName + ".http"
        let files = [ImportedFile(path: fileName, contents: httpText)] + extraFiles
        report.files = files.count
        let result = ImportResult(files: files, publicEnvironment: publicDoc,
                                  privateEnvironment: privateChanged ? privateDoc : nil, report: report)
        let summary = "\(steps.count) requests · \(correlations.count) correlated · \(analysis.constants.count) env variable\(analysis.constants.count == 1 ? "" : "s")"
            + (report.secretVariables > 0 ? " (\(report.secretVariables) secret)" : "")
        return ScenarioBuildResult(importResult: result, httpText: httpText, report: report, summary: summary, variables: variables)
    }

    // MARK: Requests

    /// `{{baseUrl}}/carts/{{cartId}}?x=1` → `/carts/{{cartId}}`.
    static func writtenPath(_ url: String) -> String {
        var s = url
        if s.hasPrefix("{{"), let close = s.range(of: "}}") { s = String(s[close.upperBound...]) }
        else if let scheme = s.range(of: "://") {
            s = String(s[scheme.upperBound...])
            s = s.firstIndex(of: "/").map { String(s[$0...]) } ?? "/"
        }
        if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
        return s.isEmpty ? "/" : s
    }

    static func displayPath(_ url: String) -> String {
        guard let c = URLComponents(string: url) else { return url }
        let p = c.percentEncodedPath
        return p.isEmpty ? "/" : p
    }

    static func writeRequest(_ e: RecordedExchange, step: Int, replacements: [RequestValueLocation: String], hosts: [HostVariable],
                             options: ScenarioOptions, report: inout ImportReport, label: String) -> ImportedRequest {
        func v(_ name: String) -> String { "{{\(name)}}" }
        // URL.
        var url = e.url
        if let c = URLComponents(string: e.url), let host = e.hostKey, let hv = hosts.first(where: { $0.host == host }) {
            let segments = CorrelationEngine.pathSegments(of: e.url)
            var path = ""
            if !segments.isEmpty {
                path = "/" + segments.enumerated().map { i, s in replacements[.pathSegment(i)].map(v) ?? s }.joined(separator: "/")
            } else if c.percentEncodedPath == "/" {
                path = "/"
            }
            var query = ""
            if let items = c.percentEncodedQueryItems, !items.isEmpty {
                var seen: [String: Int] = [:]
                query = "?" + items.map { item in
                    let name = item.name.removingPercentEncoding ?? item.name
                    let n = seen[name, default: 0]
                    seen[name] = n + 1
                    guard let value = item.value else { return item.name }
                    return item.name + "=" + (replacements[.query(name: name, occurrence: n)].map(v) ?? value)
                }.joined(separator: "&")
            }
            url = v(hv.name) + path + query
        }
        var r = ImportedRequest(method: e.method, url: url)

        // Headers.
        let type = MimeType.essence(e.contentType)
        let rewritesMultipart = type.hasPrefix("multipart/") && !e.bodyIsHTTPText
        for h in e.requestHeaders {
            let lower = h.name.lowercased()
            if RecordingHeaders.isDropped(lower, keepUserAgent: options.keepUserAgent) { continue }
            var value = h.value
            if lower == "authorization" {
                let parts = h.value.split(separator: " ", maxSplits: 1).map(String.init)
                if parts.count == 2, parts[0].lowercased() == "basic", let (user, pass) = CorrelationEngine.basicCredentials(parts[1]) {
                    let u = replacements[.basicAuth(part: 0)].map(v) ?? user
                    let p = replacements[.basicAuth(part: 1)].map(v) ?? pass
                    if !u.contains(" "), !p.contains(" ") { value = "Basic \(u) \(p)" }
                } else if parts.count == 2, let name = replacements[.authorization(scheme: parts[0])] {
                    value = parts[0] + " " + v(name)
                } else if let name = replacements[.header(lower)] {
                    value = v(name)
                }
            } else if let name = replacements[.header(lower)] {
                value = v(name)
            } else if lower == "origin", let hv = hosts.first(where: { $0.origin == h.value.lowercased() }) {
                value = v(hv.name)
            }
            if lower == "content-type", rewritesMultipart { value = "multipart/form-data; boundary=\(multipartBoundary)" }
            if r.headers.contains(where: { $0.name.caseInsensitiveCompare(h.name) == .orderedSame && $0.value == value }) { continue }
            r.headers.append(.init(name: h.name, value: value))
        }
        if e.contentType != nil, r.header("Content-Type") == nil, e.requestBody != nil || !e.formParams.isEmpty {
            r.headers.append(.init(name: "Content-Type", value: rewritesMultipart ? "multipart/form-data; boundary=\(multipartBoundary)" : e.contentType!))
        }

        // Body.
        if e.bodyIsHTTPText {
            r.body = e.requestBody
        } else if MimeType.isJSON(type) || (type.isEmpty && CorrelationEngine.looksLikeJSON(e.requestBody ?? "")),
                  let body = e.requestBody {
            r.body = jsonBody(body, replacements: replacements)
        } else if type == "application/x-www-form-urlencoded" {
            r.body = formBody(e, replacements: replacements)
        } else if rewritesMultipart {
            let fields = CorrelationEngine.multipartFields(e)
            var lines: [String] = []
            var seen: [String: Int] = [:]
            for p in fields {
                lines.append("--\(multipartBoundary)")
                var disposition = "Content-Disposition: form-data; name=\"\(p.name)\""
                if let f = p.fileName { disposition += "; filename=\"\(f)\"" }
                lines.append(disposition)
                if let t = p.contentType, !t.isEmpty { lines.append("Content-Type: \(t)") }
                lines.append("")
                if let f = p.fileName {
                    lines.append("< ./" + f)
                    report.warn("The file \"\(f)\" is not part of the recording: put it next to the .http file (multipart field \"\(p.name)\")",
                                request: label)
                } else {
                    let n = seen[p.name, default: 0]
                    seen[p.name] = n + 1
                    lines.append(replacements[.multipartField(name: p.name, occurrence: n)].map(v) ?? p.value)
                }
            }
            if fields.isEmpty {
                report.warn("The multipart body was not in the recording", request: label)
            } else {
                lines.append("--\(multipartBoundary)--")
                r.body = lines.joined(separator: "\n")
            }
        } else if let body = e.requestBody {
            r.body = body
        } else if !["GET", "HEAD", "DELETE", "OPTIONS"].contains(e.method), !type.isEmpty {
            report.warn("The request body (\(type)) was not in the recording (binary or left out by the browser)", request: label)
        }
        return r
    }

    static func jsonBody(_ text: String, replacements: [RequestValueLocation: String]) -> String {
        guard let json = try? OrderedJSON.parse(text) else { return text }
        var stringMarks: [String: String] = [:]
        var numberMarks: [String: String] = [:]
        func walk(_ value: OrderedJSON, _ path: [JSONPathComponent]) -> OrderedJSON {
            switch value {
            case .string, .number:
                guard let name = replacements[.jsonBody(path)] else { return value }
                let mark = "__teapot_var_\(stringMarks.count + numberMarks.count)__"
                if case .number = value { numberMarks[mark] = name } else { stringMarks[mark] = name }
                return .string(mark)
            case .array(let a): return .array(a.enumerated().map { walk($1, path + [.index($0)]) })
            case .object(let o): return .object(o.map { ($0.0, walk($0.1, path + [.key($0.0)])) })
            default: return value
            }
        }
        guard !replacements.keys.contains(where: { if case .jsonBody = $0 { return true } else { return false } }) else {
            var out = walk(json, []).formatted()
            for (mark, name) in stringMarks { out = out.replacingOccurrences(of: "\"\(mark)\"", with: "\"{{\(name)}}\"") }
            for (mark, name) in numberMarks { out = out.replacingOccurrences(of: "\"\(mark)\"", with: "{{\(name)}}") }
            return out
        }
        return json.formatted()
    }

    static func formBody(_ e: RecordedExchange, replacements: [RequestValueLocation: String]) -> String {
        var seen: [String: Int] = [:]
        let raw: [(String, String)] = (e.requestBody == nil && !e.formParams.isEmpty)
            ? e.formParams.map { (FormBody.encode($0.name), FormBody.encode($0.value)) }
            : FormBody.pairs(e.requestBody ?? "")
        return raw.map { name, value in
            let decoded = FormBody.decode(name)
            let n = seen[decoded, default: 0]
            seen[decoded] = n + 1
            if let v = replacements[.formField(name: decoded, occurrence: n)] { return "\(name)={{\(v)}}" }
            return "\(name)=\(value)"
        }.joined(separator: "&")
    }

    // MARK: Scripts

    static func statusTest(_ status: Int) -> [String] {
        let low = status / 100 * 100
        return [
            "client.test(\"Status \(status / 100)xx (recorded \(status))\", () => {",
            "    client.assert(response.status >= \(low) && response.status < \(low + 100), \"Expected \(status / 100)xx, got \" + response.status);",
            "});",
        ]
    }

    /// `known`: values of earlier correlations (value → variable), compared with the variable.
    static func goalTest(response: RecordedResponse, title: String, known: [String: String] = [:]) -> [String] {
        var lines = [
            "client.test(\(OrderedJSON.quote(title)), () => {",
            "    client.assert(response.status === \(response.status), \"Expected \(response.status), got \" + response.status);",
        ]
        if response.isJSON, let body = response.body, let json = try? OrderedJSON.parse(body), let pairs = json.objectPairs {
            for (key, value) in pairs.prefix(8) {
                let access = "response.body" + [JSONPathComponent.key(key)].jsAccessors
                if let text = value.scalarText, let name = known[text] {
                    lines.append("    client.assert(String(\(access)) === String(client.global.get(\(OrderedJSON.quote(name)))), \(OrderedJSON.quote(key + " is not {{" + name + "}}: ")) + \(access));")
                    continue
                }
                switch value {
                case .string(let s) where CorrelationEngine.classify(s) == nil && s.count <= 24 && !s.isEmpty:
                    lines.append("    client.assert(\(access) === \(OrderedJSON.quote(s)), \(OrderedJSON.quote(key + ": ")) + \(access));")
                case .null:
                    continue
                default:
                    lines.append("    client.assert(\(access) !== undefined && \(access) !== null, \(OrderedJSON.quote(key + " missing")));")
                }
            }
        }
        lines.append("});")
        return lines
    }

    /// The JavaScript expression that reads a source from `response`.
    public static func extraction(_ source: ResponseValueSource, response: RecordedResponse?) -> String {
        func regexEscape(_ s: String) -> String {
            var out = ""
            for ch in s {
                if "\\^$.|?*+()[]{}/".contains(ch) { out.append("\\") }
                out.append(ch)
            }
            return out
        }
        switch source {
        case .jsonBody(let path):
            let base = (response?.isJSON ?? true) ? "response.body" : "JSON.parse(response.body)"
            return base + path.jsAccessors
        case .header(let name):
            return "response.headers.valueOf(\(OrderedJSON.quote(name)))"
        case .urlPathSegment(let header, let anchor):
            let pattern = anchor.map { "\\/" + regexEscape($0) + "\\/([^\\/?#]+)" } ?? "^(?:[a-z]+:\\/\\/[^\\/]+)?\\/([^\\/?#]+)"
            return "decodeURIComponent(response.headers.valueOf(\(OrderedJSON.quote(header))).match(/\(pattern)/)[1])"
        case .urlQuery(let header, let name):
            return "decodeURIComponent(response.headers.valueOf(\(OrderedJSON.quote(header))).match(/[?&]\(regexEscape(name))=([^&#]*)/)[1])"
        case .htmlHiddenInput(let name):
            return "String(response.body).match(/<input[^>]*name=[\"']\(regexEscape(name))[\"'][^>]*>/i)[0].match(/value=[\"']([^\"']*)[\"']/i)[1]"
        case .htmlMeta(let name):
            return "String(response.body).match(/<meta[^>]*(?:name|property)=[\"']\(regexEscape(name))[\"'][^>]*>/i)[0].match(/content=[\"']([^\"']*)[\"']/i)[1]"
        }
    }
}

// MARK: - Import session

/// A recording being imported: parsed exchanges, the filter, the correlation analysis and
/// the user's accept / reject choices. `build` produces the files.
public struct RecordingImport: Sendable {
    public enum Kind: String, Sendable { case har = "HAR", curl = "cURL commands" }

    public var kind: Kind
    public var sourceName: String
    public var all: [RecordedExchange]
    public var parseWarnings: [String]
    public var filter: RecordingFilter
    public var options = ScenarioOptions()
    /// Correlation ids the user turned off / on (against their default).
    public var rejected: Set<String> = []
    public var acceptedOverrides: Set<String> = []

    public private(set) var steps: [RecordedExchange] = []
    public private(set) var dropped: [(exchange: RecordedExchange, reason: RecordingFilter.Reason)] = []
    public private(set) var analysis = CorrelationAnalysis()
    public private(set) var hosts: [HostVariable] = []

    public init(kind: Kind, sourceName: String, exchanges: [RecordedExchange], warnings: [String] = []) {
        self.kind = kind
        self.sourceName = sourceName
        all = exchanges
        parseWarnings = warnings
        filter = RecordingFilter()
        filter.hosts = filter.defaultHosts(exchanges)
        let base = (sourceName as NSString).deletingPathExtension
        let cleaned = PostmanJSON.fileName(base).replacingOccurrences(of: " ", with: "-").lowercased()
        options.fileName = cleaned.isEmpty ? "recorded-flow" : cleaned
    }

    /// A HAR file, or text with `curl` commands.
    public static func load(data: Data, name: String) throws -> RecordingImport {
        if HARParser.looksLikeHAR(data) {
            let rec = try HARParser.parse(data)
            return RecordingImport(kind: .har, sourceName: name, exchanges: rec.exchanges, warnings: rec.warnings)
        }
        guard let text = String(data: data, encoding: .utf8), CurlImporter.looksLikeCurl(text) else {
            throw HARParser.HARError.notHAR
        }
        return load(curlText: text, name: name)
    }

    public static func load(curlText: String, name: String = "cURL commands") -> RecordingImport {
        let parsed = MultiCurlParser.parse(curlText)
        return RecordingImport(kind: .curl, sourceName: name, exchanges: parsed.exchanges, warnings: parsed.warnings)
    }

    public var hostSummaries: [RecordingFilter.HostSummary] { filter.hostSummaries(all) }

    public func isAccepted(_ c: Correlation) -> Bool {
        c.acceptedByDefault ? !rejected.contains(c.id) : acceptedOverrides.contains(c.id)
    }

    public mutating func setAccepted(_ id: String, _ on: Bool) {
        guard let c = analysis.correlations.first(where: { $0.id == id }) else { return }
        if c.acceptedByDefault {
            if on { rejected.remove(id) } else { rejected.insert(id) }
        } else {
            if on { acceptedOverrides.insert(id) } else { acceptedOverrides.remove(id) }
        }
    }

    public var acceptedIDs: Set<String> { Set(analysis.correlations.filter(isAccepted).map(\.id)) }

    /// Re-filters and re-analyses. `publicEnvironment` / `privateEnvironment`: the workspace's
    /// env files (their variable names are not reused, since env values win over globals).
    public mutating func refresh(publicEnvironment: EnvironmentDocument? = nil, privateEnvironment: EnvironmentDocument? = nil) {
        let applied = filter.apply(all)
        steps = applied.kept
        dropped = applied.dropped
        let env = options.environment
        var taken = Set<String>()
        var existing: [String: String] = [:]
        for doc in [publicEnvironment, privateEnvironment].compactMap({ $0 }) {
            for scope in [env, EnvironmentSet.sharedKey] {
                for (name, entry) in doc.entries(in: scope) {
                    taken.insert(name)
                    if case .value(let text) = entry, scope == env { existing[name] = text }
                }
            }
        }
        hosts = ScenarioBuilder.hostVariables(for: steps, taken: taken, existing: { existing[$0] })
        analysis = CorrelationEngine.analyze(steps, reservedNames: taken.union(hosts.map(\.name)))
    }

    public func build(publicEnvironment: EnvironmentDocument? = nil, privateEnvironment: EnvironmentDocument? = nil) -> ScenarioBuildResult {
        var result = ScenarioBuilder.build(steps: steps, analysis: analysis, accepted: acceptedIDs, hosts: hosts, options: options,
                                           sourceName: sourceName, publicEnvironment: publicEnvironment,
                                           privateEnvironment: privateEnvironment)
        for w in parseWarnings { result.report.warn(w) }
        if kind == .curl {
            result.report.warn("cURL commands carry no responses: nothing could be correlated, and Cookie headers were left to the cookie jar")
        }
        result.importResult.report = result.report
        return result
    }
}
