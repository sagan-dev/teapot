import Foundation
import Testing
@testable import TeapotCore

@Suite("Spec cache and refresh")
struct SpecCacheTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("spec-cache-" + UUID().uuidString, isDirectory: true)
    }

    @Test func storesValidatorsAndConditionalHeaders() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = SpecCache(directory: dir)
        let url = URL(string: "https://kettle.example/openapi.json")!
        #expect(cache.conditionalHeaders(for: url).isEmpty)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try cache.store(Data("{\"openapi\":\"3.0.0\"}".utf8), etag: "\"v1\"", lastModified: "Tue, 01 Dec 2026 10:00:00 GMT", for: url, at: t0)
        #expect(cache.body(for: url) == "{\"openapi\":\"3.0.0\"}")
        #expect(cache.conditionalHeaders(for: url) == ["If-None-Match": "\"v1\"", "If-Modified-Since": "Tue, 01 Dec 2026 10:00:00 GMT"])
        let t1 = t0.addingTimeInterval(120)
        try cache.touch(url, at: t1)
        #expect(cache.entry(for: url)?.fetchedAt == t1)
        #expect(cache.entry(for: url)?.etag == "\"v1\"")
        cache.remove(url)
        #expect(cache.body(for: url) == nil)
    }

    @Test func keysAreStableAndDistinct() {
        let a = URL(string: "https://kettle.example/a.json")!, b = URL(string: "https://kettle.example/b.json")!
        #expect(SpecCache.key(for: a) == SpecCache.key(for: a))
        #expect(SpecCache.key(for: a) != SpecCache.key(for: b))
        #expect(SpecCache.key(for: a).count == 16)
    }

    @Test func diffSummary() {
        #expect(OpenAPIDiff.summary(old: ["GET /a", "GET /b"], new: ["GET /a", "GET /b"]) == "No changes")
        #expect(OpenAPIDiff.summary(old: ["GET /a"], new: ["GET /a", "POST /a", "GET /c", "DELETE /a"]) == "3 operations added")
        #expect(OpenAPIDiff.summary(old: ["GET /a", "GET /b"], new: ["GET /a", "PUT /c"]) == "1 operation added, 1 removed")
        #expect(OpenAPIDiff.summary(old: ["GET /a", "GET /b"], new: []) == "2 operations removed")
    }
}
