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
    enum Mode { case http, json, plain }

    @Binding var text: String
    var mode: Mode = .http
    var isEditable = true
    var requestLines: [Int] = []
    var revealLine: (line: Int, token: Int)?
    var onCursorLine: ((Int) -> Void)?
    var onRunLine: ((Int) -> Void)?
    /// Adds "Inspect JWT" to the context menu when the click / selection is on a JWT.
    var onInspectJWT: ((String) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let textView = NSTextView(usingTextLayoutManager: false)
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

        if mode == .http {
            let ruler = GutterRulerView(textView: textView)
            ruler.onRunLine = { line in context.coordinator.parent.onRunLine?(line) }
            ruler.requestLines = Set(requestLines)
            scroll.verticalRulerView = ruler
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
            context.coordinator.ruler = ruler
        }
        context.coordinator.textView = textView
        context.coordinator.highlight()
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
        if let ruler = c.ruler, ruler.requestLines != Set(requestLines) {
            ruler.requestLines = Set(requestLines)
            ruler.needsDisplay = true
        }
        if let reveal = revealLine, reveal.token != c.lastRevealToken {
            c.lastRevealToken = reveal.token
            c.moveCaret(toLine: reveal.line)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        weak var textView: NSTextView?
        weak var ruler: GutterRulerView?
        var lastRevealToken = 0

        init(_ parent: CodeEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            highlight()
            ruler?.needsDisplay = true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            let loc = textView.selectedRange().location
            parent.onCursorLine?(Self.line(at: loc, in: textView.string as NSString))
            ruler?.needsDisplay = true
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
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

        func moveCaret(toLine line: Int) {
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
            case .plain: []
            }
            for t in tokens where NSMaxRange(t.range) <= storage.length {
                storage.addAttribute(.foregroundColor, value: Theme.color(for: t.kind), range: t.range)
                if t.kind == .method || t.kind == .separator {
                    storage.addAttribute(.font, value: Theme.editorBoldFont, range: t.range)
                }
            }
            storage.endEditing()
        }
    }
}

/// Line numbers + clickable ▶ markers next to request lines.
final class GutterRulerView: NSRulerView {
    var requestLines: Set<Int> = []
    var onRunLine: ((Int) -> Void)?
    private weak var textView: NSTextView?

    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 46
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification,
                                               object: textView.enclosingScrollView?.contentView)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func redraw() { needsDisplay = true }

    override var isFlipped: Bool { true }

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
            let s = "\(line)" as NSString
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
}
