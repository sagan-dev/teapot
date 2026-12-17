import Foundation
import Network
import TeapotGraphQLDemo
import Testing
@testable import TeapotCore

@Suite("SSLConfiguration and proxy settings")
struct NetworkSettingsTests {
    @Test func parsesJetBrainsSSLConfiguration() throws {
        let json = try OrderedJSON.parse("""
        { "clientCertificate": "certs/client.p12", "hasCertificatePassphrase": true, "verifyHostCertificate": false }
        """)
        let spec = SSLConfigurationSpec.parse(json)
        #expect(spec.clientCertificate?.path == "certs/client.p12")
        #expect(spec.clientCertificate?.effectiveFormat == .p12)
        #expect(spec.hasCertificatePassphrase)
        #expect(!spec.verifyHostCertificate)
        #expect(SSLConfigurationSpec.parse(spec.json) == spec)
    }

    @Test func objectFormFormatsAndTeapotExtensions() throws {
        let json = try OrderedJSON.parse("""
        { "clientCertificate": {"path": "client.crt", "format": "pem"},
          "clientCertificateKey": {"path": "client.key", "format": "PEM"},
          "clientIdentity": "Tea Shop Client",
          "caCertificates": [ "ca.pem", {"path": "lab-ca.pem", "hosts": ["*.lab.test"]} ] }
        """)
        let spec = SSLConfigurationSpec.parse(json)
        #expect(spec.clientCertificate == .init(path: "client.crt", format: .pem))
        #expect(spec.clientCertificateKey?.effectiveFormat == .pem)
        #expect(spec.verifyHostCertificate) // default
        #expect(spec.clientIdentity == "Tea Shop Client")
        #expect(spec.caCertificates == [.init(path: "ca.pem"), .init(path: "lab-ca.pem", hosts: ["*.lab.test"])])
        #expect(SSLConfigurationSpec.FileRef(path: "x.der").effectiveFormat == .der)
        #expect(SSLConfigurationSpec.FileRef(path: "x.pfx").effectiveFormat == .p12)
    }

    @Test func readFromThePrivateFileOnlyAndNotAVariable() throws {
        let pub = try EnvironmentDocument(kind: .publicFile, text: """
        { "dev": { "host": "https://lab.test", "SSLConfiguration": { "verifyHostCertificate": false },
                   "Proxy": { "mode": "manual", "host": "proxy.lab.test", "port": 3128, "noProxy": ["localhost"] } } }
        """)
        let priv = try EnvironmentDocument(kind: .privateFile, text: """
        { "$shared": { "SSLConfiguration": { "clientCertificate": "client.p12" } },
          "dev": { "SSLConfiguration": { "hasCertificatePassphrase": true } } }
        """)
        let store = EnvironmentStore(publicDocument: pub, privateDocument: priv)
        let ssl = try #require(store.sslConfiguration(for: "dev"))
        #expect(ssl.clientCertificate?.path == "client.p12") // from $shared
        #expect(ssl.hasCertificatePassphrase)
        #expect(ssl.verifyHostCertificate) // the public file's SSLConfiguration has no effect (JetBrains)
        let proxy = try #require(store.proxySettings(for: "dev"))
        #expect(proxy.mode == .manual)
        #expect(proxy.port == 3128)
        #expect(proxy.bypasses("localhost"))
        let vars = store.variables(for: "dev", secrets: InMemorySecretStore())
        #expect(vars["SSLConfiguration"] == nil)
        #expect(vars["Proxy"] == nil)
        #expect(vars["host"] == "https://lab.test")
    }

    @Test func writingNetworkSettings() throws {
        var store = EnvironmentStore()
        var spec = SSLConfigurationSpec()
        spec.verifyHostCertificate = false
        store.setNetworkSettings(ssl: spec, proxy: ProxySettings(mode: .manual, kind: .socks, host: "127.0.0.1", port: 1080), env: "dev")
        let text = try #require(store.privateDocument?.text)
        #expect(text.contains("\"verifyHostCertificate\": false"))
        #expect(text.contains("\"type\": \"socks\""))
        store.setNetworkSettings(ssl: nil, proxy: .system, env: "dev")
        #expect(store.privateDocument?.root["dev"]?["SSLConfiguration"] == nil)
        #expect(store.privateDocument?.root["dev"]?["Proxy"] == nil)
    }

