import AppKit
import SwiftUI
import TeapotCore

/// `.http` source editor: NSTextView (TextKit 1) with syntax highlighting from
/// `TeapotCore.SyntaxHighlighter` and a gutter that shows line numbers plus a
/// "Run" marker on every request line.
///
/// Why NSTextView and not the SwiftUI TextEditor + AttributedString of macOS 26:
/// we need cheap incremental re-colouring on every keystroke, a ruler/gutter with
/// clickable markers, caret-line tracking and programmatic caret moves — all
/// first-class in AppKit and still awkward/expensive through TextEditor.

struct CodeEditor: NSViewRepresentable {
    enum Mode { case http, json, markup, plain }

    @Binding var text: String
    var mode: Mode = .http
    var isEditable = true
    var requestLines: [Int] = []
    /// The number shown for the first line (a focused request shows its real file line numbers).
    var firstLineNumber = 1
    var revealLine: (line: Int, token: Int)?
    var onCursorLine: ((Int) -> Void)?
    var onRunLine: ((Int) -> Void)?
    /// Adds "Inspect JWT" to the context menu when the click / selection is on a JWT.
    var onInspectJWT: ((String) -> Void)?
    /// More context-menu items for the UTF-16 offset under the pointer / selection.
    var contextActions: ((Int) -> [EditorContextAction])?
    /// Click / tap on a `{{variable}}`: the popover's content (`close` dismisses it).
    var variablePopover: ((_ name: String, _ close: @escaping () -> Void) -> AnyView)?
    /// Hover text of a `{{variable}}` (Mac).
    var variableTooltip: ((String) -> String)?
    /// Column of `revealLine` (1-based), when known.
    var revealColumn: Int?
    var diagnostics: [EditorDiagnostic] = []
    var command: (command: EditorCommand, token: Int)?
    /// Completion at a caret offset (`manual`: ⌃Space / Esc).
    var completion: ((_ text: String, _ offset: Int, _ manual: Bool) -> EditorCompletion?)?
    /// Converts pasted text (a cURL command → `.http` request); nil pastes it unchanged.
    var onPasteText: ((String) -> String?)?
    /// Line numbers and run markers (off for read-only previews).
    var showsGutter = true
    /// Keeps the scroll position under this key (used by the iOS layouts; unused on the Mac).
    var scrollKey: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = EditorScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let textView = EditorTextView(usingTextLayoutManager: false)
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = false
        textView.font = Theme.editorFont
        textView.textColor = .labelColor
        textView.typingAttributes = [.font: Theme.editorFont, .foregroundColor: NSColor.labelColor]
        textView.textContainerInset = NSSize(width: 6, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.string = text
        scroll.documentView = textView

        if mode == .http, showsGutter {
            let ruler = GutterRulerView(textView: textView)
            ruler.onRunLine = { line in context.coordinator.parent.onRunLine?(line) }
            ruler.requestLines = Set(requestLines)
            ruler.firstLineNumber = firstLineNumber
            scroll.verticalRulerView = ruler
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
            context.coordinator.ruler = ruler
        }
        context.coordinator.textView = textView
        textView.coordinator = context.coordinator
        context.coordinator.diagnostics = diagnostics
        context.coordinator.highlight()
        context.coordinator.lastCommandToken = command?.token ?? 0
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let textView = c.textView else { return }
        textView.isEditable = isEditable
        if textView.string != text {
            let selection = textView.selectedRanges
            textView.string = text
            let length = (text as NSString).length
            textView.selectedRanges = selection.map { value in
                let r = value.rangeValue
                return NSValue(range: NSRange(location: min(r.location, length), length: 0))
            }
            c.highlight()
        }
        if let ruler = c.ruler, ruler.firstLineNumber != firstLineNumber {
            ruler.firstLineNumber = firstLineNumber
            ruler.needsDisplay = true
        }
        if let ruler = c.ruler, ruler.requestLines != Set(requestLines) {
            ruler.requestLines = Set(requestLines)
            ruler.needsDisplay = true
        }
        if c.diagnostics != diagnostics {
            c.diagnostics = diagnostics
            c.highlight()
        }
        if let reveal = revealLine, reveal.token != c.lastRevealToken {
            c.lastRevealToken = reveal.token
            c.moveCaret(toLine: reveal.line, column: revealColumn)
        }
        if let command, command.token != c.lastCommandToken {
            c.lastCommandToken = command.token
            c.apply(command.command)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        weak var textView: NSTextView?
        weak var ruler: GutterRulerView?
        var lastRevealToken = 0
        var lastCommandToken = 0
        var diagnostics: [EditorDiagnostic] = []
        lazy var popup = CompletionPopup()
        /// Range the visible popup replaces.
        var completionRange: NSRange?

        init(_ parent: CodeEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            // Squiggles of edited text are stale until the next analysis: drop them past the edit.
            highlight()
            ruler?.needsDisplay = true
            updateCompletion(afterTyping: true)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            let loc = textView.selectedRange().location
            parent.onCursorLine?(Self.line(at: loc, in: textView.string as NSString))
            ruler?.needsDisplay = true
            if let r = completionRange, popup.isVisible, loc < r.location || loc > NSMaxRange(r) + 1 { hideCompletion() }
        }

        // MARK: Completion

        /// Shows / refreshes the popup. After typing it opens only on identifier characters, `$` and `@`.
        func updateCompletion(afterTyping: Bool, manual: Bool = false) {
            guard let textView, let provider = parent.completion else { return }
            let caret = textView.selectedRange()
            guard caret.length == 0 else { hideCompletion(); return }
            let ns = textView.string as NSString
            if afterTyping, !popup.isVisible {
                guard caret.location > 0, let c = Unicode.Scalar(ns.character(at: caret.location - 1)),
                      CharacterSet.letters.contains(c) || c == "_" || c == "$" || c == "@" || c == "/" || c == "?" || c == "&" || c == "\"" else { return }
            }
            guard let result = provider(textView.string, caret.location, manual), !result.items.isEmpty else {
                hideCompletion()
                if manual { NSSound.beep() }
                return
            }
            // Nothing to add: the only suggestion is exactly what is typed.
            if !manual, result.items.count == 1, NSMaxRange(result.replaceRange) <= ns.length,
               ns.substring(with: result.replaceRange) == result.items[0].insertText {
                hideCompletion()
                return
            }
            completionRange = result.replaceRange
            let anchor = textView.firstRect(forCharacterRange: NSRange(location: result.replaceRange.location, length: 0), actualRange: nil)
            popup.show(items: result.items, at: anchor, parent: textView.window) { [weak self] item in self?.accept(item) }
        }

        func hideCompletion() {
            completionRange = nil
            popup.hide()
        }

        func accept(_ item: GQLCompletionItem) {
            guard let textView, let range = completionRange, NSMaxRange(range) <= (textView.string as NSString).length else { return hideCompletion() }
            hideCompletion()
            textView.insertText(item.insertText, replacementRange: range)
            // Arguments / input fields end with ": " and selection sets with "{ }" — keep typing inside.
            if item.insertText.hasSuffix(" {  }") {
                let caret = textView.selectedRange().location - 2
                textView.setSelectedRange(NSRange(location: caret, length: 0))
            }
        }

        /// Keys while the popup is visible; returns true when handled.
        func handleCompletionKey(_ event: NSEvent) -> Bool {
            guard popup.isVisible else { return false }
            switch event.keyCode {
            case 125: popup.move(1); return true
            case 126: popup.move(-1); return true
            case 121: popup.move(8); return true
            case 116: popup.move(-8); return true
            case 36, 76, 48:
                if let item = popup.selectedItem { accept(item) } else { hideCompletion() }
                return true
            case 53: hideCompletion(); return true
            default: return false
            }
        }

        // MARK: Commands

        func apply(_ command: EditorCommand) {
            guard let textView else { return }
            textView.window?.makeFirstResponder(textView)
            switch command {
            case .insertAtCaret(let text):
                textView.insertText(text, replacementRange: textView.selectedRange())
            case .replace(let edits):
                let length = (textView.string as NSString).length
                for edit in edits.sorted(by: { $0.range.location > $1.range.location }) where NSMaxRange(edit.range) <= length {
                    textView.insertText(edit.text, replacementRange: edit.range)
                }
            case .select(let range):
                guard NSMaxRange(range) <= (textView.string as NSString).length else { return }
                textView.setSelectedRange(range)
                textView.scrollRangeToVisible(range)
                textView.showFindIndicator(for: range)
            }
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            if let actions = parent.contextActions?(charIndex), !actions.isEmpty {
                var at = 0
                for a in actions {
                    let item = NSMenuItem(title: a.title, action: #selector(runContextAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.image = NSImage(systemSymbolName: a.systemImage, accessibilityDescription: nil)
                    item.representedObject = ContextActionBox(a.action)
                    menu.insertItem(item, at: at)
                    at += 1
                }
                menu.insertItem(.separator(), at: at)
            }
            guard parent.onInspectJWT != nil else { return menu }
            let ns = view.string as NSString
            let selected = ns.substring(with: view.selectedRange())
            var token = JWT.candidates(in: selected).first
            if token == nil, charIndex < ns.length {
                // The JWT under the pointer: search its line.
                let lineRange = ns.lineRange(for: NSRange(location: charIndex, length: 0))
                let line = ns.substring(with: lineRange)
                for candidate in JWT.candidates(in: line) {
                    let r = (line as NSString).range(of: candidate)
                    if NSLocationInRange(charIndex - lineRange.location, r) { token = candidate; break }
                }
                if token == nil { token = JWT.candidates(in: line).first }
            }
            guard let token else { return menu }
            let item = NSMenuItem(title: "Inspect JWT", action: #selector(inspectJWT(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = token
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
            return menu
        }

        private var popover: NSPopover?

        /// Shows the variable popover under `{{name}}` (`range` in the text view's string).
        func showVariablePopover(_ name: String, range: NSRange) {
            guard let textView, let make = parent.variablePopover, let layout = textView.layoutManager,
                  let container = textView.textContainer else { return }
            popover?.close()
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.x += textView.textContainerOrigin.x
            rect.origin.y += textView.textContainerOrigin.y
            let p = NSPopover()
            p.behavior = .transient
            p.animates = true
            p.contentViewController = NSHostingController(rootView: make(name) { [weak p] in p?.close() })
            p.show(relativeTo: rect, of: textView, preferredEdge: .maxY)
            popover = p
        }

        @objc func runContextAction(_ sender: NSMenuItem) {
            (sender.representedObject as? ContextActionBox)?.action()
        }

        final class ContextActionBox {
            let action: () -> Void
            init(_ action: @escaping () -> Void) { self.action = action }
        }

        @objc func inspectJWT(_ sender: NSMenuItem) {
            if let token = sender.representedObject as? String { parent.onInspectJWT?(token) }
        }

        static func line(at location: Int, in ns: NSString) -> Int {
            var line = 1
            var i = 0
            let end = min(location, ns.length)
            while i < end {
                let r = ns.range(of: "\n", options: [], range: NSRange(location: i, length: end - i))
                if r.location == NSNotFound { break }
                line += 1
                i = r.location + 1
            }
            return line
        }

        func moveCaret(toLine line: Int, column: Int? = nil) {
            guard let textView else { return }
            let ns = textView.string as NSString
            var current = 1
            var loc = 0
            while current < line, loc < ns.length {
                let r = ns.range(of: "\n", options: [], range: NSRange(location: loc, length: ns.length - loc))
                if r.location == NSNotFound { break }
                loc = r.location + 1
                current += 1
            }
            let lineRange = ns.lineRange(for: NSRange(location: min(loc, ns.length), length: 0))
            if let column, column > 1 {
                // An error location: select the word at line:column.
                let start = min(lineRange.location + column - 1, NSMaxRange(lineRange))
                var end = start
                while end < NSMaxRange(lineRange), let c = Unicode.Scalar(ns.character(at: end)),
                      CharacterSet.alphanumerics.contains(c) || c == "_" || c == "$" || c == "@" { end += 1 }
                let range = NSRange(location: start, length: max(0, end - start))
                textView.setSelectedRange(range)
                textView.scrollRangeToVisible(range)
                textView.showFindIndicator(for: range.length > 0 ? range : NSRange(location: start, length: min(1, ns.length - start)))
                textView.window?.makeFirstResponder(textView)
                return
            }
            textView.setSelectedRange(NSRange(location: lineRange.location, length: 0))
            // Scroll to the start of the line only: the full line range (with its newline) spans the
            // unbounded container width and would scroll the editor horizontally.
            textView.scrollRangeToVisible(NSRange(location: lineRange.location, length: 0))
            textView.showFindIndicator(for: NSRange(location: lineRange.location, length: max(0, lineRange.length - 1)))
            textView.window?.makeFirstResponder(textView)
            // The caret is at column 1, so keep the editor scrolled fully left (also after the
            // split view settles its widths on first layout).
            let resetX = { [weak textView] in
                guard let scroll = textView?.enclosingScrollView else { return }
                let clip = scroll.contentView
                // The leftmost legal origin is not always 0 (the gutter ruler acts as an inset).
                var leftmost = clip.bounds
                leftmost.origin.x = -100_000
                let x = clip.constrainBoundsRect(leftmost).origin.x
                guard clip.bounds.origin.x != x else { return }
                clip.scroll(to: NSPoint(x: x, y: clip.bounds.origin.y))
                scroll.reflectScrolledClipView(clip)
            }
            resetX()
            DispatchQueue.main.async { resetX() }
        }

        func highlight() {
            guard let textView, let storage = textView.textStorage else { return }
            let text = textView.string
            let full = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.setAttributes([.font: Theme.editorFont, .foregroundColor: NSColor.labelColor], range: full)
            let tokens: [SyntaxToken] = switch parent.mode {
            case .http: SyntaxHighlighter.tokens(for: text)
            case .json: SyntaxHighlighter.jsonTokens(for: text)
            case .markup: MarkupFormatter.highlight(text)
            case .plain: []
            }
            for t in tokens where NSMaxRange(t.range) <= storage.length {
                let color = t.kind == .method ? Theme.methodColor((text as NSString).substring(with: t.range)) : Theme.color(for: t.kind)
                storage.addAttribute(.foregroundColor, value: color, range: t.range)
                if t.kind == .method || t.kind == .separator || t.kind == .gqlKeyword {
                    storage.addAttribute(.font, value: Theme.editorBoldFont, range: t.range)
                }
            }
            // Diagnostics: dotted underline + tooltip (errors drawn last so they win).
            for d in diagnostics.sorted(by: { !$0.isError && $1.isError }) where NSMaxRange(d.range) <= storage.length {
                let color = d.isError ? Theme.diagnosticError : Theme.diagnosticWarning
                storage.addAttributes([
                    .underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                    .underlineColor: color,
                    .toolTip: d.message,
                ], range: d.range)
            }
            storage.endEditing()
            if let ruler {
                var lines: [Int: Bool] = [:]
                var messages: [Int: String] = [:]
                for d in diagnostics {
                    lines[d.line] = (lines[d.line] ?? false) || d.isError
                    messages[d.line] = messages[d.line].map { $0 + "\n" + d.message } ?? d.message
                }
                ruler.diagnosticLines = lines
                ruler.diagnosticMessages = messages
                ruler.needsDisplay = true
            }
        }
    }
}

/// Line numbers + clickable ▶ markers next to request lines.
/// The editor's scroll view. With a vertical ruler, the clip view spans the full width and AppKit
/// keeps the text clear of the ruler with the clip view's left content inset. That inset is
/// sometimes missing when the view is created during a SwiftUI update (a file switch, an
/// appearance change), and the text then runs beneath the line numbers. `tile()` restores it.
final class EditorScrollView: NSScrollView {
    private var lastLeftInset: CGFloat = 0

    override func tile() {
        super.tile()
        defer { keepTextInPlaceWhenInsetChanges() }
        guard rulersVisible, hasVerticalRuler, let ruler = verticalRulerView, !ruler.isHidden else { return }
        let textStart = contentView.frame.minX + contentView.contentInsets.left
        let edge = ruler.frame.maxX
        if textStart < edge - 0.5 {
            var insets = contentView.contentInsets
            insets.left = edge - contentView.frame.minX
            contentView.contentInsets = insets
        }
    }

    /// When the left inset arrives late (after a reveal scrolled to the then-leftmost x = 0), the
    /// text would stay shifted under the ruler. Move the origin with the inset instead.
    private func keepTextInPlaceWhenInsetChanges() {
        let inset = contentView.contentInsets.left
        defer { lastLeftInset = inset }
        guard inset != lastLeftInset else { return }
        let clip = contentView
        var leftmost = clip.bounds
        leftmost.origin.x = -100_000
        let minX = clip.constrainBoundsRect(leftmost).origin.x
        // Only when the view sits at the old left edge: a user's horizontal scroll is kept.
        if abs(clip.bounds.origin.x - (-lastLeftInset)) < 0.5 || clip.bounds.origin.x < minX {
            clip.scroll(to: NSPoint(x: minX, y: clip.bounds.origin.y))
            reflectScrolledClipView(clip)
        }
    }

    override func layout() {
        super.layout()
        if let ruler = verticalRulerView, rulersVisible,
           contentView.frame.minX + contentView.contentInsets.left < ruler.frame.maxX - 0.5 { tile() }
    }
}

final class GutterRulerView: NSRulerView, NSViewToolTipOwner {
    var requestLines: Set<Int> = []
    var firstLineNumber = 1
    /// Line → has an error (else only warnings).
    var diagnosticLines: [Int: Bool] = [:]
    var diagnosticMessages: [Int: String] = [:]
    var onRunLine: ((Int) -> Void)?
    private weak var textView: NSTextView?

    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 46
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification,
                                               object: textView.enclosingScrollView?.contentView)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func redraw() { needsDisplay = true }

    override var isFlipped: Bool { true }

    /// Everything is drawn here, within `bounds`: the numbers and markers, then one hairline at
    /// the trailing edge (AppKit's own ruler border is not drawn).
    override func draw(_ dirtyRect: NSRect) {
        let rect = dirtyRect.intersection(bounds)
        guard !rect.isEmpty else { return }
        drawHashMarksAndLabels(in: rect)
        let scale = window?.backingScaleFactor ?? 2
        let width = 1 / scale
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - width, y: rect.minY, width: width, height: rect.height).intersection(bounds).fill()
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
        NSColor.windowBackgroundColor.withAlphaComponent(0.0).setFill()
        rect.fill()

        let ns = textView.string as NSString
        let visible = textView.visibleRect
        let glyphRange = layout.glyphRange(forBoundingRect: visible, in: container)
        let charRange = layout.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let caretLine = CodeEditor.Coordinator.line(at: textView.selectedRange().location, in: ns)

        var line = CodeEditor.Coordinator.line(at: charRange.location, in: ns)
        var index = ns.lineRange(for: NSRange(location: charRange.location, length: 0)).location
        let relativeY = convert(NSPoint.zero, from: textView).y
        let inset = textView.textContainerInset.height

        func drawLine(_ lineRect: NSRect, _ line: Int) {
            let y = lineRect.minY + inset + relativeY
            let attrs: [NSAttributedString.Key: Any] = [
                .font: numberFont,
                .foregroundColor: line == caretLine ? NSColor.labelColor : NSColor.tertiaryLabelColor,
            ]
            let s = "\(line + firstLineNumber - 1)" as NSString
            let size = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y + (lineRect.height - size.height) / 2), withAttributes: attrs)
            if requestLines.contains(line) {
                let img = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Run request")?
                    .withSymbolConfiguration(.init(pointSize: 8.5, weight: .bold))
                let tinted = img.map { image -> NSImage in
                    let copy = image.copy() as! NSImage
                    copy.lockFocus()
                    Theme.gutterRun.set()
                    NSRect(origin: .zero, size: copy.size).fill(using: .sourceAtop)
                    copy.unlockFocus()
                    return copy
                }
                tinted?.draw(in: NSRect(x: 5, y: y + (lineRect.height - 10) / 2, width: 9, height: 10))
            }
            if let isError = diagnosticLines[line] {
                (isError ? Theme.diagnosticError : Theme.diagnosticWarning).setFill()
                let size: CGFloat = 6
                NSBezierPath(ovalIn: NSRect(x: 16, y: y + (lineRect.height - size) / 2, width: size, height: size)).fill()
            }
        }

