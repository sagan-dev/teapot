import Foundation
import Testing
@testable import TeapotCore

/// Swagger 2.0 → OpenAPI 3.0, checked by round-tripping through the existing loader.
@Suite("Swagger 2.0 converter")
struct Swagger2Tests {
    // MARK: helpers
    static var fixtureURL: URL {
        Bundle.module.url(forResource: "Fixtures", withExtension: nil)!.appendingPathComponent("swagger/kettle-store.swagger.json")
    }
    static func text() throws -> String { try String(contentsOf: fixtureURL, encoding: .utf8) }

    /// Converted JSON text, parsed again by `OpenAPIParser` as a plain 3.0 document.
    static func roundTrip() throws -> OpenAPIDocument {
        let (json, _) = try Swagger2Converter.convert(text: try text(), sourceURL: URL(string: "https://store.kettle.example/v2/swagger.json"))
        #expect(OpenAPIParser.kind(of: json) == .openAPI3)
        return try OpenAPIParser().parse(text: json)
    }

    @Test func serversFromHostBasePathAndSchemes() throws {
        let doc = try Self.roundTrip()
        #expect(doc.openAPIVersion == "3.0.3")
        #expect(!doc.convertedFromSwagger2) // the converted text is plain 3.0
        #expect(doc.servers.map(\.url) == ["https://store.kettle.example/v2", "http://store.kettle.example/v2"])
        #expect(doc.title == "Kettle Store" && doc.version == "1.0.7")
        #expect(doc.tags.map(\.name) == ["kettle", "store", "user"])
    }

