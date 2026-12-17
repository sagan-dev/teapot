import Foundation

/// One `{{expression}}` of a request whose value is an array: the request runs once per element.
public struct LoopAxis: Sendable, Hashable {
    /// Where the values come from.
    public enum Source: Sendable, Hashable {
        /// An array set with `request.variables.set` (JetBrains loops).
        case script
        /// A column of the data file bound with `# @data` (Teapot extension).
        case data
    }

    public var expression: String
    public var values: [JSONValue]
    public var source: Source = .script
    /// The request uses the expression (`{{name}}`). Data columns are loop axes even when only
    /// scripts read them (`request.variables.get("expected")`).
    public var isReferenced = true
    /// A data column whose name is also set by `request.variables.set` — the script value wins,
    /// the column only counts rows.
    public var isShadowed = false

    public init(expression: String, values: [JSONValue], source: Source = .script, isReferenced: Bool = true, isShadowed: Bool = false) {
        self.expression = expression
        self.values = values
        self.source = source
        self.isReferenced = isReferenced
        self.isShadowed = isShadowed
    }
}

/// How a request expands into iterations (JetBrains semantics).
///
/// - A `{{name}}` whose per-request variable (`request.variables.set`) is an array, or a path
///   into one (`{{users[*].id}}`, `{{users.id}}`), makes the request run once per element.
/// - Several array expressions in one request are zipped by index; the run stops at the
///   shortest array and a warning is reported when lengths differ.
public struct LoopPlan: Sendable, Hashable {
    public var axes: [LoopAxis]
    /// Path expressions (`{{user.name}}`) that resolved to a single value.
    public var pathValues: [String: String]
    public var warnings: [String]
    /// The `# @data` file (path as written) when the request is data-driven.
    public var dataFile: String?

    public init(axes: [LoopAxis], pathValues: [String: String] = [:], warnings: [String] = [], dataFile: String? = nil) {
        self.axes = axes
        self.pathValues = pathValues
        self.warnings = warnings
        self.dataFile = dataFile
    }

    public var isLoop: Bool { !axes.isEmpty }

    /// Number of times the request is sent (1 without loop variables).
    public var count: Int { axes.map(\.values.count).min() ?? 1 }

    /// `{{expression}}` → value for iteration `i`.
    public func layer(for i: Int) -> [String: String] {
        var out: [String: String] = [:]
        for axis in axes where !axis.isShadowed && axis.values.indices.contains(i) { out[axis.expression] = axis.values[i].stringValue }
        return out
    }

    /// Values of the data columns in iteration `i` (visible to scripts as `request.variables.get`).
    public func dataValues(for i: Int) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for axis in axes where axis.source == .data && !axis.isShadowed && axis.values.indices.contains(i) {
            out[axis.expression] = axis.values[i]
        }
        return out
    }

    /// Values for `request.templateValue(n)` in iteration `i`: the loop expressions used by the
    /// request, in order of first appearance.
    public func templateValues(for i: Int) -> [JSONValue] {
        axes.filter(\.isReferenced).map { $0.values.indices.contains(i) ? $0.values[i] : .null }
    }

    /// Short description of iteration `i`, e.g. `cardCode = K7Q2-9XLP`.
    public func summary(for i: Int) -> [String] {
        axes.compactMap { axis in
            guard !axis.isShadowed, axis.values.indices.contains(i) else { return nil }
            return "\(axis.expression) = \(axis.values[i].stringValue)"
        }
    }

    /// The iteration table (one column per axis, one row per iteration): cell text.
    public func cell(row: Int, column: Int) -> String {
        guard axes.indices.contains(column), axes[column].values.indices.contains(row) else { return "" }
        let value = axes[column].values[row]
        if case .string(let s) = value { return s }
        return value.stringValue
    }
}