    @Test func proxyDictionaries() {
        #expect(ProxySettings.system.connectionProxyDictionary == nil)
        #expect(ProxySettings(mode: .none).connectionProxyDictionary?.isEmpty == true)
        let http = ProxySettings(mode: .manual, kind: .http, host: "127.0.0.1", port: 8888, noProxy: ["*.local"]).connectionProxyDictionary
        #expect(http?["HTTPProxy"] as? String == "127.0.0.1")
        #expect(http?["HTTPSPort"] as? Int == 8888)
        #expect(http?["ExceptionsList"] as? [String] == ["*.local"])
        let socks = ProxySettings(mode: .manual, kind: .socks, host: "127.0.0.1", port: 1080).connectionProxyDictionary
        #expect(socks?["SOCKSPort"] as? Int == 1080)
        #expect(socks?["HTTPProxy"] == nil)
    }

    @Test func missingCertificateFilesReportErrors() {
        var spec = SSLConfigurationSpec(clientCertificate: .init(path: "missing.p12"))
        var (_, errors) = NetworkSettingsLoader.tlsSettings(spec, baseDirectory: FileManager.default.temporaryDirectory, passphrase: nil)
        #expect(errors.first?.contains("not found") == true)
        spec = SSLConfigurationSpec(clientCertificate: .init(path: "client.pem"), clientCertificateKey: .init(path: "client.key"))
        (_, errors) = NetworkSettingsLoader.tlsSettings(spec, baseDirectory: FileManager.default.temporaryDirectory, passphrase: nil)
        #expect(errors.first?.contains("not found: client.pem") == true)
        #expect(NetworkSettingsLoader.certificates(from: Data("garbage".utf8)).isEmpty)
    }

    @Test func requestsGoThroughAManualProxy() async throws {
        // The test server plays an HTTP proxy: it receives the absolute URI.
        let proxy = try TestServer { req in .init(status: 200, body: Data("via proxy: \(req.method) \(req.path)".utf8)) }
        let port = try await proxy.start()
        defer { proxy.stop() }
        let settings = ExecutionSettings(network: NetworkConfiguration(proxy: ProxySettings(mode: .manual, host: "127.0.0.1", port: Int(port))))
        let r = try await HTTPExecutor().execute(PreparedRequest(method: "GET", url: URL(string: "http://tea.invalid/hello")!), settings: settings)
        #expect(r.bodyText == "via proxy: GET http://tea.invalid/hello")
        #expect(r.timeline?.hops.count == 1)
    }
}

@Suite("Connection timeline")
struct TimelineTests {
    @Test func mapsTransactionTimesToPhases() {
        let t0 = Date(timeIntervalSince1970: 1000)
        func at(_ ms: Double) -> Date { t0.addingTimeInterval(ms / 1000) }
        let times = TransactionTimes(fetchStart: at(0), domainLookupStart: at(2), domainLookupEnd: at(12), connectStart: at(12),
                                     secureConnectionStart: at(30), secureConnectionEnd: at(70), connectEnd: at(70),
                                     requestStart: at(71), requestEnd: at(72), responseStart: at(150), responseEnd: at(180))
        let phases = times.phases
        #expect(phases.map(\.kind) == [.queued, .dns, .connect, .tls, .send, .wait, .download])
        func ms(_ k: TimelinePhase.Kind) -> Int { Int(((phases.first { $0.kind == k }?.duration ?? -1) * 1000).rounded()) }
        #expect(ms(.dns) == 10)
        #expect(ms(.connect) == 18)
        #expect(ms(.tls) == 40)
        #expect(ms(.wait) == 78)
        #expect(ms(.download) == 30)
        #expect(Int((phases.first { $0.kind == .tls }!.start * 1000).rounded()) == 30)
    }

    @Test func reusedConnectionHasNoDNSOrConnect() {
        let t0 = Date()
        let times = TransactionTimes(fetchStart: t0, requestStart: t0, requestEnd: t0.addingTimeInterval(0.001),
                                     responseStart: t0.addingTimeInterval(0.02), responseEnd: t0.addingTimeInterval(0.03))
        #expect(times.phases.map(\.kind) == [.send, .wait, .download])
    }

    @Test func namesForTLSVersionsAndCiphers() {
        #expect(TimelineBuilder.tlsVersionName(0x0304) == "TLS 1.3")
        #expect(TimelineBuilder.cipherSuiteName(0x1301) == "TLS_AES_128_GCM_SHA256")
        #expect(TimelineBuilder.cipherSuiteName(0x0001) == "0x0001")
    }

