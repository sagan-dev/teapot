import CryptoKit
import Foundation
import JavaScriptCore

public struct TestResult: Sendable, Hashable, Identifiable {
    public let id = UUID()
    public var name: String
    public var passed: Bool
    public var message: String?
    public var duration: TimeInterval

    public init(name: String, passed: Bool, message: String? = nil, duration: TimeInterval = 0) {
        self.name = name
        self.passed = passed
        self.message = message
        self.duration = duration
    }
}

public struct ConsoleLine: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable { case log, warning, error }
    public let id = UUID()
    public var kind: Kind
    public var text: String

    public init(_ kind: Kind, _ text: String) {
        self.kind = kind
        self.text = text
    }
}

/// A script that threw, failed to compile or ran out of time.
public struct ScriptError: Error, Sendable, Hashable, CustomStringConvertible {
    public var message: String
    /// `demo.http` for inline scripts, the `.js` path for file scripts.
    public var source: String
    /// Line in `source` (for inline scripts: the line in the `.http` file).
    public var line: Int?
    public var isTimeout: Bool

    public init(message: String, source: String, line: Int? = nil, isTimeout: Bool = false) {
        self.message = message
        self.source = source
        self.line = line
        self.isTimeout = isTimeout
    }

    public var description: String {
        let place = line.map { "\(source):\($0)" } ?? source
        return "\(place): \(message)"
    }
}

/// What one script run produced.
public struct ScriptOutcome: Sendable {
    public var tests: [TestResult] = []
    public var console: [ConsoleLine] = []
    public var error: ScriptError?
    /// `client.exit()` was called.
    public var exited = false

    public init() {}
}

/// The `request` object as seen by a script.
public struct ScriptRequestContext: Sendable {
    public var method: String
    public var rawURL: String
    public var rawHeaders: [HTTPHeader]
    public var rawBody: String?
    /// The request as actually sent (response handlers only).
    public var sent: PreparedRequest?
    public var iteration: Int
    /// Current value of each loop expression, in order of first appearance.
    public var templateValues: [JSONValue]

    public init(definition: HTTPRequestDefinition, sent: PreparedRequest? = nil, iteration: Int = 0, templateValues: [JSONValue] = []) {
        method = definition.method
        rawURL = definition.url
        rawHeaders = definition.headers
        rawBody = definition.body?.sourceText
        self.sent = sent
        self.iteration = iteration
        self.templateValues = templateValues
    }
}

/// The `response` object as seen by a response handler.
public struct ScriptResponseContext: Sendable {
    public var status: Int
    public var headers: [HTTPHeader]
    public var bodyText: String
    public var contentType: String?

    public init(status: Int, headers: [HTTPHeader], bodyText: String, contentType: String?) {
        self.status = status
        self.headers = headers
        self.bodyText = bodyText
        self.contentType = contentType
    }

    public init(_ record: HTTPResponseRecord) {
        self.init(status: record.statusCode, headers: record.headers, bodyText: record.bodyText, contentType: record.contentType)
    }

    /// `application/json; charset=utf-8` → (`application/json`, `utf-8`).
    public var mimeType: String {
        (contentType ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    }

    public var charset: String {
        for param in (contentType ?? "").split(separator: ";").dropFirst() {
            let kv = param.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0].lowercased() == "charset" { return kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased() }
        }
        return "utf-8"
    }

    /// JSON content types (`application/json`, `…+json`, `text/json`) get a parsed `response.body`.
    public var isJSON: Bool {
        let m = mimeType
        return m.hasSuffix("/json") || m.hasSuffix("+json")
    }
}

/// Mutable state shared by the scripts of one request run (pre-request scripts, then the
/// response handlers of every loop iteration).
public final class ScriptState: @unchecked Sendable { // used by one run at a time (inside RequestRunner)
    /// `request.variables` — highest-priority `{{name}}` values; arrays drive loops.
    public var requestVariables: [String: JSONValue]
    /// `request.environment` — the selected environment (`$shared` + env + private).
    public var environment: [String: String]
    public let globals: GlobalVariableStore
    /// Substitutes `{{…}}` with the current variables (used by `tryGetSubstituted()`).
    public var substitute: (String) -> String