public enum LoopPlanner {
    /// Every variable expression used in the URL, headers, body text and body file paths,
    /// unique, in order of first appearance. Dynamic `$…` variables are skipped.
    public static func expressions(in def: HTTPRequestDefinition) -> [String] {
        var texts = [def.url]
        for h in def.headers { texts += [h.name, h.value] }
        for part in def.body?.parts ?? [] {
            switch part {
            case .text(let s): texts.append(s)
            case .file(let p): texts.append(p)
            }
        }
        var seen = Set<String>()
        return texts.flatMap(VariableResolver.variableNames(in:))
            .filter { !$0.hasPrefix("$") || $0.hasPrefix("$.") }
            .filter { seen.insert($0).inserted }
    }

    /// - Parameters:
    ///   - requestVariables: values set by `request.variables.set` (the only source of loops).
    ///   - globals: `client.global` values (paths into objects are supported, arrays do not loop).
    ///   - stringLayers: file `@vars` and environment — plain names found there are not paths.
    ///   - data: the table of the `# @data` file — every column is a loop axis (rows = iterations).
    public static func plan(for def: HTTPRequestDefinition, requestVariables: [String: JSONValue],
                            globals: [String: JSONValue], stringLayers: [[String: String]],
                            data: CSVTable? = nil, dataFile: String? = nil) -> LoopPlan {
        var axes: [LoopAxis] = []
        var pathValues: [String: String] = [:]
        var warnings: [String] = []
        let columns = data?.columns ?? []
        func dataAxis(_ name: String, referenced: Bool) -> LoopAxis? {
            guard let data, let values = data.values(of: name) else { return nil }
            let shadowed = requestVariables[name] != nil
            return LoopAxis(expression: name, values: values.map(JSONValue.string), source: .data,
                            isReferenced: referenced && !shadowed, isShadowed: shadowed)
        }

        for expr in expressions(in: def) {
            if let direct = requestVariables[expr] {
                if case .array(let values) = direct { axes.append(LoopAxis(expression: expr, values: values)) }
                continue
            }
            if let axis = dataAxis(expr, referenced: true) {
                axes.append(axis)
                continue
            }
            if stringLayers.contains(where: { $0[expr] != nil }) || globals[expr] != nil { continue }
            guard let (root, _) = VariablePath.parse(expr) else { continue }
            if requestVariables[root] != nil, let value = VariablePath.resolve(expr, in: [requestVariables]) {
                if case .array(let values) = value { axes.append(LoopAxis(expression: expr, values: values)) } else { pathValues[expr] = value.stringValue }
            } else if globals[root] != nil, let value = VariablePath.resolve(expr, in: [globals]) {
                pathValues[expr] = value.stringValue
            }
        }

        // Data columns the request does not use: still iterations, readable from scripts.
        for name in columns where !axes.contains(where: { $0.expression == name }) {
            if let axis = dataAxis(name, referenced: false) { axes.append(axis) }
        }
        for axis in axes where axis.isShadowed {
            warnings.append("request.variables \"\(axis.expression)\" overrides the data column with the same name.")
        }

        let lengths = axes.map(\.values.count)
        if let min = lengths.min(), let max = lengths.max(), min != max {
            var parts = axes.filter { $0.source == .script }.map { "\($0.expression): \($0.values.count)" }
            if let data { parts.append("\(dataFile ?? "data file"): \(data.rows.count) rows") }
            warnings.append("Loop variables have different lengths (\(parts.joined(separator: ", "))); running \(min) iteration\(min == 1 ? "" : "s").")
        }
        if let data, data.rows.isEmpty {
            warnings.append("\(dataFile ?? "The data file") has no data rows; the request is not sent.")
        }
        for axis in axes where axis.source == .script && axis.values.isEmpty {
            warnings.append("\(axis.expression) is an empty array; the request is not sent.")
        }
        return LoopPlan(axes: axes, pathValues: pathValues, warnings: warnings, dataFile: data == nil ? nil : dataFile)
    }
}
