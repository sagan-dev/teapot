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
    #if os(macOS)
    static let isPad = false
    #else
    static let isPad = true
    #endif

    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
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
        HSplitView { content }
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

extension View {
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
