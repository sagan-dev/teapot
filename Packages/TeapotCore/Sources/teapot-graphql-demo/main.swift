import Foundation
import TeapotGraphQLDemo

// Local Tea Shop GraphQL server for trying samples/graphql.http:
//   swift run teapot-graphql-demo [port] [samples/graphql directory]
// Endpoints: http://127.0.0.1:4000/graphql (+ ws:// for subscriptions),
//            /subgraphs/catalog and /subgraphs/reviews (Federation 2 subgraphs).

let args = CommandLine.arguments
let port = args.count > 1 ? UInt16(args[1]) ?? 4000 : 4000
let defaultDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("samples/graphql")
let dir = args.count > 2 ? URL(fileURLWithPath: args[2]) : defaultDir

do {
    let server = try GraphQLDemoServer.teaShop(samples: dir, port: port)
    let bound = try await server.start()
    print("Tea Shop GraphQL demo on http://127.0.0.1:\(bound)/graphql (ws:// for subscriptions)")
    print("Subgraphs: http://127.0.0.1:\(bound)/subgraphs/catalog, http://127.0.0.1:\(bound)/subgraphs/reviews")
    print("Press Ctrl-C to stop.")
    while true { try await Task.sleep(for: .seconds(3600)) }
} catch {
    FileHandle.standardError.write(Data("teapot-graphql-demo: \(error)\n".utf8))
    exit(1)
}
