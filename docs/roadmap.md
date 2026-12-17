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

## M6 — Everyday essentials (done)

1. **Cookie jar** — JetBrains-compatible: on by default, `# @no-cookie-jar` keeps a response's
   cookies out, `http-client.cookies` import / export. RFC 6265 parsing, matching and eviction
   (300 cookies), one jar per folder + environment in Application Support (not
   `HTTPCookieStorage`); a manual `Cookie` header wins by name. Cookies tab in the response
   viewer, Cookie Jar window (⌥⌘K), `response.cookies()` / `response.cookiesByName()` in scripts,
   values masked in exports and the console by default.
2. **Import** — Postman collections v2.0 / v2.1 (folders, every body mode, inherited auth,
   OAuth 2 → `Security.Auth` profile, variables → env files with secrets in the private file,
   descriptions) and environments; `pm.*` → `client.*` script translation with
   `// TODO(postman):` lines and an import report; cURL (bash and cmd quoting) in File ▸
   Import… and by pasting into the editor; drag & drop on the sidebar. Validated against a
   live corpus of public collections — see [postman-compatibility.md](postman-compatibility.md).
3. **TLS and network** — JetBrains `SSLConfiguration` (PKCS#12 client certificates with the
   passphrase in the Keychain, `verifyHostCertificate`), Keychain identities and custom CAs per
   host (Teapot extensions), HTTP / HTTPS / SOCKS proxy with a no-proxy list; Network Settings
   window (⌥⌘N).
4. **Connection timeline** — DNS / connect / TLS (version, cipher, certificate chain) /
   request / TTFB / download per hop, HTTP version, connection reuse, redirect chain.
5. **WebSocket and SSE** — `WEBSOCKET` with `===` and `=== wait-for-server`, a live message
   log with timestamps, pretty JSON and a send box; `text/event-stream` responses stream into
   an Events tab; Stop (⌘.) for both.
6. **Code export** — Copy as cURL / Swift / Python / JavaScript `fetch` / Kotlin OkHttp / Go,
   secrets masked unless *Including Secrets* is chosen.

Left for later: a public suffix list for cookie domains, SameSite enforcement, HTTP/3 details
in the timeline (PEM/DER certificates, WebSocket handlers / binary frames and Digest / OAuth 1 /
AWS auth: done in M9).

## M7 — Data and git (done)

1. **Data tab** per request: the resolved iteration table (inline `request.variables.set` arrays,
   zipped by index, JetBrains-compatible; `request.iteration()` / `request.templateValue(i)`),
   CSV files as data sources (RFC 4180, BOM, encodings, `,` / `;` / tab detection, header row →
   variable names) bound with the Teapot comment directive `# @data ./file.csv` (ignored by
   JetBrains), per-row pass / fail kept across runs, *Failed only*, Run All Rows, Run Failed and
   Run Row. A test that expects an error status now makes that exchange a success.
2. **Commit to git** from the app: Source Control window with status, diff, stage / unstage and
   commit through the system `git` (Xcode / Command Line Tools binary inside the sandbox, since
   the `/usr/bin/git` shim refuses to run there). Private env files, cookies and keys are
   excluded, never staged by Stage All and refused at commit time; `.gitignore` entries and
   *Stop Tracking* for them; staged lines are scanned for secrets. No push / pull.
3. Demo server status lines use RFC 9110 reason phrases (`200 OK`).

Left for later: Numbers / Excel data sources (M8: Numbers declined, see there), editing CSV cells in the app, push / pull / branches / history, hunk staging, repositories whose root is
above the opened folder.

## M8 — iPad and extras (done)

1. **iPad app** (iPadOS 26, iPad only, bundle id shared with the Mac app): the Mac app's SwiftUI
   views and models compiled for both platforms (`App/Sources`, plus `App/macOS` and `App/iOS`);
   folders from the document picker (iCloud Drive, On My iPad, file providers such as git client
   apps) kept with bookmarks; `UITextView` editor with the shared highlighter; editor, Send,
   response tabs, environments, Data tab; tools as sheets; menu bar keyboard shortcuts.
   No Source Control on iPad (no git executable on iPadOS); OAuth via `ASWebAuthenticationSession`
   (custom-scheme redirects recommended, loopback not verified on iPad).
2. **Built-in mock server**: `NWListener` on 127.0.0.1 and a user-chosen port, routes from
   `# @mock` inline responses / files and JetBrains `<>` response references in `.http` files and
   from OpenAPI examples or schema samples; `Prefer: code=…, example=…`; CORS; start / stop and a
   request log in both apps.