    @Test func serversWithoutHostOrSchemes() throws {
        let noHost = Swagger2Converter.convert(try SpecValue.parse(#"{"swagger":"2.0","info":{"title":"t","version":"1"},"basePath":"/api","paths":{}}"#))
        #expect(noHost.document["servers"] == .array([.object([SpecMember("url", .string("/api"))])]))
        let fromSource = Swagger2Converter.convert(try SpecValue.parse(#"{"swagger":"2.0","info":{"title":"t","version":"1"},"host":"a.example","paths":{}}"#),
                                                   sourceURL: URL(string: "http://a.example/swagger.json"))
        #expect(fromSource.document["servers"]?.array?.first?["url"] == .string("http://a.example"))
    }

    @Test func everyOperationSurvives() throws {
        let doc = try Self.roundTrip()
        #expect(doc.operations.compactMap(\.operationId).sorted() == ["addKettle", "deleteKettle", "findKettlesByStatus", "getKettleById",
                                                       "loginUser", "placeOrder", "updateKettle", "updateKettleWithForm", "uploadFile"].sorted())
        #expect(doc.op("loginUser")?.deprecated == true)
    }

    @Test func bodyParameterBecomesRequestBodyPerConsumes() throws {
        let doc = try Self.roundTrip()
        let add = try #require(doc.op("addKettle"))
        #expect(add.parameters.isEmpty)
        let body = try #require(add.requestBody)
        #expect(body.required)
        #expect(body.content.map(\.contentType) == ["application/json"])
        #expect(body.content[0].schema?.refName == "Kettle")
        let update = try #require(doc.op("updateKettle"))
        #expect(update.requestBody?.content.map(\.contentType) == ["application/json", "application/xml"])
    }

    @Test func formDataBecomesUrlencodedOrMultipart() throws {
        let doc = try Self.roundTrip()
        let form = try #require(doc.op("updateKettleWithForm")?.requestBody)
        #expect(form.content.map(\.contentType) == ["application/x-www-form-urlencoded"])
        #expect(form.content[0].schema?.properties.map(\.name) == ["name", "status"])
        #expect(form.content[0].schema?.required == ["status"])
        let upload = try #require(doc.op("uploadFile"))
        #expect(upload.requestBody?.content.map(\.contentType) == ["multipart/form-data"])
        let file = upload.requestBody?.content[0].schema?.properties.first { $0.name == "file" }?.schema
        #expect(file?.types == ["string"] && file?.format == "binary")
        // The $ref'd path parameter stays.
        #expect(upload.parameters.map(\.name) == ["kettleId"])
        #expect(upload.parameters[0].location == .path && upload.parameters[0].required)
    }

    @Test func parametersCollectionFormatsAndPathLevelRefs() throws {
        let doc = try Self.roundTrip()
        let find = try #require(doc.op("findKettlesByStatus"))
        let status = try #require(find.parameters.first)
        #expect(status.style == .form && status.explode)
        #expect(status.schema?.types == ["array"])
        #expect(status.schema?.items?.enumValues?.count == 3)
        let login = try #require(doc.op("loginUser"))
        #expect(login.parameters.first { $0.name == "fields" }?.style == .pipeDelimited)
        #expect(login.parameters.first { $0.name == "password" }?.schema?.format == "password")
        let get = try #require(doc.op("getKettleById"))
        #expect(get.parameters.map(\.name) == ["kettleId"])
        #expect(get.parameters[0].schema?.types == ["integer"])
        #expect(doc.op("deleteKettle")?.parameters.map(\.id).sorted() == ["header.api_key", "path.kettleId"])
    }

    @Test func responsesProducesExamplesAndHeaders() throws {
        let doc = try Self.roundTrip()
        let find = try #require(doc.op("findKettlesByStatus"))
        let ok = try #require(find.responses.first { $0.status == "200" })
        #expect(ok.content.map(\.contentType) == ["application/json", "application/xml"])
        #expect(ok.content[0].schema?.items?.refName == "Kettle")
        #expect(ok.content[0].example?.array?.count == 1)
        let get = try #require(doc.op("getKettleById"))
        #expect(get.responses.first { $0.status == "200" }?.headers == ["X-Rate-Limit"])
        // A response $ref → components.responses.
        #expect(get.responses.first { $0.status == "404" }?.description == "Kettle not found")
        // Upload overrides produces.
        #expect(doc.op("uploadFile")?.responses.first?.content.map(\.contentType) == ["application/json"])
    }

    @Test func definitionsBecomeComponentSchemas() throws {
        let (json, _) = try Swagger2Converter.convert(text: try Self.text())
        let root = try SpecValue.parse(json)
        #expect(root["components"]?["schemas"]?.members?.map(\.key) == ["Order", "Category", "Kettle", "Tag", "ApiResponse"])
        #expect(root["definitions"] == nil)
        #expect(!json.contains("#/definitions/"))
        let doc = try Self.roundTrip()
        let kettle = try #require(doc.op("addKettle")?.requestBody?.content.first?.schema)
        #expect(kettle.required == ["name"])
        #expect(kettle.discriminator?.propertyName == "kind")
        #expect(kettle.properties.first { $0.name == "category" }?.schema.refName == "Category")
        let order = try #require(doc.op("placeOrder")?.requestBody?.content.first?.schema)
        #expect(order.properties.first { $0.name == "note" }?.schema.nullable == true)
    }

    @Test func securityDefinitionsBecomeSecuritySchemes() throws {
        let doc = try Self.roundTrip()
        let byName = Dictionary(uniqueKeysWithValues: doc.securitySchemes.map { ($0.name, $0.kind) })
        #expect(byName["api_key"] == .apiKey(name: "api_key", location: .header))
        #expect(byName["basic"] == .http(scheme: "basic", bearerFormat: nil))
        guard case .oauth2(let implicit)? = byName["kettlestore_auth"], case .oauth2(let app)? = byName["service"] else {
            Issue.record("oauth2 schemes missing"); return
        }
        #expect(implicit.first?.kind == "implicit")
        #expect(implicit.first?.authorizationURL == "https://auth.kettle.example/oauth/authorize")
        #expect(implicit.first?.scopes.count == 2)
        #expect(app.first?.kind == "clientCredentials" && app.first?.tokenURL == "https://auth.kettle.example/oauth/token")
        #expect(doc.op("addKettle")?.security?.first?.entries.first?.name == "kettlestore_auth")
    }

    @Test func theLoaderConvertsTransparentlyAndFlagsIt() throws {
        let doc = try OpenAPIParser().parse(fileAt: Self.fixtureURL)
        #expect(doc.convertedFromSwagger2)
        #expect(doc.operations.count == 9)
        #expect(doc.op("getKettleById")?.parameters.first?.name == "kettleId")
        // Same result as the explicit round trip.
        #expect(try Self.roundTrip().operations.map(\.id) == doc.operations.map(\.id))
        #expect(SpecDiscovery.kind(ofFileNamed: "kettle-store.swagger.json") == .swagger2)
    }

    @Test func requestsCanBeGeneratedFromAConvertedOperation() throws {
        let doc = try OpenAPIParser().parse(fileAt: Self.fixtureURL)
        let op = try #require(doc.op("getKettleById"))
        let gen = OperationRequestGenerator(document: doc, operation: op)
        var state = gen.initialState()
        state.values["path.kettleId"] = "7"
        let text = gen.generate(state, baseURL: "https://store.kettle.example/v2").httpText(title: nil, name: nil)
        #expect(text.contains("GET https://store.kettle.example/v2/kettle/7"))
    }
}

extension OpenAPIDocument {
    /// By `operationId` (the model's `operation(id:)` takes `METHOD /path`).
    func op(_ operationId: String) -> OpenAPIOperation? { operations.first { $0.operationId == operationId } }
}
