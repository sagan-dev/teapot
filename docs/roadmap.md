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
  Code + PKCE (`ASWebAuthenticationSession`; the profile's exact redirect URI, default
  `http://localhost:3000`, received by an `NWListener` on every platform, or the app's scheme), Client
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
   with the same loopback listener as the Mac (the sheet keeps the app in the foreground and is
   closed when the code arrives), or the app's scheme.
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

Left for later: an iPhone app that shows `.teapot/runs/` and has Run Now (done in M11), and our own CLI
runner. Also: correlation of values that are encoded differently or derived, GraphQL-aware
correlation, and recording WebSocket / SSE steps.

## M11 — iPhone and iPhone Duo (done)

1. **One app for iPhone and iPad**: the iOS target (`TeapotPad`, bundle id `dev.sagan.teapot`)
   runs on iPhone too (device family 1, 2); iPhone in portrait and landscape.
2. **Compact layout** (compact width or height: iPhone, folded iPhone Duo, landscape iPhone,
   narrow Split View), made for running requests:
   - collections and files → request card: method + URL, environment, a big Send, the response
     (body, headers, tests, timeline, console), Copy as cURL / code;
   - Run All and Run File as Scenario; read-only run history from `.teapot/runs/` with Run Now;
   - editing is limited to the **Form** (URL, query, headers, body fields; written back into the
     `.http` file in place) and the **Data** table (CSV values, add / delete rows, run one row);
   - the request's `.http` text is read-only and highlighted; *Edit Full Screen* only in regular
     width;
   - environment variables are read-only, but **missing values can be added** from the request
     (running needs them); secrets stay in the Keychain;
   - kept: JWT inspector, OAuth + Keychain, cookie list with Clear, GraphQL schema explorer
     (read-only), OpenAPI browse + run via the form, network settings (read-only), paste **one**
     cURL as a quick request.
3. **Hidden in compact, and why**:
   - HAR import and correlation review, Postman import, pasting several cURL commands: a review
     of many requests needs a wide table;
   - the mock server: a server bound to a phone that sleeps in a pocket is not useful (it still
     starts for the samples, see below);
   - schedules: an iPhone suspends apps in the background, so the Mac runs them; the iPhone shows
     their history and Run Now;
   - git: there is no `git` on iOS (as on iPad);
   - the full code editor: regular width only.
4. **Regular width** (iPad, unfolded iPhone Duo): the iPad UI with the full editor, on iPhone
   hardware too.
5. **Fold / unfold continuity**: the size classes of the same window change; both layouts read
   the same workspace, so the selected request, the last response, a running scenario and the
   scroll positions stay. Folding while editing saves the file and opens the card of the request
   under the caret; unfolding selects that request in the editor.
6. **Form ↔ `.http`, lossless both ways** (TeapotCore `RequestFormEditor`): every edit is a
   minimal patch of the request's own ranges (UTF-16 offsets, original line endings), so
   comments, `# @directives`, scripts, `{{variables}}`, other requests, unknown headers and body
   formatting are kept; round-trip tests over every request of the samples.
7. **Several windows** (iPad and iPhone Split View): one workspace per window, menu commands for
   the focused window, saves seen by the other windows, one schedule timer per folder.
8. **Fixes from the iPad 1.0 TestFlight build**:
   - the "drag pill" over Send / Examples was the response status pill squeezed to one character
     and drawn as a tall glass capsule; the response header now keeps status, time and size on
     the first row, moves badges to a second row and turns the tabs into a menu when they do not
     fit;
   - folder-relative paths survive the `/private/var` ↔ `/var` symlink (`FolderPath`);
   - "Unresolved: …" belongs to the current request and sits next to it, not over the response;
   - the OpenAPI samples run against the built-in mock server (`mock` environment, started by
     Open Samples on iOS; a Start hint on the Mac);
   - Environments ▸ + Variable is a page in the same sheet with Cancel / Add, never a second
     dimmed sheet; fixed Mac widths are gone from iOS sheets; code fields have no
     autocapitalization, autocorrection or QuickType;
   - compact lists use the 36 pt row density of the iPad sidebar.
9. **Inline variables** (macOS, iPad, iPhone): the unresolved names of the request are tappable;
   a small form (a sheet with a detent on iPhone) takes the value — secure for secret-looking
   names — the scope (environment / `$shared` / runtime) and where to store it (env.json, private
   env, Keychain; secrets never default to the committed file); Add opens the next one; Add all…
   and Add & Send. Env files are now edited with minimal diffs (`JSONTextEditor`).

Not verified on hardware: no iPhone Duo Simulator exists, so folding was tested with the Debug
`-TeapotFoldDemo regular,compact` hook on an iPhone Simulator and with unit tests of the layout
and request-reference logic. Tapping a red `{{token}}` inside the code editor is not wired yet
(the request bar and the card's URL are).

## M12 — Start an API from zero (done)

1. **New Request** (⌘T), **New HTTP File** (⌘N), **New Folder**, from a URL or a pasted cURL command.
2. **New API…**: a `.http` file, environments with a URL variable and authentication (secrets in the private env file or the Keychain), optionally an empty OpenAPI spec. Every file it creates or changes is listed before Create.
3. **Find OpenAPI…**: from a docs page, base URL or spec URL to the spec (Swagger UI / Redoc configs, `service-desc` links, well-known paths), within a request budget, with an optional header sent only to the entered host. See [openapi-discovery.md](openapi-discovery.md).
4. **Add Operation to Spec**: method, path, tag and JSON examples written into a spec file in place.
5. **Templates** instead of Open Samples; **HTML / XML** Pretty and sandboxed Preview.

## M13 — Request tabs

The principle: **left = what we send, right = what comes back**, with the two panes symmetric.

1. **Raw | Tabs** on the request pane, like Tabs | Raw on the response pane.
   - Raw is the `.http` editor and stays the default, so power users see no change.
   - The mode and the last tab are remembered.
   - Later: a "Resolved" option inside Raw, showing the exact bytes to be sent (variables resolved, secrets masked).
2. **Tabs**, on the same overflow tab bar as the response pane:
   - core: Params, Headers, Body, Auth, Cookies;
   - dynamic: JWT, Scripts, Data, Tests.

   Tabs with content come first, as in `TabBarModel.arrange`. The labels have no counts: counts go in the accessibility label and in the section title ("3 headers"). The indicators are dots: Tests red or green after a run, JWT red when expired and amber under 5 minutes. JWT only shows when the request carries a token. Cookies is a viewer, disabled when empty. The others are editors and stay enabled.
3. **Every edit is a minimal patch** of the request's text: `RequestFormEditor` for Params, Headers and Body, `RequestAuth` for Auth, `RequestScriptEditor` for Scripts. Comments, ordering and everything outside the edited lines stay byte-identical. What a tab cannot edit safely is shown read-only, with **Edit in .http**:
   - `< file` bodies, GraphQL and WebSocket;
   - encoded Basic, `# @oauth1` and `# @aws-sigv4`;
   - several script blocks, or one-line script blocks.
4. **Auth** (Figma "Request – Auth"):
   - **Type**: Inherit (nothing in the request; labelled "from collection" when the request matches an OpenAPI operation, else "from folder/profile"), No auth (`# @no-auth`, a plain comment to JetBrains), Bearer, API key, Basic, Digest, or OAuth 2.0 / OpenID Connect (an `$auth.token` profile), written as the matching header.
   - **Active scheme**: the profile, its kind ("OpenID Connect · Authorization code + PKCE"), the session (a dot: green, amber under 5 minutes, red when expired or signed out; who is signed in; how long the access and refresh tokens last), Inspect JWT, Sign in / Sign out, the granted scopes, and what is sent with the secret masked.
   - **Operation security**: when the request's method and path match an operation of a loaded collection, its requirements (the operation's, else the spec's) as OR alternatives with AND groups on one row, each ✓ when the request satisfies it (scheme and scopes) or "Use this instead". A spec without `securitySchemes` falls back to the collection's default profile, with a note.
   - Nothing is inherited at send time: a `.http` request sends only what it declares, as in JetBrains.
5. **JWT** on the request side. Tokens are found in:
   - the Bearer value (resolved, so `{{accessToken}}` and `{{$auth.token(…)}}` count);
   - other headers and cookies;
   - query parameters and JSON body fields.

   Decoding works as on the response side.
6. **Cookies**: what the jar of the selected environment sends to the resolved URL.
7. iPad uses the same component. The iPhone compact layout keeps its Form.

8. **On / off** for parameters and headers (checkbox in Params, Headers and the iPhone Form). A
   header turned off is commented out in place (`# Name: value`). A parameter leaves the URL and
   becomes a `# &name=value` line under it, after the `?` / `&` continuation lines, so JetBrains
   reads a plain comment and the continuation lines stay intact; turned on again it is appended to
   the query. Commenting a line out in the `.http` text shows it as off in the form. Comments such
   as `# TODO: …` or `# Note: …` are not taken for headers. Off rows are read-only (turn them on to edit).
9. **`{{variable}}` completion** in value fields (Params, Headers, Body fields, Auth, the iPhone
   Form): after `{{` a list of the request's `request.variables` (pre-request script), file
   `@variables`, the environment (secrets masked), `client.global` values and names a response
   handler of the file sets, `$auth.token("profile")` and the dynamic variables. Click / tap,
   Return or Tab inserts (closing braces already there are reused); ↑ ↓ move; Esc hides.
10. **Body type picker**: None, JSON, Form URL-encoded, Multipart, Raw text, GraphQL, Binary file.
    A change writes the `Content-Type` (in place, added or removed), the method (`GRAPHQL`; a GET
    that gets a body becomes POST, with a note) and the body. JSON ↔ form is converted only when
    it comes back the same: percent-encoding both ways (`+` is a space, `{{variables}}` as
    written), numbers only as JSON writes them (`00123`, `+48`, `nan` stay strings), strings stay
    strings and variables stay quoted. Nested values, a top-level array, duplicate keys, a string
    that would come back as a number or `true`, or an unquoted `{{var}}` refuse the conversion
    with the reason. Other changes start from a small template; dropping a body asks first.
    A file body has an editable path. Multipart parts and GraphQL documents are still edited in
    the `.http` text.
11. **OAuth 1.0a and AWS Signature V4** in the Auth tab, as the Teapot directives `# @oauth1` and
    `# @aws-sigv4` (M9's signers): one `key=value` line rewritten in place (its `#` / `//` kept),
    optional keys removed when emptied, signature method and placement as menus. A directive with
    keys the tab does not know stays read-only. JetBrains sends such requests unsigned.
    Secret keys (consumer secret, token, token secret; secret key, session token) are secure
    fields (hold the eye to see the value) and never take a literal silently: a value typed or
    pasted there opens *Move to secrets* (the default action): the value goes to the selected
    environment's Keychain (or iCloud Keychain, or the private env file) under an editable name
    and the directive gets `{{name}}`. One transaction (`AuthSecrets.move`): text made in memory,
    secret stored, env files saved, `.http` saved; any failure puts the secret store, the env
    files and the text back. A name that already holds another value (environment, shared
    values, the file's `@variables`) is refused, never overwritten. The Keychain item is updated
    in place, so a failed write keeps the old value. The private env file in a git folder that
    does not ignore it is added to `.gitignore` (as the New API wizard does), or a warning says
    the secret could be committed. Writing it into the `.http` file is a separate, explicit
    button; a literal already in the file gets a warning with the same move.
12. **Added when sent**, greyed under the headers: Host, User-Agent, Accept, Accept-Encoding,
    Connection, Content-Type / Content-Length for a body, the jar's cookies (values masked) and what
    `# @oauth1` / `# @aws-sigv4` / Digest add (credentials masked). Read-only; *Override* writes the
    header into the request (not for Content-Length, Cookie and signatures). Accept-Language is not
    listed: the system decides it.
13. **Expired token chip** above the request tabs (and on the iPhone card): a JWT of the resolved
    request is past its `exp`, or the last answer to the request was 401 while it carries
    credentials. *Re-run POST /login* runs the request whose response handler sets the variable
    (`client.global.set("token", …)`, nearest above, else below) and then this one; only the
    variable that holds the expired JWT counts (for a 401, those in the credential headers).
    Anything but a GET or a POST that looks like signing in asks first. A 401 or a token from a
    run in another environment shows no chip (no dev login re-run against prod). For
    `{{$auth.token("id")}}` it is *Refresh & Re-run* (refresh, else sign in; a failure is shown).
    A token from the environment only gets the hint to update it there.

Open after M13 (from the reviews):
- **Signing directives (U4).** Each edit of an OAuth 1.0a / SigV4 field rewrites the whole
  `# @oauth1 …` / `# @aws-sigv4 …` line through `AuthTagParser.format` (spacing and quoting
  normalised, e.g. `{{$random.integer(1, 9)}}` gets quotes): keep the line's own spelling for
  the pairs that did not change. Done in M13: same pairs written differently are not rewritten;
  OAuth 1.0a → Bearer takes the existing Authorization header over (no second header); Bearer →
  OAuth 1.0a comments the header out instead of deleting it (switching back adds a new header
  above the comment: re-enabling it would be nicer).
- **`AuthSecrets.move`.** A failed rollback (`try?`) is silent: report it as an error. When
  `envScopes.save` writes one of two env files and then fails, the rollback does not save the
  first one again.
- **`.gitignore`.** The entry added before the move is not removed when the move fails
  (harmless). Detection needs `.git` in the opened folder: look for it up the tree, so a
  sub-folder of a repository is warned about too. Patterns with a `/` in the middle are skipped.
- **`KeychainSecretStore`.** The `errSecDuplicateItem` path deletes both kinds
  (`SynchronizableAny`) but restores only one when both existed. Local items use
  `AfterFirstUnlock`; `synchronizable: false` should be `…AfterFirstUnlockThisDeviceOnly`.
  iCloud Keychain needs the signed app (data protection keychain); the unsigned Debug build
  refuses it, so local ↔ iCloud was checked only as "a refused switch keeps the local value".
- **form → JSON.** A form value `5` comes back as the number 5 (form values have no types;
  JSON → form refuses the string "5" so a round trip never changes it).
- **Expired token chip.** `tokenRerunError` belongs to the workspace, so an old error can show
  on another request's chip: tie it to the request. `RowKey` is the request's position in the
  file, so after reordering a 401 can move to another request: key by name or content.
- **Added when sent.** Builds and signs the request on every redraw (Keychain reads, `< ./big.bin`):
  cache per text + environment, or debounce. Of the signing headers only `Authorization` and
  `X-Amz-Security-Token` are masked.
- **`{{` completion.** Masks Keychain values, the private env file and names that look secret;
  globals set by handlers (e.g. `sessionCookie`) and `@variables` show up to 40 characters.
- **Disabled headers.** `# https://x` or `# Remember: …` in the header section can read as an
  off header: limit to known header names, or require no `//` after the colon.
- **Move to secrets** for Bearer tokens, Basic / Digest passwords and API keys (the same
  `AuthSecrets` core).

Screenshots of 8–13 (light and dark): [docs/screenshots/m13/](screenshots/m13/).

## M14 — One tree (done)

One sidebar tree, **Requests**: folders → `.http` files → requests. The Collections and HTTP
Files sections are gone; History and Templates stay, collapsible.

1. **A spec belongs to a folder** and is optional: a spec file in the folder, a URL (with
   Refresh) or Find OpenAPI. The folder shows a spec badge (OpenAPI version, name, age of the
   download, Refresh).
2. **Requests link to operations automatically**, by method + path template (`{{id}}` matches
   `{id}`, the server's base path may come first). No new syntax in `.http` files.
   - a linked request gets completion (paths, query, headers, `Content-Type`, JSON body keys),
     a spec check before sending ("Missing required field `name`"), a check of the response
     ("Status 418 is not described in the spec"), a Docs panel next to the editor, and the
     spec's auth profiles and mock;
   - **drift**: a request whose operation was removed from the spec gets ⚠ (Stop Flagging);
     a request to the spec's API with no operation gets *undocumented* (Add to Spec…).
     A base such as `{{baseUrl}}` counts as the spec's API when it is a server's host or when
     at least half of the folder's requests to it are linked, so a shared `{{baseUrl}}` to
     other APIs is not flagged.
3. **Unused operations** are greyed in the tree, grouped by tag. Clicking one opens its preview;
   *Add to File…* turns it into a request in a chosen `.http` file, with a preview first.
   The filter menu has *Show Unused Operations* (off by default; the folder shows "12 unused")
   and *Show Only Drift*.
4. **Migration**: collections become specs attached to the folder whose requests use them (the
   nearest common folder inside the spec file's folder), else to the spec file's folder or the
   root. Nothing is written into `.teapot/collections.json` until the user adds a request from a
   spec or attaches a spec themselves. Removed operations are remembered outside the folder
   (Application Support), never in the user's repo.
5. New API, Find OpenAPI and Add Operation attach to a folder; "Inherit from collection" is
   "Inherit from folder spec".

6. **An imported API is one node.** Find OpenAPI, Attach by URL and New API put the spec (and
   New API's `.http` file) into a new folder named after the API (`info.title`, safe for the
   file system, " 2" on a clash); "New folder named after the API" can be turned off to attach
   to the chosen folder. "Add to File…" writes into that folder. A spec of the opened folder
   (earlier attachments, not moved) is itself a collapsible row with its unused operations under
   it. Two specs of one folder with the same text show "· duplicate" and offer "Move Duplicate to
   Trash…". Selected rows draw accent colours in the selection's white (`RowTint`).

Core: `SpecLinker`, `SpecAttachment`, `SpecSnapshotStore`, `RequestTree`, `SpecCheck`,
`SpecCompletion` in TeapotCore (`OpenAPI/SpecTree.swift`, `OpenAPI/SpecCheck.swift`).

Open after M14:
- Linking is by method + path only: two specs with the same path in one folder go to the one
  with more literal segments, then the nearer folder.
- The Docs panel is hidden in compact width (iPhone); there the spec check is in the bar above
  the editor.
- Only JSON bodies are checked against the schema; form and multipart bodies only for being
  there and for their Content-Type.

Screenshots (light and dark): [docs/screenshots/m14/](screenshots/m14/).

## Later / ideas

- Own CLI runner (until then, JetBrains' `ijhttp` runs the same files in CI, without
  Teapot-only extensions).
