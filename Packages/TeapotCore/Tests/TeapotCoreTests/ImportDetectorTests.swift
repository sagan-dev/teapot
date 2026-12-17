import Foundation
import Testing
@testable import TeapotCore

@Suite("Import detection (paste anywhere)")
struct ImportDetectorTests {
    @Test func curlCommands() {
        let one = ImportDetector.detect(text: "curl -X POST https://api.kettle.example/kettles -d '{\"name\":\"K1\"}'")
        #expect(one.kind == .curl(commands: 1))
        let two = ImportDetector.detect(text: "curl 'https://a.example/1' -H 'Accept: */*'\ncurl 'https://a.example/2'")
        #expect(two.kind == .curl(commands: 2))
        #expect(two.summary == "Detected: 2 cURL commands")
        let cmd = ImportDetector.detect(text: "curl ^\"https://a.example/x^\" ^\n  -H ^\"Accept: */*^\"")
        #expect(cmd.kind == .curl(commands: 1))
    }

    @Test func curlWithAPromptOrInsideAMarkdownBlock() {
        let prompt = ImportDetector.detect(text: "$ curl https://api.kettle.example/kettles")
        #expect(prompt.kind == .curl(commands: 1))
        #expect(prompt.text == "curl https://api.kettle.example/kettles")
        let md = ImportDetector.detect(text: "Try this:\n\n```bash\n$ curl -H 'Accept: application/json' https://api.kettle.example/kettles\n```\n")
        #expect(md.kind == .curl(commands: 1))
        #expect(md.text == "curl -H 'Accept: application/json' https://api.kettle.example/kettles")
    }

    @Test func postmanKinds() {
        let collection = #"{"info": {"name": "Kettle", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"}, "item": [{"name": "f", "item": [{"name": "a", "request": {"url": "https://x"}}, {"name": "b", "request": {"url": "https://y"}}]}, {"name": "c", "request": {"url": "https://z"}}]}"#
        let c = ImportDetector.detect(text: collection)
        #expect(c.kind == .postmanCollection(version: "v2.1", requests: 3))
        #expect(c.summary == "Detected: Postman collection v2.1 – 3 requests")
        let env = ImportDetector.detect(text: #"{"name": "dev", "values": [{"key": "baseUrl", "value": "https://x"}], "_postman_variable_scope": "environment"}"#)
        #expect(env.kind == .postmanEnvironment(name: "dev", variables: 1))
        let globals = ImportDetector.detect(text: #"{"values": [], "_postman_variable_scope": "globals"}"#)
        #expect(globals.kind == .postmanGlobals(variables: 0))
    }

    @Test func har() {
        let h = ImportDetector.detect(text: #"{"log": {"version": "1.2", "entries": [{"request": {}}, {"request": {}}]}}"#)
        #expect(h.kind == .har(entries: 2))
    }

    @Test func openAPIAndSwagger() {
        let yaml = "openapi: 3.1.0\ninfo:\n  title: Kettle Fleet\n  version: '1'\npaths:\n  /kettles:\n    get:\n      responses:\n        '200':\n          description: ok\n"
        #expect(ImportDetector.detect(text: yaml).kind == .openAPI(title: "Kettle Fleet", version: "1", openAPIVersion: "3.1.0", operations: 1, swagger2: false))
        let swagger = #"{"swagger": "2.0", "info": {"title": "Old", "version": "2"}, "paths": {"/a": {"get": {"responses": {"200": {"description": "ok"}}}}}}"#
        let s = ImportDetector.detect(text: swagger)
        #expect(s.kind == .openAPI(title: "Old", version: "2", openAPIVersion: "2.0", operations: 1, swagger2: true))
        #expect(s.summary.contains("Swagger 2.0"))
    }

    @Test func urls() {
        #expect(ImportDetector.detect(text: "https://api.kettle.example/v3/openapi.json").kind == .specURL(URL(string: "https://api.kettle.example/v3/openapi.json")!))
        #expect(ImportDetector.detect(text: "https://docs.kettle.example/swagger-ui/").kind == .specURL(URL(string: "https://docs.kettle.example/swagger-ui/")!))
        #expect(ImportDetector.detect(text: " https://api.kettle.example/kettles?limit=5 \n").kind == .url(URL(string: "https://api.kettle.example/kettles?limit=5")!))
    }

    @Test func filesAndPaths() {
        #expect(ImportDetector.detect(text: "file:///tmp/kettle.har").kind == .file(URL(fileURLWithPath: "/tmp/kettle.har")))
        #expect(ImportDetector.detect(text: "/tmp/Kettle Fleet.postman_collection.json").kind == .file(URL(fileURLWithPath: "/tmp/Kettle Fleet.postman_collection.json")))
    }

    @Test func httpText() {
        let t = "### Kettles\nGET {{baseUrl}}/kettles\nAccept: application/json\n\n### Boil\nPOST {{baseUrl}}/kettles/1/boil\n"
        #expect(ImportDetector.detect(text: t).kind == .httpFile(requests: 2))
        #expect(ImportDetector.detect(text: "# comment\nGET https://api.kettle.example/kettles").kind == .httpFile(requests: 1))
    }

    @Test func ambiguousInputIsUnknownWithAnExplanation() {
        let json = ImportDetector.detect(text: #"{"name": "Kettle", "temperature": 98}"#)
        #expect(json.kind == .unknown)
        #expect(json.summary.hasPrefix("JSON, but not"))
        #expect(json.summary.contains("Supported:"))
        let yaml = ImportDetector.detect(text: "name: Kettle\nopenapi_like: false\nitems:\n  - one\n")
        #expect(yaml.kind == .unknown)
        #expect(ImportDetector.detect(text: "GET is a word in this sentence").kind == .unknown)
        #expect(ImportDetector.detect(text: "   ").kind == .unknown)
        #expect(ImportDetector.detect(text: "{ not json").kind == .unknown)
    }
}