        while index < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: index, length: 0))
            let glyphs = layout.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
            if glyphs.length > 0 {
                drawLine(layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil), line)
            }
            index = NSMaxRange(lineRange)
            line += 1
            if index > NSMaxRange(charRange) { break }
        }
        // Empty document, or the empty last line after a final newline.
        if ns.length == 0 || (ns.hasSuffix("\n") && NSMaxRange(charRange) >= ns.length) {
            let extra = layout.extraLineFragmentRect
            if extra.height > 0 { drawLine(extra, CodeEditor.Coordinator.line(at: ns.length, in: ns)) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let textView, let layout = textView.layoutManager else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard point.x < 20 else { return super.mouseDown(with: event) }
        let inText = textView.convert(point, from: self)
        let y = inText.y - textView.textContainerInset.height
        let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: y), in: textView.textContainer!)
        let char = layout.characterIndexForGlyph(at: glyph)
        let line = CodeEditor.Coordinator.line(at: char, in: textView.string as NSString)
        if requestLines.contains(line) { onRunLine?(line) }
    }

    override func resetCursorRects() {
        addCursorRect(NSRect(x: 0, y: 0, width: 20, height: bounds.height), cursor: .pointingHand)
    }

    /// Diagnostic messages as the gutter tooltip of their line.
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return "" }
        let inText = textView.convert(point, from: self)
        let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: inText.y - textView.textContainerInset.height), in: container)
        let line = CodeEditor.Coordinator.line(at: layout.characterIndexForGlyph(at: glyph), in: textView.string as NSString)
        return diagnosticMessages[line] ?? ""
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeAllToolTips()
        addToolTip(NSRect(x: 0, y: 0, width: ruleThickness, height: 100_000), owner: self, userData: nil)
    }
}