3. **Numbers data sources — not feasible cleanly**: `.numbers` is a private IWA (Snappy + protobuf)
   format and AppleScript would need extra entitlements; documents are detected and the Data tab
   explains the CSV export and binds the exported file.

Left for later: git on iPad (a pure-Swift git or a hand-off to a git client app), keep-alive / TLS / templated responses in the mock server,
recording real responses into `<>` files, Excel import.

## M9 — Polish and parity (done)

1. **Auth parity** — Digest (RFC 7616 / 2617, JetBrains `Authorization: Digest user pass`, one
   challenge round-trip), OAuth 1.0a (`# @oauth1`, HMAC-SHA1 / 256 / 512, PLAINTEXT) and AWS
   Signature V4 (`# @aws-sigv4`) in TeapotCore; Postman `digest` / `oauth1` / `awsv4` and cURL
   `--digest` / `--aws-sigv4` mapped. The two Postman Echo auth requests pass.
2. **Importer translations** — `replaceIn`, `responseTime`, request header edits,
   `setNextRequest(null)` → `client.stopRun()`, `tv4` / `jsonSchema` → `jsonSchema.validate`
   (draft-07 subset on the OpenAPI schema validator). Corpus re-run: 147/172 → 150/172 tests,
   244 → 4 TODO lines.
3. **Certificates** — PEM / DER certificate + key (`clientCertificateKey`) combined into an
   in-memory PKCS#12 identity (no Keychain items, no private API).
4. **Data loops** — `# @pre-request-per-row` (Teapot; JetBrains semantics stay the default) with a
   toggle in the Data tab; columns sized to their content.
5. **WebSocket** — response handlers on the message log (`response.messages`), binary frames
   from `=== binary` (base64 or `< ./file`) and the send box.
6. **iPad** — editor gutter with ▶ run markers, GraphQL completion panel, opaque iOS app icon.

Left for later: `setNextRequest("name")`, `oauth_body_hash` / RSA-SHA1, presigned / chunked
SigV4, Digest nonce reuse, per-message WebSocket handlers, Hawk / NTLM.

## M10 — Record a flow (done)

1. **HAR import**:
   - HAR 1.2 (Chrome, Safari, Firefox) or several pasted cURL commands (bash and cmd) become one
     `.http` file, in chronological order;
   - toggles for static assets, analytics / tracking hosts and browser internals (preflights,
     `data:` / `blob:` / extension URLs, WebSockets, service worker);
   - a host filter that defaults to the first-party API hosts;
   - JSON / form / multipart bodies; browser-noise headers dropped;
   - optional `<>` response examples.
2. **Automatic correlation** (TeapotCore, tested on many edge cases):
   - sources: response JSON paths, headers, `Location` URLs, hidden inputs, CSRF meta tags;
   - uses: path, query, headers, Bearer / Basic, JSON, form and multipart fields;
   - the value is rewritten to `{{name}}`, and the producing request gets `client.global.set`;
   - trivial values are ignored; timestamps count only on exact reuse;
   - JWTs and opaque tokens are recognised;
   - a review list (masked value, source → uses, accept / reject);
   - values that are only sent become env variables, and secrets go to the private env file /
     Keychain;
   - status-class tests on every step, plus a goal assertion.
3. **Scenario runs and schedules**:
   - `# @scenario stop-on-failure fresh-cookies` and Run File as Scenario;
   - an in-app scheduler (macOS; iPad in the foreground): every N minutes, hourly or daily, per
     file + environment;
   - local notifications on failure, with permission asked only when they are turned on;
   - run history in `.teapot/runs/` inside the folder: one JSON file per run, the newest 200 per
     file, masked, never committed, readable by other devices through iCloud Drive;
   - CI with JetBrains `ijhttp` in [docs/ci-ijhttp.md](ci-ijhttp.md).
4. **Demo and tests**:
   - the demo server's `/shop/*` flow: login token + cookie, CSRF, cart, item, address, order,
     status;
   - a committed fictional HAR fixture (127.0.0.1);
   - an end-to-end test: import → run against the demo → all steps pass with fresh values;
   - unit tests for the filter, correlation, multi-cURL, scheduler timing (injected clock) and the
     run log.

Left for later: an iPhone app that shows `.teapot/runs/` and has Run Now (M11), and our own CLI
runner. Also: correlation of values that are encoded differently or derived, GraphQL-aware
correlation, and recording WebSocket / SSE steps.

## Later / ideas

- Own CLI runner (until then, JetBrains' `ijhttp` runs the same files in CI, without
  Teapot-only extensions).
