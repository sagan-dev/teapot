import Foundation
import Testing
@testable import TeapotCore

/// The sample specs in `samples/` (also bundled with the app).
enum SampleSpecs {
    static let samples = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples")
    static var teaShopURL: URL { samples.appendingPathComponent("teashop.openapi.yaml") }
    static var kettleURL: URL { samples.appendingPathComponent("kettle.openapi.json") }

    static func teaShop() throws -> OpenAPIDocument { try OpenAPIParser().parse(fileAt: teaShopURL) }
    static func kettle() throws -> OpenAPIDocument { try OpenAPIParser().parse(fileAt: kettleURL) }
}

@Suite("Spec values (ordered JSON / YAML)")
struct SpecValueTests {
    @Test func jsonKeepsKeyOrderAndNumberKinds() throws {
        let v = try SpecValue.parseJSON(#"{"z": 1, "a": 2.5, "m": [true, null, "xé\n"], "big": 1e3}"#)
        #expect(v.members?.map(\.key) == ["z", "a", "m", "big"])
        #expect(v["z"] == .int(1))
        #expect(v["a"] == .double(2.5))
        #expect(v["m"] == .array([.bool(true), .null, .string("xé\n")]))
        #expect(v["big"]?.typeName == "integer")
        #expect(v.json(pretty: false) == #"{"z":1,"a":2.5,"m":[true,null,"xé\n"],"big":1000}"#)
    }

    @Test func jsonErrorsHaveLines() {
        #expect(throws: SpecParseError.self) { try SpecValue.parseJSON("{\n \"a\": 1,\n}") }
        do { _ = try SpecValue.parseJSON("{\n\"a\": tru }") } catch let e as SpecParseError { #expect(e.line == 2) } catch {}
    }

    @Test func yamlUsesTheCoreSchema() throws {
        let v = try SpecValue.parseYAML("""
        a: yes
        b: true
        c: 012
        d: 1.5
        e: ~
        f: '42'
        g: 0x1F
        h: 2026-12-16
        list: [1, two]
        """)
        #expect(v["a"] == .string("yes"))
        #expect(v["b"] == .bool(true))
        #expect(v["c"] == .int(12))
        #expect(v["d"] == .double(1.5))
        #expect(v["e"] == .null)
        #expect(v["f"] == .string("42"))
        #expect(v["g"] == .int(31))
        #expect(v["h"] == .string("2026-12-16"))
        #expect(v["list"] == .array([.int(1), .string("two")]))
        #expect(v.members?.map(\.key) == ["a", "b", "c", "d", "e", "f", "g", "h", "list"])
    }

    @Test func jsonPointer() throws {
        let v = try SpecValue.parseJSON(#"{"paths": {"/a/{id}": {"get": 1}}, "list": [10, 20]}"#)
        #expect(v.pointer("#/paths/~1a~1%7Bid%7D/get") == .int(1))
        #expect(v.pointer("/list/1") == .int(20))
        #expect(v.pointer("/missing") == nil)
    }
}

@Suite("OpenAPI parser")
struct OpenAPIParserTests {
    @Test func teaShopBasics() throws {
        let doc = try SampleSpecs.teaShop()
        #expect(doc.openAPIVersion == "3.1.0")
        #expect(doc.isVersion31)
        #expect(doc.title == "Tea Shop API")
        #expect(doc.operations.count == 12)
        #expect(doc.warnings.isEmpty)
        #expect(doc.tags.map(\.name) == ["teas", "orders", "brewing"])
        #expect(doc.operationsByTag.map(\.tag) == ["teas", "orders", "brewing"])
        #expect(doc.operationsByTag[0].operations.count == 5)
    }

    @Test func serversWithVariables() throws {
        let doc = try SampleSpecs.teaShop()
        let prod = doc.servers[0]
        #expect(prod.variables.map(\.name) == ["region", "basePath"])
        #expect(prod.variables[0].enumValues == ["eu", "us", "ap"])
        #expect(prod.resolvedURL() == "https://eu.teashop.example/v1")
        #expect(prod.resolvedURL(["region": "ap"]) == "https://ap.teashop.example/v1")
        #expect(doc.servers[1].resolvedURL() == "http://localhost:8418/v1")
    }

    @Test func parametersFromRefsAndPathLevel() throws {
        let doc = try SampleSpecs.teaShop()
        let list = try #require(doc.operation(id: "GET /teas"))
        #expect(list.parameters.map(\.name) == ["category", "tags", "filter", "limit", "cursor"])
        let limit = try #require(list.parameters.first { $0.name == "limit" })
        #expect(limit.schema?.defaultValue == .int(20))
        #expect(limit.schema?.minimum == 1)
        #expect(limit.style == .form && limit.explode)
        let filter = try #require(list.parameters.first { $0.name == "filter" })
        #expect(filter.style == .deepObject)
        #expect(list.security == [])

        let get = try #require(doc.operation(id: "GET /teas/{teaId}"))
        let teaId = try #require(get.parameters.first)
        #expect(teaId.location == .path && teaId.required && teaId.schema?.format == "uuid")
        #expect(teaId.style == .simple && !teaId.explode)
        #expect(get.security == nil)

        let kettle = try #require(doc.operation(id: "GET /kettles/{kettleId}/state"))
        #expect(kettle.parameters.map(\.location) == [.path, .header, .cookie])
        #expect(kettle.parameters[0].style == .label)
    }

    @Test func enumsWithDescriptions() throws {
        let doc = try SampleSpecs.teaShop()
        let category = try #require(doc.operation(id: "GET /teas")?.parameters.first?.schema)
        #expect(category.refName == "Category")
        #expect(category.enumValues?.count == 6)
        #expect(category.enumDescription(at: 1) == "Fully oxidised, malty")
        #expect(OperationRequestGenerator.fieldKind(category) == .enumeration)
    }

    @Test func allOfIsMerged() throws {
        let doc = try SampleSpecs.teaShop()
        let newTea = try #require(doc.operation(id: "POST /teas")?.requestBody?.content.first?.schema)
        #expect(newTea.refName == "NewTea")
        #expect(newTea.primaryType == "object")
        #expect(newTea.properties.map(\.name) == ["name", "category", "origin", "pricePerGram", "tags", "inStock"])
        #expect(newTea.required == ["name", "category"])
        #expect(newTea.property("inStock")?.defaultValue == .bool(true))
        #expect(newTea.property("pricePerGram")?.exclusiveMinimum == 0)
        #expect(newTea.property("tags")?.uniqueItems == true)
        let tea = try #require(doc.operation(id: "GET /teas/{teaId}")?.responses.first?.content.first?.schema)
        #expect(tea.required == ["name", "category", "id"])
        #expect(tea.property("id")?.readOnly == true)
        // Examples of the request body.
        let media = try #require(doc.operation(id: "POST /teas")?.requestBody?.content.first)
        #expect(media.examples.first?.name == "sencha")
        #expect(media.examples.first?.value?["origin"] == .string("Japan"))
    }

    @Test func oneOfWithDiscriminatorAndConst() throws {
        let doc = try SampleSpecs.teaShop()
        let order = try #require(doc.operation(id: "POST /orders")?.requestBody?.content.first?.schema)
        let payment = try #require(order.property("payment"))
        #expect(payment.oneOf.count == 2)
        #expect(payment.discriminator?.propertyName == "method")
        #expect(payment.discriminator?.mapping["voucher"] == "VoucherPayment")
        #expect(payment.alternativeLabel(0) == "card")
        #expect(payment.oneOf[1].property("method")?.constValue == .string("voucher"))
        #expect(order.property("notes")?.nullable == true)
        #expect(order.property("notes")?.types == ["string"])
        #expect(order.property("items")?.items?.refName == "OrderItem")
        #expect(order.property("items")?.minItems == 1)
    }

    @Test func externalFileRefAndProblemJSON() throws {
        let doc = try SampleSpecs.teaShop()
        let coffee = try #require(doc.operation(id: "POST /brew/coffee"))
        let teapot = try #require(coffee.response(for: 418))
        #expect(teapot.content.first?.contentType == "application/problem+json")
        let problem = try #require(teapot.content.first?.schema)
        #expect(problem.refName == "Problem")
        #expect(problem.required == ["title", "status"])
        #expect(problem.property("status")?.maximum == 599)
        #expect(coffee.response(for: 200) == nil)
        let create = try #require(doc.operation(id: "POST /teas"))
        #expect(create.response(for: 422)?.content.first?.example?["status"] == .int(422))
    }

    @Test func securitySchemes() throws {
        let doc = try SampleSpecs.teaShop()
        #expect(doc.securitySchemes.map(\.name) == ["bearerAuth", "basicAuth", "apiKey", "oauth", "oidc"])
        #expect(doc.securitySchemes[0].kind == .http(scheme: "bearer", bearerFormat: "JWT"))
        #expect(doc.securitySchemes[2].kind == .apiKey(name: "X-Api-Key", location: .header))
        guard case .oauth2(let flows) = doc.securitySchemes[3].kind else { Issue.record("oauth2"); return }
        #expect(flows.first?.kind == "clientCredentials")
        #expect(flows.first?.scopes.map(\.key) == ["orders:write", "teas:read"])
        #expect(doc.securitySchemes[4].summary == "OpenID Connect")
        #expect(doc.security.map { $0.entries.map(\.name) } == [["bearerAuth"], ["apiKey"]])
        #expect(doc.operation(id: "POST /orders/{orderId}/cancel")?.deprecated == true)
    }

    @Test func openAPI30JSON() throws {
        let doc = try SampleSpecs.kettle()
        #expect(doc.openAPIVersion == "3.0.3")
        #expect(!doc.isVersion31)
        #expect(doc.operations.count == 3)
        #expect(doc.servers[0].resolvedURL() == "http://localhost:8418/api")
        let kettle = try #require(doc.operation(id: "GET /kettles")?.responses.first?.content.first?.schema?.items)
        #expect(kettle.refName == "Kettle")
        #expect(kettle.property("lastSeen")?.nullable == true)
        #expect(kettle.property("status")?.enumDescriptions == ["Idle", "Heating", "Error"])
        let boil = try #require(doc.operation(id: "POST /kettles/{id}/boil"))
        let target = try #require(boil.requestBody?.content.first?.schema?.property("target"))
        #expect(target.exclusiveMaximum == 100 && target.maximum == nil && target.minimum == 40)
        #expect(boil.parameters.first?.style == .matrix)
        #expect(boil.response(for: 418)?.content.first?.schema?.refName == "Problem")
        let status = try #require(doc.operation(id: "GET /kettles")?.parameters.first)
        #expect(status.style == .form && !status.explode)
    }

    @Test func swagger2IsConvertedOnLoad() throws {
        let text = #"{"swagger": "2.0", "info": {"title": "Old", "version": "1"}, "paths": {}}"#
        let doc = try OpenAPIParser().parse(text: text)
        #expect(doc.convertedFromSwagger2)
        #expect(doc.title == "Old" && doc.openAPIVersion == "3.0.3")
        #expect(OpenAPIParser.kind(of: text) == .swagger2)
        #expect(throws: OpenAPIError.notOpenAPI) { try OpenAPIParser().parse(text: "title: nothing") }
        #expect(throws: OpenAPIError.unsupportedVersion("2.1")) { try OpenAPIParser().parse(text: "openapi: '2.1'") }
    }

    @Test func recursiveSchemasAndMissingRefs() throws {
        let doc = try OpenAPIParser().parse(text: """
        openapi: 3.0.0
        info: { title: Tree, version: '1' }
        paths:
          /nodes:
            post:
              requestBody:
                content:
                  application/json:
                    schema: { $ref: '#/components/schemas/Node' }
              responses:
                '200':
                  description: ok
                  content:
                    application/json:
                      schema: { $ref: '#/components/schemas/Missing' }
        components:
          schemas:
            Node:
              type: object
              properties:
                name: { type: string }
                children:
                  type: array
                  items: { $ref: '#/components/schemas/Node' }
        """)
        let node = try #require(doc.operations.first?.requestBody?.content.first?.schema)
        #expect(node.property("children")?.items === node)
        #expect(doc.warnings.contains { $0.contains("Missing") })
        // A recursive schema can still be turned into a request.
        var state = OperationFormState()
        state.values["body.name"] = "root"
        state.arrayCounts["body.children"] = 1
        state.values["body.children[0].name"] = "leaf"
        let gen = OperationRequestGenerator(document: doc, operation: doc.operations[0])
        #expect(gen.bodyValue(in: state)?.json(pretty: false) == #"{"name":"root","children":[{"name":"leaf"}]}"#)
    }

    @Test func refSiblingsIn31() throws {
        let doc = try OpenAPIParser().parse(text: """
        openapi: 3.1.0
        info: { title: T, version: '1' }
        paths:
          /x:
            get:
              parameters:
                - name: q
                  in: query
                  schema: { $ref: '#/components/schemas/Q', description: Overridden }
              responses: {}
        components:
          schemas:
            Q: { type: string, description: Original, maxLength: 3 }
        """)
        let q = try #require(doc.operations.first?.parameters.first?.schema)
        #expect(q.description == "Overridden")
        #expect(q.maxLength == 3)
        #expect(q.refName == "Q")
    }
}

@Suite("Parameter serialization (style / explode)")
struct ParameterSerializationTests {
    let empty = SpecValue.string("")
    let string = SpecValue.string("blue")
    let array = SpecValue.array([.string("blue"), .string("black"), .string("brown")])
    let object = SpecValue.object([SpecMember("R", .int(100)), SpecMember("G", .int(200)), SpecMember("B", .int(150))])

    func path(_ v: SpecValue, _ style: ParameterStyle, _ explode: Bool) -> String {
        ParameterSerializer.path(name: "color", value: v, style: style, explode: explode)
    }

    func query(_ v: SpecValue, _ style: ParameterStyle, _ explode: Bool) -> String {
        ParameterSerializer.query(name: "color", value: v, style: style, explode: explode).joined(separator: "&")
    }

    @Test func matrix() {
        #expect(path(empty, .matrix, false) == ";color")
        #expect(path(string, .matrix, false) == ";color=blue")
        #expect(path(array, .matrix, false) == ";color=blue,black,brown")
        #expect(path(object, .matrix, false) == ";color=R,100,G,200,B,150")
        #expect(path(array, .matrix, true) == ";color=blue;color=black;color=brown")
        #expect(path(object, .matrix, true) == ";R=100;G=200;B=150")
    }

    @Test func label() {
        #expect(path(empty, .label, false) == ".")
        #expect(path(string, .label, false) == ".blue")
        #expect(path(array, .label, false) == ".blue,black,brown")
        #expect(path(object, .label, false) == ".R,100,G,200,B,150")
        #expect(path(array, .label, true) == ".blue.black.brown")
        #expect(path(object, .label, true) == ".R=100.G=200.B=150")
    }

    @Test func simple() {
        #expect(path(string, .simple, false) == "blue")
        #expect(path(array, .simple, false) == "blue,black,brown")
        #expect(path(object, .simple, false) == "R,100,G,200,B,150")
        #expect(path(array, .simple, true) == "blue,black,brown")
        #expect(path(object, .simple, true) == "R=100,G=200,B=150")
        #expect(path(.string("a b/c"), .simple, false) == "a%20b%2Fc")
        #expect(ParameterSerializer.header(value: object, explode: true) == "R=100,G=200,B=150")
        #expect(ParameterSerializer.header(value: array) == "blue,black,brown")
    }

    @Test func form() {
        #expect(query(empty, .form, true) == "color=")
        #expect(query(string, .form, true) == "color=blue")
        #expect(query(array, .form, false) == "color=blue,black,brown")
        #expect(query(array, .form, true) == "color=blue&color=black&color=brown")
        #expect(query(object, .form, false) == "color=R,100,G,200,B,150")
        #expect(query(object, .form, true) == "R=100&G=200&B=150")
        #expect(query(.string("tea & cake"), .form, true) == "color=tea%20%26%20cake")
        #expect(ParameterSerializer.query(name: "r", value: .string("a/b?c"), allowReserved: true) == ["r=a/b?c"])
    }

    @Test func spaceAndPipeDelimited() {
        #expect(query(array, .spaceDelimited, false) == "color=blue%20black%20brown")
        #expect(query(object, .spaceDelimited, false) == "color=R%20100%20G%20200%20B%20150")
        #expect(query(array, .pipeDelimited, false) == "color=blue|black|brown")
        #expect(query(object, .pipeDelimited, false) == "color=R|100|G|200|B|150")
        #expect(query(array, .pipeDelimited, true) == "color=blue&color=black&color=brown")
    }

    @Test func deepObject() {
        #expect(query(object, .deepObject, true) == "color[R]=100&color[G]=200&color[B]=150")
        let nested = SpecValue.object([SpecMember("filter", .object([SpecMember("origin", .string("Sri Lanka"))]))])
        #expect(query(nested, .deepObject, true) == "color[filter][origin]=Sri%20Lanka")
    }

    @Test func cookies() {
        #expect(ParameterSerializer.cookie(name: "s", value: .string("abc")) == ["s=abc"])
        #expect(ParameterSerializer.cookie(name: "s", value: array, explode: false) == ["s=blue,black,brown"])
    }

    @Test func placeholdersAreKept() {
        #expect(path(.string("{{teaId}}"), .simple, false) == "{{teaId}}")
        #expect(query(.string("x {{q}} y"), .form, true) == "color=x%20{{q}}%20y")
    }

    @Test func parameterDefaultsFollowTheLocation() {
        let q = OpenAPIParameter(name: "q", location: .query)
        #expect(q.style == .form && q.explode)
        let h = OpenAPIParameter(name: "h", location: .header)
        #expect(h.style == .simple && !h.explode)
        let p = OpenAPIParameter(name: "p", location: .path)
        #expect(p.required)
        // Parameters with `content` are serialised as JSON.
        let json = OpenAPIParameter(name: "f", location: .query, contentType: "application/json")
        #expect(ParameterSerializer.serialize(json, value: object) == [#"f=%7B%22R%22%3A100%2C%22G%22%3A200%2C%22B%22%3A150%7D"#])
    }
}

@Suite("Form → request generation")
struct OperationRequestTests {
    @Test func placeOrderFromForm() throws {
        let doc = try SampleSpecs.teaShop()
        let op = try #require(doc.operation(id: "POST /orders"))
        let gen = OperationRequestGenerator(document: doc, operation: op)
        var state = gen.initialState()
        // Defaults and minItems are prefilled, the first oneOf alternative is selected.
        #expect(state.values["body.giftWrap"] == "false")
        #expect(state.arrayCounts["body.items"] == 1)
        #expect(state.values["body.items[0].packaging"] == "bag")
        #expect(state.choices["body.payment"] == 0)
        #expect(state.values["body.payment.method"] == "card")

        state.values["header.Idempotency-Key"] = "{{$uuid}}"
        state.values["body.customer.name"] = "Ada"
        state.values["body.customer.email"] = "ada@teashop.example"
        state.values["body.items[0].teaId"] = "6f1c2a9e-3b7d-4c55-9e0a-1f2b3c4d5e6f"
        state.values["body.items[0].grams"] = "50"
        state.values["body.payment.last4"] = "4242"
        #expect(gen.validate(state).isEmpty)

        let auth = gen.effectiveAuth(operationChoice: .inherit, collectionChoice: .inherit)
        #expect(auth?.name == "bearerAuth")
        let request = gen.generate(state, baseURL: "{{baseUrl}}", auth: auth)
        #expect(request.httpText(title: op.summary, name: op.operationId) == """
        ### Place an order
        # @name placeOrder
        POST {{baseUrl}}/orders
        Accept: application/json
        Idempotency-Key: {{$uuid}}
        Authorization: Bearer {{token}}
        Content-Type: application/json

        {
          "customer": {
            "name": "Ada",
            "email": "ada@teashop.example"
          },
          "items": [
            {
              "teaId": "6f1c2a9e-3b7d-4c55-9e0a-1f2b3c4d5e6f",
              "grams": 50,
              "packaging": "bag"
            }
          ],
          "payment": {
            "method": "card",
            "last4": "4242"
          },
          "giftWrap": false
        }

        """)
        // The generated text is a valid .http request.
        let parsed = HTTPFileParser().parse(request.httpText(name: "placeOrder"))
        #expect(parsed.requests.count == 1)
        #expect(parsed.requests[0].headers.count == 4)
    }

    @Test func switchingTheOneOfAlternative() throws {
        let doc = try SampleSpecs.teaShop()
        let gen = OperationRequestGenerator(document: doc, operation: try #require(doc.operation(id: "POST /orders")))
        var state = gen.initialState()
        state.choices["body.payment"] = 1
        state.values["body.payment.method"] = "voucher"
        state.values["body.payment.code"] = "SPRING"
        #expect(gen.bodyValue(in: state)?["payment"]?.json(pretty: false) == #"{"method":"voucher","code":"SPRING"}"#)
    }

    @Test func validationErrorsAreMappedToFields() throws {
        let doc = try SampleSpecs.teaShop()
        let gen = OperationRequestGenerator(document: doc, operation: try #require(doc.operation(id: "POST /orders")))
        var state = gen.initialState()
        state.values["body.customer.email"] = "not-an-email"
        state.values["body.items[0].grams"] = "5"
        state.values["body.payment.last4"] = "42x"
        let errors = gen.validate(state)
        #expect(errors["header.Idempotency-Key"] == ["required"])
        #expect(errors["body.customer.name"] == ["required property is missing"])
        #expect(errors["body.customer.email"] == ["not a valid e-mail address"])
        #expect(errors["body.items[0].grams"]?.contains("less than minimum 10") == true)
        #expect(errors["body.items[0].teaId"] == ["required property is missing"])
        #expect(errors["body.payment.last4"] == ["does not match ^[0-9]{4}$"])
    }

    @Test func removingArrayRowsShiftsLaterRows() {
        var state = OperationFormState()
        state.arrayCounts["body.items"] = 3
        for i in 0..<3 { state.values["body.items[\(i)].sku"] = "s\(i)" }
        state.arrayCounts["body.items[2].tags"] = 1
        state.values["body.items[2].tags[0]"] = "t"
        state.values["body.items10"] = "unrelated"
        state.removeItem(at: 0, of: "body.items")
        #expect(state.arrayCounts["body.items"] == 2)
        #expect(state.values["body.items[0].sku"] == "s1")
        #expect(state.values["body.items[1].sku"] == "s2")
        #expect(state.values["body.items[2].sku"] == nil)
        #expect(state.values["body.items[1].tags[0]"] == "t")
        #expect(state.arrayCounts["body.items[1].tags"] == 1)
        #expect(state.values["body.items10"] == "unrelated")
        state.appendItem(to: "body.meta", map: true)
        state.values["body.meta{0}.key"] = "k"
        state.removeItem(at: 0, of: "body.meta", map: true)
        #expect(state.arrayCounts["body.meta{}"] == 0)
        #expect(state.values["body.meta{0}.key"] == nil)
    }

    @Test func numbersBooleansAndPlaceholders() {
        let int = Schema(); int.types = ["integer"]
        let bool = Schema(); bool.types = ["boolean"]
        let str = Schema(); str.types = ["string"]
        #expect(OperationRequestGenerator.typedValue("42", schema: int) == .int(42))
        #expect(OperationRequestGenerator.typedValue("4.5", schema: int) == .double(4.5))
        #expect(OperationRequestGenerator.typedValue("abc", schema: int) == .string("abc"))
        #expect(OperationRequestGenerator.typedValue("true", schema: bool) == .bool(true))
        #expect(OperationRequestGenerator.typedValue("{{count}}", schema: int) == .raw("{{count}}"))
        #expect(OperationRequestGenerator.typedValue("{{name}}", schema: str) == .string("{{name}}"))
        #expect(SpecValue.object([SpecMember("n", .raw("{{count}}"))]).json(pretty: false) == #"{"n":{{count}}}"#)
    }

    @Test func queryPathHeaderAndCookieParameters() throws {
        let doc = try SampleSpecs.teaShop()
        let list = try #require(doc.operation(id: "GET /teas"))
        let gen = OperationRequestGenerator(document: doc, operation: list)
        var state = gen.initialState()
        #expect(state.values["query.limit"] == "20")
        state.values["query.category"] = "oolong"
        state.arrayCounts["query.tags"] = 2
        state.values["query.tags[0]"] = "spring"
        state.values["query.tags[1]"] = "rare"
        state.values["query.filter.origin"] = "Taiwan"
        state.extraQuery = [KeyValueRow(name: "debug", value: "1"), KeyValueRow(enabled: false, name: "off", value: "x")]
        let r = gen.generate(state, baseURL: "https://eu.teashop.example/v1/",
                             auth: gen.effectiveAuth(operationChoice: .inherit, collectionChoice: .inherit))
        #expect(r.url == "https://eu.teashop.example/v1/teas?category=oolong&tags=spring&tags=rare&filter[origin]=Taiwan&limit=20&debug=1")
        #expect(!r.headers.contains { $0.name == "Authorization" }) // security: [] on this operation

        state.disabledParameters = ["query.limit"]
        #expect(!gen.generate(state, baseURL: "").url.contains("limit"))

        let kettle = try #require(doc.operation(id: "GET /kettles/{kettleId}/state"))
        let kgen = OperationRequestGenerator(document: doc, operation: kettle)
        var ks = OperationFormState()
        ks.arrayCounts["path.kettleId"] = 2
        ks.values["path.kettleId[0]"] = "3"
        ks.values["path.kettleId[1]"] = "4"
        ks.values["header.X-Trace"] = "t-1"
        ks.values["cookie.session"] = "abc"
        ks.extraHeaders = [KeyValueRow(name: "X-Debug", value: "yes")]
        let kr = kgen.generate(ks, baseURL: "{{baseUrl}}", auth: kgen.effectiveAuth(operationChoice: .inherit, collectionChoice: .scheme("bearerAuth")))
        #expect(kr.url == "{{baseUrl}}/kettles/.3,4/state") // label, explode: false
        #expect(kr.headers.map(\.name) == ["Accept", "X-Trace", "X-Api-Key", "Cookie", "X-Debug"])
        #expect(kr.headers.first { $0.name == "Cookie" }?.value == "session=abc")

        // An empty path parameter becomes a {{variable}}.
        let get = try #require(doc.operation(id: "GET /teas/{teaId}"))
        #expect(OperationRequestGenerator(document: doc, operation: get).generate(OperationFormState(), baseURL: "{{baseUrl}}").url == "{{baseUrl}}/teas/{{teaId}}")
    }

    @Test func authChoices() throws {
        let doc = try SampleSpecs.teaShop()
        let gen = OperationRequestGenerator(document: doc, operation: try #require(doc.operation(id: "POST /orders")))
        #expect(gen.effectiveAuth(operationChoice: .none, collectionChoice: .inherit) == nil)
        #expect(gen.effectiveAuth(operationChoice: .inherit, collectionChoice: .none) == nil)
        #expect(gen.effectiveAuth(operationChoice: .inherit, collectionChoice: .scheme("apiKey"))?.name == "apiKey")
        #expect(gen.effectiveAuth(operationChoice: .scheme("basicAuth"), collectionChoice: .inherit)?.name == "basicAuth")
        let basic = gen.generate(OperationFormState(), baseURL: "", auth: doc.securityScheme(named: "basicAuth"),
                                 authVariables: AuthVariables(username: "user", password: "pass"))
        #expect(basic.headers.contains(HTTPHeader(name: "Authorization", value: "Basic {{user}} {{pass}}")))
        let oauth = gen.generate(OperationFormState(), baseURL: "", auth: doc.securityScheme(named: "oauth"))
        #expect(oauth.headers.contains(HTTPHeader(name: "Authorization", value: "Bearer {{token}}")))
    }

    @Test func formURLEncodedAndMultipartBodies() throws {
        let doc = try SampleSpecs.teaShop()
        let timer = OperationRequestGenerator(document: doc, operation: try #require(doc.operation(id: "POST /brew/timers")))
        var state = timer.initialState()
        #expect(state.values["body.seconds"] == "180")
        state.values["body.label"] = "Sencha & co"
        let r = timer.generate(state, baseURL: "")
        #expect(r.body == "seconds=180&label=Sencha%20%26%20co")
        #expect(r.headers.contains(HTTPHeader(name: "Content-Type", value: "application/x-www-form-urlencoded")))

        let photo = OperationRequestGenerator(document: doc, operation: try #require(doc.operation(id: "PUT /teas/{teaId}/photo")))
        var ps = OperationFormState()
        ps.values["path.teaId"] = "t1"
        ps.values["body.file"] = "./leaves.jpg"
        ps.values["body.caption"] = "First flush"
        let m = photo.generate(ps, baseURL: "")
        #expect(m.headers.last?.value == "multipart/form-data; boundary=TeapotFormBoundary")
        #expect(m.body == """
        --TeapotFormBoundary
        Content-Disposition: form-data; name="file"; filename="leaves.jpg"

        < ./leaves.jpg
        --TeapotFormBoundary
        Content-Disposition: form-data; name="caption"

        First flush
        --TeapotFormBoundary--
        """)
        // The .http parser turns `< ./leaves.jpg` inside the body into a file part.
        let parsed = HTTPFileParser().parse(m.httpText())
        #expect(parsed.requests[0].body?.parts.contains(.file(path: "./leaves.jpg")) == true)

        let kettle = try SampleSpecs.kettle()
        let firmware = OperationRequestGenerator(document: kettle, operation: try #require(kettle.operation(id: "PUT /firmware")))
        var fs = OperationFormState()
        fs.values["body"] = "raw-bytes"
        #expect(firmware.generate(fs, baseURL: "").body == "raw-bytes")
    }

    @Test func examplesFillTheForm() throws {
        let doc = try SampleSpecs.teaShop()
        let op = try #require(doc.operation(id: "POST /orders"))
        let gen = OperationRequestGenerator(document: doc, operation: op)
        var state = gen.initialState()
        let example = try #require(op.requestBody?.content.first?.example)
        gen.applyBodyExample(example, to: &state)
        #expect(state.values["body.customer.name"] == "Ada")
        #expect(state.arrayCounts["body.items"] == 1)
        #expect(state.values["body.items[0].packaging"] == "tin")
        #expect(state.choices["body.payment"] == 0)
        #expect(gen.bodyValue(in: state)?.json(pretty: false) == example.json(pretty: false))
        // A voucher example selects the second alternative.
        gen.applyBodyExample(.object([SpecMember("payment", .object([SpecMember("method", .string("voucher")), SpecMember("code", .string("ABCDEF"))]))]), to: &state)
        #expect(state.choices["body.payment"] == 1)
        #expect(state.values["body.customer.name"] == nil)
    }

    @Test func matrixPathParameterIn30Spec() throws {
        let doc = try SampleSpecs.kettle()
        let gen = OperationRequestGenerator(document: doc, operation: try #require(doc.operation(id: "POST /kettles/{id}/boil")))
        var state = gen.initialState()
        #expect(state.values["body.target"] == "95")
        state.values["path.id"] = "7"
        let r = gen.generate(state, baseURL: "http://localhost:8418/api", auth: gen.effectiveAuth(operationChoice: .inherit, collectionChoice: .inherit))
        #expect(r.url == "http://localhost:8418/api/kettles/;id=7/boil")
        #expect(r.headers.contains(HTTPHeader(name: "Authorization", value: "Basic {{username}} {{password}}")))
        state.values["body.target"] = "100"
        #expect(gen.validate(state)["body.target"] == ["must be less than 100"])

        let list = OperationRequestGenerator(document: doc, operation: try #require(doc.operation(id: "GET /kettles")))
        var ls = OperationFormState()
        ls.arrayCounts["query.status"] = 2
        ls.values["query.status[0]"] = "0"
        ls.values["query.status[1]"] = "2"
        ls.arrayCounts["query.ids"] = 2
        ls.values["query.ids[0]"] = "7"
        ls.values["query.ids[1]"] = "9"
        #expect(list.generate(ls, baseURL: "").url == "/kettles?status=0,2&ids=7|9")
    }
}

@Suite("JSON Schema validator")
struct SchemaValidatorTests {
    func schema(_ yaml: String) throws -> Schema {
        let doc = try OpenAPIParser().parse(text: """
        openapi: 3.1.0
        info: { title: V, version: '1' }
        paths:
          /v:
            post:
              requestBody:
                content:
                  application/json:
                    schema:
        \(yaml.split(separator: "\n").map { "              " + $0 }.joined(separator: "\n"))
              responses: {}
        components:
          schemas:
            Cat: { type: object, required: [kind, lives], properties: { kind: { const: cat }, lives: { type: integer, maximum: 9 } } }
            Dog: { type: object, required: [kind], properties: { kind: { const: dog }, good: { type: boolean } } }
        """)
        return try #require(doc.operations.first?.requestBody?.content.first?.schema)
    }

    func issues(_ json: String, _ s: Schema, _ direction: SchemaValidator.Direction = .response) throws -> [String] {
        SchemaValidator(direction: direction).validate(try SpecValue.parseJSON(json), against: s).map(\.description)
    }

    @Test func typesRequiredAndAdditionalProperties() throws {
        let s = try schema("""
        type: object
        required: [id, name]
        additionalProperties: false
        properties:
          id: { type: integer }
          name: { type: string, minLength: 2 }
          tags: { type: array, items: { type: string }, maxItems: 2 }
          ratio: { type: number, minimum: 0, maximum: 1 }
          note: { type: [string, 'null'] }
        """)
        #expect(try issues(#"{"id": 1, "name": "Tea", "note": null}"#, s).isEmpty)
        #expect(try issues(#"{"id": 1.0, "name": "Tea"}"#, s).isEmpty)
        #expect(try issues(#"{"id": "1", "name": "T", "extra": true, "tags": ["a", 2, "c"], "ratio": 1.5}"#, s) == [
            "$.id: expected integer, got string",
            "$.name: shorter than 2 characters",
            "$.extra: property is not allowed",
            "$.tags: more than 2 items",
            "$.tags[1]: expected string, got integer",
            "$.ratio: greater than maximum 1",
        ])
        #expect(try issues(#"{"name": "Tea"}"#, s) == ["$.id: required property is missing"])
        #expect(try issues("[]", s) == ["$: expected object, got array"])
        #expect(try issues("null", s) == ["$: expected object, got null"])
    }

    @Test func enumConstAndFormats() throws {
        let s = try schema("""
        type: object
        properties:
          size: { type: string, enum: [s, m, l] }
          kind: { const: tea }
          id: { type: string, format: uuid }
          at: { type: string, format: date-time }
          day: { type: string, format: date }
          mail: { type: string, format: email }
          site: { type: string, format: uri }
          n: { type: integer, multipleOf: 5, exclusiveMinimum: 0 }
          unique: { type: array, uniqueItems: true }
        """)
        #expect(try issues(#"{"size": "m", "kind": "tea", "id": "6f1c2a9e-3b7d-4c55-9e0a-1f2b3c4d5e6f", "at": "2026-12-16T10:15:00.5+01:00", "day": "2026-12-16", "mail": "a@b.example", "site": "https://teashop.example", "n": 10}"#, s).isEmpty)
        #expect(try issues(#"{"size": "xl", "kind": "coffee", "id": "nope", "at": "yesterday", "day": "16.12.2026", "mail": "a@", "site": "teashop", "n": 7, "unique": [1, 1]}"#, s) == [
            #"$.size: "xl" is not one of "s", "m", "l""#,
            #"$.kind: expected "tea""#,
            "$.id: not a valid UUID",
            "$.at: not an RFC 3339 date-time",
            "$.day: not a date (YYYY-MM-DD)",
            "$.mail: not a valid e-mail address",
            "$.site: not an absolute URI",
            "$.n: not a multiple of 5",
            "$.unique: items are not unique",
        ])
        #expect(try issues(#"{"n": 0}"#, s) == ["$.n: must be greater than 0"])
    }

    @Test func oneOfAnyOfAndDiscriminator() throws {
        let one = try schema("""
        oneOf:
          - $ref: '#/components/schemas/Cat'
          - $ref: '#/components/schemas/Dog'
        """)
        #expect(try issues(#"{"kind": "cat", "lives": 7}"#, one).isEmpty)
        #expect(try issues(#"{"kind": "dog"}"#, one).isEmpty)
        #expect(try issues(#"{"kind": "cat", "lives": 12}"#, one) == ["$.lives: greater than maximum 9"])
        let overlap = try schema("""
        oneOf:
          - { type: integer }
          - { type: number }
        """)
        #expect(try issues("3", overlap) == ["$: matches 2 alternatives of oneOf (exactly one expected)"])
        #expect(try issues("3.5", overlap).isEmpty)
        let any = try schema("""
        anyOf:
          - { type: string, maxLength: 2 }
          - { type: integer }
        """)
        #expect(try issues("3", any).isEmpty)
        #expect(try issues(#""abc""#, any) == ["$: longer than 2 characters"])
        let disc = try schema("""
        oneOf:
          - $ref: '#/components/schemas/Cat'
          - $ref: '#/components/schemas/Dog'
        discriminator:
          propertyName: kind
          mapping: { cat: '#/components/schemas/Cat', dog: '#/components/schemas/Dog' }
        """)
        #expect(try issues(#"{"kind": "cat"}"#, disc) == ["$.lives: required property is missing"])
        #expect(try issues(#"{"kind": "fish"}"#, disc) == [#"$: unknown kind "fish""#])
    }

    @Test func readOnlyAndWriteOnlyDependOnDirection() throws {
        let s = try schema("""
        type: object
        required: [id, password]
        properties:
          id: { type: string, readOnly: true }
          password: { type: string, writeOnly: true }
        """)
        #expect(try issues("{}", s, .request) == ["$.password: required property is missing"])
        #expect(try issues("{}", s, .response) == ["$.id: required property is missing"])
    }

    @Test func actualResponseAgainstTheTeaShopSchema() throws {
        let doc = try SampleSpecs.teaShop()
        let op = try #require(doc.operation(id: "POST /orders"))
        let schema = try #require(op.response(for: 201)?.content.first?.schema)
        let example = try #require(op.response(for: 201)?.content.first?.example)
        #expect(SchemaValidator().validate(example, against: schema).isEmpty)
        let actual = try SpecValue.parseJSON(#"{"id": "ord_1", "status": "lost", "customer": {"name": "Ada"}, "items": [], "payment": {"method": "card", "last4": "1234"}}"#)
        #expect(SchemaValidator().validate(actual, against: schema).map(\.description) == [
            #"$.status: "lost" is not one of "placed", "brewing", "ready", "collected", "cancelled""#,
            "$.customer.email: required property is missing",
            "$.items: fewer than 1 items",
        ])
    }
}

@Suite("Operation search")
struct OperationSearchTests {
    func items() throws -> [OperationSearchItem] {
        let tea = try SampleSpecs.teaShop()
        let kettle = try SampleSpecs.kettle()
        return tea.operations.map { OperationSearchItem(collectionID: "tea", collectionName: tea.title, operation: $0) }
            + kettle.operations.map { OperationSearchItem(collectionID: "kettle", collectionName: kettle.title, operation: $0) }
    }

    func ids(_ q: String) throws -> [String] {
        OperationSearch.search(q, in: try items()).map(\.item.operation.id)
    }

    @Test func methodPlusWordFiltersByMethod() throws {
        let r = try ids("post orders")
        #expect(r.first == "POST /orders")
        #expect(r.allSatisfy { $0.hasPrefix("POST ") })
        #expect(r.contains("POST /orders/{orderId}/cancel"))
        // The deprecated operation ranks below the live one.
        #expect(r.firstIndex(of: "POST /orders")! < r.firstIndex(of: "POST /orders/{orderId}/cancel")!)
    }

    @Test func pathQueries() throws {
        #expect(try ids("GET /teas").first == "GET /teas")
        #expect(try ids("/teas/42").first == "GET /teas/{teaId}")
        #expect(try ids("/teas/42").contains("DELETE /teas/{teaId}"))
        #expect(try ids("/kettles/7/bo") == ["POST /kettles/{id}/boil"])
        #expect(try ids("/orders/{orderId}/cancel") == ["POST /orders/{orderId}/cancel"])
    }

    @Test func operationIdSummaryTagAndDescription() throws {
        #expect(try ids("placeOrder").first == "POST /orders")
        #expect(try ids("photo").first == "PUT /teas/{teaId}/photo")
        #expect(try ids("steeping").first == "POST /brew/timers")      // summary
        let teapot = try ids("teapot")
        #expect(teapot == ["POST /brew/coffee"])             // description ("Always refused — this is a teapot.")
        #expect(Set(try ids("tag:brewing")) == ["POST /brew/coffee", "POST /brew/timers", "GET /kettles/{kettleId}/state"])
        #expect(try ids("firmware").first == "PUT /firmware")
        #expect(try ids("idempotency") == ["POST /orders"])              // parameter name
    }

    @Test func pluralsAndFuzzyMatches() throws {
        #expect(try ids("photos").first == "PUT /teas/{teaId}/photo")
        #expect(try ids("plcord").first == "POST /orders")               // subsequence of placeOrder
        #expect(try ids("nothing-like-this").isEmpty)
    }

    @Test func resultsCarryTheCollectionAndMatchedFields() throws {
        let r = OperationSearch.search("boil", in: try items())
        #expect(r.first?.item.collectionName == "Kettle Fleet API")
        #expect(r.first?.matchedFields.contains("summary") == true || r.first?.matchedFields.contains("operationId") == true)
        let kettle = OperationSearch.search("kettle", in: try items()).map(\.item.operation.id)
        #expect(kettle.first == "GET /kettles")
        #expect(OperationSearch.search("collection:fleet", in: try items()).count == 3)
        #expect(OperationSearch.search("deprecated:yes", in: try items()).map(\.item.operation.operationId) == ["cancelOrder"])
        #expect(OperationSearch.search("method:put", in: try items()).count == 2)
    }
}

@Suite("Collections, diffs and request details")
struct CollectionSupportTests {
    @Test func discoveryByFileName() {
        #expect(SpecDiscovery.kind(ofFileNamed: "teashop.openapi.yaml") == .openAPI)
        #expect(SpecDiscovery.kind(ofFileNamed: "openapi.json") == .openAPI)
        #expect(SpecDiscovery.kind(ofFileNamed: "api.openapi.yml") == .openAPI)
        #expect(SpecDiscovery.kind(ofFileNamed: "swagger.json") == .swagger2)
        #expect(SpecDiscovery.kind(ofFileNamed: "openapi.txt") == nil)
        #expect(SpecDiscovery.kind(ofFileNamed: "package.json") == nil)
    }

    @Test func configRoundTripsAsStableJSON() throws {
        var config = CollectionsConfig()
        config.collections = [.init(path: "specs/extra.yaml"), .init(url: "https://teashop.example/openapi.json", name: "Remote")]
        config.settings["specs/extra.yaml"] = .init(authScheme: "apiKey", server: 1, serverVariables: ["region": "us"])
        let folder = URL.temporaryDirectory.appendingPathComponent("teapot-collections-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try config.save(to: folder)
        let loaded = try CollectionsConfig.load(from: folder)
        #expect(loaded == config)
        #expect(loaded.settings["specs/extra.yaml"]?.authSelection == .scheme("apiKey"))
        let text = try String(contentsOf: CollectionsConfig.fileURL(in: folder), encoding: .utf8)
        #expect(text.contains(#""url" : "https://teashop.example/openapi.json""#))
        #expect(try CollectionsConfig.load(from: folder.appendingPathComponent("none")) == CollectionsConfig())
    }

    @Test func structuralDiff() throws {
        let expected = try SpecValue.parseJSON(#"{"id": "a", "count": 1, "items": [{"sku": "x", "qty": 1}], "meta": {"v": 1}, "note": null}"#)
        let actual = try SpecValue.parseJSON(#"{"id": 5, "count": 2.5, "items": [{"sku": "y"}, {"sku": "z", "qty": "1", "extra": 1}], "note": "n", "more": true}"#)
        #expect(StructuralDiff.compare(expected: expected, actual: actual).map(\.description) == [
            "$.id: expected string, got number",
            "$.items[0].qty: missing",
            "$.items[1].qty: expected number, got string",
            "$.items[1].extra: extra field",
            "$.meta: missing",
            "$.more: extra field",
        ])
        #expect(StructuralDiff.compare(expected: expected, actual: expected).isEmpty)
    }

    @Test func basicAuthIsExpandedAndMultipartUsesCRLF() throws {
        let file = HTTPFileParser().parse("""
        POST http://h.test/upload
        Authorization: Basic {{user}} {{pass}}
        Content-Type: multipart/form-data; boundary=B

        --B
        Content-Disposition: form-data; name="a"

        1
        --B--
        """)
        let builder = RequestBuilder(resolver: VariableResolver(layers: [["user": "ada", "pass": "s3cret"]]), baseDirectory: nil)
        let r = try builder.build(file.requests[0])
        #expect(r.headers[0].value == "Basic " + Data("ada:s3cret".utf8).base64EncodedString())
        let body = String(decoding: r.body ?? Data(), as: UTF8.self)
        #expect(body == "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--B--")
        // A normal bearer header is untouched.
        #expect(RequestBuilder.expandBasicAuth(name: "Authorization", value: "Bearer abc") == "Bearer abc")
        #expect(RequestBuilder.expandBasicAuth(name: "Authorization", value: "Basic YWRhOnMzY3JldA==") == "Basic YWRhOnMzY3JldA==")
    }

    @Test func samplesFromSchemasValidate() throws {
        let doc = try SampleSpecs.teaShop()
        let order = try #require(doc.operation(id: "GET /orders/{orderId}")?.response(for: 200)?.content.first?.schema)
        let sample = SchemaSampler.sample(order)
        #expect(sample["payment"]?["method"] == .string("card"))
        #expect(sample["items"]?.array?.first?["packaging"] == .string("bag"))
        // Patterns are not sampled, so only the `last4` pattern fails.
        #expect(SchemaValidator().validate(sample, against: order).map(\.description) == ["$.payment.last4: does not match ^[0-9]{4}$"])
    }

    @Test func mediaTypeMatching() {
        let list = [OpenAPIMediaType(contentType: "application/json"), OpenAPIMediaType(contentType: "text/*")]
        #expect(MediaTypes.bestMatch("application/json; charset=utf-8", in: list)?.contentType == "application/json")
        #expect(MediaTypes.bestMatch("application/problem+json", in: list)?.contentType == "application/json")
        #expect(MediaTypes.bestMatch("text/plain", in: list)?.contentType == "text/*")
        #expect(MediaTypes.bestMatch("image/png", in: list) == nil)
    }
}
