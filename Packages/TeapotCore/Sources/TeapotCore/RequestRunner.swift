import Foundation

/// One HTTP exchange of a run: a single request, or one iteration of a loop.
public struct ExchangeResult: Sendable, Identifiable {
    public let id = UUID()
    public var requestIndex: Int
    public var requestName: String
    public var method: String
    /// 0-based iteration when the request ran in a loop, `nil` otherwise.
    public var iteration: Int?
    public var iterationCount: Int
    /// e.g. `["cardCode = K7Q2-9XLP"]`.
    public var loopValues: [String] = []
    public var prepared: PreparedRequest?
    public var response: HTTPResponseRecord?
    /// The request could not be built or sent (or a pre-request script failed).
    public var error: String?
    /// A response handler threw or timed out.
    public var scriptError: ScriptError?
    public var tests: [TestResult] = []
    public var console: [ConsoleLine] = []

    public init(requestIndex: Int, requestName: String, method: String, iteration: Int? = nil, iterationCount: Int = 1) {
        self.requestIndex = requestIndex
        self.requestName = requestName
        self.method = method
        self.iteration = iteration
        self.iterationCount = iterationCount
    }

    public var passedTests: Int { tests.filter(\.passed).count }
    public var failedTests: Int { tests.count - passedTests }

    /// No error, a non-4xx/5xx status, no failing test and no script error.
    public var isSuccess: Bool {
        guard error == nil, scriptError == nil, failedTests == 0, let response else { return false }
        return response.statusCode < 400
    }
}

/// Everything a run needs to know about the file it comes from.
public struct RunContext: Sendable {
    public var file: HTTPFile
    /// Name used in script error messages for inline scripts (e.g. `demo.http`).
    public var fileName: String
    /// Directory of the `.http` file: `< ./body.json` and `< ./script.js` are relative to it.
    public var baseDirectory: URL?
    /// Selected environment (`$shared` + env + private overrides).
    public var environment: [String: String]
    public var settings: ExecutionSettings
    /// Provides `{{$auth.token("id")}}` values (OAuth profiles of the selected environment).
    public var auth: AuthTokenProviding?
    /// Masks secrets in console output (OAuth tokens obtained during the run are added).
    public var redactor: Redactor

    public init(file: HTTPFile, fileName: String = "request.http", baseDirectory: URL? = nil,
                environment: [String: String] = [:], settings: ExecutionSettings = .init(),
                auth: AuthTokenProviding? = nil, redactor: Redactor = Redactor()) {
        self.file = file
        self.fileName = fileName
        self.baseDirectory = baseDirectory
        self.environment = environment
        self.settings = settings
        self.auth = auth
        self.redactor = redactor
    }
}

/// An auth profile could not provide a token for a request.
public struct AuthFailure: Error, CustomStringConvertible {
    public var id: String
    public var underlying: Error
    public var description: String { "Auth \"\(id)\": \(underlying)" }
}