/// Text view that routes keys to the completion popup and opens it on ⌃Space / Esc.
final class EditorTextView: NSTextView {
    weak var coordinator: CodeEditor.Coordinator?
    private var hoveredToken: String?

    /// A plain click on a `{{variable}}` opens its popover once the click ends (the caret moves as
    /// usual; a drag selects instead). ⌘-click and modified clicks behave normally.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let token = coordinator?.parent.variablePopover == nil || !event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty
            || event.clickCount > 1 ? nil : VariableToken.at(index, in: string)
        super.mouseDown(with: event)
        if let token, selectedRange().length == 0, NSLocationInRange(selectedRange().location, NSRange(location: token.range.location, length: token.range.length + 1)) {
            coordinator?.showVariablePopover(token.name, range: token.range)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard let tooltip = coordinator?.parent.variableTooltip else { return }
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        let name = VariableToken.at(index, in: string)?.name
        if name != hoveredToken {
            hoveredToken = name
            toolTip = name.map(tooltip)
        }
    }

    override func keyDown(with event: NSEvent) {
        if let coordinator {
            if coordinator.handleCompletionKey(event) { return }
            if event.keyCode == 49, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control {
                coordinator.updateCompletion(afterTyping: false, manual: true)
                return
            }
        }
        super.keyDown(with: event)
    }

    /// Pasting a cURL command into an `.http` file inserts it as a request.
    override func paste(_ sender: Any?) {
        if coordinator?.parent.mode == .http, isEditable,
           let text = NSPasteboard.general.string(forType: .string),
           let converted = coordinator?.parent.onPasteText?(text) {
            insertText(converted, replacementRange: selectedRange())
            return
        }
        super.paste(sender)
    }

    override func complete(_ sender: Any?) {
        guard let coordinator, coordinator.parent.completion != nil else { return super.complete(sender) }
        coordinator.updateCompletion(afterTyping: false, manual: true)
    }

    override func resignFirstResponder() -> Bool {
        coordinator?.hideCompletion()
        return super.resignFirstResponder()
    }
}
