import Foundation

/// One `{{expression}}` of a request whose value is an array: the request runs once per element.
public struct LoopAxis: Sendable, Hashable {
    public var expression: String
    public var values: [JSONValue]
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

    public var isLoop: Bool { !axes.isEmpty }

    /// Number of times the request is sent (1 without loop variables).
    public var count: Int { axes.map(\.values.count).min() ?? 1 }

    /// `{{expression}}` → value for iteration `i`.
    public func layer(for i: Int) -> [String: String] {
        var out: [String: String] = [:]
        for axis in axes where axis.values.indices.contains(i) { out[axis.expression] = axis.values[i].stringValue }
        return out
    }

    /// Values for `request.templateValue(n)` in iteration `i` (axis order = first appearance).
    public func templateValues(for i: Int) -> [JSONValue] {
        axes.map { $0.values.indices.contains(i) ? $0.values[i] : .null }
    }

    /// Short description of iteration `i`, e.g. `cardCode = K7Q2-9XLP`.
    public func summary(for i: Int) -> [String] {
        axes.compactMap { axis in
            guard axis.values.indices.contains(i) else { return nil }
            return "\(axis.expression) = \(axis.values[i].stringValue)"
        }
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
    public static func plan(for def: HTTPRequestDefinition, requestVariables: [String: JSONValue],
                            globals: [String: JSONValue], stringLayers: [[String: String]]) -> LoopPlan {
        var axes: [LoopAxis] = []
        var pathValues: [String: String] = [:]
        var warnings: [String] = []

        for expr in expressions(in: def) {
            if let direct = requestVariables[expr] {
                if case .array(let values) = direct { axes.append(LoopAxis(expression: expr, values: values)) }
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

        let lengths = axes.map(\.values.count)
        if let min = lengths.min(), let max = lengths.max(), min != max {
            let detail = axes.map { "\($0.expression): \($0.values.count)" }.joined(separator: ", ")
            warnings.append("Loop variables have different lengths (\(detail)); running \(min) iteration\(min == 1 ? "" : "s").")
        }
        for axis in axes where axis.values.isEmpty {
            warnings.append("\(axis.expression) is an empty array; the request is not sent.")
        }
        return LoopPlan(axes: axes, pathValues: pathValues, warnings: warnings)
    }
}
