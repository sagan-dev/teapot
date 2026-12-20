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
    /// Parsed GraphQL response(s) of a `GRAPHQL` request over HTTP (several for `# @batch`).
    public var graphQL: [GQLResponse]?
    /// A GraphQL subscription over WebSocket.
    public var stream: GQLStreamLog?
    /// A `WEBSOCKET` request.
    public var webSocket: WebSocketLog?
    /// A script called `client.stopRun()`: Run All stops after this exchange.
    public var stopsRun = false

    public init(requestIndex: Int, requestName: String, method: String, iteration: Int? = nil, iterationCount: Int = 1) {
        self.requestIndex = requestIndex
        self.requestName = requestName
        self.method = method
        self.iteration = iteration
        self.iterationCount = iterationCount
    }

    public var passedTests: Int { tests.filter(\.passed).count }
    public var failedTests: Int { tests.count - passedTests }

    /// No error, no failing test and no script error; then either passing tests decide
    /// (an expected `422` asserted by a test is a success, e.g. in data-driven runs) or,
    /// without tests, a non-4xx/5xx status.
    public var isSuccess: Bool {
        if let stream { return error == nil && stream.error == nil }
        if let webSocket { return error == nil && webSocket.error == nil && scriptError == nil && failedTests == 0 }
        guard error == nil, scriptError == nil, failedTests == 0, let response else { return false }
        // A GraphQL request error (no data at all) is a failure even with HTTP 200.
        if let graphQL, graphQL.contains(where: \.isRequestError) { return false }
        if !tests.isEmpty { return true }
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
    /// `GRAPHQL`: operation to send per request index (operation picker / caret).
    public var graphQLOperations: [Int: String] = [:]
    /// Stops a running GraphQL subscription gracefully.
    public var subscriptionControl: GQLSubscriptionControl?
    /// Receives subscription frames as they arrive.
    public var onStreamMessage: (@Sendable (GQLStreamMessage) async -> Void)?
    /// The cookie jar of the workspace + environment (`nil` = no cookies).
    public var cookieJar: CookieJar?
    /// Stops a Server-Sent Events response or a WebSocket; the WebSocket send box.
    public var streamControl: StreamControl?
    /// Receives Server-Sent Events as they arrive.
    public var onServerEvent: (@Sendable (SSEEvent) async -> Void)?
    /// Receives WebSocket messages as they arrive.
    public var onWebSocketMessage: (@Sendable (WebSocketMessage) async -> Void)?
    /// A single interactive run keeps a WebSocket open after its script (until Stop);
    /// Run All closes it once the script is done.
    public var keepWebSocketsOpen = false
    /// Only these iterations (0-based rows) of a loop / data-driven request are sent
    /// (`nil` = all). Used for "run this row" and "rerun failed rows".
    public var iterations: Set<Int>?
    /// `run` lines being followed (guards against files that run each other).
    var runDepth = 0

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

/// What a request would iterate over (the Data tab), computed without sending it.
public struct IterationPreview: Sendable {
    public var plan: LoopPlan?
    /// The `# @data` path of the request, if any.
    public var dataFile: String?
    /// A pre-request script or the data file failed.
    public var error: String?
    public var console: [ConsoleLine] = []

    public init(plan: LoopPlan? = nil, dataFile: String? = nil, error: String? = nil) {
        self.plan = plan
        self.dataFile = dataFile
        self.error = error
    }

    /// Number of iterations (1 for a plain request, 0 when nothing would be sent).
    public var count: Int { plan?.count ?? 0 }
}

struct RunError: Error, CustomStringConvertible {
    var message: String
    var description: String { message }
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

    /// Runs every runnable request of the file in order (gRPC is skipped; WebSockets close after their script).
    /// `stopOnFailure` (scenarios, `# @scenario stop-on-failure`): stops after the first request
    /// with a failed exchange (error, failed test, script error or an error status without tests).
    public func runAll(context: RunContext, stopOnFailure: Bool = false, onResult: ResultHandler = { _ in }) async -> [ExchangeResult] {
        var results: [ExchangeResult] = []
        var context = context
        context.keepWebSocketsOpen = false
        for def in context.file.requests where def.method != "GRPC" {
            if Task.isCancelled { break }
            let exchanges = await run(def, context: context, onResult: onResult)
            results += exchanges
            if exchanges.contains(where: \.stopsRun) { break }
            if stopOnFailure, exchanges.contains(where: { !$0.isSuccess }) { break }
        }
        return results
    }

    /// A `run #name` / `run ./file.http` line: the named request (this file first, then the
    /// imports in order) or every request of the file, with the line's `(@var=value)` as file
    /// variables. Results keep the `run` line's index so the editor shows them on that line.
    private func runDirective(_ def: HTTPRequestDefinition, context: RunContext, onResult: @escaping ResultHandler) async -> [ExchangeResult] {
        func failure(_ message: String) async -> [ExchangeResult] {
            var result = ExchangeResult(requestIndex: def.index, requestName: def.displayName, method: def.method)
            result.error = message
            await onResult(result)
            return [result]
        }
        guard context.runDepth < 8 else { return await failure("run: nested too deeply (files running each other?)") }
        guard let directive = RunDirective.parse(def.url) else { return await failure("run: expected #request name or a file path") }
        func load(_ path: String) -> (file: HTTPFile, url: URL)? {
            guard let base = context.baseDirectory else { return nil }
            let url = URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return (HTTPFileParser().parse(text), url)
        }
        var sub = context
        sub.runDepth += 1
        sub.keepWebSocketsOpen = false
        var requests: [HTTPRequestDefinition] = []
        func use(_ loaded: (file: HTTPFile, url: URL)) {
            sub.file = loaded.file
            sub.fileName = loaded.url.lastPathComponent
            sub.baseDirectory = loaded.url.deletingLastPathComponent()
        }
        switch directive.target {
        case .file(let path):
            guard let loaded = load(path) else { return await failure("run: cannot read \(path)") }
            use(loaded)
            requests = loaded.file.requests
        case .request(let name):
            if let own = context.file.requests.first(where: { RunDirective.matches($0, name: name) }) {
                requests = [own]
            } else {
                for path in context.file.imports {
                    guard let loaded = load(path), let found = loaded.file.requests.first(where: { RunDirective.matches($0, name: name) }) else { continue }
                    use(loaded)
                    requests = [found]
                    break
                }
            }
            if requests.isEmpty { return await failure("run: no request named \u{201C}\(name)\u{201D} in this file or its imports") }
        }
        sub.file.variables.merge(directive.variables) { _, override in override }
        let index = def.index
        let forward: ResultHandler = { result in
            var result = result
            result.requestIndex = index
            await onResult(result)
        }
        var results: [ExchangeResult] = []
        for request in requests where request.method != "GRPC" {
            if Task.isCancelled { break }
            let exchanges = await run(request, context: sub, onResult: forward)
            results += exchanges.map { var e = $0; e.requestIndex = index; return e }
            if exchanges.contains(where: \.stopsRun) { break }
        }
        return results
    }

    /// Runs one request (once, or once per loop iteration).
    public func run(_ def: HTTPRequestDefinition, context: RunContext, onResult: ResultHandler = { _ in }) async -> [ExchangeResult] {
        if def.method == RunDirective.method {
            return await withoutActuallyEscaping(onResult) { await runDirective(def, context: context, onResult: $0) }
        }
        let state = ScriptState(environment: context.environment, globals: globals)
        var redactor = context.redactor
        var authValues: [String: String] = [:]
        state.substitute = { [unowned state] text in
            self.resolver(state: state, context: context, extra: [:], auth: [:]).resolve(text).text
        }
        defer { state.substitute = { $0 } }

        var pending = ExchangeResult(requestIndex: def.index, requestName: def.displayName, method: def.method)
        // `# @pre-request-per-row` (Teapot): the pre-request scripts run before every iteration
        // instead of once (JetBrains semantics); the loop is planned from a dry run of them.
        let perRow = def.tags["pre-request-per-row"] != nil && !def.preRequestScripts.isEmpty

        // 1. Pre-request scripts (once, before loop expansion).
        for script in def.preRequestScripts where !perRow {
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

        // 2. Loop expansion (arrays in request.variables, columns of a `# @data` file).
        let plan: LoopPlan
        do {
            if perRow {
                let dry = preview(def, context: context)
                if let error = dry.error { throw RunError(message: error) }
                plan = dry.plan ?? LoopPlan(axes: [])
            } else {
                plan = try Self.plan(for: def, state: state, context: context, globals: globals)
            }
        } catch {
            pending.error = String(describing: error)
            await onResult(pending)
            return [pending]
        }
        pending.console += plan.warnings.map { ConsoleLine(.warning, $0) }
        if plan.count == 0 {
            pending.error = plan.warnings.last ?? "Nothing to run"
            await onResult(pending)
            return [pending]
        }
        let selected = (0..<plan.count).filter { context.iterations?.contains($0) ?? true }
        if selected.isEmpty {
            pending.error = "The selected rows are not part of this run (\(plan.count) iteration\(plan.count == 1 ? "" : "s"))."
            await onResult(pending)
            return [pending]
        }

        // 3. Iterations.
        var results: [ExchangeResult] = []
        for i in selected {
            if Task.isCancelled { break }
            var item = i == selected[0] ? pending : ExchangeResult(requestIndex: def.index, requestName: def.displayName, method: def.method)
            if plan.isLoop {
                item.iteration = i
                item.iterationCount = plan.count
                item.loopValues = plan.summary(for: i)
            }
            var extra = plan.pathValues
            extra.merge(plan.layer(for: i)) { _, new in new }
            var state = state
            if perRow {
                // A fresh `request.variables` per row, seeded with the row's data columns.
                state = ScriptState(requestVariables: plan.dataValues(for: i), environment: context.environment, globals: globals)
                let rowState = state
                let rowExtra = extra
                rowState.substitute = { [unowned rowState] text in
                    self.resolver(state: rowState, context: context, extra: rowExtra, auth: [:]).resolve(text).text
                }
                let reqCtx = ScriptRequestContext(definition: def, iteration: i, templateValues: plan.templateValues(for: i))
                var failed = false
                for script in def.preRequestScripts {
                    let outcome = runScript(script, context: context, request: reqCtx, response: nil, state: rowState)
                    item.tests += outcome.tests
                    item.console += outcome.console
                    if let error = outcome.error {
                        item.error = "Pre-request script failed: \(error)"
                        item.scriptError = error
                        failed = true
                        break
                    }
                }
                if failed {
                    item.console = item.console.map(redactor.redact)
                    results.append(item)
                    await onResult(item)
                    continue
                }
            }
            var def = def
            if !state.headerEdits.isEmpty { def.headers = ScriptState.apply(state.headerEdits, to: def.headers) }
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
                var builder = RequestBuilder(resolver: resolver(state: state, context: context, extra: extra, auth: authValues),
                                             baseDirectory: context.baseDirectory)
                if def.method == "WEBSOCKET" {
                    let (prepared, steps) = try builder.buildWebSocket(def)
                    item.prepared = prepared
                    let control = context.streamControl ?? StreamControl()
                    let sink = context.onWebSocketMessage
                    let timeout = prepared.timeout ?? context.settings.timeout
                    let keepOpen = context.keepWebSocketsOpen
                    let network = context.settings.network
                    item.webSocket = await withTaskCancellationHandler {
                        await WebSocketClient.run(url: prepared.url, headers: prepared.headers, steps: steps, control: control,
                                                  timeout: timeout, keepOpen: keepOpen, network: network,
                                                  onEvent: { await sink?($0) })
                    } onCancel: {
                        control.stop()
                    }
                    // Response handlers run on the message log once the connection is closed (Teapot extension).
                    if let log = item.webSocket, !def.responseHandlers.isEmpty {
                        let reqCtx = ScriptRequestContext(definition: def, sent: prepared, iteration: i, templateValues: plan.templateValues(for: i))
                        for script in def.responseHandlers {
                            let outcome = runScript(script, context: context, request: reqCtx, response: ScriptResponseContext(webSocket: log),
                                                    state: state)
                            item.tests += outcome.tests
                            item.console += outcome.console
                            if let error = outcome.error {
                                item.scriptError = error
                                break
                            }
                        }
                        if state.stopRequested { item.stopsRun = true }
                    }
                    item.console = item.console.map(redactor.redact)
                    results.append(item)
                    await onResult(item)
                    continue
                }
                builder.graphQLOperationName = context.graphQLOperations[def.index]
                let globalHeaders = globals.headers
                func build(_ builder: RequestBuilder) throws -> PreparedRequest {
                    var prepared = try builder.build(def)
                    for (name, value) in globalHeaders.sorted(by: { $0.key < $1.key })
                    where !prepared.headers.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                        prepared.headers.append(HTTPHeader(name: name, value: value))
                    }
                    return prepared
                }
                var prepared = try build(builder)
                item.prepared = prepared

                if prepared.graphQL?.isWebSocket == true {
                    // GraphQL subscription: stream until complete / error / Stop.
                    let control = context.subscriptionControl ?? GQLSubscriptionControl()
                    let sink = context.onStreamMessage
                    let forced = def.tags["ws-protocol"].flatMap { GQLWSProtocol(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
                    let timeout = prepared.timeout ?? context.settings.timeout
                    let toSend = prepared
                    let log = await withTaskCancellationHandler {
                        await GQLWebSocketClient.run(toSend, control: control, timeout: timeout, forcedProtocol: forced,
                                                     onEvent: { message in await sink?(message) })
                    } onCancel: {
                        control.stop()
                    }
                    item.stream = log
                    if !def.responseHandlers.isEmpty {
                        item.console.append(ConsoleLine(.warning, "Response handlers are not run for subscriptions (streamed results)."))
                    }
                    item.console = item.console.map(redactor.redact)
                    results.append(item)
                    await onResult(item)
                    continue
                }

                let cookieOptions = CookieOptions(jar: context.cookieJar, save: def.tags["no-cookie-jar"] == nil)
                let sseSink = context.onServerEvent.map { handler in
                    StreamSink(control: context.streamControl ?? StreamControl(), onEvent: handler)
                } ?? context.streamControl.map { StreamSink(control: $0) }
                var response = try await executor.execute(prepared, settings: context.settings, cookies: cookieOptions, stream: sseSink)
                if Task.isCancelled { break }
                if let info = prepared.graphQL {
                    var parsed = GQLResponse.parse(response.body)
                    if info.persisted == .hashOnly {
                        let hash = GQLHTTP.sha256Hex(info.query)
                        if GQLHTTP.isPersistedQueryNotFound(parsed?.first) {
                            item.console.append(ConsoleLine(.log, "APQ: the server does not know sha256 \(hash.prefix(12))… — retrying with the full query"))
                            builder.persistedQuery = .register
                            prepared = try build(builder)
                            item.prepared = prepared
                            response = try await executor.execute(prepared, settings: context.settings, cookies: cookieOptions)
                            if Task.isCancelled { break }
                            parsed = GQLResponse.parse(response.body)
                        } else {
                            item.console.append(ConsoleLine(.log, "APQ: persisted query hit (sha256 \(hash.prefix(12))…), the query text was not sent"))
                        }
                    }
                    item.graphQL = parsed
                }
                item.response = response

                let reqCtx = ScriptRequestContext(definition: def, sent: prepared, iteration: i, templateValues: plan.templateValues(for: i))
                // Data columns of this row are `request.variables` while the handlers run.
                let rowValues = plan.dataValues(for: i)
                let saved = rowValues.keys.map { ($0, state.requestVariables[$0]) }
                state.requestVariables.merge(rowValues) { _, row in row }
                defer { for (name, value) in saved { state.requestVariables[name] = value } }
                for script in def.responseHandlers {
                    let outcome = runScript(script, context: context, request: reqCtx, response: ScriptResponseContext(response), state: state)
                    item.tests += outcome.tests
                    item.console += outcome.console
                    if let error = outcome.error {
                        item.scriptError = error
                        break
                    }
                }
                if state.stopRequested {
                    item.stopsRun = true
                    item.console.append(ConsoleLine(.log, "client.stopRun(): the run stops after this request"))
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

    /// The loop plan of a request whose pre-request scripts have run (`state`), including the
    /// rows of its `# @data` file.
    nonisolated static func plan(for def: HTTPRequestDefinition, state: ScriptState, context: RunContext,
                                 globals: GlobalVariableStore) throws -> LoopPlan {
        var table: CSVTable?
        let binding = DataBinding(def)
        if let binding { table = try binding.load(relativeTo: context.baseDirectory) }
        var plan = LoopPlanner.plan(for: def, requestVariables: state.requestVariables, globals: globals.variables,
                                    stringLayers: [context.file.variables, context.environment],
                                    data: table, dataFile: binding?.path)
        if let table, let binding { plan.warnings = table.warnings.map { "\(binding.path): \($0)" } + plan.warnings }
        return plan
    }

    /// The iterations a request would run, without sending anything: pre-request scripts run
    /// against a copy of the globals (nothing is persisted), then the loop is planned.
    public func preview(_ def: HTTPRequestDefinition, context: RunContext) -> IterationPreview {
        let scratch = GlobalVariableStore()
        for (name, value) in globals.variables { scratch.set(name, value) }
        let state = ScriptState(environment: context.environment, globals: scratch)
        var preview = IterationPreview(dataFile: DataBinding(def)?.path)
        for script in def.preRequestScripts {
            let outcome = runScript(script, context: context, request: ScriptRequestContext(definition: def), response: nil, state: state)
            preview.console += outcome.console
            if let error = outcome.error {
                preview.error = "Pre-request script failed: \(error)"
                return preview
            }
        }
        do {
            preview.plan = try Self.plan(for: def, state: state, context: context, globals: scratch)
        } catch {
            preview.error = String(describing: error)
        }
        return preview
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