    @Test func liveRequestAndRedirectChain() async throws {
        let server = try TestServer { req in
            req.path == "/start" ? .init(status: 301, headers: ["Location": "/end"]) : .init(status: 200, body: Data("ok".utf8))
        }
        let port = try await server.start()
        defer { server.stop() }
        let r = try await HTTPExecutor().execute(PreparedRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(port)/start")!))
        let timeline = try #require(r.timeline)
        #expect(timeline.hops.count == 2)
        #expect(timeline.redirectCount == 1)
        #expect(timeline.hops[0].statusCode == 301)
        #expect(timeline.hops[0].location == "/end")
        #expect(timeline.hops[1].statusCode == 200)
        #expect(timeline.hops[1].httpVersion == "HTTP/1.1")
        #expect(timeline.hops[1].phase(.wait) != nil)
        #expect(timeline.hops[0].remoteAddress == "127.0.0.1")
        #expect(r.protocolName == "http/1.1")
    }
}

@Suite("Server-Sent Events")
struct SSETests {
    @Test func parsesFieldsCommentsAndLineEndings() {
        var p = SSEParser()
        let stream = "\u{FEFF}: hello\r\ndata: one\r\n\r\nevent: tick\ndata: two\ndata: lines\nid: 7\nretry: 3000\n\ndata:no-space\r\rdata\n\n"
        let events = p.feed(Data(stream.utf8))
        #expect(events.map(\.data) == ["one", "two\nlines", "no-space", ""])
        #expect(events[1].event == "tick")
        #expect(events[1].lastEventID == "7")
        #expect(events[1].retry == 3000)
        #expect(events[0].event == "message")
        #expect(p.comments == 1)
    }

    @Test func chunksSplitAnywhereAndIncompleteEventIsDropped() {
        var p = SSEParser()
        var out: [SSEEvent] = []
        for chunk in ["da", "ta: a", "b\r", "\n", "\r\n", "data: partial"] { out += p.feed(Data(chunk.utf8)) }
        #expect(out.map(\.data) == ["ab"])
        #expect(p.finish().isEmpty)
        #expect(SSEParser.isEventStream(contentType: "text/event-stream; charset=utf-8"))
        #expect(!SSEParser.isEventStream(contentType: "text/plain"))
    }

    @Test func streamsEventsFromALocalServer() async throws {
        let chunks = ["data: one\n\n", "event: tick\ndata: two\nid: 7\n\n", ": keep-alive\n", "data: three\n\n"].map { Data($0.utf8) }
        let server = try TestServer { _ in .init(status: 200, headers: ["Content-Type": "text/event-stream"], chunks: chunks) }
        let port = try await server.start()
        defer { server.stop() }
        let seen = Box<[String]>([])
        let sink = StreamSink { e in seen.mutate { $0.append(e.data) } }
        let r = try await HTTPExecutor().execute(PreparedRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(port)/events")!), stream: sink)
        #expect(r.isEventStream)
        #expect(r.events?.map(\.data) == ["one", "two", "three"])
        #expect(seen.value == ["one", "two", "three"])
        #expect(r.bodyText.contains(": keep-alive"))
    }

    @Test func stopKeepsWhatArrived() async throws {
        let chunks = (0..<40).map { Data("data: \($0)\n\n".utf8) }
        let server = try TestServer { _ in .init(status: 200, headers: ["Content-Type": "text/event-stream"], chunks: chunks, chunkInterval: 0.05) }
        let port = try await server.start()
        defer { server.stop() }
        let control = StreamControl()
        let sink = StreamSink(control: control) { e in if e.data == "2" { control.stop() } }
        let r = try await HTTPExecutor().execute(PreparedRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(port)/events")!), stream: sink)
        #expect(r.streamStopped)
        #expect((r.events?.count ?? 0) >= 3)
        #expect((r.events?.count ?? 99) < 40)
    }
}

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T { lock.withLock { _value } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&_value) } }
}

