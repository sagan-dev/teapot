import Foundation

/// What a `GRAPHQL` request sends, kept with the prepared request for the response viewer
/// (error locations, operation name) and for subscriptions.
public struct GQLPreparedOperation: Hashable, Sendable {
    /// The document after `{{variable}}` substitution.
    public var query: String
    public var operationName: String?
    public var operationType: GQLOperationType
    public var variables: SpecValue?
    /// Names of every operation in the document (for the picker / batches).
    public var operationNames: [String]
    public var persisted: GQLPersistedQueryMode
    public var isBatch: Bool
    /// `ws://` / `wss://` endpoint: sent over graphql-transport-ws.
    public var isWebSocket: Bool
    public var locationMapper: GQLLocationMapper
}

extension RequestBuilder {
    /// JetBrains semantics: `GRAPHQL http(s)://…` is POSTed as `application/json`
    /// `{"query": …, "variables": {…}}`; `ws(s)://` goes over WebSocket. Teapot adds
    /// `operationName` for named operations and supports `# @apq` / `# @batch`.
    func buildGraphQL(_ def: HTTPRequestDefinition, url: URL, unresolved inherited: [String]) throws -> PreparedRequest {
        var unresolved = inherited
        var headers = resolvedHeaders(def, unresolved: &unresolved)
        let parts = GQLRequestParts.split(def.body)

        var query = ""
        if let file = parts.queryFile {
            let path = resolver.resolve(file).text
            guard let text = try? String(contentsOf: resolveFile(path), encoding: .utf8) else {
                throw RequestBuildError.graphQLQueryFileNotFound(path)
            }
            query = GQLRequestParts.trimTrailing(text)
        } else if let text = parts.queryText {
            let r = resolver.resolve(text)
            unresolved += r.unresolved
            query = r.text
        }

        var variables: SpecValue?
        if let text = parts.variablesText {
            let r = resolver.resolve(text)
            unresolved += r.unresolved
            do {
                variables = try SpecValue.parseJSON(r.text)
            } catch {
                throw RequestBuildError.invalidGraphQLVariables(String(describing: error))
            }
        }

        let document = GQLParser.parse(query).document
        let names = document.operations.compactMap { $0.name?.value }
        let preferred = graphQLOperationName ?? def.tags["operation"].flatMap { $0.isEmpty ? nil : $0 }
        if let preferred, !names.contains(preferred), !document.operations.isEmpty {
            throw RequestBuildError.graphQLOperationNotFound(preferred)
        }
        let op = GQLHTTP.selectOperation(in: document, preferred: preferred)
        let isWebSocket = GQLHTTP.isWebSocketURL(url.absoluteString)
        let isBatch = def.tags["batch"] != nil && !isWebSocket
        let persisted: GQLPersistedQueryMode = persistedQuery ?? (def.tags["apq"] != nil && !isWebSocket ? .hashOnly : .off)

        let payload: SpecValue
        if isBatch {
            payload = .array(document.operations.map { o in
                GQLHTTP.body(query: query, operationName: o.name?.value, variables: GQLHTTP.variables(variables, for: o), persisted: persisted)
            })
        } else {
            payload = GQLHTTP.body(query: query, operationName: op?.name?.value, variables: variables, persisted: persisted)
        }
        if !isWebSocket, !headers.contains(where: { $0.name.lowercased() == "content-type" }) {
            headers.append(HTTPHeader(name: "Content-Type", value: "application/json"))
        }
        let info = GQLPreparedOperation(
            query: query, operationName: op?.name?.value, operationType: op?.operation ?? .query, variables: variables,
            operationNames: names, persisted: persisted, isBatch: isBatch, isWebSocket: isWebSocket,
            locationMapper: GQLLocationMapper(parts: parts))
        var seen = Set<String>()
        return PreparedRequest(
            method: isWebSocket ? "GRAPHQL" : "POST", url: url, headers: headers, body: Data(payload.json(pretty: false).utf8),
            followRedirects: def.followRedirects, timeout: def.timeout,
            unresolvedVariables: unresolved.filter { seen.insert($0).inserted }, graphQL: info)
    }
}
