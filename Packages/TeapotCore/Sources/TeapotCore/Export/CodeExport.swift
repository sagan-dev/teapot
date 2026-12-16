import Foundation

/// "Copy as…" targets for a prepared request.
public enum CodeLanguage: String, CaseIterable, Identifiable, Sendable {
    case curl = "cURL"
    case swift = "Swift (URLSession)"
    case python = "Python (requests)"
    case javascript = "JavaScript (fetch)"
    case kotlin = "Kotlin (OkHttp)"
    case go = "Go (net/http)"

    public var id: String { rawValue }
}

/// Generates client code for a request. Secrets are masked unless `includeSecrets` is set
/// (the same rules as cURL: credential headers structurally, known secret values textually).
public enum CodeExporter {
    public static func generate(_ request: PreparedRequest, language: CodeLanguage, redactor: Redactor = Redactor(),
                                includeSecrets: Bool = false) -> String {
        if language == .curl { return request.curlCommand(redactor: redactor, includeSecrets: includeSecrets) }
        let r = includeSecrets ? request : redactor.redact(request)
        let code: String = switch language {
        case .curl: ""
        case .swift: swift(r)
        case .python: python(r)
        case .javascript: javascript(r)
        case .kotlin: kotlin(r)
        case .go: go(r)
        }
        return includeSecrets ? code : redactor.redact(code)
    }

    // MARK: Helpers

    private static func bodyText(_ r: PreparedRequest) -> String? {
        guard let body = r.body else { return nil }
        return String(data: body, encoding: .utf8)
    }

