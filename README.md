# 418 Teapot

A native HTTP client for macOS, iPadOS and iOS that speaks the JetBrains HTTP Client
`.http` format. Files live in your own folder (and your git repo); the app never
locks them into a database.

![M7: a request driven by a CSV file, one row per iteration](docs/m7-data.png)

## Requirements

- macOS 26 or later (Liquid Glass UI, no back-deployment); iPadOS 26 / iOS 26 or later for the
  iPad and iPhone app (one universal iOS target)
- Xcode 26+ (built with Xcode 27.2 / Swift 6.4), Swift 6 language mode, strict concurrency
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) — the `.xcodeproj` is generated, not committed

## Dependencies

| Package | Version | License | Used for |
|---|---|---|---|
| [Yams](https://github.com/jpsim/Yams) | 6.x (resolved 6.4.1) | MIT (bundles libyaml, MIT) | Reading YAML OpenAPI specs |

Everything else uses Apple frameworks (Foundation, SwiftUI, JavaScriptCore, CryptoKit,
Security, Network, AuthenticationServices).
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

```sh
# iPad app (Simulator; scheme TeapotPad, same bundle id dev.sagan.teapot as the Mac app)
xcodebuild -project Teapot.xcodeproj -scheme TeapotPad -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-dd/xc \
  CODE_SIGNING_ALLOWED=NO build
xcrun simctl install <ipad-udid> ".build-dd/xc/Build/Products/Debug-iphonesimulator/418 Teapot.app"
xcrun simctl launch <ipad-udid> dev.sagan.teapot -TeapotOpenSamples YES
# The same build runs on an iPhone Simulator (compact layout); Debug builds only:
#   -TeapotFoldDemo regular,compact -TeapotFoldDelay 4   simulate unfolding / folding an iPhone Duo
#   -TeapotSceneStyle dark,landscape                     dark iPad in landscape (1376 × 1032 pt at 75 %)
```

Signing: the project uses automatic signing with team `7B8BP7RMGN`, but
`CODE_SIGN_IDENTITY = "-"` ("Sign to Run Locally"), so local builds are ad-hoc
signed and need no provisioning profile. Switch to an Apple Development /
Developer ID identity when distributing.

On first launch choose **Open Folder…** (any folder with `.http` files) or
**Browse Templates**: the runnable examples of `samples/`, read-only (they run from a private
copy that is refreshed from the app on every open). The sidebar lists the templates under any
opened folder too (collapsed; hide them with × or View ▸ Show Templates). A click shows a
template; **Use in This Folder** / **Copy to Folder…** copy the `.http` file (renamed `name 2.http`
on a collision) with the files it references, and add the environments, variables and auth
profiles it needs to `http-client.env.json` (only what is missing; never private values or
secrets), with Undo. Samples copied and edited by 1.0 are offered once: **Save Edited
Samples…** moves the old copy to a folder of yours.

Debug launch arguments (used for screenshots):
`-TeapotOpenSamples YES` opens the samples, `-TeapotAutoRun <name>` runs the
request with that `###` title or `# @name`, `-TeapotResponseTab Tests` preselects
a response tab, `-TeapotOpenOperation placeOrder` opens an OpenAPI operation by
operationId (with `-TeapotOperationTab Form|.http|…`, `-TeapotFillExample YES`,
`-TeapotSendOperation YES`), `-TeapotSearch "post"` prefills the sidebar search,
`-TeapotOpenWindow schema` opens the Schema Explorer (with `-TeapotExplorerType Tea`),
`-TeapotEditorTab Data` opens the Data tab, `-TeapotOpenWindow mock` opens the Mock Server
(a sheet on iPad). These work on iPad too.
Debug builds only: `-TeapotSnapshot <name>` writes PNGs of the open windows to the app
container's `tmp` folder and quits (`-TeapotSnapshotDelay <s>`); `-TeapotDemoRepo YES` builds a
fictional git repository in the container's `tmp` folder and opens it; `-TeapotStartMock YES` starts
the mock server before `-TeapotAutoRun`, and `-TeapotRunAll YES` then runs the whole file (both
apps); `-TeapotImportBase64 <base64>` opens Import with a Postman file or a HAR; `-TeapotDemoSchedules YES`
opens a fresh copy of the samples in the container's `tmp` folder, adds two `shop.http` schedules and
runs them against the demo server (both apps); `-TeapotSidebarDemo YES` expands, collapses and selects
sidebar rows in a fresh copy of the samples; `-TeapotRegression fresh|keep` runs the regression pass of
[docs/release-checklist.md](docs/release-checklist.md) and logs `TPREG` lines (`keep` reuses the previous
copy, for the relaunch check; all three platforms). The iPad screenshots are taken with `xcrun simctl io <udid> screenshot`.
The snapshots are drawn with `cacheDisplay` inside the app (no screen-recording permission), which
cannot draw Liquid Glass surfaces and the main window's list rows: the sidebar, the iterations list
and the status pill come out empty although they render normally on screen.

## Layout

```
project.yml                       XcodeGen spec: targets Teapot (macOS) and TeapotPad (iPadOS), both "418 Teapot",
                                  bundle id dev.sagan.teapot (universal purchase)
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
    LoopPlanner.swift             array variables and data columns → iterations (zipped by index)
    JSONValue.swift               structured script values, {{users[*].id}} paths
    GlobalVariableStore.swift     client.global (persisted per folder)
    JSONFormatter.swift           order-preserving JSON pretty printer
    SyntaxHighlighter.swift       tokenizer for the editor (UTF-16 ranges)
    Recording/
      RecordedExchange.swift      HAR 1.2 parser (Chrome, Safari, Firefox), several cURL commands → exchanges
      RecordingFilter.swift       noise filter (assets, trackers, preflights, browser internals), host summary
      CorrelationEngine.swift     value sources / uses, classification, naming, constants and secrets
      ScenarioBuilder.swift       .http scenario + env files from a correlated recording; RecordingImport session
      Scenario.swift              # @scenario directive, ScenarioRunner, run records
      Schedule.swift              schedules, timing with an injected clock
      RunLog.swift                .teapot/runs/ run files (rotation, masking)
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
      SpecTree.swift              one tree: folder specs, request ↔ operation links, drift, unused operations
      SpecCheck.swift             spec check of requests and responses, spec completion in the editor
      StructuralDiff.swift        example vs actual: missing / extra / type mismatch
      Collections.swift           .teapot/collections.json, spec file discovery
    Variables/
      OrderedJSON.swift           order-preserving JSON for editing env files in place
      EnvironmentStore.swift      env documents, Keychain references, write-back, Security.Auth merge
      SecretStore.swift           SecretStore protocol, Keychain and in-memory stores
      VariableCatalog.swift       every variable with its sources and the winning value
      Redactor.swift              masking of credential headers and secret values
    Auth/
      AuthConfig.swift            JetBrains Security.Auth profiles, $auth.token / $auth.idToken
      OAuthClient.swift           token endpoint grants, PKCE, discovery, device flow
      AuthManager.swift           token cache (Keychain), refresh, sign-in orchestration
      LoopbackRedirectServer.swift  loopback redirect listener (localhost / 127.0.0.1 / ::1)
    JWT/
      JWT.swift                   JWS decode, time claims, JWE detection, token finder
      JWTVerifier.swift           HS/RS/PS/ES verification, PEM / JWK / JWKS keys
    GraphQL/
      GraphQLLexer.swift          tokens with UTF-16 spans, block strings, unicode escapes, {{templates}}
      GraphQLAST.swift            executable + type-system AST with source ranges
      GraphQLParser.swift         recursive-descent parser with error recovery
      GraphQLSchema.swift         schema model (types, directives, applied directives, possible types)
      GraphQLSchemaBuilder.swift  schema from SDL or introspection, introspection query, SDL printer
      GraphQLValidator.swift      spec validation rules, deprecation warnings, suggestions
      GraphQLFederation.swift     @link imports/renames, federation definitions, entities, _entities builder
      GraphQLCompletion.swift     schema-aware completion
      GraphQLFormatter.swift      prettifier (keeps comments and {{templates}})
      GraphQLHTTP.swift           body split (query / variables), request bodies, APQ, responses, error locations
      GraphQLAnalysis.swift       editor diagnostics of GRAPHQL requests in .http files
      GraphQLSchemaStore.swift    .teapot/graphql cache, schema fetcher (introspection / _service)
      GraphQLWebSocket.swift      graphql-transport-ws and legacy graphql-ws client
      GraphQLExecutor.swift       small executor (used by the demo server and tests)
      RequestBuilder+GraphQL.swift  GRAPHQL request → POST JSON / WebSocket subscription
    Cookies/
      Cookie.swift                RFC 6265 Set-Cookie parser, cookie dates, domain / path matching
      CookieJar.swift             jar per environment (LRU, 300), JSON persistence, http-client.cookies
    Network/
      NetworkConfiguration.swift  proxy, TLS settings, client identities, auth challenges
      SSLConfiguration.swift      JetBrains SSLConfiguration + Proxy in env files, PKCS#12 / CA loading
      ConnectionTimeline.swift    task metrics → DNS / connect / TLS / TTFB / download per hop
      ServerSentEvents.swift      incremental text/event-stream parser
      WebSocketRequest.swift      WEBSOCKET scripts (=== / wait-for-server) and client
    Export/CodeExport.swift       Swift / Python / JavaScript / Kotlin / Go code generation
    Data/
      CSV.swift                   RFC 4180 reader / writer (BOM, encodings, `,` `;` tab detection, header row)
      DataBinding.swift           `# @data ./file.csv`, loading, editing the directive in the .http text
    Git/
      GitStatus.swift             `git status --porcelain=v2 -z` parser, identity
      GitDiff.swift               unified diff parser, untracked files as additions
      GitSafety.swift             secret files (private env, cookies, keys), secret patterns, .gitignore edits
      GitClient.swift             runs the system git (macOS): status, diff, stage / unstage, commit
    Mock/
      MockRoute.swift             mock responses, path patterns ({{var}} / {param} / partial segments), routes
      MockRouteBuilder.swift      routes from `# @mock` / `<>` response files of .http files and from OpenAPI
      MockRouter.swift            matching (specificity, Prefer: code / example), OpenAPI example / schema answers, CORS
      MockServer.swift            NWListener HTTP/1.1 server on 127.0.0.1 with a request log
    Import/
      HTTPWriter.swift            imported requests → .http text
      CurlImporter.swift          cURL (bash / cmd quoting) → request
      PostmanImporter.swift       Postman collections v2.0 / v2.1 and environments
      PostmanScriptTranslator.swift  pm.* → JetBrains client.* with TODO(postman) lines
  Sources/TeapotGraphQLDemo/      fictional Tea Shop GraphQL server (HTTP + WebSocket, two subgraphs)
  Sources/teapot-graphql-demo/    `swift run teapot-graphql-demo [port]`
  Tests/TeapotCoreTests/          Swift Testing suites + local NWListener test servers
App/
  Sources/                        SwiftUI views and models shared by the macOS and iPad apps
    Platform.swift                pasteboard / open URL / file picker / split views / control styles per platform
    Workspace.swift               @Observable state: folder, files, envs, running, history
    CommonViews.swift             environment picker, welcome screen, mock toolbar button, Settings
    EditorCommand.swift           programmatic editor edits, line / offset helpers (both editors)
    MockServerModel.swift         mock server state: routes from the folder, start / stop, request log
    MockServerView.swift          Mock Server window / sheet (port, routes, log)
    DebugHooks.swift              Debug-only launch arguments (start the mock, run a whole file)
    SidebarView.swift             HTTP FILES list (files → requests), filter, history
    EditorPane.swift              request bar, editor, status bar
    ResponseView.swift            Iterations list, status, Body / Headers / Raw / Tests / Console, contract badge
    CollectionsModel.swift        collections (load, add file/URL, settings), operation sessions, runs
    OperationView.swift           operation request bar, tabs, server picker, .http preview
    SchemaForm.swift              Form tab generated from parameters and the body schema
    OperationTabs.swift           Params / Headers tables, Auth, Body, Examples (+ compare with actual)
    ZebraTable.swift              the shared table style (zebra rows, vertical separators)
    Workspace+Variables.swift     variables editing, Keychain moves, auth profiles, ASWebAuthenticationSession
    VariablesView.swift           Environments & Variables window
    AuthProfilesView.swift        Auth Profiles window (status, sign in / refresh / sign out, device code)
    JWTInspectorView.swift        JWT Inspector window and the response JWT tab
    GraphQLModel.swift            schemas per endpoint, analysis cache, operation picks, completion
    Workspace+GraphQL.swift       Refresh Schema, Prettify, error locations, _entities request
    GraphQLViews.swift            operation picker, schema status, Errors tab, subscription stream
    SchemaExplorerView.swift      Schema Explorer window (types, entities, Insert field path)
    Workspace+Essentials.swift    cookie jars, network settings, code export, import entry points
    EssentialsViews.swift         Cookies, Timeline, Events (SSE) and WebSocket response views
    EssentialsWindows.swift       Cookie Jar and Network Settings windows
    ImportView.swift              File ▸ Import… sheet (Postman, cURL, HAR) with preview, report and correlation review
    ScheduleModel.swift           in-app scheduler, run history, failure notifications
    SchedulesView.swift           Schedules window (macOS) / sheet (iPad)
    Workspace+Data.swift          iteration previews, CSV binding, row runs and row results
    DataView.swift                Data tab: iteration table, pass / fail per row, Run Failed / Run Row
    MethodBadge.swift             36 pt method badge (DELETE → DEL)
    Theme.swift                   colours from the Figma file, formatting helpers
  macOS/                          macOS only
    TeapotApp.swift               scene, windows, menus (⌘↩ run, ⇧⌘O open folder)
    ContentView.swift             NavigationSplitView, toolbar, git button, windows for tools
    CodeEditor.swift              NSTextView editor + gutter (line numbers, ▶ Run markers)
    CompletionPopup.swift         completion list under the caret
    GitModel.swift / GitView.swift  Source Control (status, diff, staging, commit with secret checks)
    DebugDemoRepo.swift           Debug-only fictional git repository for screenshots
    DebugSnapshot.swift           Debug-only window snapshots for docs
    Info.plist, Teapot.entitlements
  iOS/                            iPad and iPhone
    TeapotPadApp.swift            scenes (one workspace per window), menu bar commands and keyboard shortcuts
    AdaptiveRootView.swift        compact or regular layout from the size classes, fold / unfold, sheets
    PadContentView.swift          regular: sidebar + editor / response (side by side or stacked)
    CompactRootView.swift         compact: collections and files → request card, quick cURL request
    RequestCardView.swift         compact request card: Send, response, Form, Data, read-only .http
    RequestFormView.swift         the Form, written back into the .http file as minimal patches
    CompactDataView.swift         CSV rows: edit, add, delete, run one row
    RunHistoryView.swift          .teapot/runs/ history with Run Now
    CompactTools.swift            read-only variables, network, schema explorer; cookies with Clear; operations
    CodeEditor.swift              UITextView editor with the same highlighting and editor commands
    Info.plist
  Resources/Assets.xcassets       app icon, generated from design/icon-source.png (tools/make-icon.swift)
samples/                          demo.http, scripts.http, loops.http (httpbin.org), local.http, auth.http, env files,
                                  teashop.openapi.yaml (3.1), kettle.openapi.json (3.0), shared/problem.yaml,
                                  graphql.http + graphql/ (Tea Shop schema, two federation subgraphs, a query file),
                                  essentials.http (cookies, redirects, SSE, WebSocket against the demo server),
                                  data.http + data/orders.csv (data-driven orders against the demo server),
                                  mock.http + mock/ (requests answered by the built-in mock server),
                                  recordings/kettle-and-leaf.har + shop.http (a recorded flow and its import)
docs/roadmap.md                   milestones
docs/postman-compatibility.md     Postman import results against public collections
docs/ci-ijhttp.md                 running scenarios in CI with JetBrains ijhttp (GitHub Actions)
docs/run-history.md               the .teapot/runs/ run file format
```

## Architecture

- **TeapotCore** has no UI and no AppKit dependency, so the iPad app (M8) reuses
  parser, environments, variable resolution, execution, scripts, OpenAPI, GraphQL, data and the
  mock server as-is (git is the only macOS-only part).
- **Two app targets, one set of views**: `App/Sources` is compiled into both apps; the few
  platform differences (pasteboard, open / save panels vs. the document picker, split views,
  checkbox / link styles, windows vs. sheets) go through `Platform.swift` and an `openTool`
  environment action; `#if os(macOS)` is used only where an API does not exist on iPadOS.
- **Parser** is a line-based state machine (preamble → request line → headers →
  body → handlers) per `###` block. Every request keeps its block range and the
  exact range of its request line, which the editor uses for gutter Run markers
  and for "run request under cursor".
- **Variables** resolve in this order: dynamic (`$uuid`, `$timestamp`,
  `$isoTimestamp`, `$randomInt`, `$random.*`, `$env.NAME`, `$auth.*`) → loop value of the
  current iteration → `request.variables` set by the pre-request script → in-place
  `@var` of the file → selected environment (private env incl. Keychain → env.json →
  private `$shared` → `$shared`) → `client.global`.
  Values may reference other variables (bounded recursion). Unresolved variables
  in the URL stop the request; elsewhere they are sent as-is and reported.
- **Env files apply per folder**, as in the JetBrains HTTP Client ("For File" environments).
  A `.http` file uses the `http-client.env.json` / `http-client.private.env.json` of its own
  folder, then each parent folder up to the opened one. Each environment comes **whole from the
  nearest folder that defines it** (in either file). That folder's public and private files merge
  as usual (private wins). Variables are not merged across folders: `api/`'s `dev` hides the
  root's `dev`, while an environment only the root defines (`stage`) still applies in `api/`.
  `$shared` comes from the environment's folder. The environment picker lists the environments
  of the selected file's folders. Switching to a file without the selected environment picks the
  first one and says so in the picker. New variables go to the env files the environment comes
  from; if no folder up the chain has env files, they are created next to the `.http` file.
  Keychain items of a subfolder are named `<workspace id>/<subfolder>/<env>/<name>`. Env files
  are re-read when they change on disk. Run All, scenarios and schedules use the env files of
  the file they run. OpenAPI operations use the opened folder's.
- **Execution** uses an ephemeral `URLSession` (cookies kept for the app session,
  no cache). A per-task delegate decides on redirects and records the protocol
  (`http/1.1`, `h2`). Duration is wall-clock to the last byte; size = body +
  approximate header bytes.
- **Editor**: an `NSTextView` (TextKit 1) instead of the macOS 26 SwiftUI
  `TextEditor` + `AttributedString`. Reason: recolouring on every keystroke, a
  ruler with clickable Run markers, caret-line tracking and programmatic caret
  moves are first-class in AppKit and still awkward/expensive in `TextEditor`.
  The tokenizer lives in TeapotCore; the iPad editor is a `UITextView` with the same colours
  and editor commands.
- **Sandbox**: the app is sandboxed (`network.client`, `network.server` for the
  loopback OAuth redirect listener and the mock server, `files.user-selected.read-write`). The opened folder is remembered with a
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
| `GRAPHQL` (query, variables block, `< file.graphql`, `ws://` subscriptions) | ✅ (M5, see below) |
| `WEBSOCKET` (`===`, `=== wait-for-server`) | ✅ (M6); response handlers and `=== binary` (M9) |
| `# @no-cookie-jar`, `http-client.cookies` | ✅ (M6) |
| `SSLConfiguration` in the private env file | ✅ PKCS#12 (M6), PEM / DER + `clientCertificateKey` (M9) |
| `Authorization: Basic user pass` / `Digest user pass` | ✅ (Digest: M9) |
| `# @oauth1 …`, `# @aws-sigv4 …`, `# @pre-request-per-row` (Teapot extensions, comments) | ✅ (M9, see below) |
| `# @data ./file.csv` (Teapot extension, a comment) | ✅ (M7, see below) |
| `<> ./2026-01-01T120000.200.json` response references | ✅ served by the mock server (M8) |
| `# @mock 200` + `# \|` inline response (Teapot extension, a comment) | ✅ (M8, see below) |
| `GRPC` | parsed, not runnable |

## JetBrains compatibility

Teapot reads and writes the JetBrains HTTP Client format, so the same files work in
IntelliJ IDEA / WebStorm etc. To run them in CI today, use JetBrains' official
[`ijhttp`](https://www.jetbrains.com/help/idea/http-client-cli.html) CLI
(`ijhttp --env-file http-client.env.json --env dev requests.http`). Teapot-only extensions
are not available there: `# @apq`, `# @batch`, `# @operation`, `# @schema`,
`# @ws-protocol`, `# @data` (sends the request once), `# @mock` (a comment, nothing is mocked),
`# @oauth1` / `# @aws-sigv4` (sent unsigned), `# @pre-request-per-row`, `=== binary` WebSocket frames,
the script extensions marked *Teapot* below, Keychain secrets (`{"keychain": true}`), OpenAPI collections,
`# @scenario` (a comment: every request is sent) and schedules ([docs/ci-ijhttp.md](docs/ci-ijhttp.md)). The
GraphQL tags are comments, so other clients ignore them and send a normal GraphQL request.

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
  (`12 ok · 2 failed`) and a *Failed only* filter; after the run the first failure is selected.
- An exchange is a success when nothing failed and either all its tests pass (so a test that
  expects `422` turns a `422` green) or, without tests, the status is below 400.

### Supported JavaScript API

| Object | Members |
|---|---|
| `client` | `global.set/get/clear/clearAll/isEmpty`, `global.headers.set/clear`, `variables.global`, `test(name, fn)`, `assert(cond, message)`, `log(...)`, `exit()`; *Teapot:* `stopRun()` (Run All stops after this request) |
| `request` (pre-request) | `variables.set/get`, `environment.get`, `iteration()`, `templateValue(i)`, `method`, `url.getRaw()/tryGetSubstituted()`, `body.getRaw()/tryGetSubstituted()`, `headers.all()/findByName(name)` → `name`, `getRawValue()`, `tryGetSubstitutedValue()`; *Teapot:* `headers.set(name, value)/add(name, value)/remove(name)` |
| `request` (handler) | all of the above plus `url()`, `body()`, header `value()` (values as sent) |
| `response` | `status`, `body` (parsed for `application/json` / `+json`, string otherwise), `headers.valueOf(name)/valuesOf(name)/all()`, `contentType.mimeType/charset`; *Teapot:* `responseTime` (ms), `statusText`, `messages` (WebSocket log) |
| `jsonSchema` (*Teapot*) | `validate(data, schema)` → `{valid, errors: [{dataPath, message}], error, missing}`, `lastError` — a draft-07 subset (type, enum, const, required, properties, additionalProperties, patternProperties, items, min/max*, pattern, format, allOf / anyOf / oneOf / not, local `$ref`) |
| `crypto` | `md5()`, `sha1()`, `sha256()`, `sha384()`, `sha512()` and `crypto.hmac.<alg>().withTextSecret/withHexSecret/withBase64Secret(...)`, with `updateWithText/updateWithHex/updateWithBase64(...).digest().toHex()/toBase64(urlSafe)` |
| helpers | `$random.uuid/email/integer(a,b)/float(a,b)/alphabetic(n)/alphanumeric(n)/hexadecimal(n)`, `$uuid`, `$timestamp`, `$isoTimestamp`, `$randomInt`, `console.log/info/warn/error` |

Not supported (yet): `crypto.subtle`, `crypto.hmac.sha3`, `jwt.*`, `jsonPath(...)`,
`response.cookies()` / `cookiesByName()`, `response.body` as XML DOM or
`TextStreamResponse` (streaming), `request.environment` writes, `setTimeout` /
promises that outlive the script, `require` / modules, non-UTF-8 encodings in
`updateWithText`. Unsupported calls fail with a normal script error.

## OpenAPI collections (M3)

![M3: operation search across collections](docs/m3-search.png)

Since M14 a spec belongs to a folder of the **Requests** tree (see [Done in M14](#done-in-m14));
the rules below still decide which specs are found and how they are added:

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
| Security schemes: http basic / bearer, apiKey (header / query / cookie), oauth2, openIdConnect | ✅ (OAuth / OIDC through auth profiles, M4) |
| `callbacks`, `links`, `webhooks`, response headers' schemas, XML | ❌ ignored |

## Variables, secrets and auth (M4)

![M4: JWT inspector](docs/m4-jwt.png)

### Environments & Variables (⌥⌘E)

A window that lists every variable a request sees in the chosen environment: **Name |
Value | Source | Scope**, in the shared zebra-table style. *Source* is `env.json`,
`private.env.json`, `Keychain` / `iCloud Keychain`, `client.global` or `file @var`; a `+N`
badge means the value overrides N other definitions, and the inspector on the right
shows the whole resolution chain (which one *wins*, which are *overridden*).

- Values are edited in place (Return or leaving the cell saves). *+ Variable* asks for
  the environment and the store (env.json, private env, Keychain, iCloud Keychain);
  *+ Environment* adds an empty environment.
- Changes are written back to the right file with the original key order and 2-space
  indentation (`OrderedJSON`); other keys and the `Security` section are untouched.
- Secrets (Keychain and private-file values) are masked; the eye button / context
  menu reveals them.
- **Unresolved** `{{names}}` of the current `.http` file are listed with *Create*.
- `client.global` values are shown and can be cleared one by one or all at once.

### Secrets model

- A variable marked secret lives in the Keychain: `kSecClassGenericPassword`, service
  `dev.sagan.teapot`, account `<workspace id>/<environment>/<name>`
  (`$shared` for shared values). The workspace id is a random UUID stored in
  `.teapot/workspace.json` (safe to commit — it is not a secret).
- `http-client.private.env.json` keeps only a reference, so the file stays valid JSON
  and the JetBrains client can still open it:

  ```json
  { "dev": { "token": { "keychain": true }, "apiKey": { "keychain": "icloud" } } }
  ```

  `"icloud"` = synchronizable (iCloud Keychain), off by default. iCloud Keychain needs
  the data-protection keychain and therefore a signed build with a keychain access
  group; ad-hoc builds store local items only. **JetBrains compatibility:** the
  JetBrains client sees `{"keychain": true}` as an object value, not the secret — use
  a plain value in a separate private file there, or keep values in the private file
  if you switch clients often.
- **Move to Keychain** (inspector, context menu, or *Tools → Move Private Values to
  Keychain* for all at once) migrates values out of the private file; *Move Back to
  Private File* reverses it. Deleting a variable deletes its Keychain item.
- Secrets never go into `.http` files. Console output (`client.log`), **Copy as cURL**
  (the menu offers an explicit *Including Secrets* variant) and history entries mask
  `Authorization` / `Proxy-Authorization` / `Cookie` / API-key headers (`Bearer ••••••`)
  and every Keychain value, private-file value and OAuth token obtained in the session.
- Tests use an in-memory store; one real-Keychain test uses the service
  `dev.sagan.teapot.tests` and deletes its item.

### OAuth 2 / OpenID Connect (JetBrains `Security.Auth`)

Auth profiles are defined per environment exactly like in the JetBrains HTTP Client,
and used with `{{$auth.token("id")}}` (access token, or the ID token when
`"Use ID Token": true`) and `{{$auth.idToken("id")}}`:

```json
{
  "local": {
    "Security": {
      "Auth": {
        "tea-shop": {
          "Type": "OAuth2",
          "Grant Type": "Authorization Code",
          "Issuer": "https://auth.teashop.example",
          "Client ID": "teapot-demo",
          "Scope": "openid orders:read",
          "Redirect URL": "http://localhost:3000",
          "PKCE": true
        }
      }
    }
  }
}
```

```http
GET {{localUrl}}/orders
Authorization: Bearer {{$auth.token("tea-shop")}}
```

- Supported keys: `Type` (`OAuth2`, `Mock` with `Token` / `ID Token`), `Grant Type`
  (`Authorization Code`, `Client Credentials`, `Password`, `Device Authorization`),
  `Auth URL`, `Token URL`, `Device Auth URL`, `Client ID`, `Client Secret`,
  `Client Credentials` (`basic` default, `in body`, `none`), `Redirect URL`, `Scope`,
  `PKCE` (`true` = S256, or `{"Code Challenge Method": "Plain"|"SHA-256", "Code Verifier": …}`),
  `Username`, `Password`, `Use ID Token`, `Acquire Automatically` (default `true`),
  `Open Complete URI`, `Custom Request Parameters` and `Custom Request Headers`
  (`Use`: `Everywhere` / `In Auth Request` / `In Token Request`). Values may contain
  `{{variables}}`, so `"Client Secret": "{{clientSecret}}"` can come from the Keychain.
  Keys of the same profile in the private env file are merged over the public ones.
- Teapot extension: `"Issuer"` (or `"Discovery URL"`) fills missing endpoints from
  `/.well-known/openid-configuration`. JetBrains ignores it.
- **Redirect URI.** Every authorization-code profile has a `Redirect URL` (Auth Profiles: an
  editable field with Copy). New profiles get `http://localhost:3000`. Teapot sends it as
  `redirect_uri` exactly as written (same path or none, same port), because many providers
  compare it character by character, and listens on that port with Network.framework on the
  Mac, iPad and iPhone alike: one listener on the loopback interface serves 127.0.0.1 and ::1
  (`localhost` may resolve to either) and is not reachable from the network. Allowed:
  `http://localhost`, `http://127.0.0.1` or `http://[::1]` with a port, or the app's scheme
  `dev.sagan.teapot:/oauth/callback` as a fallback. **Any free port** (a URI without a port,
  RFC 8252 §7.3) is a switch for providers such as Keycloak that ignore the loopback port. A busy
  port is an error ("Port 3000 is in use … Stop it or change the redirect URI in the profile");
  Teapot never moves to another port. The listener checks `state`, answers "You can return to
  Teapot", and ends on the code, on cancel or after 10 minutes; on iPad and iPhone the sign-in
  sheet keeps the app in the foreground and is closed once the code arrives. Profiles without a
  `Redirect URL` keep their old behaviour (Mac `http://127.0.0.1:41800/callback`, iPad / iPhone
  the app's scheme); profiles with `http://127.0.0.1/callback` keep any free port.
- **Sign in with this API.** When an operation of a spec is the `authorizationUrl` of one of its
  `securitySchemes` (oauth2 `authorizationCode`, or the `authorization_endpoint` an
  `openIdConnect` scheme's discovery names), Send becomes **Sign In…**: it uses the profile
  named after the scheme (or one with the same Auth URL), or creates it from the spec, then signs
  in. "Send the Request Anyway" stays in its menu.
- **Keycloak / OpenID Connect.** Auth Profiles ▸ Add OpenID Connect… takes a Keycloak server and
  realm (issuer `…/realms/<realm>`) or any issuer, reads discovery, and writes a profile with
  PKCE, the supported scopes, optional `audience`, `kc_idp_hint` and `prompt=login`. Nothing secret
  is written. Teapot extensions: `"End Session URL"` (else from discovery),
  `"Post Logout Redirect URL"` (`dev.sagan.teapot:/oauth/logout`) and `"Ephemeral Session": true`
  (a private browser session without shared cookies).
- **Session.** The profile list, the toolbar's environment menu and the Auth tab show
  "Signed in as …" and the expiry. Tokens with a refresh token are refreshed ~30 s before they
  expire, and before a Run All that would cross the expiry. If a silent refresh fails, the banner
  "Session expired – Sign In Again" appears; requests are not blocked. Sign Out forgets the token
  and ends the identity provider session (`end_session_endpoint`).
- **From OpenAPI.** `components.securitySchemes` become profiles named after the scheme key:
  `openIdConnect` → Authorization Code + PKCE through discovery, with the scopes the spec
  requires that the provider supports; `oauth2` → Authorization Code, Client Credentials or
  Password (implicit is not supported). `x-client-id`, `x-usePkce` / `x-pkce`, `x-audience`,
  `x-scopes-default` and `x-tokenName` are honoured; without `x-client-id` Teapot asks once. An
  operation needing such a scheme shows "This API uses OpenID Connect – Set Up Sign-In" and then
  sends `Authorization: Bearer {{$auth.token("<scheme>")}}`.
- Tokens are fetched before the request is built, cached in the Keychain
  (`<workspace>/<env>/$auth/<id>`) with their expiry, refreshed with the refresh token
  when expired (30 s leeway), and re-acquired when the refresh fails. Changing the
  profile (endpoints, client, scope) invalidates the cache. With
  `"Acquire Automatically": false` you sign in from *Auth Profiles* first.
- **Auth Profiles** window (*Tools*, ⌥⇧⌘A): status (signed in / expired / signed out),
  valid until, scopes, refresh / ID token present, *Sign In*, *Refresh*, *Sign Out*; the
  device flow shows the user code and the verification page.
- **Authorization Code + PKCE** runs in `ASWebAuthenticationSession`.
  **Redirect URL to register with your IdP:**
  - default / recommended: `http://127.0.0.1:41800/callback` — a loopback redirect
    (RFC 8252 §7.3). Teapot listens on that port only during sign-in; any free port works
    if you put it in `Redirect URL`.
  - or a custom scheme such as `dev.sagan.teapot:/oauth/callback` — the sign-in sheet
    completes on it directly (no listener).
  The `state` parameter is checked on the redirect; `error` responses are shown.
- The Implicit grant is not supported (use Authorization Code + PKCE).
- **OpenAPI:** for `oauth2` / `openIdConnect` schemes the collection's Auth tab picks an
  auth profile (`Authorization: Bearer {{$auth.token("profile")}}`) or creates one in the
  selected environment from the spec (flows, URLs, scopes, discovery URL).

### JWT inspector (⌥⌘J)

- Paste a token in *Tools → JWT Inspector*, right-click a token in a response body or
  header → **Inspect JWT**, or open the **JWT** tab that appears (with a badge next to the
  status) when a response contains JWT-looking strings.
- Header and payload as a claims table or pretty JSON (claim order kept); `exp` / `iat` /
  `nbf` / `auth_time` shown as dates with “in 12 min” / “3 h ago”.
- Verdicts: signature valid / invalid / unverified, expired / not yet valid (±30 s skew),
  no `exp`, `alg: none` warning, symmetric-algorithm note, issuer.
- Signature checks with CryptoKit / Security only: HS256/384/512 (secret), RS256/384/512,
  PS256/384/512, ES256/384/512 with a PEM public key (`PUBLIC KEY`, `RSA PUBLIC KEY`),
  a certificate, a JWK, a JWKS, or the issuer's JWKS fetched via discovery (`jwks_uri`).
  Keys are matched by `kid`; a key of the wrong type never verifies (no algorithm confusion).
- Encrypted tokens (JWE, five parts) are recognised and reported as
  “Encrypted token, cannot be decoded”.

## GraphQL (M5)

![Schema Explorer of a federation subgraph](docs/m5-schema.png)

### Requests (JetBrains format)

```http
### Teas
GRAPHQL http://{{gqlHost}}/graphql
Authorization: Bearer {{token}}

query Teas($kind: TeaKind, $first: Int = 3) {
  teas(filter: { kind: $kind }, first: $first) { id name }
}

{ "kind": "GREEN" }
```

- `GRAPHQL` method, the document, then an optional JSON variables block; the document may
  come from a file (`< ./queries/tea-card.graphql`). `{{variables}}` work in the document and
  the variables block; pre-request scripts and response handlers run as for HTTP.
- Sent as `POST` with `Content-Type: application/json` and
  `{"query", "operationName", "variables"}` (`operationName` only for named operations;
  no GET). A query file is sent verbatim.
- `ws://` / `wss://` URLs run subscriptions over WebSocket: `graphql-transport-ws` (the
  `graphql-ws` library), falling back to the legacy `subscriptions-transport-ws` protocol when
  the server only offers that. Request headers go into the handshake and into the
  `connection_init` payload. Results stream into the **Stream** tab; **Stop** (⌘.) sends
  `complete` and keeps the log. Response handlers do not run for subscriptions.
- Documents with several operations: ▶ / ⌘↩ sends the operation under the caret; the
  request bar has an operation picker.
- Copy as cURL works for GraphQL HTTP requests.

### Teapot extensions (comment tags)

| Tag | Effect |
|---|---|
| `# @apq` | Automatic persisted queries: sends `extensions.persistedQuery.sha256Hash` without the query; on `PersistedQueryNotFound` resends with the query (logged in Console) |
| `# @batch` | Sends every operation of the document as one JSON array (batching) |
| `# @operation Name` | Operation to send by default |
| `# @schema ./a.graphqls[, ./b.graphqls]` | Use SDL files as the schema (offline, no introspection) |
| `# @ws-protocol graphql-ws` | Force the legacy subscription protocol (`graphql-transport-ws` is the default) |

### Schemas, editor and responses

- **Schemas** are downloaded with the introspection query of the current spec
  (`isRepeatable`, `specifiedByURL`, input value deprecation, `isOneOf`), with fallbacks for
  older servers, and cached as SDL in `.teapot/graphql/<host>[-port][_path].graphql` (safe to
  commit). The first successful request to an endpoint fetches it; **GraphQL ▸ Refresh
  Schema** (⌥⌘R) refreshes it. For Apollo Federation subgraphs the SDL of
  `{ _service { sdl } }` is cached instead, so `@key` & co. are kept.
- **Editor**: GraphQL highlighting inside `.http` files; completion (⌃Space / Esc, also while
  typing) of fields, arguments, input fields, enum values, variables, fragments, directives
  and types, with descriptions and deprecations; validation with precise ranges (dotted
  underline, gutter dot, tooltip, status bar) — all executable-document rules of the spec
  (fields, arguments, values incl. `@oneOf`, variables usage and positions, fragments and
  cycles, directives, overlapping fields) plus deprecated usage as warnings and checks of the
  variables block against the operation; **Prettify** (⌥⇧⌘F) for the document and variables.
- **Responses**: badges for partial data / request errors / error count; **Errors** tab with
  message, path, `extensions.code` and clickable locations (mapped back to the `.http` line
  or the query file); Body as usual; batched responses are supported.
- **Schema Explorer** (⌥⌘G): search over types and fields, descriptions, arguments with
  defaults, deprecations, implementations / possible types, “returned by”; **Insert field
  path** inserts the nested selection walked so far at the caret.
- **Federation** (v1 and v2.x): `@link` imports, renames (`{ name: "@tag", as: "@label" }`) and
  namespaced names (`@federation__inaccessible`); `@key` (repeatable, `resolvable: false`),
  `@external`, `@requires`, `@provides`, `@shareable`, `@override`, `@inaccessible`, `@tag`,
  `@interfaceObject`, `@extends`; generated `_Any`, `FieldSet`, `_Service`, `_Entity`,
  `Query._service` and `Query._entities`. The explorer lists **Entities** with their keys and
  annotations and inserts a ready `_entities` request with a representations block.

### Local demo server

```sh
cd Packages/TeapotCore
swift run teapot-graphql-demo          # http://127.0.0.1:4000/graphql (+ ws), /subgraphs/catalog, /subgraphs/reviews
```

A fictional Tea Shop (queries, a `@oneOf` input, a deprecated field and enum value, a mutation,
a subscription, a field that fails with `FORBIDDEN` for partial data, APQ, batching) and two
Federation 2.5 subgraphs. `samples/graphql.http` exercises all of it; the tests run the same
server in-process.

## Everyday essentials (M6)

![Cookies tab and the cookie jar](docs/m6-cookies.png)

- **Cookies** — every response's `Set-Cookie` headers go to the jar of the selected environment
  (one jar per folder + environment, stored in Application Support, never in your folder) and
  are sent with later matching requests (RFC 6265 domain / path / secure / expiry rules). A
  manual `Cookie` header wins over jar cookies with the same name. `# @no-cookie-jar` keeps a
  response's cookies out of the jar. The response's **Cookies** tab lists received cookies
  (stored, deleted or rejected with a reason) and those that were sent; **Tools ▸ Cookie Jar**
  (⌥⌘K) edits, deletes and clears them and imports / exports JetBrains `http-client.cookies`.
  Scripts get `response.cookies()` and `response.cookiesByName(name)`. Cookie values are
  masked in copied code and the console (Settings ▸ *Mask cookie values*).
- **Network settings** (⌥⌘N, per environment, saved in `http-client.private.env.json`):
  JetBrains `SSLConfiguration` — `clientCertificate` (PKCS#12; the passphrase lives in the
  Keychain), `hasCertificatePassphrase`, `verifyHostCertificate` (ignoring TLS errors is never
  the default and shows a warning) — plus Teapot extensions `clientIdentity` (a Keychain
  identity) and `caCertificates` (custom CA PEM per host), and a `Proxy` entry (system by
  default; HTTP / HTTPS / SOCKS5, no-proxy list, password in the Keychain).
- **HTML, XML and SVG bodies** (build 6): Pretty indents them with syntax colours (a tolerant
  tokenizer; `pre`, `textarea`, `script` and `style` stay as received; broken markup never
  fails, at worst the raw text is shown highlighted). Bodies over 2 MB show as received with
  **Format Anyway**; formatting runs off the main thread. **Preview** (HTML, SVG) renders the
  page with JavaScript off, nothing loaded from the network (optional **Load images**), no
  cookies, and links that open only with ⌘-click after a confirmation. ⌘F searches the body.
  `application/x-www-form-urlencoded` bodies show as a table; `text/plain` JSON is formatted
  as JSON. `samples/mock.http` has a `GET {{mockHost}}/teapot.html` page.
- **Timeline** tab: queue / DNS / TCP / TLS / request / TTFB / download per hop, HTTP version,
  new or reused connection, remote address, TLS version, cipher and certificate chain, and the
  redirect chain.
- **WebSockets** — `WEBSOCKET ws://…` with messages separated by `===` and
  `=== wait-for-server`; a single run stays open with a send box until Close (⌘.); Run All
  closes after the script. **Server-Sent Events** — `text/event-stream` responses stream into
  an Events tab; ⌘. stops them and keeps what arrived. `samples/essentials.http` covers cookies,
  redirects, SSE and WebSockets against the local demo server.
- **Copy as…** — Request ▸ Copy Request As and the response's Copy menu: cURL, Swift
  (URLSession), Python (requests), JavaScript (fetch), Kotlin (OkHttp), Go (net/http). Secrets
  are masked unless you choose *Including Secrets*.

### Import (⇧⌘I)

![Importing a Postman collection](docs/m6-import.png)

**File ▸ Import…** previews the files before writing them: Postman collections v2.0 / v2.1
(one `.http` file per top-level folder or a single file, into a target sub-folder), Postman
environment / globals exports (merged into the env files; secret values go to the private
file) and cURL commands. Dropping a Postman JSON file on the sidebar opens the same sheet, and
pasting a `curl …` command into the editor inserts it as a request. Postman scripts are
translated to the JetBrains API (`pm.test`, `pm.expect` chains, `pm.response.to.*`, variable
scopes, legacy `tests[…]`); anything without an equivalent is commented out under a
`// TODO(postman):` line and listed in the report. Results against public collections are in
[docs/postman-compatibility.md](docs/postman-compatibility.md).

## Data and git (M7)

### Data tab and CSV files

Every request has a **Data** tab next to *Request* (above the editor). It shows the iteration
table of the request under the caret — computed without sending anything: the pre-request script
runs against a copy of the globals, the data file is read, and the loop is planned exactly as a
run would plan it.

- **Inline arrays** (JetBrains loops): `request.variables.set("tea", ["Sencha", "Matcha"])` arrays
  that the request uses become columns, zipped by index; `request.iteration()` and
  `request.templateValue(i)` work as before. There is no `request.run`.
- **CSV files** (Teapot extension) are bound with a comment directive, so the `.http` file stays
  readable and the JetBrains client simply ignores it (and sends the request once):

  ```http
  ### Place orders from a CSV file
  # @data ./data/orders.csv
  POST http://{{shopHost}}/essentials/orders
  Content-Type: application/json

  { "tea": "{{tea}}", "quantity": {{quantity}}, "email": "{{email}}" }

  > {%
    const expected = request.variables.get("expected");
    client.test("row " + (request.iteration() + 1), () => {
      client.assert(String(response.status) === expected, "got " + response.status);
    });
  %}
  ```

  The header row names the variables, every row is one iteration. Columns the request does not
  use are still variables of the row: response handlers read them with
  `request.variables.get("expected")`. Data values beat file `@vars` and the environment; a
  `request.variables.set` of the same name beats the column (with a warning). Inline arrays and
  CSV rows can be combined (zipped, shortest wins). The path is relative to the `.http` file
  (quote it when it has spaces). **Bind CSV…** in the Data tab writes the line for you (files
  picked outside the folder are copied next to the `.http` file); the ⋯ menu opens the file,
  reveals it or removes the binding.
- **CSV dialect**: RFC 4180 (quoted fields with `""`, delimiters and line breaks inside quotes,
  CRLF / LF / CR), UTF-8 with or without BOM, UTF-16 with BOM, Windows-1252 as a fallback;
  the delimiter is detected from the header row (`,`, `;` as exported by Excel / Numbers in many
  locales, tab, `|`), `.tsv` is always tab-separated. Empty lines are skipped; short rows are
  padded and long rows cut, with a warning; empty or duplicate header names are renamed.
  Values are strings. Apple Numbers documents are not read (see M8: export them as CSV).
- **Per-row results**: the table shows ✓ / ✗, status, tests passed and time per row and keeps the
  latest result of every row across runs. *Failed only* filters, **Run Failed** resends only the
  failed rows, the ▶ in a row (or its context menu) runs that single row, *Run All Rows* (⌘↩)
  runs everything; clicking a row shows its response.

### Source Control (⌃⌘C)

![M7: Source Control window with a staged diff and an excluded private env file](docs/m7-git.png)

The toolbar shows the branch and the number of changed files of the opened folder; the
**Source Control** window lists *Staged Changes*, *Changes* and *Excluded — Secrets*
(requests first, then environment files, Teapot files, data, the rest), shows the diff of the
selected file (staged or working tree, untracked files as additions), stages / unstages single
files or all, and commits with a message. **Commit only** — no push, pull, branches or history.

- **Secrets are never committed by Teapot**: `http-client.private.env.json` (and
  `*.private.env.json`), `.env` / `.env.*`, `http-client.cookies`, `*.p12` / `*.pfx` / `*.pem` /
  `*.key` and SSH keys are listed as excluded, never staged by *Stage All*, and a commit with one
  of them in the index is refused (even if it was staged in Terminal). Untracked ones get
  **Ignore** / *Add All to .gitignore* (writes the file name under a comment into the folder's
  `.gitignore`); a secret file that is already tracked gets **Stop Tracking**
  (`git rm --cached`, the file stays on disk). Before committing, the staged lines are scanned
  for things that look like real secrets (JWTs, private keys, AWS / GitHub / Slack / Stripe /
  Google keys); findings are shown masked and need *Commit Anyway*.
- **How git runs**: the app calls the system `git` with `Process` (no libgit2). Inside the App
  Sandbox `/usr/bin/git` is an `xcrun` shim that refuses to run (“xcrun: error: cannot be used
  within an App Sandbox”), so Teapot falls back to the real binary of Xcode
  (`/Applications/Xcode.app/Contents/Developer/usr/bin/git`), the Command Line Tools
  (`/Library/Developer/CommandLineTools/usr/bin/git`) or Homebrew. Git then inherits the sandbox:
  it works when the **repository root is the opened folder or inside it** (verified); opening a
  sub-folder of a repository is expected to fail because the `.git` directory above it is outside
  the sandbox grant (not verified — open the repository root instead), it cannot read `~/.gitconfig`, and
  hooks run sandboxed. The author comes from the repository's `user.name` / `user.email`; when
  that is missing the commit box asks for it (optionally saved with `git config` in the
  repository) — git is never allowed to guess an identity from the host name. Commit signing
  configured only in `~/.gitconfig` does not apply.

## iPad, mock server and Numbers (M8)

### iPad app

![M8: the iPad app with a request answered by the built-in mock server](docs/m8-ipad.png)

The same app on iPadOS 26 (in M8 iPad only — since M11 iPhone too, see below; bundle id `dev.sagan.teapot` like the Mac app, so one
purchase covers both). All SwiftUI views and models are shared with the Mac app; TeapotCore
runs unchanged (JavaScriptCore scripts, OpenAPI, GraphQL, cookies, data, mock server).

- **Files**: *Open Folder…* shows the document picker for a folder in iCloud Drive, On My iPad
  or any file provider (for example a git client that exposes its repositories in Files). The
  folder is kept with a bookmark and reopened at launch (URLs from the picker are security
  scoped; on iPadOS the bookmark needs no `.withSecurityScope` option). iCloud placeholders of
  `.http` files are downloaded on open; files autosave and are saved when the app goes to the
  background. The app's own Documents folder is visible in Files too.
- **Editor, Send, responses, environments, Data tab** work as on the Mac. The editor is a
  `UITextView` with the same highlighting, Find (⌘F) and cURL paste; editor and response sit side
  by side in wide layouts and stacked in portrait / Split View. Tools (Environments & Variables,
  Auth Profiles, JWT Inspector, Cookie Jar, Network Settings, Schema Explorer, Mock Server,
  Settings) open as sheets from the Tools menu in the toolbar.
- **Keyboard** (iPadOS menu bar / hold ⌘): ⌘↩ run, ⇧⌘↩ run all, ⌘. stop, ⇧⌘O open folder,
  ⇧⌘I import, ⌘S save, ⇧⌘R reload, ⌥⌘1 / ⌥⌘2 request / Data tab, ⌥⌘C copy as cURL,
  ⌥⌘E variables, ⇧⌥⌘A auth profiles, ⌥⌘J JWT, ⌥⌘K cookies, ⌥⌘N network, ⌥⌘M mock server,
  ⌥⌘G schema explorer, ⌥⌘R refresh schema, ⇧⌥⌘F prettify GraphQL, ⌘, settings.
- **No Source Control on iPad**: there is no `git` executable on iPadOS (and no `Process`), so
  the Source Control window and the branch button exist only on the Mac. On iPad, open the
  repository folder that a git client app exposes in Files and commit / push there.
- **OAuth sign-in** uses `ASWebAuthenticationSession` on both platforms. On iPad and iPhone the
  redirect must be the custom scheme `dev.sagan.teapot:/oauth/callback` (registered by the app);
  loopback redirects are refused there. Device flow and client credentials need no redirect.
- Not on iPad yet: exporting the cookie jar to a file (it is copied to the pasteboard instead), Reveal in Finder /
  Open in default app, multiple windows.

### Mock server (⌥⌘M)

![M8: Mock Server window with routes from mock.http and two OpenAPI collections, and the request log](docs/m8-mock.png)

A local HTTP/1.1 server in TeapotCore (`NWListener`), bound to **127.0.0.1 only** on a port you
choose (default 4180; 0 picks a free one). Start / Stop in the Mock Server window (a sheet on
iPad) or the toolbar button; routes are rebuilt when files are saved or collections load; the
request log shows time, method, path, status and what answered.

Routes come from:

- **`# @mock` (Teapot extension, a comment the JetBrains client ignores)** above a request:
  `# @mock 404`, `# @mock 200 ./mocks/tea.json` (a file next to the `.http` file), or an inline
  response in `# |` lines — optional `Name: value` header lines, an empty `# |`, then the body
  (JSON bodies get `Content-Type: application/json`):

  ```http
  ### Get a tea
  # @mock 200
  # | Content-Type: application/json
  # |
  # | {"id": 1, "name": "Sencha"}
  GET {{host}}/teas/{{id}}
  ```

- **JetBrains response references** `<> 2026-01-01T120000.200.json` below a request: the file's
  content is the body, the status comes from the file name, the content type from the extension;
  the file is looked up next to the `.http` file and in `.idea/httpRequests/`. `# @mock` wins
  over `<>`; of several references the first is used.
- **OpenAPI collections**: every operation, at its path and also below the path of its first
  server (`/v1/teas/{teaId}`). The answer is the first 2xx response (else `default`), its media
  type picked by `Accept` (else JSON), with the named example, the example, the first of
  `examples`, or a sample generated from the schema.

The request URL becomes a path pattern: known variables (environment, file `@vars`) are
substituted, scheme / host or a leading `{{host}}` dropped, unknown `{{vars}}` and `{params}`
match one segment (also inside a segment: `tea-{{id}}`). The most specific route wins (literal
segments first), `.http` routes before OpenAPI ones. A `Prefer: code=404` header picks a
documented status (or the `.http` route with that status), `Prefer: example=gyokuro` a named
example — the convention of common mock servers. `HEAD` uses `GET` routes, CORS preflights are
answered and every response carries `Access-Control-Allow-Origin` and `X-Teapot-Mock: 1`.
Unknown paths get a 404 JSON listing the routes. Try `samples/mock.http`.

On iPad the server runs only while the app is in the foreground (it stops when the app goes
to the background). The macOS app already had the `network.server` entitlement (OAuth loopback).

### Numbers documents — decision: not read, export to CSV

`.numbers` files are ZIP archives (or packages) of Snappy-compressed protobuf "IWA" streams whose
message schema is private, undocumented and changes between Numbers versions. Reading them would
need a ZIP reader, a Snappy decoder and a reverse-engineered table schema — far more code and
risk than a data-source feature is worth, and no public Apple API reads them. Driving Numbers
through AppleScript would need the Apple Events entitlement plus a sandbox exception, so it is
not used either. Instead Teapot detects Numbers documents: they can be picked in *Bind CSV…*,
and the Data tab then explains **File ▸ Export To ▸ CSV…**, offers *Open in Numbers* (Mac) and
binds the exported `name.csv` with one click once it exists next to the document.

## Polish and parity (M9)

### Request auth

```http
### Digest (JetBrains syntax) — the first 401 challenge is answered automatically
GET http://127.0.0.1:4000/digest
Authorization: Digest tea earl-grey

### OAuth 1.0a (Teapot extension; HMAC-SHA1 / SHA256 / SHA512 or PLAINTEXT)
# @oauth1 consumerKey={{ck}} consumerSecret={{cs}} token={{token}} tokenSecret={{ts}}
GET https://api.example.test/1/teas?limit=5

### AWS Signature V4 (Teapot extension)
# @aws-sigv4 accessKey={{awsKey}} secretKey={{awsSecret}} region=eu-central-1 service=execute-api
GET https://abc123.execute-api.eu-central-1.amazonaws.com/prod/teas
```

- **Digest** (RFC 7616 / 2617): MD5, MD5-sess, SHA-256, SHA-256-sess, `qop=auth` / `auth-int`,
  `userhash`. Teapot sends the request without credentials, answers a `401` Digest challenge once
  and shows the final exchange; a complete `Authorization: Digest username="…", …` header is sent
  as written. Copy as cURL gives `--digest -u`.
- **`# @oauth1`** — `consumerKey`, `consumerSecret`, `token`, `tokenSecret`, `signatureMethod`
  (`HMAC-SHA1` default), `realm`, `callback`, `verifier`, `version`, `in=header|query|body`,
  fixed `nonce` / `timestamp` (for tests). Values may use `{{variables}}`; quote values with spaces.
  Form bodies are part of the signature (RFC 5849); body hashes are not sent.
- **`# @aws-sigv4`** — `accessKey`, `secretKey`, `region`, `service`, `sessionToken`. Adds
  `X-Amz-Date` (an explicit one is kept), `X-Amz-Security-Token` and, for `s3`,
  `X-Amz-Content-Sha256`; signs `host` and all other headers. Unknown keys are an error.
- The Postman importer maps `digest` → `Authorization: Digest`, `oauth1` → `# @oauth1` and
  `awsv4` → `# @aws-sigv4` (with warnings for what does not map, such as `includeBodyHash`);
  cURL `--digest`, `--basic` and `--aws-sigv4 "aws:amz:region:service"` are read too.
- Secrets in the `Authorization` value are masked in the console, history and copied code.

### Client certificates: PEM and DER

`SSLConfiguration.clientCertificate` may now be a PEM or DER certificate with the key in
JetBrains' `clientCertificateKey` (or a single PEM file with both). Keys: PKCS#8 (also
encrypted, PBES2 — the certificate passphrase is used), PKCS#1 RSA and SEC1 EC. The pair is
combined into a PKCS#12 in memory and imported with `kSecImportToMemoryOnly`, so nothing is
written to the Keychain (PKCS#12 files are now imported the same way). Legacy OpenSSL
encrypted PEM keys (`Proc-Type: 4,ENCRYPTED`) are refused with the `openssl pkcs8 -topk8`
command to convert them. Network Settings has a key file field for PEM / DER.

### Scripts and Postman translation

- `pm.variables.replaceIn` (and the other scopes) → a small `{{…}}` replacement over
  `request.variables`, the environment and globals; `pm.response.responseTime` →
  `response.responseTime`; `pm.response.status` → `response.statusText`;
  `pm.request.headers.upsert/add/remove` → `request.headers.set/add/remove`;
  `postman.setNextRequest(null)` / `pm.execution.setNextRequest(null)` → `client.stopRun()`
  (a named next request stays a TODO); `tv4.validate/validateResult/validateMultiple`,
  `tv4.error`, `pm.response.to.have.jsonSchema` and `pm.expect(x).to.have.jsonSchema` →
  `jsonSchema.validate`. Updated corpus results: [docs/postman-compatibility.md](docs/postman-compatibility.md).
- **`# @pre-request-per-row`** (Teapot): with a `# @data` file or array loop, the pre-request
  script runs once per row with that row's values (`request.iteration()` is the row). Without it
  the JetBrains semantics stay: the script runs once, before loop expansion. The Data tab has a
  *Pre-request per row* toggle that writes the tag; its columns are sized to their content.

### WebSockets

- Response handlers (`> {% %}`) run on the finished log: `response.status` is `101` once
  connected, `response.body` is the array of received messages (JSON parsed where possible), `response.messages` lists every frame
  (`type`, `text`, `data` — parsed JSON when possible, `binary`, `base64`, `time`).
- `=== binary` sends the following base64 text — or a `< ./file` line — as one binary frame;
  the send box has a Text / Binary (base64) switch and *File…*; binary frames are labelled in
  the log.

### iPad

![iPad editor with the run gutter](docs/m9-ipad-gutter.png)

- The editor has the line-number gutter with ▶ markers on request lines (tap to run) and the
  GraphQL completion panel under the caret (⌃Space opens it; ↑ ↓ ⏎ ⇥ Esc with a keyboard).
- The iOS app icon is a full-bleed, opaque 1024 px rendering of the same design
  (`swift tools/make-icon.swift ios`); the macOS sizes keep their margin.

## Record a flow (M10)

**HAR import → correlated `.http` scenario → scheduled runs.** You click through a flow once in
the browser, and Teapot turns it into a file that runs again with fresh tokens, ids and CSRF
values.

> **Warning:** a scenario repeats the recorded side effects every time it runs. A scheduled
> "place order" creates **real orders**, one on every run. Point scheduled flows at staging,
> use test payment methods, or end the file with a cleanup request.

### Import a recording

![Correlation review in the HAR import](docs/m10-har-import.png)

**File ▸ Import… ▸ HAR**, or drop a `.har` file on the sidebar. The recording comes from
DevTools ▸ Network ▸ *Save all as HAR* in Chrome, Edge, Safari or Firefox (HAR 1.2). Pasting
several commands into the **cURL** tab (*Copy all as cURL*, bash or Windows cmd quoting) goes
through the same pipeline. cURL commands carry no responses, so nothing is correlated for them.

1. **Filter.** Three toggles, each showing how many entries it drops:
   - static assets: images, fonts, CSS, JS, media;
   - analytics and tracking hosts: Google Analytics / Tag Manager, Segment, Sentry, Hotjar, …;
   - browser internals: CORS preflights, `data:` / `blob:` / extension URLs, WebSockets, cached,
     failed and service-worker answers.

   A host list (with counts) starts with the first-party API hosts selected.
2. **Requests.** Requests are written in chronological order, one `.http` file. Teapot drops these
   headers: hop-by-hop headers, `sec-ch-*`, `sec-fetch-*`, `accept-encoding`, `content-length` and
   `cookie` (the cookie jar sends cookies again). `user-agent` is dropped unless you keep it. JSON,
   form-urlencoded and multipart bodies are kept. A file part becomes `< ./file` and the report
   warns about it. Responses can be saved as `<>` examples (off by default).
3. **Correlation** (TeapotCore `CorrelationEngine`). A value counts as a correlation when a
   response produced it and a later request sends it.

   Teapot reads values from:
   - response JSON paths;
   - headers (`Location` and custom headers; `Set-Cookie` is left to the cookie jar);
   - path segments and query items of a `Location` URL;
   - HTML hidden inputs and `<meta name="csrf-token">`.

   Teapot finds them in:
   - the URL path and query;
   - headers (`Authorization: Bearer`, `X-CSRF-Token`, …);
   - Basic credentials;
   - JSON bodies, form fields and multipart fields.

   The producing request gets `client.global.set("cartId", response.body.id)`. Every use
   becomes `{{cartId}}`.

   Names come from the JSON key, the header, or the path segment before the value
   (`/carts/{id}` → `cartId`). Names that already exist in the target environment are avoided,
   because environment values win over globals.

   These values are ignored:
   - short or trivial values (booleans, small numbers, words, MIME types, prose);
   - timestamps, unless the exact value is reused in two or more requests.

   JWTs, UUIDs, opaque tokens and numeric or prefixed ids (`ORD-…`) are recognised.

   **Review.** Every correlation shows its name, a masked value, its source and its uses (by step),
   and can be turned off. A turned-off value stays as recorded.
4. **Environment.** Some values are only ever sent and never produced by a response. These become
   env variables (`{{email}}`, `{{baseUrl}}`). Secrets (passwords, API keys, client secrets) go to
   `http-client.private.env.json`, and by default on to the Keychain. Secrets never stay in the
   `.http` file.
5. **Tests.** Each step checks the recorded status class (`2xx`, `3xx` with `# @no-redirect`). The
   *goal* step gets a stronger check: by default the last request, or any step you pick. It checks
   the exact status and the top-level keys of the response. Earlier correlated values are compared
   with their variables, for example `orderId === client.global.get("orderId")`.

`samples/recordings/kettle-and-leaf.har` is a fictional recording of the demo shop, and
`samples/shop.http` is its import. Run the demo with `swift run teapot-graphql-demo`
(127.0.0.1:4000) and select the `shop` environment. The flow is:

- login: a JSON token and a session cookie;
- the checkout page: a CSRF meta tag and a hidden `checkout_ref`;
- cart → item → address;
- order → order status.

### Run a file as a scenario

```http
# @scenario stop-on-failure fresh-cookies
```

A file with this directive (the importer adds it) runs as a scenario under **Run All** (⇧⌘↩).
**Request ▸ Run File as Scenario** (⌥⇧⌘↩) does the same for any file.

- `stop-on-failure` (the default for scenarios) stops at the first request with a transport error,
  a script error or a failed test. `continue-on-failure` sends every request.
- `fresh-cookies` starts from an empty in-memory cookie jar, so the environment's saved cookies
  are not used or changed. `keep-cookies` uses the environment's jar.

The directive is a comment, so JetBrains clients and `ijhttp` ignore it.

### Schedules (⌥⌘S)

![Schedules window with run history](docs/m10-schedule.png)

**Tools ▸ Schedules** (a sheet on iPad).

- **What runs:** a file plus an environment, every N minutes (kept on the N-minute grid), hourly
  at a minute, or daily at a time.
- **Run Now** starts a run at once.
- **Fresh cookie jar** is on by default.
- **Missed runs:** runs missed while the app was closed collapse into one. A slot is skipped while
  the previous run is still busy.
- **No background agents:** the timer lives in the app. There are no launchd agents or daemons.
  On macOS schedules run while Teapot is running; on iPad only while the app is in the foreground.
- **Isolation:** each run gets its own copy of the folder's globals, so it never races an
  interactive run.
- **Notifications:** turning on *Notify when a run fails* asks for notification permission at
  that moment, not before. A failed run then posts a local notification with the failed step and
  status.

**Run history** is stored in the opened folder:

```
.teapot/runs/<file-stem>/<timestamp>-<environment>.json
```

There is one small JSON file per run, the newest 200 per file. It holds:

- pass / fail, duration and the environment;
- the failed step;
- the status of every step;
- short masked response excerpts. Known secrets, secret-looking JSON keys, JWTs, Bearer / cookie
  values and CSRF tags are masked.

Scheduled runs, Run Now and Run All on a `# @scenario` file all write there. In a folder synced
with iCloud Drive, other devices can read the runs. The format is documented and versioned in
[docs/run-history.md](docs/run-history.md). The Source Control window treats `.teapot/runs/` as
excluded, like private env files, and offers to add it to `.gitignore`. If the folder cannot be
written, the runs go to Application Support. Schedules themselves are always kept in Application
Support, per folder.

**CI:** to run the same file in GitHub Actions with JetBrains `ijhttp`, see
[docs/ci-ijhttp.md](docs/ci-ijhttp.md).

## iPhone and iPhone Duo (M11)

![M11: the request card on iPhone with a response from the built-in mock server](docs/m11-iphone.png)

The iOS app runs on iPhone too (same bundle id, iPhone in portrait and landscape). The layout
follows the size classes of each window:

- **Compact** (iPhone, folded iPhone Duo, landscape iPhone, narrow Split View) is made for
  running requests: folders → files and collections → a request card with method + URL, the
  environment, a big Send and the response (body, headers, tests, timeline, console). Run All /
  Run File as Scenario, run history from `.teapot/runs/` with Run Now, Copy as cURL / code, JWT
  inspector, OAuth with the Keychain, cookies (list + Clear), the GraphQL schema explorer and
  network settings (read-only), OpenAPI operations run via their form, and *Paste cURL as Quick
  Request* (one command).
- Editing in compact width is limited to the **Form** (URL, query, headers, body fields) and the
  **Data** table (CSV values, add / delete / run one row). The `.http` text is read-only and
  highlighted; *Edit Full Screen* opens the full editor in regular width only. Variables are
  read-only, except that a missing value can be added from the request (below).
- **Hidden in compact**: HAR import and correlation review, Postman import and multi-cURL (a
  review of many requests needs a wide table), the mock server window, schedules (an iPhone
  suspends apps in the background; the Mac runs them and the iPhone shows their history), git
  (no `git` on iOS) and the full code editor.
- **Regular** (iPad, unfolded iPhone Duo) is the iPad UI with the full editor, on iPhone hardware
  too.
- **Fold / unfold**: both layouts read the same workspace, so the selected request, the last
  response, a running scenario and the scroll positions stay. Folding while editing saves the file
  and opens the card of the request under the caret; unfolding selects that request in the editor.
- **Several windows** (iPad, iPhone Split View): each window has its own workspace; the menu bar
  acts on the focused one; a save in one window reaches the others; one schedule timer per folder.

**Form ↔ `.http`** is lossless both ways: `RequestFormEditor` (TeapotCore) turns each form edit
into minimal text patches of the request's own ranges — the request line, one header line, one
JSON member or form field — on UTF-16 offsets with the file's line endings. Comments,
`# @directives`, scripts, `{{variables}}`, other requests, unknown headers and the body's
formatting stay byte-identical. Bodies the form cannot represent (multipart, files, GraphQL,
WebSocket) are shown read-only. CSV rows are edited the same way (`CSVDocument`: only changed
rows are rewritten; encoding, delimiter and line endings kept).

### Unresolved variables, inline

![M11: an unresolved variable added from the request; Environments ▸ + Variable as a page](docs/m11-ipad-variables.png)

The request bar (and the card on iPhone) lists the unresolved `{{variables}}` of the current
request only. Tap a name — or a red `{{token}}` in the URL — to add its value: a small form (a
sheet with a detent on iPhone) with a secure field for secret-looking names, the scope (the
environment, `$shared` or runtime `client.global`) and where to store it (env.json, the private
env file or the Keychain; secrets never default to the committed file). Add (⏎) opens the next
unresolved name; *Add all…* lists them together; *Add & Send* runs the request. Env files are
edited with minimal diffs (`JSONTextEditor`): only the touched member changes, the rest of the
file keeps its layout.

### Fixes from the iPad 1.0 build

![M11: the response header before and after, iPad in landscape](docs/m11-ipad-fixes.png)

- The "drag handle" over Send and Examples was the status pill, squeezed to one character by a
  header row that did not fit and drawn as a tall glass capsule. The header now keeps status, time
  and size on the first row, moves the badges ("Status 404 is not documented", JWT, redirects) to
  a second row when narrow, and turns the response and operation tabs into a menu when the
  segments do not fit.
- Relative paths no longer show `/private…` on device: both URLs are standardized and symlinks
  resolved before relativizing (`FolderPath`).
- The OpenAPI samples run against the built-in mock server: the samples have a `mock`
  environment (`baseUrl` = `http://127.0.0.1:4180`, added to older sample folders too); Open
  Samples on iOS selects it and starts the mock server; on the Mac nothing changes and the
  operation shows a *Start* hint while the mock is stopped.
- Environments ▸ + Variable / + Environment and the cookie editor are pages in the same sheet
  with Cancel / Add on iOS, not a second sheet; fixed Mac widths are gone from iOS sheets; text
  fields for code have no autocapitalization, autocorrection or QuickType suggestions.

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

## Done in M4

- TeapotCore: ordered JSON editing of env files, Keychain-backed variables, variable
  catalog (sources, precedence, unresolved names), redaction, JetBrains `Security.Auth`
  profiles with Authorization Code + PKCE, Client Credentials, Password, Device
  Authorization, refresh, OIDC discovery and a Keychain token cache, `$auth.token` /
  `$auth.idToken`, JWT decode and HS/RS/PS/ES verification with PEM / JWK / JWKS;
  207 Swift Testing tests in total (mock IdP, loopback redirect, keys generated per test)
- macOS app: Environments & Variables, Auth Profiles and JWT Inspector windows, JWT tab and
  badge in the response viewer, *Inspect JWT* context menu, masked Copy as cURL, auth
  profiles in the OpenAPI Auth tab
- Samples: `auth.http` and auth profiles in the sample environments (fictional
  `*.example` issuer, a demo JWT signed with `teapot-demo-secret`)

## Done in M5

- TeapotCore: GraphQL lexer/parser (executable documents and SDL, error recovery), schema
  model from SDL or introspection, validation, completion, formatter, Apollo Federation
  support, schema cache and fetcher, GRAPHQL requests (variables, query files, operation
  selection, APQ, batching), subscriptions over `graphql-transport-ws` / legacy `graphql-ws`,
  error location mapping; a demo server with two subgraphs; 287 Swift Testing tests in total
  (80 for GraphQL, end-to-end against the in-process server, including the whole
  `samples/graphql.http`)
- macOS app: GraphQL highlighting, completion popup, inline diagnostics, Prettify, operation
  picker, Schema Explorer with federation entities, Errors and Stream tabs, partial-data badge,
  subscription Stop, pink `GQL` method badge
- Samples: `graphql.http`, `graphql/teashop.graphqls`, two subgraph SDLs, a query file

## Done in M6

- TeapotCore: RFC 6265 cookie parser and jar (JetBrains `http-client.cookies` format), network
  configuration (`SSLConfiguration`, client identities, custom CAs, proxies), connection
  timeline from task metrics, SSE parser and streaming, `WEBSOCKET` requests, code export,
  Postman collection / environment and cURL importers with script translation, a live
  compatibility corpus (opt-in); 357 Swift Testing tests in total
- macOS app: Cookies / Timeline / Events / Messages tabs, Cookie Jar and Network Settings
  windows, Import sheet with preview and report, drag & drop, cURL paste, Copy Request As
- Samples: `essentials.http`; the demo server gained cookie, SSE and WebSocket echo endpoints

## Done in M7

- TeapotCore: RFC 4180 CSV reader / writer with encoding and delimiter detection, `# @data`
  binding and editing, data columns as loop axes, single-row / selected-row runs, iteration
  preview without sending; git status / diff parsers, secret file and content checks,
  `.gitignore` edits and a `git` process client (stage, unstage, stop tracking, commit with
  identity checks); 400 Swift Testing tests in total (including runs against real temporary
  repositories and data-driven runs against a local server)
- macOS app: Data tab (iteration table, Bind CSV, per-row pass / fail, Failed only, Run Failed,
  Run Row), *Failed only* in the iterations list, Source Control window (status, diff, stage,
  commit, secrets excluded, .gitignore / stop tracking) and a branch button in the toolbar
- Samples: `data.http` with `data/orders.csv`; the demo server gained `/essentials/orders` and
  sends real reason phrases (`200 OK` instead of `200 No Error`)

## Done in M8

- TeapotCore: mock server (routes from `# @mock` and `<>` response files, OpenAPI examples and
  schema samples, path patterns, `Prefer: code / example`, CORS, `NWListener` on 127.0.0.1 with a
  request log), Numbers documents detected with export advice; 429 Swift Testing tests in total
  (including a real server on a free port answered over `URLSession`)
- iPad app (`TeapotPad` target, iPadOS 26, iPad only, same bundle id): shared views, document
  picker folders with bookmarks, `UITextView` editor, tools as sheets, menu bar shortcuts; the Mac
  app's sources were split into `App/Sources` (shared), `App/macOS` and `App/iOS`
- Both apps: Mock Server window / sheet and toolbar button; Numbers fallback in the Data tab
- Samples: `mock.http` and `mock/2026-01-01T120000.404.json`

## Done in M9

- TeapotCore: Digest / OAuth 1.0a / AWS SigV4 request auth, PEM / DER client identities built
  in memory, JSON Schema validation for scripts, request header edits and `client.stopRun()`,
  per-row pre-request scripts, WebSocket response handlers and binary frames, new Postman and
  cURL mappings; 452 Swift Testing tests
- Both apps: certificate key field, per-row toggle and content-sized columns in the Data tab,
  binary sends in the WebSocket send box; iPad editor gutter and completion; opaque iOS icon
- Samples: a binary frame + handler WebSocket request in `essentials.http` (the demo echo
  returns binary frames)

## Done in M10

- TeapotCore:
  - HAR 1.2 parser (Chrome / Safari / Firefox quirks) and a multi-cURL splitter (bash and cmd);
  - noise and host filter;
  - correlation engine (JSON, headers, Location, hidden inputs, CSRF meta → path, query, headers,
    Bearer / Basic, JSON, form, multipart);
  - scenario writer with env and private env, status and goal tests;
  - `# @scenario` directive, stop-on-failure Run All and `ScenarioRunner`;
  - scheduler timing with an injected clock;
  - `.teapot/runs/` run log with rotation and masking;
  - 497 Swift Testing tests, including an end-to-end test: import the HAR fixture, run it against
    the demo shop, every step passes with fresh values.
- Both apps:
  - HAR source and correlation review in Import, `.har` drop on the sidebar;
  - Run File as Scenario;
  - Schedules (window / sheet) with Run Now, history and failure notifications;
  - `.teapot/runs/` excluded in Source Control.
- Demo server: the fictional Kettle & Leaf shop under `/shop/*`. Samples: `recordings/kettle-and-leaf.har`,
  `shop.http`, `shop` / `shop-staging` environments.
- Docs: [docs/ci-ijhttp.md](docs/ci-ijhttp.md), [docs/run-history.md](docs/run-history.md).

## Done in M11

- TeapotCore: `RequestForm` / `RequestFormEditor` (minimal-diff form edits), `CSVDocument`,
  `AdaptiveLayout` and `RequestReference` (fold / unfold continuity), `FolderPath`,
  `JSONTextEditor` (minimal-diff env file writes), unresolved variables per request; 573 Swift
  Testing tests.
- iOS app: iPhone support, compact layout, request card, Form, Data table, run history, quick
  cURL request, several windows; inline unresolved variables on all platforms.
- Fixes from the iPad 1.0 build (response header, `/private` paths, variables sheet, samples on
  the mock server, compact list density).

## Done in M12

- **Start an API from zero.** Each of these is in the HTTP Files "+" menu, the Collections "+" menu, File ▸ New or the context menu of a collection:
  - **New Request** (⌘T): from a URL or a pasted cURL command, with `{{variable}}` and path completion.
  - **New HTTP File** (⌘N) and **New Folder**.
  - **New API…**: a `.http` file, environments with a URL variable, authentication (Bearer, Basic, API key, OAuth 2) with its secrets in the private env file or the Keychain, and optionally an empty OpenAPI spec. Every file it creates or changes is listed before Create.
  - **Find OpenAPI…**: from a docs page, base URL or spec URL to the spec, then Add by URL or Save to Folder. See [docs/openapi-discovery.md](docs/openapi-discovery.md).
  - **Add Operation…**: method, path, tag and JSON examples written into a spec file, with the rest of the file kept as it is.
- **Templates** replace Open Samples: read-only, runnable, with Use in This Folder / Copy to Folder.
- **HTML / XML responses**: Pretty with highlighting and a sandboxed Preview (no scripts, network or cookies).
- **OpenID Connect setup** from the issuer's discovery document (Keycloak preset).

![New OpenID Connect profile from a discovery document](docs/m13-oidc-signin.png)

## Done in M14

![M14: one Requests tree, a request linked to its folder's spec, with the Docs panel](docs/screenshots/m14/tree-light.png)

- **One tree, Requests**: folders → `.http` files → requests. Collections and HTTP Files are
  one section; History and Templates stay, collapsible.
- **A spec is attached to a folder** (a spec file in it, a URL with Refresh, or Find OpenAPI),
  shown as a badge on the folder. Existing collections are attached to the folder whose
  requests use them; nothing is written to `.teapot/collections.json` until you add a request
  from a spec or attach one yourself.
- **Requests link to operations by method and path**, with no new syntax. A linked request
  gets spec completion, a check before sending and of the response, a Docs panel and the
  spec's auth profiles and mock.
- **Drift**: ⚠ on a request whose operation was removed from the spec, a question mark
  (*undocumented*) on a request to the spec's API that the spec does not describe (Add to Spec…).
- **Unused operations**, greyed and grouped by tag (filter menu: Show Unused Operations, Show
  Only Drift). *Add to File…* writes one into a `.http` file, with a preview first.
- TeapotCore: `SpecLinker`, `SpecAttachment`, `SpecSnapshotStore`, `RequestTree`, `SpecCheck`,
  `SpecCompletion`; 812 Swift Testing tests.
- Screenshots: [docs/screenshots/m14/](docs/screenshots/m14/).

## Not done yet / known limitations

- iPhone (M11):
  - No iPhone Duo Simulator exists: folding was checked with `-TeapotFoldDemo` on an iPhone
    Simulator and with unit tests, not on hardware.
  - Tapping a red `{{token}}` inside the code editor does not open the inline form yet (the
    request bar, the card's URL and the names in the warning do).
  - The mock server and schedules are not offered in compact width.

- Recording (M10):
  - Correlation is value matching, not data-flow analysis:
    - a value that the server derives (hashes, signatures, request-time HMACs) or the browser
      computes in JavaScript is not found;
    - a value that appears in a response but is sent in a different encoding (base64, a JSON
      string inside a form field) is not found;
    - short values (under 4 characters, numbers below 1000, plain words) are never correlated.
  - Cookies are left to the cookie jar.
  - GraphQL bodies are correlated as JSON, without operation awareness.
  - WebSocket and SSE steps are dropped.
  - Multipart files must be added by hand.
  - Schedules run only while the app runs (iPad: in the foreground). There is no CLI runner; use
    `ijhttp` in CI.
  - Run history on iPhone is read-only (Run Now runs the file there; schedules stay on the Mac).

- iPad: no Source Control (no git on iPadOS), one window; OAuth loopback redirects not verified on a device; built and run in the Simulator only.
- Mock server: HTTP/1.1 with `Connection: close` (no keep-alive, no TLS, no chunked request
  bodies, no WebSocket / SSE / GraphQL mocking); responses are static (no templating of request
  values); `# @mock` lines must stand in the comment block above the request line.

- Data: pre-request scripts run once per request unless `# @pre-request-per-row` is set; CSV values are strings; no editing of CSV
  cells in the app; the Data tab shows the first 1000 rows; `.numbers` / `.xlsx` are not read
  (export them as CSV).
- Git: commit only (no push / pull / branches / history / amend / partial staging of hunks);
  open the repository root (a sub-folder of a repository is expected to fail in the sandbox); `~/.gitconfig`,
  credential helpers and global hooks are not visible to the sandboxed git; the secret scan is a
  heuristic and only warns.

- Cookies: no public suffix list (a `Domain` without a dot is rejected unless it is the
  host), SameSite is stored but not enforced, session cookies persist like in the JetBrains
  jar until cleared.
- Network: legacy OpenSSL-encrypted PEM keys must be converted to PKCS#8 (`openssl pkcs8 -topk8`);
  certificate files outside the opened folder are not readable by
  the sandboxed app after a restart.
- WebSockets: response handlers run once, after the connection closes (not per message); a
  frame sent from the send box after the scripted steps is not seen by handlers of that run.
- Auth: Digest answers one challenge per request (no nonce caching across requests); OAuth 1
  `oauth_body_hash` and RSA-SHA1 are not supported; AWS SigV4 does not do chunked / unsigned
  payload uploads or presigned URLs.
- Postman import: Hawk and NTLM auth are reported, not converted; `pm.sendRequest`,
  `setNextRequest("name")`, data files, `require()`, lodash and CryptoJS become TODO lines.


- GraphQL: no multipart responses (`@defer` / `@stream`, incremental delivery) and no file
  uploads (multipart request spec); subscriptions over SSE are not supported (WebSocket only);
  response handlers do not run for subscriptions; no supergraph composition or query planning
  (subgraphs are explored one at a time); the schema of an endpoint is not refreshed
  automatically when it changes; completion and validation work on the inline document only
  (a `< file.graphql` reference is validated and errors are summarised on its line); the
  Schema Explorer edits nothing (read-only) and `.graphql` files open in their default editor.

- Pre-request scripts run **once** per request, before loop expansion (not once per
  iteration; `request.iteration()` is `0` there) unless `# @pre-request-per-row` is set.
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
- Variables window: values set by scripts (`request.variables`) exist only during a run
  and are not listed; the window shows one environment at a time (no all-environments
  matrix yet); object/array env values are edited as text and written back as strings.
- OAuth: no Implicit grant, no token revocation endpoint, no `private_key_jwt` / mTLS
  client authentication, no per-request `Custom Request Headers` on API calls; the
  `$auth.*` lookup follows variables one level deep (e.g. `Authorization: {{authHeader}}`).
- iCloud Keychain (`"keychain": "icloud"`) needs a signed build with a keychain access
  group; with the ad-hoc local signing used here writing such an item is expected to
  fail with a Keychain error (not verified with a signed build yet).
- JWT: JWE cannot be decrypted; `crit` headers and `x5c` chains are not validated; `aud`
  is shown but not checked against an expected value.
- Response headers come from `HTTPURLResponse` (case/order normalised, duplicates merged;
  `Set-Cookie` headers are split back for the cookie jar).
- Binary responses are shown as text (no image/PDF preview yet).
- Unsigned (ad-hoc) builds only; no App Store / TestFlight setup.

See [docs/roadmap.md](docs/roadmap.md).

## License

Licensed under the [Apache License, Version 2.0](LICENSE). Copyright 2026 sagan.dev.

## Trademark

The name “418 Teapot” and the app icon are not covered by the license. Forks
and redistributions must use a different name and icon.