/// WebSocket echo server on 127.0.0.1 (Network.framework): greets every client with
/// `welcome`, answers each text message with `echo:<text>`; `bye` makes it close the socket.
final class WebSocketTestServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ws-test-server")

    init() throws {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            conn.start(queue: queue)
            send("welcome", on: conn)
            receive(conn)
        }
        let flag = Box(false)
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if !flag.value { flag.mutate { $0 = true }; c.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let e):
                    if !flag.value { flag.mutate { $0 = true }; c.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func send(_ text: String, on conn: NWConnection) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        conn.send(content: Data(text.utf8), contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .close { conn.cancel(); return }
            if let data, meta?.opcode == .text {
                let text = String(decoding: data, as: UTF8.self)
                if text == "bye" {
                    let close = NWProtocolWebSocket.Metadata(opcode: .close)
                    close.closeCode = .protocolCode(.normalClosure)
                    let ctx = NWConnection.ContentContext(identifier: "close", metadata: [close])
                    conn.send(content: Data("see you".utf8), contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
                    return
                }
                send("echo:" + text, on: conn)
            } else if let data, meta?.opcode == .binary {
                // Binary frames come back reversed, as binary.
                let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
                let ctx = NWConnection.ContentContext(identifier: "binary", metadata: [meta])
                conn.send(content: Data(data.reversed()), contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
            }
            receive(conn)
        }
    }
}

@Suite("WebSocket requests", .serialized)
struct WebSocketTests {
    @Test func parsesJetBrainsMessageScript() {
        let steps = WebSocketScript.parse("""
        ===
        { "message": "Hello" }
        === wait-for-server
        === wait-for-server
        second
        line two
        ===
        third
        """)
        #expect(steps == [.send(#"{ "message": "Hello" }"#), .waitForServer, .waitForServer, .send("second\nline two"), .send("third")])
        #expect(WebSocketScript.parse("").isEmpty)
    }

    @Test func runsScriptWithWaitForServer() async throws {
        let server = try WebSocketTestServer()
        let port = try await server.start()
        defer { server.stop() }
        let file = HTTPFileParser().parse("""
        WEBSOCKET ws://127.0.0.1:{{port}}/ws
        Content-Type: application/json

        ===
        first
        === wait-for-server
        === wait-for-server
        {"n": {{n}}}
        """)
        #expect(file.requests.first?.method == "WEBSOCKET")
        let context = RunContext(file: file, environment: ["port": String(port), "n": "2"], settings: .init(timeout: 5))
        let results = await RequestRunner(globals: GlobalVariableStore()).runAll(context: context)
        let log = try #require(results.first?.webSocket)
        #expect(log.error == nil)
        let traffic = log.messages.filter { $0.direction == .sent || $0.direction == .received }.map { "\($0.direction == .sent ? ">" : "<")\($0.text)" }
        // The greeting races with the first message; the rest is ordered by wait-for-server.
        #expect(traffic.contains("<welcome"))
        #expect(traffic.filter { $0 != "<welcome" } == [">first", "<echo:first", #">{"n": 2}"#, #"<echo:{"n": 2}"#])
        #expect(results.first?.isSuccess == true)
        #expect(results.first?.prepared?.url.absoluteString == "ws://127.0.0.1:\(port)/ws")
    }

    @Test func binaryFramesAndResponseHandlers() async throws {
        let server = try WebSocketTestServer()
        let port = try await server.start()
        defer { server.stop() }
        let dir = try scratch("ws-binary")
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x00, 0xFF, 0x10]).write(to: dir.appendingPathComponent("frame.bin"))
        let file = HTTPFileParser().parse("""
        WEBSOCKET ws://127.0.0.1:{{port}}/ws

        === binary
        AQID
        === wait-for-server
        === binary
        < ./frame.bin
        === wait-for-server
        {"tea": "sencha"}
        === wait-for-server

        > {%
          client.test("connected", () => client.assert(response.status === 101, "status " + response.status));
          const binary = response.messages.filter((m) => m.binary && m.type === "received").map((m) => m.base64);
          client.test("binary echo", () => client.assert(binary.join(",") === "AwIB,EP8A", binary.join(",")));
          client.test("json reply", () => client.assert(response.body.includes('echo:{"tea": "sencha"}'), JSON.stringify(response.body)));
          client.global.set("frames", response.messages.length);
        %}
        """)
        #expect(WebSocketScript.parse("=== binary\nAQID\n===\ntext").prefix(2) == [.sendBinary(Data([1, 2, 3])), .send("text")])
        var context = RunContext(file: file, baseDirectory: dir, environment: ["port": String(port)], settings: .init(timeout: 5))
        context.keepWebSocketsOpen = false
        let globals = GlobalVariableStore()
        let results = await RequestRunner(globals: globals).run(file.requests[0], context: context)
        let r = try #require(results.first)
        #expect(r.webSocket?.error == nil)
        #expect(r.tests.map(\.name) == ["connected", "binary echo", "json reply"])
        let messages = r.tests.compactMap(\.message)
        #expect(r.failedTests == 0, "\(messages)")
        #expect(r.isSuccess)
        let frames = globals.get("frames")?.stringValue ?? ""
        let frameCount = Double(frames) ?? 0 // 3 sent, 3 replies (+ the greeting)
        #expect(frameCount >= 6, "\(frames)")
        #expect(r.webSocket?.messages.contains { $0.isBinary && $0.text.hasPrefix("3 bytes · base64") } == true)
    }

    @Test func interactiveSendAndServerClose() async throws {
        let server = try WebSocketTestServer()
        let port = try await server.start()
        defer { server.stop() }
        let control = StreamControl()
        let log = await WebSocketClient.run(url: URL(string: "ws://127.0.0.1:\(port)/")!, headers: [], steps: [], control: control,
                                            timeout: 5, keepOpen: true) { m in
            if m.text == "welcome" { control.send("ping") }
            if m.text == "echo:ping" { control.send("bye") }
        }
        #expect(log.messages.contains { $0.direction == .received && $0.text == "echo:ping" })
        #expect(log.closeCode == 1000)
        #expect(log.sentCount == 2)
    }

    @Test func stopClosesAnInteractiveSocket() async throws {
        let server = try WebSocketTestServer()
        let port = try await server.start()
        defer { server.stop() }
        let control = StreamControl()
        let log = await WebSocketClient.run(url: URL(string: "ws://127.0.0.1:\(port)/")!, headers: [], steps: [.send("hi")], control: control,
                                            timeout: 5, keepOpen: true) { m in
            if m.text == "echo:hi" { control.stop() }
        }
        #expect(log.stoppedByUser)
        #expect(log.receivedCount == 2)
    }

    @Test func failedHandshakeIsReported() async throws {
        let http = try TestServer { _ in .init(status: 404) }
        let port = try await http.start()
        defer { http.stop() }
        let log = await WebSocketClient.run(url: URL(string: "ws://127.0.0.1:\(port)/")!, headers: [], steps: [], control: StreamControl(),
                                            timeout: 5, keepOpen: false)
        #expect(log.error != nil)
    }
}

