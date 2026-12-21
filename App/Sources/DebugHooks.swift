#if DEBUG
import Foundation
import SwiftUI
import TeapotCore
#if os(macOS)
import AppKit
#endif

/// State the in-process checks (`-TeapotM13Check`) read: the key of the open "Move to secrets" proposal.
@MainActor
enum DebugProbe {
    static var secretProposal: String?
}

/// Debug builds only: launch arguments for screenshots and demos that are not in Release.
@MainActor
enum DebugHooks {
    /// `-TeapotStartMock YES` starts the mock server (on the saved port) before
    /// `-TeapotAutoRun` sends a request, so the request can be answered by it.
    static func startMockIfRequested(_ workspace: Workspace) async {
        guard UserDefaults.standard.bool(forKey: "TeapotStartMock"), workspace.folderURL != nil else { return }
        workspace.mock.start(workspace)
        for _ in 0..<40 where !workspace.mock.isRunning && workspace.mock.error == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// `-TeapotDemoSchedules YES` (with the demo server on 127.0.0.1:4000): opens a fresh copy of
    /// the bundled samples in the container's tmp folder, schedules `shop.http` against `shop` and
    /// `shop-staging` (nothing listens there, so it fails) and runs them, for the Schedules screenshot.
    static func demoSchedulesIfRequested(_ workspace: Workspace) async {
        guard UserDefaults.standard.bool(forKey: "TeapotDemoSchedules"),
              let bundled = Bundle.main.url(forResource: "samples", withExtension: nil) else { return }
        // After the last folder is restored, which would replace the demo folder.
        for _ in 0..<30 where workspace.folderURL == nil { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(300))
        let fm = FileManager.default
        let parent = URL.temporaryDirectory.appendingPathComponent("schedules-demo", isDirectory: true)
        let folder = parent.appendingPathComponent("Samples", isDirectory: true)
        try? fm.removeItem(at: parent)
        try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
        guard (try? fm.copyItem(at: bundled, to: folder)) != nil else { return }
        workspace.open(folder: folder, saveBookmark: false)
        if let file = workspace.files.first(where: { $0.relativePath == "shop.http" }) {
            workspace.selectedFileURL = file.url
            workspace.sidebarSelection = .file(file.url)
        }
        let model = workspace.schedules
        for s in model.schedules { model.remove(s.id) }
        if let dir = model.runLog?.directory { try? FileManager.default.removeItem(at: dir) }
        var staging = model.add(file: "shop.http", environment: "shop-staging", frequency: .hourly(minute: 30))
        staging.notifyOnFailure = false
        model.update(staging)
        var shop = model.add(file: "shop.http", environment: "shop", frequency: .everyMinutes(15))
        shop.notifyOnFailure = false
        model.update(shop)
        for id in [shop.id, staging.id, shop.id, shop.id] {
            model.runNow(id)
            for _ in 0..<100 where model.running.contains(id) { try? await Task.sleep(for: .milliseconds(100)) }
        }
        model.selectedID = shop.id
    }

    /// A fresh copy of the bundled samples in the container's tmp folder, opened without saving a
    /// bookmark (the user's own Samples folder is not touched).
    static func openFreshSamples(_ workspace: Workspace, name: String, keep: Bool = false) async -> Bool {
        guard let bundled = Bundle.main.url(forResource: "samples", withExtension: nil) else { return false }
        for _ in 0..<30 where workspace.folderURL == nil { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(300))
        let fm = FileManager.default
        let parent = URL.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let folder = parent.appendingPathComponent("Samples", isDirectory: true)
        if !(keep && fm.fileExists(atPath: folder.path)) {
            try? fm.removeItem(at: parent)
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            guard (try? fm.copyItem(at: bundled, to: folder)) != nil else { return false }
        }
        workspace.open(folder: folder, saveBookmark: false)
        return true
    }

    /// `-TeapotSidebarDemo YES`: a fresh copy of the samples, then a session of expanding and
    /// collapsing files, collections and tags and selecting rows (the outline regression of 1.0 (2)).
    static func sidebarDemoIfRequested(_ workspace: Workspace) async {
        guard UserDefaults.standard.bool(forKey: "TeapotSidebarDemo"), await openFreshSamples(workspace, name: "sidebar-demo") else { return }
        for _ in 0..<50 where workspace.collections.contains(where: { $0.document == nil }) { try? await Task.sleep(for: .milliseconds(100)) }
        let step = Duration.milliseconds(400)
        workspace.expandedFiles = Set(workspace.files.map(\.url))
        try? await Task.sleep(for: step)
        workspace.expandedCollections = Set(workspace.collections.map(\.id))
        try? await Task.sleep(for: step)
        for c in workspace.collections {
            for op in c.document?.operations ?? [] { workspace.expandedTags.formUnion(Workspace.groupKeys(c.id, path: op.path)) }
        }
        try? await Task.sleep(for: step)
        if let file = workspace.files.first { workspace.expandedFiles.remove(file.url) }
        try? await Task.sleep(for: step)
        if let file = workspace.files.first {
            workspace.expandedFiles.insert(file.url)
            workspace.select(.request(file.url, max(0, file.parsed.requests.count - 1)))
        }
        try? await Task.sleep(for: step)
        if let c = workspace.collections.first, let op = c.document?.operations.last { workspace.select(.operation(c.id, op.id)) }
        try? await Task.sleep(for: step)
        // Leave only the first collection, its tags and two files open for the screenshot.
        workspace.expandedCollections = Set(workspace.collections.prefix(1).map(\.id))
        workspace.expandedFiles = Set(workspace.files.prefix(2).map(\.url))
        if let file = workspace.files.first { workspace.select(.request(file.url, max(0, file.parsed.requests.count - 1))) }
    }

    /// M13 screenshots: edits made as the request tabs make them.
    static func m13Demo(_ demo: String, workspace: Workspace, file: HTTPFileDocument, request: HTTPRequestDefinition) {
        let ref = RequestReference(fileURL: file.url, request: request)
        switch demo {
        case "toggles":
            workspace.applyForm([.addQuery(name: "limit", value: "10"), .addQuery(name: "origin", value: "Uji"), .disableQuery(1),
                                 .addHeader(name: "X-Trace", value: "{{$uuid}}"), .addHeader(name: "Prefer", value: "code=404"),
                                 .disableHeader(2)], to: ref)
        case "secret":
            // SigV4 with a literal secret key in the file: the tab offers "Move to secrets".
            if let form = RequestForm(text: file.text, requestIndex: request.index) {
                let target = RequestAuth.awsSigV4([.init("accessKey", "AKIAIOSFODNN7EXAMPLE"), .init("secretKey", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"),
                                                   .init("region", "eu-central-1"), .init("service", "execute-api")])
                workspace.applyForm(target.edits(from: form.headers, tags: request.tags), to: ref)
            }
        case "oauth1", "sigv4":
            if let form = RequestForm(text: file.text, requestIndex: request.index) {
                let target = demo == "oauth1" ? RequestAuth.oauth1Template : RequestAuth.sigV4Template
                workspace.applyForm(target.edits(from: form.headers, tags: request.tags), to: ref)
            }
        case "expired":
            // A token set by the login request's handler, expired 15 minutes ago.
            func b64(_ s: String) -> String {
                Data(s.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
                    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            }
            let exp = Int(Date().timeIntervalSince1970) - 900
            workspace.globals.set("token", .string(b64(#"{"alg":"HS256","typ":"JWT"}"#) + "." + b64(#"{"sub":"earl.grey","exp":\#(exp)}"#) + ".c2ln"))
        case "bodyform":
            if let edits = try? RequestBodyType.form.edits(text: file.text, requestIndex: request.index) {
                workspace.applyForm(edits, to: ref)
            }
        default:
            break
        }
    }

    /// `-TeapotRegression fresh|keep`: the release checklist's regression pass, driven from
    /// inside the app (no accessibility access needed). Opens a copy of the samples in the
    /// container's tmp folder (`keep` reuses the copy of an earlier launch: the relaunch check),
    /// expands / collapses everything, selects every operation and request, sends operations to
    /// the mock server, resizes the window and opens the tool windows. Results are logged as
    /// `TPREG` lines.
    static func regressionIfRequested(_ workspace: Workspace, openWindow: @escaping (String) -> Void) async {
        guard let mode = UserDefaults.standard.string(forKey: "TeapotRegression"),
              await openFreshSamples(workspace, name: "regression", keep: mode == "keep") else { return }
        func log(_ s: String) { NSLog("TPREG %@", s) }
        // `response`: a file's first request answered by the mock server (screenshots);
        // `-TeapotOpenPath "Kettle Fleet/fleet.http" -TeapotOpenEnv acc` (default mock.http, mock).
        if mode == "response" {
            let path = UserDefaults.standard.string(forKey: "TeapotOpenPath") ?? "mock.http"
            workspace.mock.start(workspace)
            for _ in 0..<40 where !workspace.mock.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            // `-TeapotOpenRequest 5`: another request of the file than the first.
            let index = UserDefaults.standard.integer(forKey: "TeapotOpenRequest")
            if let f = workspace.files.first(where: { $0.relativePath == path }),
               let r = f.parsed.requests[safeIndex: index] ?? f.parsed.requests.first {
                workspace.expandedFiles.insert(f.url)
                workspace.select(.request(f.url, r.index))
                workspace.selectedEnvironment = UserDefaults.standard.string(forKey: "TeapotOpenEnv") ?? "mock"
                workspace.responseRaw = UserDefaults.standard.bool(forKey: "TeapotResponseRaw")
                if UserDefaults.standard.bool(forKey: "TeapotDataTab") { workspace.editorTab = .data }
                if UserDefaults.standard.bool(forKey: "TeapotTestsTab") { workspace.editorTab = .tests }
                // `-TeapotShowRequestTab Headers`: the request pane's Tabs view on that tab (M13).
                if let name = UserDefaults.standard.string(forKey: "TeapotShowRequestTab"), let tab = EditorTab(rawValue: name) {
                    workspace.editorTab = tab
                }
                if UserDefaults.standard.bool(forKey: "TeapotWholeFile") { workspace.showWholeFile = true }
                var r = r
                // `-TeapotM13Demo toggles`: the request edited the way the Form does it, for screenshots.
                // `-TeapotCRLF YES`: the file as a Windows (CRLF) file first, to check the Form keeps it.
                if UserDefaults.standard.bool(forKey: "TeapotCRLF") {
                    f.text = f.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
                    f.saveNow()
                    r = f.parsed.requests[safeIndex: r.index] ?? r
                }
                if let demo = UserDefaults.standard.string(forKey: "TeapotM13Demo") {
                    m13Demo(demo, workspace: workspace, file: f, request: r)
                    r = f.parsed.requests[safeIndex: r.index] ?? r
                }
                #if os(macOS)
                // `-TeapotM13Check secret|undo|keychain`: in-process checks of the running app, then quit.
                if let check = UserDefaults.standard.string(forKey: "TeapotM13Check") {
                    await DebugM13Checks.run(check, workspace: workspace, file: f, request: r)
                    return
                }
                #endif
                if UserDefaults.standard.bool(forKey: "TeapotAddTestDemo") {
                    // The Tests tab screenshot: one template added the way "Add Test" does, failing on purpose.
                    workspace.addTest(TestAuthoring.snippet(.jsonPathType([.index(0), .key("id")], .string)), to: r, in: f)
                    r = f.parsed.requests.first ?? r
                }
                workspace.run(r, in: f)
                for _ in 0..<100 where workspace.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            }
            try? await Task.sleep(for: .milliseconds(600))
            // `-TeapotStartSheet newAPI | addOperation | <URL>`: a Start sheet for screenshots
            // (a URL opens Find OpenAPI and starts the search).
            if let sheet = UserDefaults.standard.string(forKey: "TeapotStartSheet") {
                switch sheet {
                case "newAPI":
                    let model = NewAPIModel(workspace: workspace)
                    model.name = "Kettle Fleet"
                    model.environments = [.init(name: "dev", url: "http://127.0.0.1:8080"), .init(name: "staging", url: "https://staging.kettle.example")]
                    model.authKind = .bearer
                    model.token = "{{token}}"
                    model.createOpenAPI = true
                    workspace.startSheet = .newAPI(model)
                case "addOperation":
                    if let c = workspace.collections.first(where: { if case .file = $0.source { $0.document != nil } else { false } }) {
                        workspace.presentAddOperation(to: c, tag: "kettles")
                        if case .addOperation(let m)? = workspace.startSheet {
                            m.method = "POST"
                            m.path = "/kettles/{id}/descale"
                            m.summary = "Descale a kettle"
                            m.responseExample = #"{"id": "k-42", "status": "descaling"}"#
                        }
                    }
                default:
                    workspace.presentFindOpenAPI(sheet, autoStart: true)
                }
                try? await Task.sleep(for: .seconds(3))
            }
            log("done")
            return
        }
        // `soak`: mock.http run against the mock server until 500 requests were sent, footprint
        // logged on the way; the app then stays idle for `leaks`. `-TeapotSoakCount` changes 500.
        if mode == "soak" {
            workspace.mock.start(workspace)
            for _ in 0..<40 where !workspace.mock.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            workspace.selectedEnvironment = "mock"
            guard let f = workspace.files.first(where: { $0.relativePath == "mock.http" }) else { log("no mock.http"); return }
            workspace.select(.file(f.url))
            let requested = UserDefaults.standard.integer(forKey: "TeapotSoakCount")
            let target = requested > 0 ? requested : 500
            var sent = 0, round = 0
            log("soak start footprint=\(footprintMB()) MB")
            while sent < target {
                workspace.runAll(in: f)
                for _ in 0..<400 where workspace.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
                sent += f.parsed.requests.count
                round += 1
                if round % 10 == 0 { log("soak sent=\(sent) footprint=\(footprintMB()) MB") }
            }
            try? await Task.sleep(for: .seconds(2))
            log("soak end sent=\(sent) footprint=\(footprintMB()) MB")
            log("done")
            return
        }
        // `templates`: the Templates section expanded and one template shown (screenshots).
        if mode == "templates" {
            workspace.collapsedSections = ["history"]
            workspace.expandedCollections = []
            workspace.expandedFiles = []
            if let info = workspace.templates.first(where: { $0.relativePath == "mock.http" }) ?? workspace.templates.first {
                workspace.showTemplatePreview(info)
            }
            log("templates=\(workspace.templates.count)")
            try? await Task.sleep(for: .seconds(1))
            log("done")
            return
        }
        // `oidc`: the mock server answers discovery; Auth Profiles ▸ Add OpenID Connect… filled in
        // (`-TeapotOIDCIssuer`, read by the sheet) (screenshots).
        if mode == "oidc" {
            workspace.mock.start(workspace)
            for _ in 0..<40 where !workspace.mock.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            workspace.selectedEnvironment = "mock"
            openWindow("auth")
            try? await Task.sleep(for: .seconds(3))
            log("done")
            return
        }
        // `removal`: Delete Request + Undo (byte check), History delete, a collapsed section, and
        // the Undo toast left on screen (screenshots).
        if mode == "removal" {
            // The 1.0 (5) bug: hiding one collection expanded the others.
            for _ in 0..<60 where workspace.collections.contains(where: { $0.document == nil && $0.error == nil }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if workspace.collections.count >= 2 {
                let first = workspace.collections[0], others = workspace.collections.dropFirst().map(\.id)
                workspace.expandedCollections = [first.id]
                workspace.removeCollectionWithUndo(first)
                try? await Task.sleep(for: .milliseconds(400))
                let expandedOthers = others.filter { workspace.expandedCollections.contains($0) }
                log(expandedOthers.isEmpty ? "hide keeps expansion ok" : "FAIL hide expanded \(expandedOthers)")
                workspace.performUndo()
                try? await Task.sleep(for: .milliseconds(400))
                log(workspace.collections.first?.id == first.id && workspace.expandedCollections == [first.id]
                    ? "undo hide ok" : "FAIL undo hide \(workspace.collections.map(\.id)) \(workspace.expandedCollections)")
            }
            if let f = workspace.files.first(where: { $0.relativePath == "mock.http" }), f.parsed.requests.count > 1 {
                let before = f.text
                let count = f.parsed.requests.count
                workspace.deleteRequest(1, in: f)
                log(f.parsed.requests.count == count - 1 ? "delete ok" : "FAIL delete count")
                workspace.performUndo()
                log(f.text == before ? "undo ok" : "FAIL undo text differs")
                workspace.collapsedSections = ["history"]
                workspace.expandedFiles.insert(f.url)
                workspace.select(.request(f.url, 0))
                workspace.deleteRequest(2, in: f)
            }
            try? await Task.sleep(for: .milliseconds(900))
            log("done")
            return
        }
        // `tree`: the one tree (M14) for screenshots: the Kettle Fleet spec attached to its folder,
        // a request linked to an operation with the docs panel, sent to the mock server.
        // `-TeapotTreeDemo unused|drift|addToFile|findOpenAPI|newSpec|variable` shows the other states.
        if mode == "tree" {
            for _ in 0..<60 where workspace.collections.contains(where: { $0.document == nil && $0.error == nil }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if let kettle = workspace.collections.first(where: { $0.id == "kettle.openapi.json" }) {
                workspace.attachSpec(kettle, to: "Kettle Fleet")
            }
            workspace.collapsedSections = ["templates"]
            workspace.expandedFiles = []
            workspace.mock.start(workspace)
            for _ in 0..<40 where !workspace.mock.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            workspace.selectedEnvironment = "mock"
            workspace.showSpecDocs = true
            workspace.editorTab = .request
            let demo = UserDefaults.standard.string(forKey: "TeapotTreeDemo") ?? ""
            if let fleet = workspace.files.first(where: { $0.relativePath == "Kettle Fleet/fleet.http" }) {
                workspace.expandedFiles.insert(fleet.url)
            }
            if let mock = workspace.files.first(where: { $0.relativePath == "mock.http" }) {
                workspace.expandedFiles.insert(mock.url)
                let index = demo == "drift" ? (mock.parsed.requests.firstIndex { $0.url.hasSuffix("/kombucha") } ?? 0) : 0
                if let r = mock.parsed.requests[safeIndex: index] {
                    workspace.select(.request(mock.url, r.index))
                    workspace.run(r, in: mock)
                    for _ in 0..<100 where workspace.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
                }
            }
            switch demo {
            case "unused":
                workspace.showUnusedOperations = true
                if let kettle = workspace.collection(id: "kettle.openapi.json"), let op = workspace.unusedOperations(of: kettle).first {
                    for op in kettle.document?.operations ?? [] { workspace.expandedTags.formUnion(Workspace.groupKeys(kettle.id, path: op.path)) }
                    workspace.select(.operation(kettle.id, op.id))
                }
            case "newSpec":
                // A spec saved twice into a folder without requests: one spec, its operations
                // listed by tag (collapsed but the first), an unused operation selected.
                guard let root = workspace.folderURL, let tea = workspace.collection(id: "teashop.openapi.yaml"),
                      case .file(let source) = tea.source else { log("FAIL newSpec"); break }
                let folder = root.appendingPathComponent("Tea Catalog", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent("tea-catalog.openapi.yaml")
                try? FileManager.default.copyItem(at: source, to: copy)
                workspace.addSpecFile(copy, folderURL: root, attachTo: "Tea Catalog")
                workspace.addSpecFile(copy, folderURL: root, attachTo: "Tea Catalog")
                for _ in 0..<60 where workspace.collections.contains(where: { $0.document == nil && $0.error == nil }) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                let specs = workspace.specs(attachedTo: "Tea Catalog")
                let entries = workspace.collectionsConfig.collections.filter { $0.path?.hasPrefix("Tea Catalog/") == true }
                log(specs.count == 1 && entries.count == 1 ? "attach twice ok" : "FAIL attach twice: \(specs.map(\.id)) \(entries.map(\.key))")
                workspace.expandedFiles = []
                workspace.expandedFolders = ["Tea Catalog"]
                if let spec = specs.first, let doc = spec.document, let op = doc.operations.dropFirst().first ?? doc.operations.first {
                    workspace.select(.operation(spec.id, op.id))
                }
            case "selectedSpec":
                // A spec saved twice at the root (builds before 13): the copy reads "· duplicate"
                // and folds its operations under its row; the original's row is selected.
                guard let root = workspace.folderURL, let tea = workspace.collection(id: "teashop.openapi.yaml"),
                      case .file(let source) = tea.source else { log("FAIL selectedSpec"); break }
                try? FileManager.default.copyItem(at: source, to: root.appendingPathComponent("teashop-2.openapi.yaml"))
                workspace.reload()
                for _ in 0..<60 where workspace.collection(id: "teashop-2.openapi.yaml")?.contentHash == nil {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                let copy = workspace.collection(id: "teashop-2.openapi.yaml")
                log(copy.flatMap(workspace.duplicateOriginal(of:))?.id == "teashop.openapi.yaml" ? "duplicate ok" : "FAIL duplicate")
                workspace.expandedCollections.insert("teashop-2.openapi.yaml")
                workspace.select(.collection("teashop.openapi.yaml"))
                #if os(macOS)
                // `-TeapotRowShot <png>`: the window snapshot does not draw the sidebar (glass), so the
                // rows are rendered on their own, unselected and selected (accent, increased prominence).
                if let path = UserDefaults.standard.string(forKey: "TeapotRowShot"), let copy {
                    func rows(_ scheme: ColorScheme) -> some View {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach([false, true], id: \.self) { selected in
                                ForEach([tea, copy], id: \.id) { spec in
                                    HStack(spacing: 6) { SpecBadge(spec: spec); Spacer(); MethodBadge(method: "POST") }
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .background(selected ? Color.accentColor : .clear, in: .rect(cornerRadius: 8))
                                        .environment(\.backgroundProminence, selected ? .increased : .standard)
                                }
                            }
                        }
                        .padding(10).frame(width: 340)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.colorScheme, scheme)
                    }
                    let renderer = ImageRenderer(content: HStack(spacing: 0) { rows(.light); rows(.dark) }.environment(workspace))
                    renderer.scale = 2
                    if let cg = renderer.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: path))
                        log("row shot \(path)")
                    }
                }
                #endif
            case "variable":
                // `{{baseUrl}}` not set in `local` (with `-TeapotVariablePopover baseUrl`).
                workspace.selectedEnvironment = "local"
                if let shop = workspace.files.first(where: { $0.relativePath == "shop.http" }), let r = shop.parsed.requests.first {
                    workspace.expandedFiles.insert(shop.url)
                    workspace.select(.request(shop.url, r.index))
                }
            case "paths":
                // A spec with several path levels attached to a folder: its operations grouped by
                // path (folders per static segment, a request file per path), compact folders (a
                // path folder with one child is one row: `graph/device-categories`,
                // `audit-srv/admin/v1/events`), and one request already added (a real
                // `consent-srv/v2/consents.http`, its folders on disk compacted to `consent-srv/v2`).
                guard let root = workspace.folderURL else { log("FAIL paths"); break }
                let folder = root.appendingPathComponent("Device Hub", isDirectory: true)
                let consents = folder.appendingPathComponent("consent-srv/v2", isDirectory: true)
                try? FileManager.default.createDirectory(at: consents, withIntermediateDirectories: true)
                try? "### List consents\nGET {{baseUrl}}/consent-srv/v2/consents\n".write(to: consents.appendingPathComponent("consents.http"), atomically: true, encoding: .utf8)
                let spec = folder.appendingPathComponent("device-hub.openapi.yaml")
                try? Self.deviceHubSpec.write(to: spec, atomically: true, encoding: .utf8)
                workspace.reload()
                workspace.addSpecFile(spec, folderURL: root, attachTo: "Device Hub")
                for _ in 0..<60 where workspace.collections.contains(where: { $0.document == nil && $0.error == nil }) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                workspace.showUnusedOperations = true
                workspace.expandedFolders = ["Device Hub", "Device Hub/consent-srv/v2"]
                workspace.expandedFiles = Set(workspace.files.filter { $0.relativePath.hasPrefix("Device Hub/") }.map(\.url))
                for hub in workspace.specs(attachedTo: "Device Hub") {
                    for op in hub.document?.operations ?? [] { workspace.expandedTags.formUnion(Workspace.groupKeys(hub.id, path: op.path)) }
                    workspace.expandedTags.remove(Workspace.tagKey(hub.id, "health.http"))
                }
                #if os(macOS)
                if let path = UserDefaults.standard.string(forKey: "TeapotRowShot") {
                    try? await Task.sleep(for: .milliseconds(300))
                    log(TreeSnapshot.write(workspace, to: path) ? "tree shot \(path)" : "FAIL tree shot")
                }
                #endif
            case "collectionVariables":
                // Kettle Fleet is a collection: its own environments (acc, prod), a `$shared`
                // collection value, and the spec's view with its variables (`-TeapotOpenWindow variables`).
                workspace.addVariable("apiVersion", env: EnvironmentSet.sharedKey, folder: "Kettle Fleet", value: "2026-01", location: .publicFile)
                workspace.addVariable("fleetToken", env: "acc", folder: "Kettle Fleet", value: "acc-demo-token", location: .privateFile)
                if let kettle = workspace.collection(id: "kettle.openapi.json") {
                    workspace.expandedFolders.insert("Kettle Fleet")
                    workspace.showSpecSettings(kettle)
                    try? await Task.sleep(for: .milliseconds(300))
                    workspace.selectedEnvironment = "acc"
                }
                log("collection \(workspace.envScopeFolder) env \(workspace.selectedEnvironment ?? "-") baseUrl \(workspace.resolver.lookup("baseUrl") ?? "-") fleetUrl \(workspace.resolver.lookup("fleetUrl") ?? "-") apiKey \(workspace.resolver.lookup("apiKey") ?? "-")")
            case "drift":
                workspace.showOnlyDrift = true
            case "addToFile":
                workspace.showUnusedOperations = true
                if let tea = workspace.collection(id: "teashop.openapi.yaml"), let op = workspace.unusedOperations(of: tea).first(where: { $0.method == "POST" }) {
                    workspace.presentAddToFile(tea, operation: op)
                }
            case "findOpenAPI":
                workspace.select(.folder("Kettle Fleet"))
                workspace.presentFindOpenAPI("http://127.0.0.1:\(workspace.mock.port)", autoStart: true, attachTo: "Kettle Fleet")
            default:
                break
            }
            try? await Task.sleep(for: .seconds(2))
            log("done")
            return
        }
        // `open`: only the fresh samples with auth.http selected (screenshots).
        if mode == "open" {
            if let f = workspace.files.first(where: { $0.relativePath == "auth.http" }) {
                workspace.expandedFiles.insert(f.url)
                workspace.select(.request(f.url, 0))
            }
            try? await Task.sleep(for: .seconds(1))
            // Scroll the sidebar (a far row) so an overlay scroller is visible in the screenshot.
            if let last = workspace.files.last, let r = last.parsed.requests.last, let f = workspace.files.first(where: { $0.relativePath == "auth.http" }) {
                workspace.expandedFiles.insert(last.url)
                workspace.select(.request(last.url, r.index))
                try? await Task.sleep(for: .milliseconds(400))
                workspace.select(.request(f.url, 0))
                try? await Task.sleep(for: .milliseconds(250))
            }
            log("done")
            return
        }
        let pause = Duration.milliseconds(350)
        for _ in 0..<80 where workspace.collections.contains(where: { $0.document == nil && $0.error == nil }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        log("files=\(workspace.files.count) collections=\(workspace.collections.count) loaded=\(workspace.collections.filter { $0.document != nil }.count) hidden=\(workspace.hiddenCollectionPaths.count)")
        for c in workspace.collections where c.error != nil { log("FAIL collection \(c.id): \(c.error ?? "")") }
        if let e = workspace.collectionsError { log("FAIL collectionsError \(e)") }
        if workspace.collections.isEmpty { log("FAIL no collections") }
        // Expand / collapse everything twice.
        for round in 1...2 {
            workspace.expandedFiles = Set(workspace.files.map(\.url))
            workspace.expandedCollections = Set(workspace.collections.map(\.id))
            for c in workspace.collections {
                for op in c.document?.operations ?? [] { workspace.expandedTags.formUnion(Workspace.groupKeys(c.id, path: op.path)) }
            }
            try? await Task.sleep(for: pause)
            for f in workspace.files { workspace.expandedFiles.remove(f.url); try? await Task.sleep(for: .milliseconds(60)) }
            for c in workspace.collections {
                for op in c.document?.operations ?? [] {
                    workspace.expandedTags.subtract(Workspace.groupKeys(c.id, path: op.path)); try? await Task.sleep(for: .milliseconds(20))
                }
                workspace.expandedCollections.remove(c.id)
            }
            try? await Task.sleep(for: pause)
            log("expand/collapse round \(round) ok")
        }
        // Select every request and operation.
        var selected = 0
        for f in workspace.files {
            workspace.expandedFiles.insert(f.url)
            for r in f.parsed.requests {
                workspace.select(.request(f.url, r.index))
                if workspace.selectedFileURL != f.url || workspace.cursorLine != r.requestLineRange.startLine { log("FAIL select \(f.relativePath)#\(r.index)") }
                selected += 1
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        // One tree (M14): an unused operation opens its preview; a used one opens its request.
        workspace.showUnusedOperations = true
        for c in workspace.collections {
            let unused = Set(workspace.unusedOperations(of: c).map(\.id))
            for op in c.document?.operations ?? [] {
                workspace.select(.operation(c.id, op.id))
                if unused.contains(op.id) {
                    if workspace.activeSession == nil { log("FAIL operation \(c.id) \(op.id)") }
                } else if case .request? = workspace.sidebarSelection {
                } else {
                    log("FAIL used operation \(c.id) \(op.id) did not open its request")
                }
                selected += 1
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        workspace.showUnusedOperations = false
        log("selected \(selected) rows")
        let tree = workspace.treeState
        let linked = tree.links.values.filter { if case .linked = $0 { true } else { false } }.count
        let drift = tree.links.values.filter(\.isDrift).count
        let unusedTotal = workspace.collections.reduce(0) { $0 + workspace.unusedOperations(of: $1).count }
        log("tree specs=\(workspace.specFolders.sorted { $0.key < $1.key }.map { "\($0.key)→\($0.value.isEmpty ? "/" : $0.value)" }.joined(separator: ",")) linked=\(linked) drift=\(drift) unused=\(unusedTotal)")
        if let folder = workspace.folderURL, FileManager.default.fileExists(atPath: CollectionsConfig.fileURL(in: folder).path) {
            log("FAIL .teapot/collections.json written without a user action")
        }
        // Send a few operations to the mock server.
        workspace.mock.start(workspace)
        for _ in 0..<40 where !workspace.mock.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        workspace.selectedEnvironment = "mock"
        log("mock running=\(workspace.mock.isRunning) port=\(workspace.mock.port)")
        var sent = 0
        for c in workspace.collections {
            let unused = Set(workspace.unusedOperations(of: c).map(\.id))
            for op in (c.document?.operations ?? []).filter({ $0.method == "GET" && !$0.path.contains("{") && unused.contains($0.id) }).prefix(2) {
                workspace.select(.operation(c.id, op.id))
                guard let s = workspace.activeSession else { continue }
                workspace.runOperation(s)
                for _ in 0..<100 where workspace.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
                let status = workspace.results.first?.response?.statusCode
                log("sent \(op.method) \(op.path) → \(status.map(String.init) ?? "no response: \(workspace.results.first?.error ?? workspace.runError ?? "?")")")
                sent += 1
            }
        }
        // A request of an .http file without auth, sent to the mock server.
        if let f = workspace.files.first(where: { $0.relativePath == "mock.http" }) ?? workspace.files.first,
           let r = f.parsed.requests.first(where: { !$0.headers.contains { $0.name == "Authorization" } }) {
            workspace.select(.request(f.url, r.index))
            workspace.run(r, in: f)
            for _ in 0..<200 where workspace.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            log("sent \(f.relativePath) \(r.method) \(r.url) → \(workspace.results.first?.response.map { String($0.statusCode) } ?? "no response: \(workspace.results.first?.error ?? workspace.runError ?? "?")")")
        }
        #if os(macOS)
        // Window sizes.
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true || $0.title.contains("Samples") }) {
            for size in [CGSize(width: 900, height: 560), CGSize(width: 1800, height: 1100), CGSize(width: 1200, height: 760)] {
                window.setFrame(NSRect(origin: window.frame.origin, size: size), display: true, animate: false)
                try? await Task.sleep(for: pause)
                log("window \(Int(window.frame.width))x\(Int(window.frame.height))")
            }
        } else {
            log("FAIL main window not found")
        }
        #endif
        // Tool windows and Import.
        for id in ["variables", "schedules", "cookies", "network", "mock", "git"] {
            openWindow(id)
            try? await Task.sleep(for: .milliseconds(700))
            log("opened \(id)")
        }
        workspace.showImport()
        try? await Task.sleep(for: pause)
        workspace.importModel?.ingest(text: "$ curl -X POST https://127.0.0.1:4180/kettles -H 'Content-Type: application/json' -d '{\"name\":\"K1\"}'")
        log("import detection: \(workspace.importModel?.detection?.summary ?? "none") source=\(workspace.importModel?.source.rawValue ?? "-")")
        log("done")
    }

    /// The process's physical footprint (what Activity Monitor shows as Memory), in MB.
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    /// `-TeapotRunAll YES` runs every request of the file selected by `-TeapotAutoRun`.
    static func runAllIfRequested(_ workspace: Workspace) {
        guard UserDefaults.standard.bool(forKey: "TeapotRunAll") else { return }
        workspace.runAllInFile()
    }
}
#endif

#if DEBUG
extension DebugHooks {
    /// A spec with several path levels (the `paths` tree demo).
    static let deviceHubSpec = """
    openapi: 3.0.3
    info: {title: Device Hub, version: "1.0"}
    servers:
      - {url: "https://hub.example.com", description: Production}
      - {url: "https://sandbox.hub.example.com", description: Sandbox}
    paths:
      /access-srv/device/register:
        post: {summary: Register a device, operationId: registerDevice, responses: {"201": {description: Registered}}}
      /access-srv/device/{id}:
        get: {summary: Get a device, operationId: getDevice, responses: {"200": {description: OK}}}
        delete: {summary: Remove a device, operationId: removeDevice, responses: {"204": {description: Removed}}}
      /access-srv/v1/passes:
        post: {summary: Issue a pass, operationId: issuePass, responses: {"201": {description: Issued}}}
      /access-srv/v1/passes/{passId}:
        get: {summary: Get a pass, operationId: getPass, responses: {"200": {description: OK}}}
      /consent-srv/v2/consents:
        get: {summary: List consents, operationId: listConsents, responses: {"200": {description: OK}}}
        post: {summary: Give consent, operationId: giveConsent, responses: {"201": {description: Given}}}
      /consent-srv/v2/consents/{id}:
        delete: {summary: Withdraw consent, operationId: withdrawConsent, responses: {"204": {description: Withdrawn}}}
      /consent-srv/v2/purposes:
        get: {summary: List purposes, operationId: listPurposes, responses: {"200": {description: OK}}}
      /access-srv/graph/device-categories:
        post: {summary: Link device categories, operationId: linkDeviceCategories, responses: {"201": {description: Linked}}}
      /access-srv/device-categories/{id}:
        get: {summary: Get a device category, operationId: getDeviceCategory, responses: {"200": {description: OK}}}
      /audit-srv/admin/v1/events:
        get: {summary: List audit events, operationId: listAuditEvents, responses: {"200": {description: OK}}}
      /health:
        get: {summary: Health, operationId: health, responses: {"200": {description: OK}}}
    """
}
#endif
