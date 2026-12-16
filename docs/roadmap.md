# Roadmap

Platform baseline: macOS 26 and iPadOS 26 (Liquid Glass, `@Observable`, no `#available` branches).

## M1 — `.http` client core (done)

Parser, environments, variables, URLSession execution, macOS app with editor and response viewer.

## M2 — Scripts (JavaScriptCore) (done)

- Execute `< {% %}` pre-request and `> {% %}` response-handler scripts (inline and `file.js`) in JavaScriptCore.
- `client.global.set/get/clear/isEmpty`, `client.log`, `client.test`, `client.assert`.
- `request.variables.set/get`, `request.environment.get`, `request.headers`, `request.body`.
- `response.status`, `response.headers.valueOf/valuesOf`, `response.body` (parsed JSON or string), `response.contentType`.
- Tests panel (passed/failed with timings) and Console tab.
- Loops with JetBrains semantics: an array passed to `request.variables.set("x", [...])`
  runs the request once per element; several array variables are zipped by index
  (parallel arrays); `request.iteration()` gives the current index and
  `request.templateValue(i)` the value for an iteration. There is **no**
  `request.run` / `client.exchange` — loops come only from array variables.
- Run all requests in a file (⇧⌘↩), Stop, Iterations list in the response panel.

Left for later: `crypto.subtle`, `jwt`, `jsonPath()`, response cookies, XML/streaming
bodies, pre-request scripts per loop iteration.

## M3 — OpenAPI collections (done)

- OpenAPI 3.0 / 3.1 specs (JSON / YAML) as collections in the sidebar above `.http` files:
  discovered by file name or added (file / URL) in `.teapot/collections.json`; grouped by tag.
- Operation search across collections (summary, description, operationId, path, method, tag).
- Operation view: Form generated from the schema (enums, toggles, numbers, dates, UUIDs,
  arrays, nested objects, oneOf), live `.http` with "Save to .http", Params / Headers tables,
  Auth per collection and operation (bearer, basic, API key; OAuth 2 / OIDC parsed), Body,
  Examples with "Compare with actual" and a contract check badge on responses.
- Release builds keep script timeouts without private API (watchdog only in Debug).

Left for later: Swagger 2.0, remote `$ref`s, `.http` → form parsing, callbacks/links/webhooks,
spec file watching, persisting form state.

## M4 — Variables, secrets, auth (done)

- Environments & Variables window: Name / Value / Source / Scope, resolution chain
  (wins / overridden), in-place editing written back to the env files (stable key order,
  2-space indent), unresolved `{{vars}}` with *Create*, `client.global` values.
- Keychain-backed secrets (`{"keychain": true}` references in the private env, optional
  iCloud Keychain), *Move to Keychain* migration, masking in console / history / cURL.
- JetBrains `Security.Auth` profiles and `$auth.token` / `$auth.idToken`: Authorization
  Code + PKCE (`ASWebAuthenticationSession`, loopback or custom-scheme redirect), Client
  Credentials, Password, Device Authorization, refresh, OIDC discovery, Keychain token
  cache; Auth Profiles window; OpenAPI `oauth2` / `openIdConnect` → auth profile.
- JWT inspector: decode, time claims, HS/RS/PS/ES signature checks with PEM / JWK / JWKS
  (issuer discovery), JWE detection; JWT tab and *Inspect JWT* in responses.

Left for later: Implicit grant, token revocation, `private_key_jwt`, all-environments
matrix view, `aud` expectations in the JWT inspector, JWE decryption.

## M5 — GraphQL (done)

- JetBrains-compatible `GRAPHQL` requests: document + variables block, `< file.graphql`,
  `{{variables}}`, scripts and handlers, POST JSON (`query`, `operationName`, `variables`).
- Lexer/parser for executable documents and SDL with source ranges; schema from SDL or
  introspection (current spec: `isRepeatable`, `specifiedByURL`, input value deprecation,
  `@oneOf`); schema cache in `.teapot/graphql/` with Refresh Schema.
- Validation with precise ranges and deprecation warnings, completion with descriptions,
  Prettify, operation picker, error locations mapped back to the editor, partial-data badge.
- Subscriptions over WebSocket (`graphql-transport-ws`, legacy `graphql-ws`) with a stream view
  and Stop; APQ (`# @apq`) and batching (`# @batch`) as Teapot extensions.
- Apollo Federation subgraphs: `_service { sdl }`, `@link` imports/renames, federation
  directives, entities with keys and an `_entities` request builder in the Schema Explorer.
- Local Tea Shop demo server (`swift run teapot-graphql-demo`) with two subgraphs.

Left for later: `@defer` / `@stream` (incremental delivery), GraphQL multipart uploads,
subscriptions over SSE, supergraph composition / query plans, completion inside `.graphql` files.

## M6 — Everyday essentials

1. **Cookie jar** — JetBrains-compatible (`# @no-cookie-jar`), one jar per environment, a
   Cookies tab in the response viewer, `response.cookies` in scripts.
2. **Import** — Postman collections v2.1 and environments (with `pm.*` → JetBrains `client.*`
   script translation) and cURL commands. Validated against a compatibility corpus of public
   Postman collections (Postman Echo, JSONPlaceholder, PokeAPI, Rick and Morty, Countries
   GraphQL, Restful Booker, ReqRes), downloaded at test time and not committed, with a
   results table in the docs.
3. **TLS and network** — client certificates (mTLS), proxy, custom CA, ignore TLS errors.
4. **Connection timeline** — DNS / connect / TLS / TTFB and the redirect chain.
5. **WebSocket and SSE requests** (`WEBSOCKET`, `text/event-stream`).
6. **Code export** — Swift, Python, JavaScript `fetch`, Kotlin, Go.

## M7 — Data and git

- Data tab: inline arrays for loops, CSV / Numbers as data sources.
- Commit `.http` / env changes to git from the app.

## M8 — iPad and extras

- iPadOS app reusing TeapotCore, with a git repository as the source of files.
- Built-in mock server from `.http` examples / OpenAPI.
- `.numbers` data sources.

## Later / ideas

- Own CLI runner (until then, JetBrains' `ijhttp` runs the same files in CI, without
  Teapot-only extensions).