/// Runs requests with their scripts: pre-request scripts → loop expansion → for every
/// iteration build, send and run response handlers. Globals persist in `globals`.
public actor RequestRunner {
    nonisolated public let globals: GlobalVariableStore
    private let executor: HTTPExecutor
    private let engine: ScriptEngine
    private let dynamic: DynamicVariables

    public init(globals: GlobalVariableStore, executor: HTTPExecutor = HTTPExecutor(),
                engine: ScriptEngine = ScriptEngine(), dynamic: DynamicVariables = DynamicVariables()) {
        self.globals = globals
        self.executor = executor
        self.engine = engine
        self.dynamic = dynamic
    }

    public typealias ResultHandler = @Sendable (ExchangeResult) async -> Void

    /// Runs every runnable request of the file in order (WebSocket/gRPC are skipped).
    public func runAll(context: RunContext, onResult: ResultHandler = { _ in }) async -> [ExchangeResult] {
        var results: [ExchangeResult] = []
        for def in context.file.requests where !["WEBSOCKET", "GRPC"].contains(def.method) {
            if Task.isCancelled { break }
            results += await run(def, context: context, onResult: onResult)
        }
        return results
    }

    /// Runs one request (once, or once per loop iteration).
    public func run(_ def: HTTPRequestDefinition, context: RunContext, onResult: ResultHandler = { _ in }) async -> [ExchangeResult] {
        let state = ScriptState(environment: context.environment, globals: globals)
        var redactor = context.redactor
        var authValues: [String: String] = [:]
        state.substitute = { [unowned state] text in
            self.resolver(state: state, context: context, extra: [:], auth: [:]).resolve(text).text
        }
        defer { state.substitute = { $0 } }

        var pending = ExchangeResult(requestIndex: def.index, requestName: def.displayName, method: def.method)

        // 1. Pre-request scripts (once, before loop expansion).
        for script in def.preRequestScripts {
            let outcome = runScript(script, context: context, request: ScriptRequestContext(definition: def), response: nil, state: state)
            pending.tests += outcome.tests
            pending.console += outcome.console
            if let error = outcome.error {
                pending.error = "Pre-request script failed: \(error)"
                pending.scriptError = error
                pending.console = pending.console.map(redactor.redact)
                await onResult(pending)
                return [pending]
            }
        }

        // 2. Loop expansion.
        let stringLayers = [context.file.variables, context.environment]
        let plan = LoopPlanner.plan(for: def, requestVariables: state.requestVariables,
                                    globals: globals.variables, stringLayers: stringLayers)
        pending.console += plan.warnings.map { ConsoleLine(.warning, $0) }
        if plan.count == 0 {
            pending.error = plan.warnings.last ?? "Nothing to run"
            await onResult(pending)
            return [pending]
        }

        // 3. Iterations.
        var results: [ExchangeResult] = []
        for i in 0..<plan.count {
            if Task.isCancelled { break }
            var item = i == 0 ? pending : ExchangeResult(requestIndex: def.index, requestName: def.displayName, method: def.method)
            if plan.isLoop {
                item.iteration = i
                item.iterationCount = plan.count
                item.loopValues = plan.summary(for: i)
            }
            var extra = plan.pathValues
            extra.merge(plan.layer(for: i)) { _, new in new }
            do {
                // `{{$auth.token("id")}}`: acquire / refresh tokens before building.
                let plain = resolver(state: state, context: context, extra: extra, auth: [:])
                for call in Self.authCalls(in: def, resolver: plain) where authValues[call.key] == nil {
                    guard let auth = context.auth else {
                        throw OAuthError.missingConfiguration("$auth.\(call.kind.rawValue)(\"\(call.id)\") needs a Security.Auth configuration")
                    }
                    do {
                        let value = try await auth.value(for: call)
                        authValues[call.key] = value
                        redactor.add([value])
                    } catch {
                        throw AuthFailure(id: call.id, underlying: error)
                    }
                }
                let builder = RequestBuilder(resolver: resolver(state: state, context: context, extra: extra, auth: authValues),
                                             baseDirectory: context.baseDirectory)
                var prepared = try builder.build(def)
                for (name, value) in globals.headers.sorted(by: { $0.key < $1.key })
                where !prepared.headers.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    prepared.headers.append(HTTPHeader(name: name, value: value))
                }
                item.prepared = prepared
                let response = try await executor.execute(prepared, settings: context.settings)
                if Task.isCancelled { break }
                item.response = response

                let reqCtx = ScriptRequestContext(definition: def, sent: prepared, iteration: i, templateValues: plan.templateValues(for: i))
                for script in def.responseHandlers {
                    let outcome = runScript(script, context: context, request: reqCtx, response: ScriptResponseContext(response), state: state)
                    item.tests += outcome.tests
                    item.console += outcome.console
                    if let error = outcome.error {
                        item.scriptError = error
                        break
                    }
                }
            } catch {
                if Task.isCancelled { break }
                item.error = String(describing: error)
            }
            item.console = item.console.map(redactor.redact)
            results.append(item)
            await onResult(item)
        }
        return results
    }

    /// request.variables > path expressions/loop values > file `@vars` > environment > globals.
    nonisolated private func resolver(state: ScriptState, context: RunContext, extra: [String: String],
                                      auth: [String: String]) -> VariableResolver {
        var r = VariableResolver(
            layers: [
                extra,
                state.requestVariables.mapValues(\.stringValue),
                context.file.variables,
                context.environment,
                globals.stringValues,
            ],
            dynamic: dynamic
        )
        r.authValues = auth
        return r
    }

    /// `$auth.*` calls in the request, directly or one variable deep
    /// (`Authorization: {{authHeader}}` with `authHeader = Bearer {{$auth.token("x")}}`).
    static func authCalls(in def: HTTPRequestDefinition, resolver: VariableResolver) -> [AuthCall] {
        var texts = [def.url] + def.headers.flatMap { [$0.name, $0.value] }
        for part in def.body?.parts ?? [] { if case .text(let t) = part { texts.append(t) } }
        var seen = Set<AuthCall>()
        var out: [AuthCall] = []
        func scan(_ text: String, depth: Int) {
            for name in VariableResolver.variableNames(in: text) {
                if let call = AuthCall(variable: name) {
                    if seen.insert(call).inserted { out.append(call) }
                } else if depth < 3, !name.hasPrefix("$"), let value = resolver.lookup(name) {
                    scan(value, depth: depth + 1)
                }
            }
        }
        texts.forEach { scan($0, depth: 0) }
        return out
    }

    private func runScript(_ script: RequestScript, context: RunContext, request: ScriptRequestContext,
                           response: ScriptResponseContext?, state: ScriptState) -> ScriptOutcome {
        defer { globals.save() }
        switch script.source {
        case .inline(let code):
            return engine.run(code, sourceName: context.fileName, firstLine: script.firstCodeLine,
                              request: request, response: response, state: state)
        case .file(let path):
            let builder = RequestBuilder(resolver: VariableResolver(layers: []), baseDirectory: context.baseDirectory)
            let url = builder.resolveFile(path)
            guard let code = try? String(contentsOf: url, encoding: .utf8) else {
                var o = ScriptOutcome()
                let error = ScriptError(message: "Script file not found", source: path)
                o.error = error
                o.console = [ConsoleLine(.error, error.description)]
                return o
            }
            return engine.run(code, sourceName: path, firstLine: 1, request: request, response: response, state: state)
        }
    }
}
