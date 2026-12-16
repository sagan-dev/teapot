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

## M5 — Import, data, git

- Import from cURL commands and Postman collections/environments.
- Data tab: inline arrays for loops, Numbers/CSV as data sources.
- Commit `.http` / env changes to git from the app.

## M6 — iPad and extras

- iPadOS app reusing TeapotCore, with a git repository as the source of files.
- Built-in mock server from `.http` examples / OpenAPI.
- `.numbers` data sources.
