import Foundation

/// OpenAPI 3 parameter serialisation (`style` + `explode`), as in the specification's
/// style table. Values are percent-encoded except `{{variable}}` placeholders, which are
/// kept verbatim so the `.http` request can substitute them.
public enum ParameterSerializer {
    /// RFC 3986 unreserved characters.
    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    /// Unreserved + reserved (for `allowReserved: true`).
    static let reserved = unreserved.union(CharacterSet(charactersIn: ":/?#[]@!$&'()*+,;="))

    /// Percent-encodes `text`, leaving `{{…}}` placeholders untouched.
    public static func encode(_ text: String, allowReserved: Bool = false) -> String {
        let allowed = allowReserved ? reserved : unreserved
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{"), let close = rest[open.upperBound...].range(of: "}}") {
            out += String(rest[..<open.lowerBound]).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            out += rest[open.lowerBound..<close.upperBound]
            rest = rest[close.upperBound...]
        }
        out += String(rest).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return out
    }

    private enum Shape {
        case primitive(String)
        case array([String])
        case object([(String, String)])
        case empty
    }

    private static func shape(_ value: SpecValue) -> Shape {
        switch value {
        case .array(let a): return a.isEmpty ? .empty : .array(a.map(\.plainText))
        case .object(let m): return m.isEmpty ? .empty : .object(m.map { ($0.key, $0.value.plainText) })
        case .null: return .empty
        case .string(let s) where s.isEmpty: return .empty
        default: return .primitive(value.plainText)
        }
    }

    /// The text that replaces `{name}` in the path (styles `simple`, `label`, `matrix`).
    public static func path(name: String, value: SpecValue, style: ParameterStyle = .simple, explode: Bool = false) -> String {
        let e = { (s: String) in encode(s) }
        switch (style, shape(value)) {
        case (.label, .empty): return "."
        case (.label, .primitive(let v)): return "." + e(v)
        case (.label, .array(let a)): return "." + a.map(e).joined(separator: explode ? "." : ",")
        case (.label, .object(let o)):
            return "." + (explode ? o.map { "\(e($0.0))=\(e($0.1))" }.joined(separator: ".") : o.flatMap { [e($0.0), e($0.1)] }.joined(separator: ","))
        case (.matrix, .empty): return ";" + e(name)
        case (.matrix, .primitive(let v)): return ";\(e(name))=\(e(v))"
        case (.matrix, .array(let a)):
            return explode ? a.map { ";\(e(name))=\(e($0))" }.joined() : ";\(e(name))=" + a.map(e).joined(separator: ",")
        case (.matrix, .object(let o)):
            return explode ? o.map { ";\(e($0.0))=\(e($0.1))" }.joined() : ";\(e(name))=" + o.flatMap { [e($0.0), e($0.1)] }.joined(separator: ",")
        case (_, .empty): return ""
        case (_, .primitive(let v)): return e(v)
        case (_, .array(let a)): return a.map(e).joined(separator: ",")
        case (_, .object(let o)):
            return explode ? o.map { "\(e($0.0))=\(e($0.1))" }.joined(separator: ",") : o.flatMap { [e($0.0), e($0.1)] }.joined(separator: ",")
        }
    }

    /// Query string pieces (`id=3`, `id=4` …) for styles `form`, `spaceDelimited`,
    /// `pipeDelimited`, `deepObject`. Joined with `&` by the caller.
    public static func query(name: String, value: SpecValue, style: ParameterStyle = .form, explode: Bool = true,
                             allowReserved: Bool = false) -> [String] {
        let e = { (s: String) in encode(s, allowReserved: allowReserved) }
        let n = encode(name)
        if style == .deepObject {
            return deepObject(prefix: n, value: value, encode: e)
        }
        switch shape(value) {
        case .empty:
            return ["\(n)="]
        case .primitive(let v):
            return ["\(n)=\(e(v))"]
        case .array(let a):
            switch style {
            case .spaceDelimited where !explode: return ["\(n)=" + a.map(e).joined(separator: "%20")]
            case .pipeDelimited where !explode: return ["\(n)=" + a.map(e).joined(separator: "|")]
            default:
                return explode ? a.map { "\(n)=\(e($0))" } : ["\(n)=" + a.map(e).joined(separator: ",")]
            }
        case .object(let o):
            switch style {
            case .spaceDelimited where !explode: return ["\(n)=" + o.flatMap { [e($0.0), e($0.1)] }.joined(separator: "%20")]
            case .pipeDelimited where !explode: return ["\(n)=" + o.flatMap { [e($0.0), e($0.1)] }.joined(separator: "|")]
            default:
                return explode ? o.map { "\(e($0.0))=\(e($0.1))" } : ["\(n)=" + o.flatMap { [e($0.0), e($0.1)] }.joined(separator: ",")]
            }
        }
    }

    private static func deepObject(prefix: String, value: SpecValue, encode e: (String) -> String) -> [String] {
        switch value {
        case .object(let members):
            return members.flatMap { deepObject(prefix: "\(prefix)[\(encode($0.key))]", value: $0.value, encode: e) }
        case .array(let items):
            return items.enumerated().flatMap { deepObject(prefix: "\(prefix)[\($0.offset)]", value: $0.element, encode: e) }
        default:
            return ["\(prefix)=\(e(value.plainText))"]
        }
    }

    /// Header value (style `simple`; not percent-encoded).
    public static func header(value: SpecValue, explode: Bool = false) -> String {
        switch shape(value) {
        case .empty: return ""
        case .primitive(let v): return v
        case .array(let a): return a.joined(separator: ",")
        case .object(let o):
            return explode ? o.map { "\($0.0)=\($0.1)" }.joined(separator: ",") : o.flatMap { [$0.0, $0.1] }.joined(separator: ",")
        }
    }

    /// `name=value` pairs for the `Cookie` header (style `form`).
    public static func cookie(name: String, value: SpecValue, explode: Bool = true) -> [String] {
        switch shape(value) {
        case .empty: return ["\(name)="]
        case .primitive(let v): return ["\(name)=\(v)"]
        case .array(let a): return explode ? a.map { "\(name)=\($0)" } : ["\(name)=" + a.joined(separator: ",")]
        case .object(let o):
            return explode ? o.map { "\($0.0)=\($0.1)" } : ["\(name)=" + o.flatMap { [$0.0, $0.1] }.joined(separator: ",")]
        }
    }

    /// Serialises one parameter into its place in the request.
    public static func serialize(_ parameter: OpenAPIParameter, value: SpecValue) -> [String] {
        // Parameters declared with `content` are sent as JSON text.
        let v: SpecValue = parameter.contentType.map { MediaTypes.isJSON($0) ? SpecValue.string(value.json(pretty: false)) : value } ?? value
        switch parameter.location {
        case .path: return [path(name: parameter.name, value: v, style: parameter.style, explode: parameter.explode)]
        case .query: return query(name: parameter.name, value: v, style: parameter.style, explode: parameter.explode, allowReserved: parameter.allowReserved)
        case .header: return [header(value: v, explode: parameter.explode)]
        case .cookie: return cookie(name: parameter.name, value: v, explode: parameter.explode)
        }
    }
}
