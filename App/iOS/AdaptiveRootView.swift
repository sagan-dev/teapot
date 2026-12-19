import SwiftUI
import TeapotCore

/// Picks the layout of a window from its size classes (M11):
///
/// - **compact** (iPhone, folded iPhone Duo, a landscape iPhone, narrow iPad Split View / Slide
///   Over): collections → files → request card, made for running requests;
/// - **regular** (iPad, unfolded iPhone Duo): the iPad UI with the full code editor.
///
/// Folding or unfolding an iPhone Duo changes the size classes of the same scene. Both layouts
/// read the same workspace, so the selected request, the last response, a running scenario and
/// the navigation stack survive the switch; going to compact while editing saves the file and
/// lands on the card of the request under the caret.
struct AdaptiveRootView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.undoManager) private var undoManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Debug builds: a layout forced by `-TeapotFoldDemo` (simulates folding in the Simulator).
    @State private var forcedLayout: AdaptiveLayout?
    /// Debug builds: the landscape mirror window of `-TeapotSceneStyle` (runs no launch hooks).
    var isMirror = false
    @AppStorage(AppearanceSetting.defaultsKey) private var appearance = AppearanceSetting.system.rawValue

    private var layout: AdaptiveLayout {
        forcedLayout ?? AdaptiveLayout.resolve(horizontalCompact: horizontalSizeClass == .compact,
                                               verticalCompact: verticalSizeClass == .compact)
    }

    var body: some View {
        @Bindable var workspace = workspace
        Group {
            switch layout {
            case .compact: CompactRootView()
            case .regular: PadContentView()
            }
        }
        .environment(\.compactLayout, layout == .compact)
        .preferredColorScheme(Appearance.colorScheme(AppearanceSetting(stored: appearance)))
        .onAppear {
            workspace.isCompactLayout = layout == .compact
            // Every scene (new windows too) gets the app's appearance on its UIKit window.
            if !isMirror { Appearance.apply() }
        }
        .onChange(of: layout) { _, new in
            workspace.isCompactLayout = new == .compact
            switch new {
            case .compact: workspace.enterCompactLayout()
            case .regular: workspace.enterRegularLayout()
            }
        }
        // Presented above both layouts, so a sheet stays open while the layout switches.
        .environment(\.openTool, OpenToolAction { id in
            if id == "schema" { workspace.prepareSchemaExplorer() }
            workspace.presentedTool = PadTool(id: id)
        })
        .sheet(item: $workspace.presentedTool) { tool in
            ToolSheet(tool: tool)
                .environment(workspace)
                .environment(\.compactLayout, layout == .compact)
        }
        .startSheets(workspace)
        .onAppear { workspace.undoManager = undoManager }
        .onChange(of: undoManager) { _, u in workspace.undoManager = u }
        .overlay(alignment: .bottom) { UndoToastView().environment(workspace).animation(.snappy, value: workspace.undoToast?.id) }
        .overlay(alignment: .bottom) { SamplesMigrationBanner().environment(workspace) }
        .overlay(alignment: .top) { SessionExpiredBanner().environment(workspace).animation(.snappy, value: workspace.expiredSession) }
        .sheet(item: Binding(get: { workspace.importModel }, set: { workspace.importModel = $0 })) { model in
            NavigationStack {
                ImportView(model: model)
                    .navigationTitle("Import")
                    .navigationBarTitleDisplayMode(.inline)
            }
            .environment(workspace)
        }
        .fileImporter(
            isPresented: Binding(get: { workspace.fileRequest != nil }, set: { if !$0 { workspace.fileRequest = nil } }),
            allowedContentTypes: workspace.fileRequest?.types ?? [.item]
        ) { result in
            let request = workspace.fileRequest
            workspace.fileRequest = nil
            guard let request, case .success(let url) = result else { return }
            // Document picker URLs are security-scoped: hold access while the handler reads.
            let scoped = url.startAccessingSecurityScopedResource()
            request.handler(url)
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        // Mock routes follow the .http files and the loaded OpenAPI documents (both layouts).
        .onChange(of: workspace.files.filter(\.isDirty).count) {
            if workspace.mock.isRunning { workspace.mock.refreshRoutes(workspace) }
        }
        .onChange(of: workspace.collections.filter { $0.document != nil }.count) {
            if workspace.mock.isRunning { workspace.mock.refreshRoutes(workspace) }
        }
        .task { await launchHooks() }
    }

    /// Launch arguments for demos and screenshots: `-TeapotOpenWindow mock` opens a tool.
    private func launchHooks() async {
        guard !isMirror else { return }
        let d = UserDefaults.standard
        #if DEBUG
        await sceneStyle()
        if let name = d.string(forKey: "TeapotInlineVariable") {
            // `-TeapotInlineVariable password`: opens the inline Add Variable form (screenshots).
            try? await Task.sleep(for: .seconds(3))
            workspace.inlineVariable = name
        }
        await DebugHooks.demoSchedulesIfRequested(workspace)
        await DebugHooks.sidebarDemoIfRequested(workspace)
        await DebugHooks.regressionIfRequested(workspace) { id in
            // The iPhone layout has no git; tools are sheets, one at a time.
            guard id != "git" else { return }
            workspace.presentedTool = PadTool(id: id)
            Task { try? await Task.sleep(for: .milliseconds(600)); workspace.presentedTool = nil }
        }
        await foldDemo()
        #endif
        if let id = d.string(forKey: "TeapotOpenWindow") {
            try? await Task.sleep(for: .milliseconds(600))
            if id == "schema" { workspace.prepareSchemaExplorer() }
            workspace.presentedTool = PadTool(id: id)
        }
    }

    #if DEBUG
    /// Debug builds only: `-TeapotSceneStyle dark,landscape` for documentation screenshots of a
    /// dark iPad in landscape without changing the Simulator's settings. A headless Simulator
    /// cannot rotate, so `landscape` lays the same workspace out in a 1376 × 1032 pt window (an
    /// iPad Pro 13" in landscape) drawn at 75 % in the top-left corner of the screen.
    private func sceneStyle() async {
        guard let style = UserDefaults.standard.string(forKey: "TeapotSceneStyle") else { return }
        try? await Task.sleep(for: .milliseconds(300))
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        if style.contains("dark") { scene.windows.forEach { $0.overrideUserInterfaceStyle = .dark } }
        if style.contains("landscape") {
            let size = CGSize(width: 1376, height: 1032), scale = 0.75
            let window = UIWindow(windowScene: scene)
            let container = UIViewController()
            let host = UIHostingController(rootView: AdaptiveRootView(isMirror: true).environment(workspace))
            container.addChild(host)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)
            host.view.translatesAutoresizingMaskIntoConstraints = true
            host.view.autoresizingMask = []
            host.view.bounds = CGRect(origin: .zero, size: size)
            host.view.transform = CGAffineTransform(scaleX: scale, y: scale)
            host.view.center = CGPoint(x: size.width * scale / 2, y: size.height * scale / 2)
            container.view.backgroundColor = .black
            window.rootViewController = container
            window.windowLevel = .normal + 1
            window.overrideUserInterfaceStyle = style.contains("dark") ? .dark : .unspecified
            window.isHidden = false
            DebugMirror.window = window
        }
    }

    /// Debug builds only: `-TeapotFoldDemo regular,compact` forces the layouts in turn, one every
    /// `-TeapotFoldDelay` seconds (default 4), to check the fold / unfold continuity in a Simulator
    /// without an iPhone Duo. The last layout stays.
    private func foldDemo() async {
        guard let steps = UserDefaults.standard.string(forKey: "TeapotFoldDemo") else { return }
        let delay = UserDefaults.standard.double(forKey: "TeapotFoldDelay")
        let layouts = steps.split(separator: ",").compactMap { AdaptiveLayout(rawValue: String($0).trimmingCharacters(in: .whitespaces)) }
        for (i, next) in layouts.enumerated() {
            if i > 0 { try? await Task.sleep(for: .seconds(delay > 0 ? delay : 4)) }
            forcedLayout = next
        }
    }
    #endif
}

#if DEBUG
@MainActor enum DebugMirror { static var window: UIWindow? }

#Preview("Compact (iPhone, folded Duo)") {
    AdaptiveRootView()
        .environment(Workspace())
        .environment(\.horizontalSizeClass, .compact)
}

#Preview("Regular (iPad, unfolded Duo)") {
    AdaptiveRootView()
        .environment(Workspace())
        .environment(\.horizontalSizeClass, .regular)
        .environment(\.verticalSizeClass, .regular)
}
#endif
