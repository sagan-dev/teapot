import Foundation
import Testing
@testable import TeapotCore

@Suite("Variable popover")
struct VariableInspectionTests {
    @Test func tokenUnderOffset() throws {
        let text = "GET {{host}}/kettles/{{ id }}\nX: {{host"
        let ns = text as NSString
        let host = try #require(VariableToken.at(ns.range(of: "host").location, in: text))
        #expect(host.name == "host")
        #expect(ns.substring(with: host.range) == "{{host}}")
        #expect(VariableToken.at(ns.range(of: " id ").location, in: text)?.name == "id")
        #expect(VariableToken.at(ns.range(of: "/kettles").location, in: text) == nil)
        #expect(VariableToken.at(ns.length - 2, in: text) == nil)
    }

    private func catalog(_ env: String, _ json: String) throws -> VariableCatalog {
        VariableCatalog.build(environment: env,
                              store: EnvironmentStore(publicDocument: try EnvironmentDocument(kind: .publicFile, text: json)),
                              secrets: InMemorySecretStore())
    }

    @Test func valueSourceAndOtherEnvironments() throws {
        let json = #"{"acc": {"fleetUrl": "http://127.0.0.1:4180"}, "prod": {"fleetUrl": "https://fleet.kettle.example"}}"#
        let acc = try catalog("acc", json), prod = try catalog("prod", json)
        let text = "### List\nGET {{fleetUrl}}/kettles\n"
        let file = HTTPFileParser().parse(text)
        let i = VariableInspection.inspect(name: "fleetUrl", request: file.requests[0], file: file, catalog: acc, selected: "acc",
                                           environments: [("acc", acc), ("prod", prod)])
        #expect(i.value == "http://127.0.0.1:4180")
        #expect(i.isEditable)
        #expect(i.otherEnvironments.map(\.value) == ["http://127.0.0.1:4180", "https://fleet.kettle.example"])
        #expect(i.otherEnvironments.map(\.isSelected) == [true, false])
        if case .defined(let c) = i.origin { #expect(c.source == .publicEnv && c.scope == "acc") } else { Issue.record("origin") }

        // Unresolved here, defined elsewhere: the popover says where it exists.
        let only = try catalog("prod", #"{"acc": {}, "prod": {"token": "t"}}"#)
        let none = try catalog("acc", #"{"acc": {}, "prod": {"token": "t"}}"#)
        let u = VariableInspection.inspect(name: "token", request: nil, file: nil, catalog: none, selected: "acc",
                                           environments: [("acc", none), ("prod", only)])
        #expect(u.origin == .unresolved)
        #expect(u.otherEnvironments.map(\.environment) == ["prod"])
        #expect(!u.isEditable)
    }

    @Test func jwtExpiryAndDynamic() throws {
        let exp = 2_000_000_000
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        }
        let token = b64(#"{"alg":"none"}"#) + "." + b64("{\"exp\":\(exp)}") + ".sig"
        let c = try catalog("dev", "{\"dev\": {\"jwt\": \"\(token)\"}}")
        let i = VariableInspection.inspect(name: "jwt", request: nil, file: nil, catalog: c, selected: "dev", environments: [("dev", c)])
        #expect(i.jwtExpiry == Date(timeIntervalSince1970: TimeInterval(exp)))
        let d = VariableInspection.inspect(name: "$uuid", request: nil, file: nil, catalog: c, selected: "dev", environments: [])
        #expect(d.origin == .dynamic)
    }
}