    public init(requestVariables: [String: JSONValue] = [:], environment: [String: String] = [:],
                globals: GlobalVariableStore, substitute: @escaping (String) -> String = { $0 }) {
        self.requestVariables = requestVariables
        self.environment = environment
        self.globals = globals
        self.substitute = substitute
    }
}

/// Runs JetBrains HTTP Client compatible scripts in JavaScriptCore.
///
/// Every script gets a fresh `JSContext`; state that outlives a script (request variables,
/// globals) lives in Swift (`ScriptState`, `GlobalVariableStore`). Runaway scripts are
/// terminated after `timeout` seconds.
public struct ScriptEngine: Sendable {
    public var timeout: TimeInterval
    public var dynamic: DynamicVariables

    public init(timeout: TimeInterval = 10, dynamic: DynamicVariables = DynamicVariables()) {
        self.timeout = timeout
        self.dynamic = dynamic
    }

    static let preludeName = "teapot-prelude.js"
    static let terminatedMessage = "JavaScript execution terminated."

    /// Runs `code`.
    /// - Parameters:
    ///   - sourceName: shown in errors and used to map stack frames to lines.
    ///   - firstLine: line number of the first code line inside `sourceName`.
    public func run(_ code: String, sourceName: String, firstLine: Int = 1,
                    request: ScriptRequestContext, response: ScriptResponseContext? = nil,
                    state: ScriptState) -> ScriptOutcome {
        let collector = Collector()
        guard let ctx = JSContext() else {
            var o = ScriptOutcome()
            o.error = ScriptError(message: "JavaScriptCore is not available", source: sourceName)
            return o
        }
        install(native: collector, in: ctx, state: state)
        ctx.setObject(Self.requestObject(request), forKeyedSubscript: "__req" as NSString)
        if let response {
            ctx.setObject(Self.responseObject(response), forKeyedSubscript: "__res" as NSString)
        }
        _ = evaluate(Self.prelude, in: ctx, sourceName: Self.preludeName, firstLine: 1)
        if let ex = ctx.exception {
            collector.error = ScriptError(message: "Internal script error: \(ex)", source: Self.preludeName)
            return collector.outcome
        }

        Self.setTimeLimit(ctx, seconds: timeout)
        let exception = evaluate(code, in: ctx, sourceName: sourceName, firstLine: firstLine)
        Self.setTimeLimit(ctx, seconds: nil)

        if let ex = exception {
            if ex.isObject, ex.forProperty("__teapotExit")?.toBool() == true {
                collector.exited = true
            } else {
                let message = ex.isObject ? (ex.forProperty("message")?.toString() ?? ex.toString() ?? "Error") : (ex.toString() ?? "Error")
                let name = ex.isObject ? ex.forProperty("name")?.toString() : nil
                let line = Self.line(of: ex, in: sourceName)
                if message == Self.terminatedMessage || ex.toString() == Self.terminatedMessage {
                    collector.error = ScriptError(
                        message: "Script timed out after \(Format.seconds(timeout)) s and was stopped",
                        source: sourceName, line: nil, isTimeout: true)
                } else if name == "AssertionError" {
                    // `client.assert` outside `client.test`: reported as a failed test.
                    let where_ = line.map { " (line \($0))" } ?? ""
                    collector.tests.append(TestResult(name: "Assertion\(where_)", passed: false, message: message))
                } else {
                    let full = (name.map { $0 == "Error" ? "" : "\($0): " } ?? "") + message
                    collector.error = ScriptError(message: full, source: sourceName, line: line)
                }
            }
        }
        if let error = collector.error {
            collector.console.append(ConsoleLine(.error, error.description))
        }
        return collector.outcome
    }

    // MARK: - Evaluation

    /// Evaluates with the C API so the starting line number maps errors onto the `.http` file.
    private func evaluate(_ code: String, in ctx: JSContext, sourceName: String, firstLine: Int) -> JSValue? {
        let script = JSStringCreateWithCFString(code as CFString)
        let url = JSStringCreateWithCFString(sourceName as CFString)
        defer { JSStringRelease(script); JSStringRelease(url) }
        var exception: JSValueRef?
        _ = JSEvaluateScript(ctx.jsGlobalContextRef, script, nil, url, Int32(clamping: firstLine), &exception)
        ctx.exception = nil
        return exception.map { JSValue(jsValueRef: $0, in: ctx) }
    }

