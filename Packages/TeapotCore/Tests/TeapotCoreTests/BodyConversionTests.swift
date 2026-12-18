import Foundation
import Testing
@testable import TeapotCore

@Suite("Body type: lossless JSON ↔ form")
struct BodyConversionTests {
    private func convert(_ text: String, to type: RequestBodyType) throws -> String {
        try RequestFormEditor.apply(type.edits(text: text, requestIndex: 0), toRequest: 0, in: text)
    }

    private func body(_ text: String) -> String {
        HTTPFileParser().parse(text).requests[0].body?.sourceText ?? ""
    }

    @Test func jsonToFormToJSON() throws {
        let json = "POST /a\nContent-Type: application/json\n\n{\n  \"q\": \"a&b=c\",\n  \"name\": \"Earl Grey+\",\n  \"n\": 5,\n  \"pi\": -1.5e3,\n  \"ok\": true,\n  \"none\": null,\n  \"zip\": \"00123\",\n  \"phone\": \"+48 600\",\n  \"who\": \"{{user}}\",\n  \"x y\": \"żółw %\"\n}\n"
        let form = try convert(json, to: .form)
        #expect(body(form) == "q=a%26b%3Dc&name=Earl+Grey%2B&n=5&pi=-1.5e3&ok=true&none=null&zip=00123&phone=%2B48+600&who={{user}}&x+y=%C5%BC%C3%B3%C5%82w+%25")
        let back = try convert(form, to: .json)
        #expect(back == json)
    }

    @Test func formToJSONToForm() throws {
        let form = "POST /a\nContent-Type: application/x-www-form-urlencoded\n\nq=a%26b&first+name=Ann+Lee&age=42&zip=00123&inf=inf&nan=nan&big=+48&id={{id}}&mix=a{{x}}b%20c\n"
        let json = try convert(form, to: .json)
        // Only what JSON writes as a number is a number; variables stay strings.
        #expect(body(json) == "{\n  \"q\": \"a&b\",\n  \"first name\": \"Ann Lee\",\n  \"age\": 42,\n  \"zip\": \"00123\",\n  \"inf\": \"inf\",\n  \"nan\": \"nan\",\n  \"big\": \" 48\",\n  \"id\": \"{{id}}\",\n  \"mix\": \"a{{x}}b c\"\n}")
        let back = try convert(json, to: .form)
        #expect(body(back) == "q=a%26b&first+name=Ann+Lee&age=42&zip=00123&inf=inf&nan=nan&big=+48&id={{id}}&mix=a{{x}}b+c")
        #expect(try convert(back, to: .json) == json)
    }

    @Test func lossyConversionsAreRefused() throws {
        func refused(_ text: String, _ type: RequestBodyType) -> Bool {
            do { _ = try type.edits(text: text, requestIndex: 0); return false } catch is RequestBodyType.ConversionError { return true } catch { return false }
        }
        let json = "POST /a\nContent-Type: application/json\n\n"
        #expect(refused(json + "{\"a\": {\"b\": 1}}\n", .form))
        #expect(refused(json + "{\"a\": [1, 2]}\n", .form))
        #expect(refused(json + "[1, 2]\n", .form))
        #expect(refused(json + "{\"n\": \"5\"}\n", .form))
        #expect(refused(json + "{\"t\": \"true\"}\n", .form))
        #expect(refused(json + "{\"n\": {{count}}}\n", .form))
        let form = "POST /a\nContent-Type: application/x-www-form-urlencoded\n\n"
        #expect(refused(form + "tag=a&tag=b\n", .json))
        #expect(refused(form + "flag&b=1\n", .json))
        // Nothing is written when refused, and the error says why.
        do {
            _ = try RequestBodyType.form.edits(text: json + "{\"a\": {\"b\": 1}}\n", requestIndex: 0)
        } catch {
            #expect(String(describing: error).contains("object or array"))
        }
    }

    @Test func changeReportsDiscardsAndMethod() throws {
        let get = "GET /a\n"
        let c = try RequestBodyType.json.change(text: get, requestIndex: 0)
        #expect(c.newMethod == "POST" && !c.discardsBody)
        let json = "POST /a\nContent-Type: application/json\n\n{\"a\": 1}\n"
        #expect(try RequestBodyType.none.change(text: json, requestIndex: 0).discardsBody)
        #expect(try RequestBodyType.multipart.change(text: json, requestIndex: 0).discardsBody)
        #expect(try !RequestBodyType.text.change(text: json, requestIndex: 0).discardsBody)
        #expect(try !RequestBodyType.form.change(text: json, requestIndex: 0).discardsBody)
        #expect(try RequestBodyType.form.change(text: json, requestIndex: 0).newMethod == nil)
    }
}