@Suite("Code export")
struct CodeExportTests {
    let request = PreparedRequest(
        method: "POST", url: URL(string: "https://api.teapot.example/orders?x=1")!,
        headers: [HTTPHeader(name: "Content-Type", value: "application/json"), HTTPHeader(name: "Authorization", value: "Bearer s3cr3t-token")],
        body: Data(#"{"tea": "sencha", "note": "say \"hi\"\n$5"}"#.utf8)
    )

    @Test func secretsAreMaskedByDefault() {
        for language in CodeLanguage.allCases {
            let masked = CodeExporter.generate(request, language: language, redactor: Redactor(secrets: ["sencha"]))
            #expect(!masked.contains("s3cr3t-token"), "\(language)")
            #expect(!masked.contains("sencha"), "\(language)")
            #expect(masked.contains(Redactor.mask), "\(language)")
            let full = CodeExporter.generate(request, language: language, redactor: Redactor(secrets: ["sencha"]), includeSecrets: true)
            #expect(full.contains("s3cr3t-token"), "\(language)")
        }
    }

    @Test func swiftAndPython() {
        let swift = CodeExporter.generate(request, language: .swift, includeSecrets: true)
        #expect(swift.contains(#"var request = URLRequest(url: URL(string: "https://api.teapot.example/orders?x=1")!)"#))
        #expect(swift.contains(#"request.httpMethod = "POST""#))
        #expect(swift.contains(#"request.setValue("application/json", forHTTPHeaderField: "Content-Type")"#))
        #expect(swift.contains(#"Data("{\"tea\": \"sencha\", \"note\": \"say \\\"hi\\\"\\n$5\"}".utf8)"#))
        let py = CodeExporter.generate(request, language: .python, includeSecrets: true)
        #expect(py.contains(#"response = requests.request("POST", url, headers=headers, data=data.encode("utf-8"))"#))
        #expect(py.contains(#"    "Authorization": "Bearer s3cr3t-token","#))
    }

    @Test func javascriptKotlinGo() {
        let js = CodeExporter.generate(request, language: .javascript, includeSecrets: true)
        #expect(js.contains(#"const response = await fetch("https://api.teapot.example/orders?x=1", {"#))
        #expect(js.contains(#"  method: "POST","#))
        let kt = CodeExporter.generate(request, language: .kotlin, includeSecrets: true)
        #expect(kt.contains(#".method("POST", body)"#))
        #expect(kt.contains(#"\$5"#)) // `$` escaped in Kotlin strings
        #expect(kt.contains(#".toRequestBody("application/json".toMediaTypeOrNull())"#))
        let go = CodeExporter.generate(request, language: .go, includeSecrets: true)
        #expect(go.contains(#"req, err := http.NewRequest("POST", "https://api.teapot.example/orders?x=1", strings.NewReader("#))
        #expect(go.contains(#"req.Header.Add("Authorization", "Bearer s3cr3t-token")"#))
        #expect(go.contains("\"strings\""))
    }

    @Test func getWithoutBodyAndNoRedirect() {
        var get = PreparedRequest(method: "GET", url: URL(string: "http://localhost:8080/tea")!)
        get.followRedirects = false
        #expect(CodeExporter.generate(get, language: .python).contains("allow_redirects=False"))
        #expect(CodeExporter.generate(get, language: .javascript).contains(#"redirect: "manual""#))
        #expect(CodeExporter.generate(get, language: .go).contains("http.ErrUseLastResponse"))
        #expect(CodeExporter.generate(get, language: .kotlin).contains(#".method("GET", null)"#))
        #expect(!CodeExporter.generate(get, language: .go).contains("strings"))
    }
}

/// `samples/essentials.http` against the in-process demo server (cookies, SSE, WebSocket).
@Suite("Essentials sample against the demo server", .serialized)
struct EssentialsSampleTests {
    @Test func sampleFileRuns() async throws {
        let server = try GraphQLDemoServer.teaShop(samples: GraphQLSamples.directory)
        let port = try await server.start()
        defer { server.stop() }
        let samples = GraphQLSamples.directory.deletingLastPathComponent()
        let text = try String(contentsOf: samples.appendingPathComponent("essentials.http"), encoding: .utf8)
            .replacingOccurrences(of: "127.0.0.1:4000", with: "127.0.0.1:\(port)")
        let file = HTTPFileParser().parse(text)
        #expect(file.diagnostics.isEmpty)
        let jar = CookieJar()
        var context = RunContext(file: file, baseDirectory: samples, settings: ExecutionSettings(timeout: 10))
        context.cookieJar = jar
        let results = await RequestRunner(globals: GlobalVariableStore()).runAll(context: context)
        #expect(results.count == 8)
        for r in results { #expect(r.isSuccess, "\(r.requestName): \(r.error ?? "") \(r.webSocket?.error ?? "")") }
        #expect(results.flatMap(\.tests).count == 4)
        #expect(results.flatMap(\.tests).allSatisfy { $0.passed })
        // Manual header overrides the jar's session cookie.
        #expect(results[2].response?.bodyText.contains("session=manual-override") == true)
        #expect(results[2].response?.bodyText.contains("sencha-7f3a") == false)
        // Redirect: two hops in the timeline, the hop cookie stored.
        #expect(results[3].response?.timeline?.hops.map(\.statusCode) == [302, 200])
        #expect(Set(jar.all().map(\.name)) == ["session", "theme", "visited"])
        #expect(results[5].response?.events?.count == 6)
        #expect(results[5].response?.events?.first?.event == "brew")
        let ws = try #require(results[6].webSocket)
        #expect(ws.messages.filter { $0.direction == .received }.count == 3)
        #expect(ws.messages.contains { $0.text.contains(#""echo":"{ \"tea\": \"gyokuro\", \"grams\": 4 }""#) })
        // Binary frame echoed and checked by the response handler.
        let binary = try #require(results[7].webSocket)
        #expect(binary.messages.contains { $0.direction == .received && $0.isBinary })
        #expect(results[7].tests.map(\.name) == ["Binary frame echoed", "Text echo"])
        for t in results[7].tests where !t.passed { Issue.record("\(t.name): \(t.message ?? "")") }
    }
}
