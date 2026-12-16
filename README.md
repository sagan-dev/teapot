# 418 Teapot

A native HTTP client for macOS (iPadOS later) that speaks the JetBrains HTTP Client
`.http` format. Files live in your own folder (and your git repo); the app never
locks them into a database.

![M1 screenshot](docs/m1.png)

## Requirements

- macOS 26 or later (Liquid Glass UI, no back-deployment), iPadOS 26 later
- Xcode 26+ (built with Xcode 27.2 / Swift 6.4), Swift 6 language mode, strict concurrency
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) — the `.xcodeproj` is generated, not committed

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
request with that `###` title or `# @name`.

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
    JSONFormatter.swift           order-preserving JSON pretty printer
    SyntaxHighlighter.swift       tokenizer for the editor (UTF-16 ranges)
  Tests/TeapotCoreTests/          Swift Testing suites + local NWListener test server
App/
  Sources/                        SwiftUI macOS app
    TeapotApp.swift               scene, menus (⌘↩ run, ⇧⌘O open folder), Settings
    Workspace.swift               @Observable state: folder, files, envs, running, history
    ContentView.swift             NavigationSplitView, toolbar, environment picker, welcome
    SidebarView.swift             HTTP FILES list (files → requests), filter, history
    EditorPane.swift              request bar, editor, status bar
    CodeEditor.swift              NSTextView editor + gutter (line numbers, ▶ Run markers)
    ResponseView.swift            status pill, time, size, Body / Headers / Raw
    MethodBadge.swift             36 pt method badge (DELETE → DEL)
    Theme.swift                   colours from the Figma file, formatting helpers
  Resources/Assets.xcassets       placeholder icon (tools/make-icon.swift)
samples/                          demo.http (httpbin.org), local.http (localhost:8080), env files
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
  `$isoTimestamp`, `$randomInt`, `$random.*`, `$env.NAME`) → in-place `@var` of the
  file → selected environment (private file merged over public, over `$shared`).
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

## `.http` support in M1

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
| `< {% %}` / `> {% %}` / `< file.js` / `> file.js` scripts | parsed & kept, **not executed** (M2) |
| `<> previous-response` refs | ignored |
| `GRAPHQL` | sent as JSON POST `{ "query": … }` |
| `WEBSOCKET`, `GRPC` | parsed, not runnable |

## Done in M1

- TeapotCore: parser, environments, variables, execution, JSON formatter, tokenizer
- 60 Swift Testing tests (parser edge cases, substitution, env merge, builder,
  execution against a local in-process server incl. redirects and timeouts)
- macOS app: folder sidebar with files and requests, highlighted editor with
  gutter Run markers and ⌘↩, response viewer (status, time, size, Body / Headers /
  Raw, pretty JSON), environment picker, history, Copy as cURL, settings
  (redirects, timeout)

## Not done yet / known limitations

- Scripts are not executed (M2). `client.global` values are therefore not available.
- No request tabs (the Figma design has them); the request under the caret is the
  active one.
- No OpenAPI collections, quick open (⌘K), Params/Auth/Form views (M3+).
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
