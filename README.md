# 418 Teapot

A native HTTP client for macOS (iPadOS later) that speaks the JetBrains HTTP Client
`.http` format. Files live in your own folder (and your git repo); the app never
locks them into a database.

![M3: an OpenAPI operation as a generated form](docs/m3-form.png)

## Requirements

- macOS 26 or later (Liquid Glass UI, no back-deployment), iPadOS 26 later
- Xcode 26+ (built with Xcode 27.2 / Swift 6.4), Swift 6 language mode, strict concurrency
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) — the `.xcodeproj` is generated, not committed

## Dependencies

| Package | Version | License | Used for |
|---|---|---|---|
| [Yams](https://github.com/jpsim/Yams) | 6.x (resolved 6.4.1) | MIT (bundles libyaml, MIT) | Reading YAML OpenAPI specs |

Everything else uses Apple frameworks (Foundation, SwiftUI, JavaScriptCore, CryptoKit).
JSON specs are read by TeapotCore's own order-preserving parser.

## Build & run

```sh
# Core library + tests (no network needed — tests use an in-process HTTP server)
cd Packages/TeapotCore
swift test

# macOS app
cd ../..
xcodegen generate
xcodebuild -project Teapot.xcodeproj -scheme Teapot -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build-dd/xc build
open ".build-dd/xc/Build/Products/Debug/418 Teapot.app"
```

Or open `Teapot.xcodeproj` in Xcode and press ⌘R.

Signing: the project uses automatic signing with team `7B8BP7RMGN`, but
`CODE_SIGN_IDENTITY = "-"` ("Sign to Run Locally"), so local builds are ad-hoc
signed and need no provisioning profile. Switch to an Apple Development /
Developer ID identity when distributing.

On first launch choose **Open Folder…** (any folder with `.http` files) or
**Open Samples** (copies `samples/` into the app container so it is editable).

Debug launch arguments (used for screenshots):
`-TeapotOpenSamples YES` opens the samples, `-TeapotAutoRun <name>` runs the
request with that `###` title or `# @name`, `-TeapotResponseTab Tests` preselects
a response tab, `-TeapotOpenOperation placeOrder` opens an OpenAPI operation by
operationId (with `-TeapotOperationTab Form|.http|…`, `-TeapotFillExample YES`,
`-TeapotSendOperation YES`), `-TeapotSearch "post"` prefills the sidebar search.

## Layout

```
project.yml                       XcodeGen spec (app target "418 Teapot", bundle id dev.sagan.teapot)
Packages/TeapotCore/              platform-neutral Swift package (macOS 26 / iOS 26)
  Sources/TeapotCore/
    Models.swift                  HTTPFile, HTTPRequestDefinition, BodyPart, RequestScript, SourceRange
    HTTPFileParser.swift          .http parser (line/column ranges for every request)
    Environments.swift            http-client.env.json + http-client.private.env.json
    VariableResolver.swift        {{var}} substitution, dynamic $variables
    RequestBuilder.swift          definition + variables → PreparedRequest (+ cURL export)
    HTTPExecutor.swift            URLSession execution, timing, size, redirects, timeout
    ScriptEngine.swift            JavaScriptCore: client / request / response / crypto / $random
    RequestRunner.swift           pre-request scripts → loop iterations → send → handlers; Run All
    LoopPlanner.swift             array variables → iterations (zipped by index)
    JSONValue.swift               structured script values, {{users[*].id}} paths
    GlobalVariableStore.swift     client.global (persisted per folder)
    JSONFormatter.swift           order-preserving JSON pretty printer
    SyntaxHighlighter.swift       tokenizer for the editor (UTF-16 ranges)
    OpenAPI/
      SpecValue.swift             ordered JSON/YAML values, JSON parser, YAML via Yams, JSON pointers
      OpenAPIModel.swift          document, servers, operations, parameters, bodies, responses, security
      Schema.swift                resolved JSON Schema (allOf merged, oneOf/anyOf kept), allOf merge
      OpenAPIParser.swift         3.0/3.1 parser, $ref resolution (local + relative files)
      ParameterSerializer.swift   style/explode serialisation (matrix, label, form, simple, …)
      OperationRequest.swift      form state → .http request, prefill, examples, validation, auth
      SchemaValidator.swift       JSON Schema subset validator (contract check)
      SchemaSampler.swift         example values generated from schemas
      OperationSearch.swift       token search across collections
      StructuralDiff.swift        example vs actual: missing / extra / type mismatch
      Collections.swift           .teapot/collections.json, spec file discovery
  Tests/TeapotCoreTests/          Swift Testing suites + local NWListener test server
App/
  Sources/                        SwiftUI macOS app
    TeapotApp.swift               scene, menus (⌘↩ run, ⇧⌘O open folder), Settings
    Workspace.swift               @Observable state: folder, files, envs, running, history
    ContentView.swift             NavigationSplitView, toolbar, environment picker, welcome
    SidebarView.swift             HTTP FILES list (files → requests), filter, history
    EditorPane.swift              request bar, editor, status bar
    CodeEditor.swift              NSTextView editor + gutter (line numbers, ▶ Run markers)
    ResponseView.swift            Iterations list, status, Body / Headers / Raw / Tests / Console, contract badge
    CollectionsModel.swift        collections (load, add file/URL, settings), operation sessions, runs
    OperationView.swift           operation request bar, tabs, server picker, .http preview
    SchemaForm.swift              Form tab generated from parameters and the body schema
    OperationTabs.swift           Params / Headers tables, Auth, Body, Examples (+ compare with actual)
    ZebraTable.swift              the shared table style (zebra rows, vertical separators)
    MethodBadge.swift             36 pt method badge (DELETE → DEL)
    Theme.swift                   colours from the Figma file, formatting helpers
  Resources/Assets.xcassets       placeholder icon (tools/make-icon.swift)
samples/                          demo.http, scripts.http, loops.http (httpbin.org), local.http, env files,
                                  teashop.openapi.yaml (3.1), kettle.openapi.json (3.0), shared/problem.yaml
docs/roadmap.md                   M2–M6
```

## Architecture

- **TeapotCore** has no UI and no AppKit dependency, so the iPad app (M6) reuses
  parser, environments, variable resolution, execution and the tokenizer as-is.
- **Parser** is a line-based state machine (preamble → request line → headers →
  body → handlers) per `###` block. Every request keeps its block range and the
  exact range of its request line, which the editor uses for gutter Run markers
  and for "run request under cursor".
- **Variables** resolve in this order: dynamic (`$uuid`, `$timestamp`,
  `$isoTimestamp`, `$randomInt`, `$random.*`, `$env.NAME`) → loop value of the
  current iteration → `request.variables` set by the pre-request script → in-place
  `@var` of the file → selected environment (private file merged over public, over
  `$shared`) → `client.global`.
  Values may reference other variables (bounded recursion). Unresolved variables
  in the URL stop the request; elsewhere they are sent as-is and reported.
- **Execution** uses an ephemeral `URLSession` (cookies kept for the app session,
  no cache). A per-task delegate decides on redirects and records the protocol
  (`http/1.1`, `h2`). Duration is wall-clock to the last byte; size = body +
  approximate header bytes.
- **Editor**: an `NSTextView` (TextKit 1) instead of the macOS 26 SwiftUI
  `TextEditor` + `AttributedString`. Reason: recolouring on every keystroke, a
  ruler with clickable Run markers, caret-line tracking and programmatic caret
  moves are first-class in AppKit and still awkward/expensive in `TextEditor`.
  The tokenizer lives in TeapotCore so a UITextView editor on iPad can share it.
- **Sandbox**: the app is sandboxed (`network.client`,
  `files.user-selected.read-write`). The opened folder is remembered with a
  security-scoped bookmark. ATS allows arbitrary loads — an HTTP client has to
  reach plain-http and local servers.
- **Files** autosave 0.8 s after the last edit (and on ⌘S / quit); the folder is
  the source of truth.

## `.http` support

| Feature | Status |
|---|---|
| `###` separators (text = request name), `# @name` | ✅ |
| `METHOD URL [HTTP/x]`, bare URL → GET, custom uppercase methods | ✅ |
| Indented `?`/`&` URL continuation lines | ✅ |
| Headers, blank line, body (trimmed) | ✅ |
| `< ./file` body parts (also inside multipart bodies) | ✅ (`<@` read as plain file) |
| `#` and `//` comments | ✅ |
| `@var = value` in-place variables | ✅ |
| `{{var}}` + dynamic variables | ✅ |
| `# @no-redirect`, `# @timeout N` | ✅ |
| `< {% %}` / `> {% %}` / `< file.js` / `> file.js` scripts | ✅ executed in JavaScriptCore (M2) |
| Loops over array variables (`request.variables.set("x", [...])`) | ✅ (M2) |
| `<> previous-response` refs | ignored |
| `GRAPHQL` | sent as JSON POST `{ "query": … }` |
| `WEBSOCKET`, `GRPC` | parsed, not runnable |

## Scripts (M2)

Scripts follow the [JetBrains HTTP Client](https://www.jetbrains.com/help/idea/http-client-reference.html)
API. Each script runs in a fresh JavaScriptCore context; state that outlives a script
(per-request variables, globals) lives on the Swift side.

- **Pre-request** scripts (`< {% %}`, `< ./file.js`) run once before the request is
  built. A script error stops the request.
- **Response handlers** (`> {% %}`, `> ./file.js`) run after every response — once
  per loop iteration. A handler error keeps the response and is shown in Console.
- Scripts are stopped after **10 s** (runaway loops; see the timeout note below). Errors are reported with the
  line in the `.http` file (or the `.js` file) and never crash the app.
- `client.global` values are stored per opened folder in the app's Application
  Support container, never in your folder or repo. *Request ▸ Clear Global
  Variables* removes them.

### Loops

When a pre-request script sets an array and the request uses it, the request is sent
once per element:

```
### Add a stamp to 3 cards (loop)
< {%
  request.variables.set("cardCode", ["K7Q2-9XLP", "B2M8-4QWE", "Z9P1-7RTY"])
%}
POST {{baseUrl}}/post
Content-Type: application/json

{ "cardCode": "{{cardCode}}", "count": 1 }
```

- Several arrays used in one request are **zipped by index** (parallel arrays); the
  run stops at the shortest array and Console shows a warning when lengths differ.
- Paths into arrays of objects loop too: `{{users[*].id}}`, `{{users.id}}`
  (a JSONPath subset: `.prop`, `[n]`, `[*]`, `['key']`, optional `$.` prefix).
  Paths into single objects work for request variables and globals (`{{auth.token}}`).
- `request.iteration()` is the 0-based index; `request.templateValue(n)` returns the
  current value of the *n*-th loop expression of the request (in order of first
  appearance), so with one array `request.templateValue(0)` is the current element.
- Only arrays from `request.variables` loop; arrays in globals or environments are
  substituted as JSON. There is no `request.run` / `client.exchange`.
- The response panel lists iterations (`#3 · 409 Conflict`) with a summary
  (`12 ok · 2 failed`); after the run the first failure is selected.

### Supported JavaScript API

| Object | Members |
|---|---|
| `client` | `global.set/get/clear/clearAll/isEmpty`, `global.headers.set/clear`, `variables.global`, `test(name, fn)`, `assert(cond, message)`, `log(...)`, `exit()` |
| `request` (pre-request) | `variables.set/get`, `environment.get`, `iteration()`, `templateValue(i)`, `method`, `url.getRaw()/tryGetSubstituted()`, `body.getRaw()/tryGetSubstituted()`, `headers.all()/findByName(name)` → `name`, `getRawValue()`, `tryGetSubstitutedValue()` |
| `request` (handler) | all of the above plus `url()`, `body()`, header `value()` (values as sent) |
| `response` | `status`, `body` (parsed for `application/json` / `+json`, string otherwise), `headers.valueOf(name)/valuesOf(name)/all()`, `contentType.mimeType/charset` |
| `crypto` | `md5()`, `sha1()`, `sha256()`, `sha384()`, `sha512()` and `crypto.hmac.<alg>().withTextSecret/withHexSecret/withBase64Secret(...)`, with `updateWithText/updateWithHex/updateWithBase64(...).digest().toHex()/toBase64(urlSafe)` |
| helpers | `$random.uuid/email/integer(a,b)/float(a,b)/alphabetic(n)/alphanumeric(n)/hexadecimal(n)`, `$uuid`, `$timestamp`, `$isoTimestamp`, `$randomInt`, `console.log/info/warn/error` |

Not supported (yet): `crypto.subtle`, `crypto.hmac.sha3`, `jwt.*`, `jsonPath(...)`,
`response.cookies()` / `cookiesByName()`, `response.body` as XML DOM or
`TextStreamResponse` (streaming), `request.environment` writes, `setTimeout` /
promises that outlive the script, `require` / modules, non-UTF-8 encodings in
`updateWithText`. Unsupported calls fail with a normal script error.

## OpenAPI collections (M3)

![M3: operation search across collections](docs/m3-search.png)

**Collections** appear in the sidebar above *HTTP Files*:

- Specs are **discovered** in the opened folder by name: `*.openapi.json|yaml|yml` and
  `openapi.json|yaml|yml`. `swagger.json|yaml` is listed with "Swagger 2.0 not supported yet".
- Specs can be **added** with **+** (a file, or a URL that is downloaded when the folder opens;
  the last good download is cached for offline use). Added specs and per-collection settings
  live in `.teapot/collections.json` in the opened folder — plain, sorted JSON you can commit:

  ```json
  {
    "collections" : [
      { "path" : "specs/billing.openapi.yaml" },
      { "url" : "https://api.example.com/openapi.json" }
    ],
    "settings" : {
      "specs/billing.openapi.yaml" : { "authScheme" : "bearerAuth", "server" : 0, "serverVariables" : { "region" : "eu" } }
    }
  }
  ```

  Files picked outside the folder are copied to `.teapot/specs/` (the app is sandboxed and the
  config stays relative). Removing a discovered spec stores it as `"hidden": true`.
- Each collection shows its operation count, operations are **grouped by tag** (both levels
  collapse), each row has the method badge and the path; deprecated operations are struck through.

**Search** (the sidebar search field) looks through all collections: summary, description,
operationId, path, method, tags and parameter names. Every word must match; a method word
filters (`post orders`), paths match by segment with `{param}` wildcards (`GET /teas/42`
finds `/teas/{teaId}`), exact/prefix matches rank above substrings, then plural-insensitive and
subsequence (`plcord` → `placeOrder`) matches. Qualifiers: `method:put`, `tag:brewing`,
`collection:fleet`, `deprecated:yes`. Results show the collection and the matched fields.

**Opening an operation** creates an editable request (kept for the app session):

| Tab | |
|---|---|
| **Form** | Generated from path / query / header / cookie parameters and the body schema: enums → picker with `x-enum-descriptions` / `x-enumNames`, booleans → toggle, integers with a stepper and min/max checks, `date-time`/`date` picker, `uuid` generator, `email`, arrays with add/remove rows, nested objects as indented groups, `oneOf`/`anyOf` → segmented choice (discriminator values as labels), free-form objects → key/value rows, `*` for required, `default`/`const` prefilled, examples as placeholders, *Fill from example*. Validation errors show inline (missing required fields after the first Send); invalid requests are still sent. |
| **.http** | The generated JetBrains request, live. Editing it makes the text the source (banner + *Regenerate from Form*). *Save to .http* appends it to a chosen file (or a new one) with `### summary` and `# @name operationId`. |
| **Params / Headers** | Tables (Enabled ✓ · Name · Value · Description) with the spec's parameters, the headers added by auth/body (read-only), and your own rows. |
| **Auth** | Per collection: default scheme (from the spec's `security` or chosen) and the environment variable names; per operation: inherit / no auth / a scheme. Bearer → `Authorization: Bearer {{token}}`, Basic → `Authorization: Basic {{username}} {{password}}` (encoded when sent, like JetBrains), API key in header/query/cookie → `{{apiKey}}`, OAuth 2 / OpenID Connect → bearer `{{token}}` (sign-in flows are M4). Shows whether the variables exist in the selected environment. |
| **Body** | Content type (JSON, form-urlencoded, multipart fields — `format: binary` parts become `< ./file` — or raw text for other types) and the generated body. |
| **Examples** | Response examples per status and content type (named examples, `application/problem+json` too; generated from the schema when the spec has none) and **Compare with actual**: contract check + structural diff (missing / extra fields, type mismatches) against the last response. |

The base URL comes from the spec's `servers` (picker with server variables) or `{{baseUrl}}`
of the selected environment (default when defined; relative servers are appended to it).
After sending, the response panel shows a **contract badge** — *Matches schema* or *3 issues* —
from validating the JSON body against the documented response schema of that status.

### Supported OpenAPI subset

| Feature | Status |
|---|---|
| OpenAPI 3.0.x and 3.1.x, JSON and YAML (YAML 1.2 core schema for scalars) | ✅ (3.2 read as 3.1) |
| Swagger 2.0 | ❌ shown as "not supported yet" |
| `$ref` to `#/components/...`, relative files (`./shared/problem.yaml#/Problem`), chained refs, recursive schemas | ✅ |
| `$ref` to `http(s)` URLs | ❌ (warning) |
| `$ref` siblings (3.1, e.g. description override) | ✅ |
| `allOf` (merged), `oneOf` / `anyOf` (alternatives), `discriminator` (+ `mapping`) | ✅ |
| `not`, `if`/`then`/`else`, `dependentSchemas`, `patternProperties`, `prefixItems` (first item only), `$dynamicRef` | ❌ ignored |
| `enum`, `const`, `x-enum-descriptions` / `x-enumDescriptions` / `x-enumNames` / `x-enum-varnames` | ✅ |
| `nullable` (3.0), `type: [x, "null"]` (3.1), `exclusiveMinimum` as bool (3.0) or number (3.1) | ✅ |
| `default`, `example`, `examples` (schema arrays, named media-type/parameter examples) | ✅ (`externalValue` not loaded) |
| `format`, `pattern`, length / number / item limits, `readOnly` / `writeOnly`, `deprecated` | ✅ |
| Servers with variables (document, path and operation level) | ✅ |
| Parameters in path / query / header / cookie, `style` + `explode` (matrix, label, form, simple, spaceDelimited, pipeDelimited, deepObject), `allowReserved`, `content` (sent as JSON) | ✅ |
| Request bodies: JSON (`+json`), `application/x-www-form-urlencoded`, `multipart/form-data` (fields; binary parts as file references), others as raw text | ✅ (`encoding` objects ignored) |
| Responses per status (`200`, `4XX`, `default`) and content type, incl. `application/problem+json` | ✅ |
| Security schemes: http basic / bearer, apiKey (header / query / cookie), oauth2 (flows parsed), openIdConnect (parsed) | ✅ (OAuth / OIDC sign-in in M4) |
| `callbacks`, `links`, `webhooks`, response headers' schemas, XML | ❌ ignored |

## Done in M1

- TeapotCore: parser, environments, variables, execution, JSON formatter, tokenizer
- 60 Swift Testing tests (parser edge cases, substitution, env merge, builder,
  execution against a local in-process server incl. redirects and timeouts)
- macOS app: folder sidebar with files and requests, highlighted editor with
  gutter Run markers and ⌘↩, response viewer (status, time, size, Body / Headers /
  Raw, pretty JSON), environment picker, history, Copy as cURL, settings
  (redirects, timeout)

## Done in M2

- TeapotCore: `ScriptEngine` (JavaScriptCore), `RequestRunner`, loop planning,
  persistent globals; 103 Swift Testing tests in total
- macOS app: Tests and Console tabs, Iterations list, Run All (⇧⌘↩), Stop,
  Clear Global Variables; new samples `scripts.http` and `loops.http`

## Done in M3

- TeapotCore: OpenAPI model and parser (3.0/3.1, JSON/YAML), parameter serialisation,
  form → `.http` generation, JSON Schema validator subset, schema sampler, operation search,
  structural diff, collections config; script timeouts without private API in Release;
  157 Swift Testing tests in total
- macOS app: Collections in the sidebar, operation search, operation view with Form / .http /
  Params / Headers / Auth / Body / Examples, server and auth settings per collection, contract
  badge, compare with actual, save to `.http`; zebra tables everywhere
- Samples: `teashop.openapi.yaml` (3.1), `kettle.openapi.json` (3.0), `shared/problem.yaml`

## Not done yet / known limitations

- Pre-request scripts run **once** per request, before loop expansion (not once per
  iteration); `request.iteration()` is `0` there.
- Script timeouts in **Release / App Store builds** use public API only: each script
  runs on its own thread; after 10 s the run is reported as timed out, its JavaScript
  context is discarded and every further call into `client` / `request` throws. A
  script stuck in a pure-JavaScript loop (`while (true) {}`) keeps that thread busy
  until the app quits. **Debug builds** define `TEAPOT_SCRIPT_WATCHDOG` and use
  JavaScriptCore's execution-time watchdog, which really terminates the script but is
  declared only in a private header (resolved at runtime), so it must not ship to the
  App Store. For direct (Developer ID) distribution you may opt in by dropping the
  `.when(configuration: .debug)` condition of `TEAPOT_SCRIPT_WATCHDOG` in
  `Packages/TeapotCore/Package.swift`.
- A running script cannot be interrupted by Stop; Stop takes effect between
  iterations/requests (or after the 10 s script timeout).
- Duplicate response headers are merged by `HTTPURLResponse`, so `valuesOf` returns
  one comma-joined value.
- No request tabs (the Figma design has them); the request under the caret is the
  active one.
- No quick open (⌘K) yet.
- OpenAPI: the `.http` tab is two-way only in the sense that hand edits replace the form
  (text → form is not parsed back). Form state lives for the app session only (not saved).
  Specs are not watched for changes (*Reload Collections*). Remote specs cannot use relative
  file `$ref`s. Large specs (thousands of operations) are parsed off the main thread but the
  sidebar lists every operation without virtualisation beyond `List`.
- The contract check validates JSON bodies only and uses the subset above (unknown `format`s pass).
- The editor recolours the whole file on each keystroke — fine for typical
  `.http` files, may need incremental highlighting for very large files.
- Environment files are read from the opened folder root only (JetBrains also
  looks next to each `.http` file).
- Response headers come from `HTTPURLResponse` (case/order normalised, duplicates merged).
- Binary responses are shown as text (no image/PDF preview yet).
- Unsigned (ad-hoc) builds only; no App Store / TestFlight setup.

See [docs/roadmap.md](docs/roadmap.md).

## License

Licensed under the [Apache License, Version 2.0](LICENSE). Copyright 2026 sagan.dev.

## Trademark

The name “418 Teapot” and the app icon are not covered by the license. Forks
and redistributions must use a different name and icon.
