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
    /// Cookies set by the server (`response.cookies()`).
    public var cookies: [Cookie]
    /// Milliseconds from sending to the last byte (`response.responseTime`, a Teapot extension).
    public var responseTime: Double?
    /// `WEBSOCKET` requests: the frames as JSON (`response.messages`, a Teapot extension).
    public var messagesJSON: String?

    public init(status: Int, headers: [HTTPHeader], bodyText: String, contentType: String?, cookies: [Cookie] = [],
                responseTime: Double? = nil) {
        self.status = status
        self.headers = headers
        self.bodyText = bodyText
        self.contentType = contentType
        self.cookies = cookies
        self.responseTime = responseTime
    }

    public init(_ record: HTTPResponseRecord) {
        self.init(status: record.statusCode, headers: record.headers, bodyText: record.bodyText, contentType: record.contentType,
                  cookies: record.cookies.compactMap(\.cookie), responseTime: (record.duration * 1000).rounded())
    }

    /// A `WEBSOCKET` exchange for response handlers (Teapot extension): `status` 101 when the
    /// connection was established, `body` the received messages (parsed JSON when possible),
    /// `messages` every sent / received frame.
    public init(webSocket log: WebSocketLog) {
        let received = log.messages.filter { $0.direction == .received }.map { m -> Any in
            if !m.isBinary, let parsed = try? JSONSerialization.jsonObject(with: Data(m.text.utf8), options: [.fragmentsAllowed]) { return parsed }
            return m.text
        }
        let body = (try? JSONSerialization.data(withJSONObject: received, options: [])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        self.init(status: log.connected ? 101 : 0, headers: [], bodyText: body, contentType: "application/json",
                  responseTime: (log.duration * 1000).rounded())
        messagesJSON = log.scriptMessagesJSON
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
    /// `request.headers.set/add/remove` of pre-request scripts (Teapot extension), applied in order
    /// to the request before it is built.
    public var headerEdits: [HeaderEdit] = []
    /// `client.stopRun()` (Teapot extension): Run All stops after this request.
    public var stopRequested = false

    public enum HeaderEdit: Hashable, Sendable {
        case set(name: String, value: String)
        case add(name: String, value: String)
        case remove(name: String)
    }

    /// `headers` with the script's edits applied (`set` replaces every header of that name).
    public static func apply(_ edits: [HeaderEdit], to headers: [HTTPHeader]) -> [HTTPHeader] {
        var out = headers
        for edit in edits {
            switch edit {
            case .set(let name, let value):
                if let i = out.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    let line = out[i].line
                    out.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                    out.insert(HTTPHeader(name: name, value: value, line: line), at: min(i, out.count))
                } else {
                    out.append(HTTPHeader(name: name, value: value))
                }
            case .add(let name, let value):
                out.append(HTTPHeader(name: name, value: value))
            case .remove(let name):
                out.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            }
        }
        return out
    }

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
/// stopped after `timeout` seconds — see `TimeoutMode`.
public struct ScriptEngine: Sendable {
    /// How a script that runs longer than `timeout` is stopped.
    public enum TimeoutMode: Sendable, Hashable {
        /// The script runs on its own thread; after the deadline the run is reported as timed
        /// out, its context is discarded and every native callback becomes a no-op (it throws
        /// back into JavaScript). Public API only — the default for App Store builds. A
        /// script stuck in a tight loop keeps its thread busy until it ends or the app quits.
        case abandonThread
        #if TEAPOT_SCRIPT_WATCHDOG
        /// JavaScriptCore's execution-time watchdog (`JSContextGroupSetExecutionTimeLimit`).
        /// It really terminates the script, but the symbol is only declared in a private
        /// header, so this mode is compiled in only with `TEAPOT_SCRIPT_WATCHDOG` (Debug
        /// builds; opt-in for direct distribution outside the App Store).
        case watchdog
        #endif
    }

    public var timeout: TimeInterval
    public var dynamic: DynamicVariables
    public var timeoutMode: TimeoutMode

    public init(timeout: TimeInterval = 10, dynamic: DynamicVariables = DynamicVariables(),
                timeoutMode: TimeoutMode = ScriptEngine.defaultTimeoutMode) {
        self.timeout = timeout
        self.dynamic = dynamic
        self.timeoutMode = timeoutMode
    }

    /// `.watchdog` when compiled in and available at runtime, `.abandonThread` otherwise.
    public static var defaultTimeoutMode: TimeoutMode {
        #if TEAPOT_SCRIPT_WATCHDOG
        if Watchdog.isAvailable { return .watchdog }
        #endif
        return .abandonThread
    }

    /// Scripts are always time-limited (with one of the `TimeoutMode`s).
    public static var supportsTimeouts: Bool { true }

    static let preludeName = "teapot-prelude.js"
    static let terminatedMessage = "JavaScript execution terminated."

    /// Runs `code`.
    /// - Parameters:
    ///   - sourceName: shown in errors and used to map stack frames to lines.
    ///   - firstLine: line number of the first code line inside `sourceName`.
    public func run(_ code: String, sourceName: String, firstLine: Int = 1,
                    request: ScriptRequestContext, response: ScriptResponseContext? = nil,
                    state: ScriptState) -> ScriptOutcome {
        #if TEAPOT_SCRIPT_WATCHDOG
        if timeoutMode == .watchdog {
            let gate = Gate()
            let collector = Collector()
            execute(code, sourceName: sourceName, firstLine: firstLine, request: request,
                    response: response, state: state, collector: collector, gate: gate, watchdog: true)
            return collector.outcome
        }
        #endif
        return runOnThread(code, sourceName: sourceName, firstLine: firstLine,
                           request: request, response: response, state: state)
    }

    /// Runs the script on a dedicated thread and waits until it finishes or the deadline passes.
    private func runOnThread(_ code: String, sourceName: String, firstLine: Int,
                             request: ScriptRequestContext, response: ScriptResponseContext?,
                             state: ScriptState) -> ScriptOutcome {
        let gate = Gate()
        let collector = Collector()
        let done = DispatchSemaphore(value: 0)
        let engine = self
        let worker = Thread {
            engine.execute(code, sourceName: sourceName, firstLine: firstLine, request: request,
                           response: response, state: state, collector: collector, gate: gate, watchdog: false)
            done.signal()
        }
        worker.name = "Teapot script"
        worker.stackSize = 8 << 20 // JavaScriptCore wants a deep stack
        worker.qualityOfService = .userInitiated
        worker.start()
        if done.wait(timeout: .now() + max(0.01, timeout)) == .success {
            return collector.outcome
        }
        // Deadline passed: from now on the script cannot touch Swift state any more.
        var outcome = gate.abandon { collector.outcome }
        let error = ScriptError(
            message: "Script timed out after \(Format.seconds(timeout)) s; its JavaScript context was discarded",
            source: sourceName, line: nil, isTimeout: true)
        outcome.error = error
        outcome.console.append(ConsoleLine(.error, error.description))
        return outcome
    }

    /// Evaluates the prelude and the script, filling `collector` (all writes go through `gate`).
    private func execute(_ code: String, sourceName: String, firstLine: Int,
                         request: ScriptRequestContext, response: ScriptResponseContext?,
                         state: ScriptState, collector: Collector, gate: Gate, watchdog: Bool) {
        guard let ctx = JSContext() else {
            gate.run { collector.error = ScriptError(message: "JavaScriptCore is not available", source: sourceName) }
            return
        }
        install(native: collector, gate: gate, in: ctx, state: state)
        ctx.setObject(Self.requestObject(request), forKeyedSubscript: "__req" as NSString)
        if let response {
            ctx.setObject(Self.responseObject(response), forKeyedSubscript: "__res" as NSString)
        }
        _ = evaluate(Self.prelude, in: ctx, sourceName: Self.preludeName, firstLine: 1)
        if let ex = ctx.exception {
            gate.run { collector.error = ScriptError(message: "Internal script error: \(ex)", source: Self.preludeName) }
            return
        }

        #if TEAPOT_SCRIPT_WATCHDOG
        if watchdog { Watchdog.setTimeLimit(ctx, seconds: timeout) }
        #endif
        let exception = evaluate(code, in: ctx, sourceName: sourceName, firstLine: firstLine)
        #if TEAPOT_SCRIPT_WATCHDOG
        if watchdog { Watchdog.setTimeLimit(ctx, seconds: nil) }
        #endif

        gate.run {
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
        }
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

    /// Serialises every write a script makes to Swift state. Once abandoned (timeout), all
    /// further callbacks are refused, so a discarded script can never race with the caller.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var abandoned = false

        /// Runs `body` unless the script was abandoned; returns `nil` then.
        @discardableResult
        func run<T>(_ body: () -> T) -> T? {
            lock.lock(); defer { lock.unlock() }
            return abandoned ? nil : body()
        }

        func abandon<T>(_ snapshot: () -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            abandoned = true
            return snapshot()
        }

        var isAbandoned: Bool { lock.withLock { abandoned } }
    }

    #if TEAPOT_SCRIPT_WATCHDOG
    /// Debug-only access to JavaScriptCore's execution-time limit (private header).
    enum Watchdog {
        private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
        private typealias SetTimeLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void
        private typealias ClearTimeLimit = @convention(c) (JSContextGroupRef?) -> Void

        private static let setLimit: SetTimeLimit? = {
            guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return nil }
            return unsafeBitCast(sym, to: SetTimeLimit.self)
        }()
        private static let clearLimit: ClearTimeLimit? = {
            guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupClearExecutionTimeLimit") else { return nil }
            return unsafeBitCast(sym, to: ClearTimeLimit.self)
        }()

        static var isAvailable: Bool { setLimit != nil && clearLimit != nil }

        static func setTimeLimit(_ ctx: JSContext, seconds: TimeInterval?) {
            let group = JSContextGetGroup(ctx.jsGlobalContextRef)
            if let seconds { setLimit?(group, max(0.01, seconds), nil, nil) } else { clearLimit?(group) }
        }
    }
    #endif

    // MARK: - Bridged objects

    private final class Collector: @unchecked Sendable { // guarded by `Gate`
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
            "responseTime": r.responseTime as Any? ?? NSNull(),
            "statusText": HTTPStatus.reasonPhrase(r.status),
            "messagesJSON": r.messagesJSON as Any? ?? NSNull(),
            "cookies": r.cookies.map { c -> [String: Any] in
                [
                    "name": c.name, "value": c.value, "domain": c.domain, "path": c.path,
                    "expires": c.expires.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
                    "secure": c.secure, "httpOnly": c.httpOnly, "hostOnly": c.hostOnly,
                    "sameSite": c.sameSite as Any? ?? NSNull(),
                ]
            },
        ]
    }

    // swiftlint:disable:next function_body_length
    private func install(native c: Collector, gate: Gate, in ctx: JSContext, state: ScriptState) {
        let native = JSValue(newObjectIn: ctx)!
        func def(_ name: String, _ block: Any) { native.setObject(block, forKeyedSubscript: name as NSString) }
        func js(_ value: JSONValue?) -> JSValue {
            guard let value, let ctx = JSContext.current() else { return JSValue(nullIn: JSContext.current()) }
            return JSValue(object: value.foundation, in: ctx)
        }
        /// Runs a callback through the gate; once the script is abandoned it throws into JS instead.
        func g<T>(_ fallback: @autoclosure () -> T, _ body: () -> T) -> T {
            if let value = gate.run(body) { return value }
            if let ctx = JSContext.current() {
                ctx.exception = JSValue(newErrorFromMessage: "Script was abandoned after a timeout", in: ctx)
            }
            return fallback()
        }
        let dynamic = self.dynamic

        let log: @convention(block) (String) -> Void = { m in g((), { c.console.append(ConsoleLine(.log, m)) }) }
        let warn: @convention(block) (String) -> Void = { m in g((), { c.console.append(ConsoleLine(.warning, m)) }) }
        let err: @convention(block) (String) -> Void = { m in g((), { c.console.append(ConsoleLine(.error, m)) }) }
        let gGet: @convention(block) (String) -> JSValue = { n in g(js(nil), { js(state.globals.get(n)) }) }
        let gSet: @convention(block) (String, JSValue) -> Void = { n, v in
            let value = JSONValue(any: v.toObject())
            g((), { state.globals.set(n, value) })
        }
        let gClear: @convention(block) (String) -> Void = { n in g((), { state.globals.clear(n) }) }
        let gClearAll: @convention(block) () -> Void = { g((), { state.globals.clearAll() }) }
        let gIsEmpty: @convention(block) () -> Bool = { g(true, { state.globals.isEmpty }) }
        let hSet: @convention(block) (String, String) -> Void = { n, v in g((), { state.globals.setHeader(n, v) }) }
        let hClear: @convention(block) (String) -> Void = { n in g((), { state.globals.clearHeader(n) }) }
        let vGet: @convention(block) (String) -> JSValue = { n in g(js(nil), { js(state.requestVariables[n]) }) }
        let vSet: @convention(block) (String, JSValue) -> Void = { n, v in
            let value = JSONValue(any: v.toObject())
            g((), { state.requestVariables[n] = value })
        }
        let eGet: @convention(block) (String) -> JSValue = { n in g(js(nil), { js(state.environment[n].map(JSONValue.string)) }) }
        let subst: @convention(block) (String) -> String = { t in g(t, { state.substitute(t) }) }
        let test: @convention(block) (String, Bool, JSValue, Double) -> Void = { name, passed, message, ms in
            let msg = message.isNull || message.isUndefined ? nil : message.toString()
            g((), { c.tests.append(TestResult(name: name, passed: passed, message: msg, duration: ms / 1000)) })
        }
        let hash: @convention(block) (String, String, JSValue) -> String = { alg, hex, key in
            let keyHex = key.isNull || key.isUndefined ? nil : key.toString()
            return Hashing.digest(alg, data: Hashing.bytes(hex: hex), key: keyHex.map(Hashing.bytes(hex:))).hex
        }
        let textHex: @convention(block) (String) -> String = { Data($0.utf8).hex }
        let b64Hex: @convention(block) (String, Bool) -> String = { Hashing.base64Decode($0, urlSafe: $1)?.hex ?? "" }
        let hexB64: @convention(block) (String, Bool) -> String = { Hashing.base64Encode(Hashing.bytes(hex: $0), urlSafe: $1) }
        let rnd: @convention(block) (String) -> String = { dynamic.value(for: $0) ?? "" }
        let hEdit: @convention(block) (String, String, String) -> Void = { kind, name, value in
            let edit: ScriptState.HeaderEdit = kind == "remove" ? .remove(name: name)
                : kind == "add" ? .add(name: name, value: value) : .set(name: name, value: value)
            g((), { state.headerEdits.append(edit) })
        }
        let stop: @convention(block) () -> Void = { g((), { state.stopRequested = true }) }
        let schema: @convention(block) (String, String) -> [[String: String]] = { instance, schema in
            JSONSchemaCheck.validate(instanceJSON: instance, schemaJSON: schema).map { ["path": $0.path, "message": $0.message] }
        }

        def("log", log); def("warn", warn); def("err", err)
        def("gGet", gGet); def("gSet", gSet); def("gClear", gClear); def("gClearAll", gClearAll); def("gIsEmpty", gIsEmpty)
        def("hSet", hSet); def("hClear", hClear)
        def("vGet", vGet); def("vSet", vSet); def("eGet", eGet); def("subst", subst)
        def("test", test); def("hash", hash); def("textHex", textHex); def("b64Hex", b64Hex); def("hexB64", hexB64)
        def("rnd", rnd); def("hEdit", hEdit); def("stop", stop); def("schema", schema)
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
        // Teapot extension: Run All stops after this request (Postman's setNextRequest(null)).
        stopRun() { T.stop(); },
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
      function editHeader(kind, name, value) {
        const n = String(name), v = value === undefined || value === null ? "" : String(value), k = n.toLowerCase();
        T.hEdit(kind, n, v);
        const entry = { name: n, getRawValue() { return v; }, tryGetSubstitutedValue() { return T.subst(v); }, value() { return T.subst(v); } };
        if (kind !== "add") {
          for (let i = headerList.length - 1; i >= 0; i--) if (headerList[i].name.toLowerCase() === k) headerList.splice(i, 1);
        }
        if (kind !== "remove") headerList.push(entry);
      }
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
          // Teapot extensions (pre-request scripts): change this request's headers before it is sent.
          set(name, value) { editHeader("set", name, value); },
          add(name, value) { editHeader("add", name, value); },
          remove(name) { editHeader("remove", name, ""); },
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
          responseTime: S.responseTime, // Teapot extension (milliseconds)
          statusText: S.statusText, // Teapot extension ("Created")
          messages: S.messagesJSON ? JSON.parse(S.messagesJSON) : undefined, // Teapot extension (WEBSOCKET)
          cookies() { return S.cookies.map((c) => Object.assign({}, c)); },
          cookiesByName(name) {
            const n = String(name);
            return S.cookies.filter((c) => c.name === n).map((c) => Object.assign({}, c));
          },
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

      // Teapot extension: JSON Schema (draft-04 … 2020-12 subset) validation.
      const jsonSchema = {
        lastError: null,
        validate(data, schema) {
          const errors = T.schema(JSON.stringify(data === undefined ? null : data), JSON.stringify(schema === undefined ? {} : schema))
            .map((e) => ({ dataPath: e.path, path: e.path, message: e.path + ": " + e.message }));
          const error = errors.length ? errors[0] : null;
          jsonSchema.lastError = error ? error.message : null;
          return { valid: errors.length === 0, errors, error, missing: [] };
        },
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
      define("jsonSchema", jsonSchema);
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