    /// Line of the innermost stack frame in `sourceName` (falls back to the error's `line`).
    static func line(of exception: JSValue, in sourceName: String) -> Int? {
        guard exception.isObject else { return nil }
        if let stack = exception.forProperty("stack")?.toString(), stack != "undefined" {
            for frame in stack.split(separator: "\n") {
                guard let at = frame.range(of: "@" + sourceName + ":") ?? (frame.hasPrefix(sourceName + ":") ? frame.range(of: sourceName + ":") : nil) else { continue }
                let nums = frame[at.upperBound...].split(separator: ":")
                if let first = nums.first, let n = Int(first) { return n }
            }
        }
        if exception.forProperty("sourceURL")?.toString() == sourceName,
           let line = exception.forProperty("line"), line.isNumber {
            return Int(line.toInt32())
        }
        return nil
    }

    // MARK: - Timeouts

    private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetTimeLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void
    private typealias ClearTimeLimit = @convention(c) (JSContextGroupRef?) -> Void

    /// `JSContextGroupSetExecutionTimeLimit` is exported by JavaScriptCore but declared only in a
    /// private header, so it is looked up at runtime. Without it scripts run unbounded.
    private static let setLimit: SetTimeLimit? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return nil }
        return unsafeBitCast(sym, to: SetTimeLimit.self)
    }()
    private static let clearLimit: ClearTimeLimit? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupClearExecutionTimeLimit") else { return nil }
        return unsafeBitCast(sym, to: ClearTimeLimit.self)
    }()

    public static var supportsTimeouts: Bool { setLimit != nil }

    private static func setTimeLimit(_ ctx: JSContext, seconds: TimeInterval?) {
        let group = JSContextGetGroup(ctx.jsGlobalContextRef)
        if let seconds { setLimit?(group, max(0.01, seconds), nil, nil) } else { clearLimit?(group) }
    }

    // MARK: - Bridged objects

    private final class Collector {
        var tests: [TestResult] = []
        var console: [ConsoleLine] = []
        var error: ScriptError?
        var exited = false

        var outcome: ScriptOutcome {
            var o = ScriptOutcome()
            o.tests = tests
            o.console = console
            o.error = error
            o.exited = exited
            return o
        }
    }

    private static func requestObject(_ r: ScriptRequestContext) -> [String: Any] {
        var obj: [String: Any] = [
            "method": r.sent?.method ?? r.method,
            "rawURL": r.rawURL,
            "rawHeaders": r.rawHeaders.map { ["name": $0.name, "value": $0.value] },
            "rawBody": r.rawBody as Any? ?? NSNull(),
            "iteration": r.iteration,
            "templateValues": r.templateValues.map(\.foundation),
        ]
        if let sent = r.sent {
            obj["url"] = sent.url.absoluteString
            obj["sentHeaders"] = sent.headers.map { ["name": $0.name, "value": $0.value] }
            obj["body"] = sent.body.map { String(decoding: $0, as: UTF8.self) } as Any? ?? NSNull()
        }
        return obj
    }

    private static func responseObject(_ r: ScriptResponseContext) -> [String: Any] {
        [
            "status": r.status,
            "headers": r.headers.map { ["name": $0.name, "value": $0.value] },
            "bodyText": r.bodyText,
            "isJSON": r.isJSON,
            "mimeType": r.mimeType,
            "charset": r.charset,
        ]
    }

    // swiftlint:disable:next function_body_length
    private func install(native c: Collector, in ctx: JSContext, state: ScriptState) {
        let native = JSValue(newObjectIn: ctx)!
        func def(_ name: String, _ block: Any) { native.setObject(block, forKeyedSubscript: name as NSString) }
        func js(_ value: JSONValue?) -> JSValue {
            guard let value, let ctx = JSContext.current() else { return JSValue(nullIn: JSContext.current()) }
            return JSValue(object: value.foundation, in: ctx)
        }
        let dynamic = self.dynamic

        let log: @convention(block) (String) -> Void = { c.console.append(ConsoleLine(.log, $0)) }
        let warn: @convention(block) (String) -> Void = { c.console.append(ConsoleLine(.warning, $0)) }
        let err: @convention(block) (String) -> Void = { c.console.append(ConsoleLine(.error, $0)) }
        let gGet: @convention(block) (String) -> JSValue = { js(state.globals.get($0)) }
        let gSet: @convention(block) (String, JSValue) -> Void = { state.globals.set($0, JSONValue(any: $1.toObject())) }
        let gClear: @convention(block) (String) -> Void = { state.globals.clear($0) }
        let gClearAll: @convention(block) () -> Void = { state.globals.clearAll() }
        let gIsEmpty: @convention(block) () -> Bool = { state.globals.isEmpty }
        let hSet: @convention(block) (String, String) -> Void = { state.globals.setHeader($0, $1) }
        let hClear: @convention(block) (String) -> Void = { state.globals.clearHeader($0) }
        let vGet: @convention(block) (String) -> JSValue = { js(state.requestVariables[$0]) }
        let vSet: @convention(block) (String, JSValue) -> Void = { state.requestVariables[$0] = JSONValue(any: $1.toObject()) }
        let eGet: @convention(block) (String) -> JSValue = { js(state.environment[$0].map(JSONValue.string)) }
        let subst: @convention(block) (String) -> String = { state.substitute($0) }
        let test: @convention(block) (String, Bool, JSValue, Double) -> Void = { name, passed, message, ms in
            let msg = message.isNull || message.isUndefined ? nil : message.toString()
            c.tests.append(TestResult(name: name, passed: passed, message: msg, duration: ms / 1000))
        }
        let hash: @convention(block) (String, String, JSValue) -> String = { alg, hex, key in
            let keyHex = key.isNull || key.isUndefined ? nil : key.toString()
            return Hashing.digest(alg, data: Hashing.bytes(hex: hex), key: keyHex.map(Hashing.bytes(hex:))).hex
        }
        let textHex: @convention(block) (String) -> String = { Data($0.utf8).hex }
        let b64Hex: @convention(block) (String, Bool) -> String = { Hashing.base64Decode($0, urlSafe: $1)?.hex ?? "" }
        let hexB64: @convention(block) (String, Bool) -> String = { Hashing.base64Encode(Hashing.bytes(hex: $0), urlSafe: $1) }
        let rnd: @convention(block) (String) -> String = { dynamic.value(for: $0) ?? "" }

        def("log", log); def("warn", warn); def("err", err)
        def("gGet", gGet); def("gSet", gSet); def("gClear", gClear); def("gClearAll", gClearAll); def("gIsEmpty", gIsEmpty)
        def("hSet", hSet); def("hClear", hClear)
        def("vGet", vGet); def("vSet", vSet); def("eGet", eGet); def("subst", subst)
        def("test", test); def("hash", hash); def("textHex", textHex); def("b64Hex", b64Hex); def("hexB64", hexB64)
        def("rnd", rnd)
        ctx.setObject(native, forKeyedSubscript: "__t" as NSString)
    }

    // The JavaScript side of the API. Kept in one place so it reads like the JetBrains reference.
    static let prelude = #"""
    (function () {
      "use strict";
      const T = globalThis.__t, R = globalThis.__req, S = globalThis.__res;
      delete globalThis.__t; delete globalThis.__req; delete globalThis.__res;
      const EXIT = Object.freeze({ __teapotExit: true });

      function fmt(a) {
        if (typeof a === "string") return a;
        if (a === undefined) return "undefined";
        if (a instanceof Error) return String(a);
        if (typeof a === "function") return String(a);
        try { const j = JSON.stringify(a); return j === undefined ? String(a) : j; } catch (e) { return String(a); }
      }
      class AssertionError extends Error {
        constructor(message) { super(message); this.name = "AssertionError"; }
      }
      const toJS = (v) => (v === undefined ? null : v);

      const global = {
        set(name, value) { T.gSet(String(name), toJS(value)); },
        get(name) { return T.gGet(String(name)); },
        clear(name) { T.gClear(String(name)); },
        clearAll() { T.gClearAll(); },
        isEmpty() { return T.gIsEmpty(); },
        headers: {
          set(name, value) { T.hSet(String(name), String(value)); },
          clear(name) { T.hClear(String(name)); },
        },
      };

      const client = {
        global,
        variables: { global },
        log(...args) { T.log(args.map(fmt).join(" ")); },
        test(name, fn) {
          const t0 = Date.now();
          try {
            if (typeof fn === "function") fn();
            T.test(String(name), true, null, Date.now() - t0);
          } catch (e) {
            if (e === EXIT) { T.test(String(name), true, null, Date.now() - t0); throw e; }
            const msg = e && e.message !== undefined ? String(e.message) : String(e);
            T.test(String(name), false, msg, Date.now() - t0);
          }
        },
        assert(condition, message) {
          if (!condition) throw new AssertionError(message === undefined ? "Assertion failed" : String(message));
        },
        exit() { throw EXIT; },
      };

      function accessor(raw, sent) {
        const f = function () { return sent !== undefined && sent !== null ? sent : (raw === null ? null : T.subst(raw)); };
        f.getRaw = () => raw;
        f.tryGetSubstituted = () => (raw === null ? null : T.subst(raw));
        f.toString = () => String(f());
        return f;
      }
      const headerList = R.rawHeaders.map((h, i) => {
        const sent = R.sentHeaders ? R.sentHeaders[i] : undefined;
        return {
          name: h.name,
          getRawValue() { return h.value; },
          tryGetSubstitutedValue() { return T.subst(h.value); },
          value() { return sent ? sent.value : T.subst(h.value); },
        };
      });
      const request = {
        method: R.method,
        url: accessor(R.rawURL, R.url),
        body: accessor(R.rawBody, R.body),
        headers: {
          all() { return headerList.slice(); },
          findByName(name) {
            const k = String(name).toLowerCase();
            return headerList.find((h) => h.name.toLowerCase() === k) || null;
          },
        },
        variables: {
          set(name, value) { T.vSet(String(name), toJS(value)); },
          get(name) { return T.vGet(String(name)); },
        },
        environment: { get(name) { return T.eGet(String(name)); } },
        iteration() { return R.iteration; },
        templateValue(i) { const v = R.templateValues[i]; return v === undefined ? null : v; },
      };

      let response;
      if (S) {
        let body = S.bodyText;
        if (S.isJSON) { try { body = JSON.parse(S.bodyText); } catch (e) { /* keep text */ } }
        const hs = S.headers;
        response = {
          status: S.status,
          body,
          headers: {
            valueOf(name) {
              const k = String(name).toLowerCase();
              const h = hs.find((x) => x.name.toLowerCase() === k);
              return h ? h.value : null;
            },
            valuesOf(name) {
              const k = String(name).toLowerCase();
              return hs.filter((x) => x.name.toLowerCase() === k).map((x) => x.value);
            },
            all() { return hs.map((x) => ({ name: x.name, value: x.value })); },
          },
          contentType: { mimeType: S.mimeType, charset: S.charset },
        };
      }

      function hasher(alg, keyHex) {
        let data = "";
        const b = {
          updateWithText(text) { data += T.textHex(String(text)); return b; },
          updateWithHex(hex) { data += String(hex).toLowerCase(); return b; },
          updateWithBase64(text, urlSafe) { data += T.b64Hex(String(text), !!urlSafe); return b; },
          digest() {
            const hex = T.hash(alg, data, keyHex === undefined ? null : keyHex);
            return { toHex() { return hex; }, toBase64(urlSafe) { return T.hexB64(hex, !!urlSafe); } };
          },
        };
        return b;
      }
      function hmac(alg) {
        return {
          withTextSecret(secret) { return hasher(alg, T.textHex(String(secret))); },
          withHexSecret(hex) { return hasher(alg, String(hex).toLowerCase()); },
          withBase64Secret(text, urlSafe) { return hasher(alg, T.b64Hex(String(text), !!urlSafe)); },
        };
      }
      const crypto = {
        md5: () => hasher("md5"),
        sha1: () => hasher("sha1"),
        sha256: () => hasher("sha256"),
        sha384: () => hasher("sha384"),
        sha512: () => hasher("sha512"),
        hmac: {
          md5: () => hmac("md5"),
          sha1: () => hmac("sha1"),
          sha256: () => hmac("sha256"),
          sha384: () => hmac("sha384"),
          sha512: () => hmac("sha512"),
        },
      };

      const arg = (v, d) => (v === undefined || v === null ? d : v);
      const $random = {
        get uuid() { return T.rnd("$random.uuid"); },
        get email() { return T.rnd("$random.email"); },
        integer(from, to) { return Number(T.rnd(`$random.integer(${arg(from, 0)}, ${arg(to, 1000)})`)); },
        float(from, to) { return Number(T.rnd(`$random.float(${arg(from, 0)}, ${arg(to, 1)})`)); },
        alphabetic(n) { return T.rnd(`$random.alphabetic(${arg(n, 8)})`); },
        alphanumeric(n) { return T.rnd(`$random.alphanumeric(${arg(n, 8)})`); },
        hexadecimal(n) { return T.rnd(`$random.hexadecimal(${arg(n, 8)})`); },
      };

      const console = {
        log: client.log, info: client.log, debug: client.log,
        warn(...args) { T.warn(args.map(fmt).join(" ")); },
        error(...args) { T.err(args.map(fmt).join(" ")); },
      };

      const define = (name, value) =>
        Object.defineProperty(globalThis, name, { value, writable: true, configurable: true });
      define("client", client);
      define("request", request);
      if (response) define("response", response);
      define("crypto", crypto);
      define("$random", $random);
      define("console", console);
      Object.defineProperty(globalThis, "$uuid", { get() { return T.rnd("$uuid"); }, configurable: true });
      Object.defineProperty(globalThis, "$timestamp", { get() { return Number(T.rnd("$timestamp")); }, configurable: true });
      Object.defineProperty(globalThis, "$isoTimestamp", { get() { return T.rnd("$isoTimestamp"); }, configurable: true });
      Object.defineProperty(globalThis, "$randomInt", { get() { return Number(T.rnd("$randomInt")); }, configurable: true });
    })();
    """#
}

enum Hashing {
    static func digest(_ alg: String, data: Data, key: Data?) -> Data {
        if let key {
            let k = SymmetricKey(data: key)
            switch alg {
            case "md5": return Data(HMAC<Insecure.MD5>.authenticationCode(for: data, using: k))
            case "sha1": return Data(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: k))
            case "sha384": return Data(HMAC<SHA384>.authenticationCode(for: data, using: k))
            case "sha512": return Data(HMAC<SHA512>.authenticationCode(for: data, using: k))
            default: return Data(HMAC<SHA256>.authenticationCode(for: data, using: k))
            }
        }
        switch alg {
        case "md5": return Data(Insecure.MD5.hash(data: data))
        case "sha1": return Data(Insecure.SHA1.hash(data: data))
        case "sha384": return Data(SHA384.hash(data: data))
        case "sha512": return Data(SHA512.hash(data: data))
        default: return Data(SHA256.hash(data: data))
        }
    }

    static func bytes(hex: String) -> Data {
        var data = Data(capacity: hex.utf8.count / 2)
        var high: UInt8?
        for c in hex.utf8 {
            let v: UInt8
            switch c {
            case 48...57: v = c - 48
            case 97...102: v = c - 87
            case 65...70: v = c - 55
            default: continue
            }
            if let h = high { data.append(h << 4 | v); high = nil } else { high = v }
        }
        return data
    }

    static func base64Decode(_ s: String, urlSafe: Bool) -> Data? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if urlSafe || t.contains("-") || t.contains("_") {
            t = t.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        }
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    static func base64Encode(_ d: Data, urlSafe: Bool) -> String {
        let s = d.base64EncodedString()
        guard urlSafe else { return s }
        return s.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

enum Format {
    static func seconds(_ t: TimeInterval) -> String {
        t.rounded() == t ? String(Int(t)) : String(format: "%.1f", t)
    }
}