    /// Double-quoted literal with C-style escapes (Swift, JS, Kotlin, Go, Python).
    static func quoted(_ s: String, dollar: Bool = false, swiftInterpolation: Bool = false) -> String {
        var out = "\""
        for ch in s.unicodeScalars {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "$" where dollar: out += "\\$"
            default:
                if ch.value < 0x20 {
                    out += swiftInterpolation ? "\\u{\(String(ch.value, radix: 16))}" : String(format: "\\u%04x", ch.value)
                } else {
                    out.unicodeScalars.append(ch)
                }
            }
        }
        return out + "\""
    }

    private static func isStandardBodyless(_ method: String) -> Bool { ["GET", "HEAD"].contains(method) }

    // MARK: Swift

    static func swift(_ r: PreparedRequest) -> String {
        func q(_ s: String) -> String { quoted(s, swiftInterpolation: true) }
        var lines = [
            "import Foundation",
            "",
            "var request = URLRequest(url: URL(string: \(q(r.url.absoluteString)))!)",
            "request.httpMethod = \(q(r.method))",
        ]
        for h in r.headers { lines.append("request.setValue(\(q(h.value)), forHTTPHeaderField: \(q(h.name)))") }
        if let text = bodyText(r) {
            lines.append("request.httpBody = Data(\(q(text)).utf8)")
        } else if r.body != nil {
            lines.append("request.httpBody = try Data(contentsOf: URL(fileURLWithPath: \"body.bin\")) // binary body")
        }
        lines += [
            "",
            "let (data, response) = try await URLSession.shared.data(for: request)",
            "let status = (response as? HTTPURLResponse)?.statusCode ?? 0",
            "print(status, String(decoding: data, as: UTF8.self))",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Python

    static func python(_ r: PreparedRequest) -> String {
        func q(_ s: String) -> String { quoted(s) }
        var lines = ["import requests", ""]
        lines.append("url = \(q(r.url.absoluteString))")
        if !r.headers.isEmpty {
            lines.append("headers = {")
            for h in r.headers { lines.append("    \(q(h.name)): \(q(h.value)),") }
            lines.append("}")
        }
        var args = ["url"]
        if !r.headers.isEmpty { args.append("headers=headers") }
        if let text = bodyText(r) {
            lines.append("data = \(q(text))")
            args.append("data=data.encode(\"utf-8\")")
        } else if r.body != nil {
            lines.append("data = open(\"body.bin\", \"rb\").read()  # binary body")
            args.append("data=data")
        }
        if !r.followRedirects { args.append("allow_redirects=False") }
        lines += [
            "",
            "response = requests.request(\(q(r.method)), \(args.joined(separator: ", ")))",
            "print(response.status_code, response.text)",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: JavaScript

    static func javascript(_ r: PreparedRequest) -> String {
        func q(_ s: String) -> String { quoted(s) }
        var opts = ["  method: \(q(r.method)),"]
        if !r.headers.isEmpty {
            opts.append("  headers: {")
            for h in r.headers { opts.append("    \(q(h.name)): \(q(h.value)),") }
            opts.append("  },")
        }
        if let text = bodyText(r) { opts.append("  body: \(q(text)),") } else if r.body != nil {
            opts.append("  body: binaryBody, // binary body")
        }
        if !r.followRedirects { opts.append("  redirect: \"manual\",") }
        return """
        const response = await fetch(\(q(r.url.absoluteString)), {
        \(opts.joined(separator: "\n"))
        });
        console.log(response.status, await response.text());

        """
    }

    // MARK: Kotlin

    static func kotlin(_ r: PreparedRequest) -> String {
        func q(_ s: String) -> String { quoted(s, dollar: true) }
        let contentType = r.headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
        var lines = [
            "import okhttp3.OkHttpClient",
            "import okhttp3.Request",
            "import okhttp3.MediaType.Companion.toMediaTypeOrNull",
            "import okhttp3.RequestBody.Companion.toRequestBody",
            "",
            "val client = OkHttpClient.Builder()",
            "    .followRedirects(\(r.followRedirects))",
            "    .build()",
        ]
        var body = "null"
        if let text = bodyText(r) {
            lines.append("val body = \(q(text)).toRequestBody(\(contentType.map { q($0) + ".toMediaTypeOrNull()" } ?? "null"))")
            body = "body"
        } else if r.body != nil {
            lines.append("val body = java.io.File(\"body.bin\").readBytes().toRequestBody() // binary body")
            body = "body"
        } else if !isStandardBodyless(r.method), ["POST", "PUT", "PATCH"].contains(r.method) {
            lines.append("val body = ByteArray(0).toRequestBody()")
            body = "body"
        }
        lines += ["val request = Request.Builder()", "    .url(\(q(r.url.absoluteString)))"]
        lines.append("    .method(\(q(r.method)), \(body))")
        for h in r.headers { lines.append("    .addHeader(\(q(h.name)), \(q(h.value)))") }
        lines += [
            "    .build()",
            "",
            "client.newCall(request).execute().use { response ->",
            "    println(\"${response.code} ${response.body?.string()}\")",
            "}",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Go

    static func go(_ r: PreparedRequest) -> String {
        func q(_ s: String) -> String { quoted(s) }
        var imports = ["\"fmt\"", "\"io\"", "\"net/http\""]
        var bodyExpr = "nil"
        var pre: [String] = []
        if let text = bodyText(r) {
            imports.append("\"strings\"")
            bodyExpr = "strings.NewReader(\(q(text)))"
        } else if r.body != nil {
            imports.append("\"os\"")
            pre.append("\tbody, _ := os.Open(\"body.bin\") // binary body")
            bodyExpr = "body"
        }
        var lines = ["package main", "", "import ("]
        lines += imports.sorted().map { "\t" + $0 }
        lines += [")", "", "func main() {"]
        lines += pre
        lines.append("\treq, err := http.NewRequest(\(q(r.method)), \(q(r.url.absoluteString)), \(bodyExpr))")
        lines += ["\tif err != nil {", "\t\tpanic(err)", "\t}"]
        for h in r.headers { lines.append("\treq.Header.Add(\(q(h.name)), \(q(h.value)))") }
        if r.followRedirects {
            lines.append("\tclient := &http.Client{}")
        } else {
            lines.append("\tclient := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}")
        }
        lines += [
            "\tresp, err := client.Do(req)",
            "\tif err != nil {",
            "\t\tpanic(err)",
            "\t}",
            "\tdefer resp.Body.Close()",
            "\tdata, _ := io.ReadAll(resp.Body)",
            "\tfmt.Println(resp.StatusCode, string(data))",
            "}",
        ]
        return lines.joined(separator: "\n") + "\n"
    }
}
