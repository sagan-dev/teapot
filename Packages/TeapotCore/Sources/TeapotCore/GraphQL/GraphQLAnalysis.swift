import Foundation

/// Editor view of one `GRAPHQL` request in an `.http` file: where the inline document and the
/// variables block are, the parsed document, and diagnostics (syntax, validation, variables)
/// with ranges in `.http`-file UTF-16 offsets.
public struct GQLRequestAnalysis: Sendable {
    /// Absolute range of the inline document (nil when the query comes from a file).
    public var queryRange: NSRange?
    public var variablesRange: NSRange?
    public var queryText: String
    public var document: GQLDocument
    public var diagnostics: [GQLDiagnostic]
    public var parts: GQLRequestParts

    public var operations: [GQLOperation] { document.operations }

    /// - Parameters:
    ///   - fileText: the whole `.http` file (offsets are relative to it).
    ///   - queryFileText: contents of `< ./query.graphql` when the request uses one.
    public static func analyze(_ request: HTTPRequestDefinition, fileText: String, schema: GQLSchema?,
                               queryFileText: String? = nil) -> GQLRequestAnalysis? {
        guard request.method == "GRAPHQL" else { return nil }
        let parts = GQLRequestParts.split(request.body)
        let source = GQLSource(fileText)
        var base: Int?
        var queryText = queryFileText ?? ""
        if let text = parts.queryText, let line = parts.queryStartLine {
            base = source.offset(of: GQLLocation(line: line, column: 1))
            queryText = text
        }
        let parsed = GQLParser.parse(queryText)
        var diagnostics = parsed.diagnostics
        if let schema, !parsed.document.definitions.isEmpty {
            diagnostics += GQLValidator.validate(parsed.document, schema: schema)
        }
        if parsed.document.operations.isEmpty, parts.queryText != nil || queryFileText != nil {
            diagnostics.append(GQLDiagnostic(.error, "The request has no GraphQL operation.", span: GQLSpan(0, min(1, queryText.utf16.count)), rule: "Syntax"))
        }

        var variablesRange: NSRange?
        if let offset = parts.variablesOffset, let base, let vars = parts.variablesText {
            variablesRange = NSRange(location: base + offset, length: vars.utf16.count)
        } else if let vars = parts.variablesText, let line = parts.variablesStartLine {
            variablesRange = NSRange(location: source.offset(of: GQLLocation(line: line, column: 1)), length: vars.utf16.count)
        }

        // Shift document diagnostics to file offsets (only for inline documents).
        var out: [GQLDiagnostic] = []
        if let base {
            out = diagnostics.map { d in
                var c = d
                c.span = GQLSpan(base + d.span.start, base + d.span.end)
                return c
            }
        } else if let file = parts.queryFile, !diagnostics.isEmpty {
            // Point at the `< file` line.
            let line = request.body?.range.startLine ?? request.requestLineRange.startLine
            let start = source.offset(of: GQLLocation(line: line, column: 1))
            let errors = diagnostics.filter { $0.severity == .error }.count
            if errors > 0 || !diagnostics.isEmpty {
                out.append(GQLDiagnostic(errors > 0 ? .error : .warning,
                                         "\(file): \(diagnostics[0].message)\(diagnostics.count > 1 ? " (+\(diagnostics.count - 1) more)" : "")",
                                         span: GQLSpan(start, start + 2 + file.utf16.count), rule: diagnostics[0].rule))
            }
        }

        // Variables block vs. the selected operation's variable definitions.
        if let op = GQLHTTP.selectOperation(in: parsed.document, preferred: request.tags["operation"]) {
            out += checkVariables(op, parts: parts, variablesRange: variablesRange, base: base)
        }
        return GQLRequestAnalysis(queryRange: base.map { NSRange(location: $0, length: queryText.utf16.count) }, variablesRange: variablesRange,
                                  queryText: queryText, document: parsed.document, diagnostics: out, parts: parts)
    }

    static func checkVariables(_ op: GQLOperation, parts: GQLRequestParts, variablesRange: NSRange?, base: Int?) -> [GQLDiagnostic] {
        var out: [GQLDiagnostic] = []
        let required = op.variableDefinitions.filter { $0.type.type.isNonNull && $0.defaultValue == nil }
        guard let text = parts.variablesText, let range = variablesRange else {
            for v in required {
                let span = base.map { GQLSpan($0 + v.span.start, $0 + v.span.end) } ?? .zero
                out.append(GQLDiagnostic(.warning, "Variable \"$\(v.variable.value)\" is required but there is no variables block.", span: span, rule: "Variables"))
            }
            return out
        }
        // `{{templates}}` make the block invalid JSON until substitution — check keys only when it parses.
        let probe = text.replacingOccurrences(of: #"\{\{[^}]*\}\}"#, with: "0", options: .regularExpression)
        let blockSpan = GQLSpan(range.location, range.location + 1)
        guard let value = try? SpecValue.parseJSON(probe) else {
            out.append(GQLDiagnostic(.error, "The variables block is not valid JSON.", span: blockSpan, rule: "Variables"))
            return out
        }
        guard case .object(let members) = value else {
            out.append(GQLDiagnostic(.error, "The variables block must be a JSON object.", span: blockSpan, rule: "Variables"))
            return out
        }
        let defined = Set(op.variableDefinitions.map(\.variable.value))
        func keySpan(_ key: String) -> GQLSpan {
            let r = (text as NSString).range(of: "\"\(key)\"")
            return r.location == NSNotFound ? blockSpan : GQLSpan(range.location + r.location, range.location + r.location + r.length)
        }
        for m in members where !defined.contains(m.key) {
            let name = op.name.map { " \"\($0.value)\"" } ?? ""
            out.append(GQLDiagnostic(.warning, "Variable \"\(m.key)\" is not defined by operation\(name).", span: keySpan(m.key), rule: "Variables"))
        }
        for v in required where !members.contains(where: { $0.key == v.variable.value }) {
            out.append(GQLDiagnostic(.error, "Variable \"$\(v.variable.value)\" of required type \"\(v.type.type)\" was not provided.", span: blockSpan, rule: "Variables"))
        }
        for m in members where m.value == .null {
            if let v = op.variableDefinitions.first(where: { $0.variable.value == m.key }), v.type.type.isNonNull {
                out.append(GQLDiagnostic(.error, "Variable \"$\(m.key)\" of non-null type \"\(v.type.type)\" must not be null.", span: keySpan(m.key), rule: "Variables"))
            }
        }
        return out
    }

    /// The operation containing a file offset (the caret).
    public func operation(atFileOffset offset: Int) -> GQLOperation? {
        guard let q = queryRange else { return nil }
        return document.operation(at: offset - q.location)
    }
}
