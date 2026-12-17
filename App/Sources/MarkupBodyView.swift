import SwiftUI
import TeapotCore
import WebKit

/// HTML / XML / SVG response bodies: highlighted source, pretty-printed (off the main thread;
/// bodies over 2 MB only on request), and for HTML and SVG a sandboxed preview.
struct MarkupBodyView: View {
    let response: HTTPResponseRecord
    let dialect: MarkupFormatter.Dialect
    let pretty: Bool
    let scrollKey: String

    enum Mode: String { case source = "Source", preview = "Preview" }
    @State private var mode: Mode = {
        #if DEBUG
        // `-TeapotMarkupPreview YES` (screenshots).
        if UserDefaults.standard.bool(forKey: "TeapotMarkupPreview") { return .preview }
        #endif
        return .source
    }()
    @State private var formatted: String?
    @State private var formatAnyway = false
    @AppStorage("TeapotPreviewLoadImages") private var loadImages = false

    private var isSVG: Bool { response.contentType?.lowercased().contains("svg") == true || response.bodyText.prefix(256).contains("<svg") }
    private var canPreview: Bool { dialect == .html || isSVG }
    private var isLarge: Bool { response.body.count > MarkupFormatter.largeBodyLimit }

    var body: some View {
        VStack(spacing: 0) {
            if canPreview {
                HStack(spacing: 10) {
                    Picker("View", selection: $mode) {
                        Text("Source").tag(Mode.source)
                        Text("Preview").tag(Mode.preview)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    if mode == .preview {
                        Toggle("Load images", isOn: $loadImages)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .help("Off: nothing is loaded from the network. Scripts never run; links open only with ⌘-click, after a confirmation.")
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                Divider()
            }
            content
        }
        .task(id: "\(response.body.count)-\(pretty)-\(formatAnyway)") {
            formatted = nil
            guard pretty, !isLarge || formatAnyway else { return }
            let text = response.bodyText, d = dialect
            formatted = await Task.detached(priority: .userInitiated) { MarkupFormatter.format(text, dialect: d) ?? text }.value
        }
    }

    @ViewBuilder
    private var content: some View {
        if mode == .preview, canPreview {
            MarkupPreview(markup: response.bodyText, isSVG: isSVG && dialect != .html, loadImages: loadImages)
        } else if pretty, let formatted {
            CodeEditor(text: .constant(formatted), mode: .markup, isEditable: false, scrollKey: scrollKey + "-pretty")
        } else {
            VStack(spacing: 0) {
                if pretty, isLarge, !formatAnyway {
                    HStack {
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(response.body.count), countStyle: .file)) – shown as received.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Format Anyway") { formatAnyway = true }.controlSize(.small)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    Divider()
                } else if pretty {
                    ProgressView().controlSize(.small).padding(4)
                }
                CodeEditor(text: .constant(response.bodyText), mode: .markup, isEditable: false, scrollKey: scrollKey + "-source")
            }
        }
    }
}

/// `application/x-www-form-urlencoded` bodies as a table.
struct FormBodyTable: View {
    struct Row: Identifiable { let id: Int; let name: String; let value: String }
    let body_: String
    init(body: String) { body_ = body }

    var body: some View {
        let rows = FormURLEncoded.rows(body_).enumerated().map { Row(id: $0.offset, name: $0.element.name, value: $0.element.value) }
        Table(rows) {
            TableColumn("Name") { Text($0.name).font(.system(size: 12, design: .monospaced)).textSelection(.enabled) }
            TableColumn("Value") { Text($0.value).font(.system(size: 12, design: .monospaced)).textSelection(.enabled) }
        }
    }
}

/// A WKWebView without JavaScript, network (unless images are allowed), cookies or navigation.
@MainActor
struct MarkupPreview {
    let markup: String
    let isSVG: Bool
    let loadImages: Bool

    /// Nothing loads but inline styles and (optionally) images.
    var document: String {
        let images = loadImages ? "img-src data: https: http:;" : "img-src data:;"
        let csp = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; \(images)\">"
        if isSVG {
            return csp + "<body style=\"margin:0;display:grid;place-items:center;min-height:100vh\">" + markup + "</body>"
        }
        return csp + markup
    }

    func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = coordinator
        return view
    }

    func load(_ view: WKWebView, _ coordinator: Coordinator) {
        let doc = document
        guard coordinator.loaded != doc else { return }
        coordinator.loaded = doc
        coordinator.initialLoad = true
        view.loadHTMLString(doc, baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: String?
        var initialLoad = true

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if initialLoad, action.navigationType == .other {
                return .allow
            }
            // Links never navigate inside the preview; ⌘-click asks to open them in the browser.
            if action.navigationType == .linkActivated, let url = action.request.url, ["http", "https"].contains(url.scheme ?? "") {
                #if os(macOS)
                guard action.modifierFlags.contains(.command) else { return .cancel }
                let alert = NSAlert()
                alert.messageText = "Open this link in your browser?"
                alert.informativeText = url.absoluteString
                alert.addButton(withTitle: "Open")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn { Platform.open(url) }
                #else
                confirm(url, from: webView)
                #endif
            }
            return .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            initialLoad = false
            #if DEBUG
            NSLog("TPREG preview loaded \(webView.frame.debugDescription)")
            #if os(macOS)
            // Window captures leave out web content (another process): `-TeapotMarkupPreview YES`
            // lays a snapshot over the view for screenshots.
            if UserDefaults.standard.bool(forKey: "TeapotMarkupPreview") {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let image = try? await webView.takeSnapshot(configuration: nil) else { return }
                    let overlay = NSImageView(image: image)
                    overlay.imageScaling = .scaleAxesIndependently
                    overlay.frame = webView.bounds
                    overlay.autoresizingMask = [.width, .height]
                    webView.addSubview(overlay)
                    NSLog("TPREG preview snapshot")
                }
            }
            #endif
            #endif
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            initialLoad = false
            NSLog("Teapot: preview failed: \(error)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            initialLoad = false
            NSLog("Teapot: preview failed: \(error)")
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            NSLog("Teapot: preview content process ended")
            loaded = nil
        }

        #if os(iOS)
        private func confirm(_ url: URL, from view: UIView) {
            let alert = UIAlertController(title: "Open this link in your browser?", message: url.absoluteString, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Open", style: .default) { _ in Platform.open(url) })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            var top = view.window?.rootViewController
            while let presented = top?.presentedViewController { top = presented }
            top?.present(alert, animated: true)
        }
        #endif
    }
}

#if os(macOS)
extension MarkupPreview: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView {
        let v = makeWebView(context.coordinator)
        load(v, context.coordinator)
        return v
    }
    func updateNSView(_ view: WKWebView, context: Context) { load(view, context.coordinator) }
}
#else
extension MarkupPreview: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let v = makeWebView(context.coordinator)
        load(v, context.coordinator)
        return v
    }
    func updateUIView(_ view: WKWebView, context: Context) { load(view, context.coordinator) }
}
#endif
