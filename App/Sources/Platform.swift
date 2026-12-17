import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit

typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
#else
import UIKit

typealias PlatformColor = UIColor
typealias PlatformFont = UIFont

extension Color {
    /// Same spelling on both platforms (`Color(nsColor: Theme.variable)`).
    init(nsColor color: UIColor) { self.init(uiColor: color) }
}
#endif

/// The few platform services the shared views and models need (macOS app and iPad app).
@MainActor
enum Platform {
    /// iPadOS or iOS (the touch app: iPad, iPhone and iPhone Duo).
    #if os(macOS)
    static let isPad = false
    static let isPhone = false
    #else
    static let isPad = true
    /// iPhone hardware (also an unfolded iPhone Duo, which has a regular-width layout).
    static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    #endif

    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    /// The pasteboard's text, or the path of a copied file (Finder ⌘C).
    static func pasteboardText() -> String? {
        #if os(macOS)
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], let url = urls.first {
            return url.absoluteString
        }
        return pb.string(forType: .string)
        #else
        if let url = UIPasteboard.general.url, url.isFileURL { return url.absoluteString }
        return UIPasteboard.general.string ?? UIPasteboard.general.url?.absoluteString
        #endif
    }

    static func beep() {
        #if os(macOS)
        NSSound.beep()
        #else
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        #endif
    }

    /// Opens a web page or a file in its default app.
    static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        // Files cannot be handed to another app by URL on iPadOS (web pages only).
        guard !url.isFileURL else { return beep() }
        UIApplication.shared.open(url)
        #endif
    }

    /// Finder only; there is no equivalent on iPad (the Files app has no "reveal").
    static var canReveal: Bool { !isPad }

    static func reveal(_ urls: [URL]) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        #endif
    }
}

/// Opens a tool: a window on macOS (`openWindow(id:)`), a sheet on iPad.
struct OpenToolAction {
    var action: @MainActor (String) -> Void
    @MainActor func callAsFunction(id: String) { action(id) }
}

extension EnvironmentValues {
    @Entry var openTool = OpenToolAction { _ in }
    /// The compact layout (iPhone, folded iPhone Duo, narrow Split View): shared views pick
    /// menus over wide segmented controls and drop actions that need room.
    @Entry var compactLayout = false
}

/// A file (or folder) the user is asked to pick. macOS shows an open panel right away; the
/// iPad app presents the document picker (`.fileImporter`) for `Workspace.fileRequest`.
struct FileRequest: Identifiable {
    let id = UUID()
    var types: [UTType]
    var message: String
    var handler: @MainActor (URL) -> Void
}

extension Workspace {
    /// Asks for a file; `handler` runs with the picked URL (security-scoped access is held
    /// while it runs on iPad, so copy or read the file inside it).
    func pickFile(types: [UTType], directory: URL? = nil, message: String, prompt: String = "Open",
                  handler: @escaping @MainActor (URL) -> Void) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = !types.contains(.folder)
        panel.canChooseDirectories = types.contains(.folder)
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = types.filter { $0 != .folder }
        panel.directoryURL = directory
        panel.prompt = prompt
        panel.message = message
        guard panel.runModal() == .OK, let url = panel.url else { return }
        handler(url)
        #else
        fileRequest = FileRequest(types: types, message: message, handler: handler)
        #endif
    }
}

/// Side by side: a resizable split view on macOS, a plain stack with a divider on iPad.
struct SplitHStack<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        #if os(macOS)
        // A flexible height: otherwise the split view takes its panes' ideal height and the sheet
        // or window shows them in a band (the Import sheet of 1.0 (2)).
        HSplitView { content }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        HStack(spacing: 0) { content }
        #endif
    }
}

/// Top and bottom: a resizable split view on macOS, a plain stack on iPad.
struct SplitVStack<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        #if os(macOS)
        VSplitView { content }
        #else
        VStack(spacing: 0) { content }
        #endif
    }
}

// MARK: - Control styles that exist only on macOS

#if os(iOS)
/// A square checkbox (macOS `.checkbox`) for table rows on iPad.
struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .foregroundStyle(configuration.isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                configuration.label
            }
        }
        .buttonStyle(.borderless)
    }
}
#endif

extension Platform {
    /// A pane's minimum width in a Mac window; nil on iOS, where a sheet is narrower and the panes
    /// share whatever width it has.
    static func macMin(_ width: CGFloat) -> CGFloat? {
        #if os(macOS)
        width
        #else
        nil
        #endif
    }
}

extension View {
    /// Applies `transform` on the Mac only (fixed dialog widths: an iOS sheet sizes itself).
    @ViewBuilder
    func onMac<Content: View>(_ transform: (Self) -> Content) -> some View {
        #if os(macOS)
        transform(self)
        #else
        self
        #endif
    }

    /// A dialog over a tool: a sheet on the Mac; on iOS a page pushed onto the tool sheet's
    /// navigation stack, so there is never a second dimmed sheet over a sheet. The content brings
    /// its own Cancel / confirm toolbar buttons and title.
    func dialog<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        #if os(macOS)
        sheet(item: item, content: content)
        #else
        navigationDestination(isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })) {
            if let value = item.wrappedValue {
                content(value)
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationBarBackButtonHidden()
            }
        }
        #endif
    }

    func dialog<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(macOS)
        sheet(isPresented: isPresented, content: content)
        #else
        navigationDestination(isPresented: isPresented) {
            content()
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarBackButtonHidden()
        }
        #endif
    }

    /// Text fields for code: names, values, URLs, headers, JSON, tokens. No autocapitalization or
    /// autocorrection (no QuickType suggestions); `ascii` adds the ASCII keyboard for names, URLs
    /// and ports (not for values, which may be any language). With autocorrection off, UIKit's
    /// default smart quotes / dashes are off too, so `"` stays `"` and `--` stays two hyphens.
    func codeInput(ascii: Bool = false) -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(ascii ? .asciiCapable : .default)
        #else
        autocorrectionDisabled()
        #endif
    }

    /// The URL keyboard on iOS.
    func keyboardTypeURL() -> some View {
        #if os(iOS)
        keyboardType(.URL)
        #else
        self
        #endif
    }

    /// The minimum size of a tool window (macOS) or sheet (iPad). An iPhone sheet takes the
    /// screen's width instead.
    func toolWindowFrame(minWidth: CGFloat, minHeight: CGFloat) -> some View {
        frame(minWidth: Platform.isPhone ? nil : minWidth, minHeight: Platform.isPhone ? nil : minHeight)
    }

    /// Text-like buttons (macOS `.link`).
    func linkButtonStyle() -> some View {
        #if os(macOS)
        buttonStyle(.link)
        #else
        buttonStyle(.borderless)
        #endif
    }

    func checkboxToggleStyle() -> some View {
        #if os(macOS)
        toggleStyle(.checkbox)
        #else
        toggleStyle(CheckboxToggleStyle())
        #endif
    }

    /// A list of choices (macOS radio buttons, a menu on iPad).
    func radioPickerStyle() -> some View {
        #if os(macOS)
        pickerStyle(.radioGroup)
        #else
        pickerStyle(.menu)
        #endif
    }
}
