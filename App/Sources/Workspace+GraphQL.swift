import AppKit
import Foundation
import TeapotCore

extension Workspace {
    /// The GRAPHQL request under the caret.
    var currentGraphQLRequest: HTTPRequestDefinition? {
        guard let r = currentRequest, r.method == "GRAPHQL" else { return nil }
        return r
    }

    func graphQLSchemaKey(for request: HTTPRequestDefinition, in file: HTTPFileDocument) -> String? {
        graphQL.schemaKey(for: request, baseDirectory: file.url.deletingLastPathComponent(), resolver: resolver)
    }

    func refreshSchema() {
        guard let file = selectedFile, let request = currentGraphQLRequest else {
            NSSound.beep()
            return
        }
        graphQL.explorerKey = graphQLSchemaKey(for: request, in: file)
        graphQL.refresh(request: request, baseDirectory: file.url.deletingLastPathComponent(), resolver: resolver, executor: HTTPExecutor())
    }

    /// Prettifies the query and the variables block of the GRAPHQL request under the caret (undoable).
    func prettifyGraphQL() {
        guard let file = selectedFile, let request = currentGraphQLRequest,
              let analysis = graphQL.analyses(for: file, resolver: resolver)[request.index] else {
            NSSound.beep()
            return
        }
        var edits: [(range: NSRange, text: String)] = []
        if let q = analysis.queryRange {
            let formatted = GQLFormatter.format(analysis.queryText)
            if formatted != analysis.queryText { edits.append((q, formatted)) }
        }
        if let v = analysis.variablesRange, let text = analysis.parts.variablesText,
           let pretty = JSONFormatter.prettyPrint(text), pretty != text {
            edits.append((v, pretty))
        }
        if !edits.isEmpty { send(.replace(edits)) }
    }

    /// Selects the schema of the current request for the explorer.
    func prepareSchemaExplorer() {
        if let file = selectedFile, let request = currentGraphQLRequest,
           let key = graphQLSchemaKey(for: request, in: file) {
            graphQL.explorerKey = key
        } else if graphQL.explorerKey == nil {
            graphQL.explorerKey = graphQL.knownKeys.first
        }
    }

    /// Jumps to a GraphQL error location of the selected result.
    func reveal(_ location: GQLLocation, of result: ExchangeResult) {
        guard let mapper = result.prepared?.graphQL?.locationMapper, let target = mapper.map(location) else { return }
        switch target {
        case .httpFile(let line, let column):
            reveal(line: line, column: column)
        case .queryFile(let path, _, _):
            // `.graphql` files are not edited in Teapot: open the file in its default editor.
            guard let file = selectedFile else { return }
            NSWorkspace.shared.open(file.url.deletingLastPathComponent().appendingPathComponent(path))
        }
    }

    /// Inserts a new GRAPHQL request with an `_entities` query for a federation entity, below the
    /// current request (or at the end of the file).
    func insertEntitiesRequest(entity: GQLFederation.Entity, key: GQLFederation.Key, schema: GQLSchema) {
        guard let file = selectedFile else { return }
        let built = GQLFederation.entitiesQuery(for: entity, key: key, schema: schema)
        let url = currentGraphQLRequest?.url ?? "{{subgraphUrl}}"
        let block = "\n### \(entity.typeName) by \(key.fields)\nGRAPHQL \(url)\n\n\(built.query)\n\n\(built.variables)\n"
        let ns = file.text as NSString
        var at = ns.length
        if let r = currentRequest {
            let source = GQLSource(file.text)
            let nextLine = r.range.endLine + 1
            at = min(ns.length, source.offset(of: GQLLocation(line: nextLine, column: 1)))
        }
        let prefix = at > 0 && ns.character(at: at - 1) != 0x0A ? "\n" : ""
        send(.replace([(NSRange(location: at, length: 0), prefix + block)]))
    }
}
