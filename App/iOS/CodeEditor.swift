import SwiftUI
import TeapotCore
import UIKit

/// `.http` source editor on iPad: `UITextView` (TextKit 1) with the same syntax highlighting
/// as the macOS editor (`TeapotCore.SyntaxHighlighter`), caret-line tracking, programmatic
/// caret moves and edits, Find (⌘F), cURL paste conversion and *Inspect JWT* in the edit menu.
///
/// Same interface as the macOS `CodeEditor` so the shared views use either: a line-number
/// gutter with ▶ run markers on request lines (tap to run) and a GraphQL completion panel under
/// the caret (↑ ↓ ⏎ ⇥ Esc with a hardware keyboard, ⌃Space to open it).
struct CodeEditor: UIViewRepresentable {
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
    var onInspectJWT: ((String) -> Void)?
    /// More context-menu items for the UTF-16 offset under the pointer / selection.
    var contextActions: ((Int) -> [EditorContextAction])?
    /// Click / tap on a `{{variable}}`: the popover's content (`close` dismisses it).
    var variablePopover: ((_ name: String, _ close: @escaping () -> Void) -> AnyView)?
    /// Hover text of a `{{variable}}` (Mac).
    var variableTooltip: ((String) -> String)?
    var revealColumn: Int?
    var diagnostics: [EditorDiagnostic] = []
    var command: (command: EditorCommand, token: Int)?
    var completion: ((_ text: String, _ offset: Int, _ manual: Bool) -> EditorCompletion?)?
    var onPasteText: ((String) -> String?)?
    var showsGutter = true
    /// The scroll position is remembered under this key and restored when an editor with the
    /// same key appears again (the layout switching on an iPhone Duo fold / unfold).
    var scrollKey: String?

    /// Scroll offsets by `scrollKey` (this app session only).
    static var savedOffsets: [String: CGPoint] = [:]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> EditorUITextView {
        let view = EditorUITextView(usingTextLayoutManager: false)
        view.isEditable = isEditable
        view.isSelectable = true
        view.backgroundColor = .clear
        view.font = Theme.editorFont
        view.textColor = .label
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardType = .asciiCapable
        view.dataDetectorTypes = []
        view.isFindInteractionEnabled = true
        view.alwaysBounceVertical = true
        view.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        view.typingAttributes = [.font: Theme.editorFont, .foregroundColor: UIColor.label]
        view.text = text
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        if mode == .http, showsGutter {
            let gutter = GutterView()
            gutter.textView = view
            gutter.requestLines = Set(requestLines)
            gutter.firstLineNumber = firstLineNumber
            gutter.onRunLine = { [weak coordinator = context.coordinator] line in coordinator?.parent.onRunLine?(line) }
            view.gutter = gutter
            view.addSubview(gutter)
            view.textContainerInset.left = GutterView.width + 4
        }
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tappedVariable(_:)))
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        context.coordinator.textView = view
        context.coordinator.diagnostics = diagnostics
        context.coordinator.lastCommandToken = command?.token ?? 0
        context.coordinator.highlight()
        context.coordinator.restoreScroll(for: scrollKey)
        return view
    }

    func updateUIView(_ view: EditorUITextView, context: Context) {
        let c = context.coordinator
        c.parent = self
        view.isEditable = isEditable
        if let gutter = view.gutter, gutter.firstLineNumber != firstLineNumber {
            gutter.firstLineNumber = firstLineNumber
            gutter.setNeedsDisplay()
        }
        if let gutter = view.gutter, gutter.requestLines != Set(requestLines) {
            gutter.requestLines = Set(requestLines)
            gutter.setNeedsDisplay()
        }
        if view.text != text {
            let selection = view.selectedRange
            view.text = text
            let length = (text as NSString).length
            view.selectedRange = NSRange(location: min(selection.location, length), length: 0)
            c.highlight()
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
        if scrollKey != c.scrollKey { c.restoreScroll(for: scrollKey) }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: CodeEditor
        weak var textView: EditorUITextView?
        var lastRevealToken = 0
        var lastCommandToken = 0
        var diagnostics: [EditorDiagnostic] = []
        private var isHighlighting = false

        init(_ parent: CodeEditor) { self.parent = parent }

        // MARK: {{variable}} popover

        private func token(at point: CGPoint) -> (name: String, range: NSRange)? {
            guard parent.variablePopover != nil, let textView,
                  let position = textView.closestPosition(to: point) else { return nil }
            let offset = textView.offset(from: textView.beginningOfDocument, to: position)
            guard let token = VariableToken.at(offset, in: textView.text) ?? VariableToken.at(max(0, offset - 1), in: textView.text),
                  let start = textView.position(from: textView.beginningOfDocument, offset: token.range.location),
                  let end = textView.position(from: start, offset: token.range.length),
                  let range = textView.textRange(from: start, to: end),
                  textView.firstRect(for: range).insetBy(dx: -4, dy: -4).contains(point) else { return nil }
            return token
        }

        /// A tap on a token (not a long press: selection keeps working) opens its popover.
        @objc func tappedVariable(_ tap: UITapGestureRecognizer) {
            guard let textView, let make = parent.variablePopover, let token = token(at: tap.location(in: textView)),
                  let start = textView.position(from: textView.beginningOfDocument, offset: token.range.location),
                  let end = textView.position(from: start, offset: token.range.length),
                  let range = textView.textRange(from: start, to: end),
                  var presenter = textView.window?.rootViewController else { return }
            while let next = presenter.presentedViewController { presenter = next }
            var host: UIViewController?
            let controller = UIHostingController(rootView: make(token.name) { host?.dismiss(animated: true) })
            host = controller
            controller.modalPresentationStyle = .popover
            controller.preferredContentSize = controller.sizeThatFits(in: CGSize(width: 380, height: 600))
            if let pop = controller.popoverPresentationController {
                pop.sourceView = textView
                pop.sourceRect = textView.firstRect(for: range)
                pop.permittedArrowDirections = [.up, .down]
            }
            // Compact width: a bottom sheet.
            controller.sheetPresentationController?.detents = [.medium(), .large()]
            presenter.present(controller, animated: true)
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let textView, g is UITapGestureRecognizer, g.view === textView else { return true }
            return token(at: g.location(in: textView)) != nil
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        // MARK: Scroll position

        private(set) var scrollKey: String?
        private var isRestoring = false

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let scrollKey, !isRestoring else { return }
            CodeEditor.savedOffsets[scrollKey] = scrollView.contentOffset
        }

        /// Scrolls to the offset saved for `key` once the text is laid out.
        func restoreScroll(for key: String?) {
            scrollKey = key
            guard let key, let saved = CodeEditor.savedOffsets[key] else { return }
            isRestoring = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let view = self.textView, self.scrollKey == key else { self?.isRestoring = false; return }
                view.layoutIfNeeded()
                let maxY = max(-view.adjustedContentInset.top, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
                view.setContentOffset(CGPoint(x: saved.x, y: min(saved.y, maxY)), animated: false)
                self.isRestoring = false
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            highlight()
            (textView as? EditorUITextView)?.gutter?.setNeedsDisplay()
            updateCompletion(afterTyping: true)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isHighlighting else { return }
            parent.onCursorLine?(EditorText.line(at: textView.selectedRange.location, in: textView.text as NSString))
            if let r = completionRange, !panel.isHidden {
                let loc = textView.selectedRange.location
                if loc < r.location || loc > NSMaxRange(r) + 1 { hideCompletion() }
            }
        }

        // MARK: Completion

        let panel = CompletionPanel()
        var completionRange: NSRange?

        /// Shows / refreshes the panel. After typing it opens only on identifier characters, `$` and `@`.
        func updateCompletion(afterTyping: Bool, manual: Bool = false) {
            guard let textView, let provider = parent.completion else { return }
            let caret = textView.selectedRange
            guard caret.length == 0 else { hideCompletion(); return }
            let ns = textView.text as NSString
            if afterTyping, panel.isHidden {
                guard caret.location > 0, let c = Unicode.Scalar(ns.character(at: caret.location - 1)),
                      CharacterSet.letters.contains(c) || c == "_" || c == "$" || c == "@" || c == "/" || c == "?" || c == "&" || c == "\"" else { return }
            }
            guard let result = provider(textView.text, caret.location, manual), !result.items.isEmpty else {
                hideCompletion()
                return
            }
            if !manual, result.items.count == 1, NSMaxRange(result.replaceRange) <= ns.length,
               ns.substring(with: result.replaceRange) == result.items[0].insertText {
                hideCompletion()
                return
            }
            completionRange = result.replaceRange
            if panel.superview !== textView { textView.addSubview(panel) }
            panel.onPick = { [weak self] item in self?.accept(item) }
            panel.show(items: result.items)
            if let start = textView.position(from: textView.beginningOfDocument, offset: result.replaceRange.location) {
                let caretRect = textView.caretRect(for: start)
                let size = panel.preferredSize
                var x = caretRect.minX
                x = min(x, textView.bounds.width - size.width - 8)
                var y = caretRect.maxY + 4
                // Above the caret when there is no room below (keyboard / bottom edge).
                if y + size.height > textView.contentOffset.y + textView.bounds.height - textView.adjustedContentInset.bottom {
                    y = caretRect.minY - size.height - 4
                }
                panel.frame = CGRect(x: max(4, x), y: y, width: size.width, height: size.height)
            }
        }

        func hideCompletion() {
            completionRange = nil
            panel.isHidden = true
        }

        func accept(_ item: GQLCompletionItem) {
            guard let textView, let range = completionRange, NSMaxRange(range) <= (textView.text as NSString).length else { return hideCompletion() }
            hideCompletion()
            textView.replace(range: range, with: item.insertText)
            if item.insertText.hasSuffix(" {  }") {
                textView.selectedRange = NSRange(location: textView.selectedRange.location - 2, length: 0)
            }
            parent.text = textView.text
            highlight()
        }

        /// Hardware-keyboard keys while the panel is visible; returns true when handled.
        func handleCompletionKey(_ input: String) -> Bool {
            guard !panel.isHidden else { return false }
            switch input {
            case UIKeyCommand.inputDownArrow: panel.move(1)
            case UIKeyCommand.inputUpArrow: panel.move(-1)
            case "\r", "\t":
                if let item = panel.selectedItem { accept(item) } else { hideCompletion() }
            case UIKeyCommand.inputEscape: hideCompletion()
            default: return false
            }
            return true
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            let extra = (parent.contextActions?(range.location) ?? []).map { a in
                UIAction(title: a.title, image: UIImage(systemName: a.systemImage)) { _ in a.action() }
            }
            guard let inspect = parent.onInspectJWT else { return extra.isEmpty ? nil : UIMenu(children: extra + suggestedActions) }
            let ns = textView.text as NSString
            var token = JWT.candidates(in: ns.substring(with: range)).first
            if token == nil {
                let line = ns.substring(with: ns.lineRange(for: NSRange(location: range.location, length: 0)))
                token = JWT.candidates(in: line).first
            }
            guard let token else { return extra.isEmpty ? nil : UIMenu(children: extra + suggestedActions) }
            let action = UIAction(title: "Inspect JWT", image: UIImage(systemName: "key.viewfinder")) { _ in inspect(token) }
            return UIMenu(children: extra + [action] + suggestedActions)
        }

        func paste(_ text: String) -> String {
            parent.onPasteText?(text) ?? text
        }

        func apply(_ command: EditorCommand) {
            guard let textView else { return }
            switch command {
            case .insertAtCaret(let text):
                textView.replace(range: textView.selectedRange, with: text)
            case .replace(let edits):
                let length = (textView.text as NSString).length
                for edit in edits.sorted(by: { $0.range.location > $1.range.location }) where NSMaxRange(edit.range) <= length {
                    textView.replace(range: edit.range, with: edit.text)
                }
            case .select(let range):
                guard NSMaxRange(range) <= (textView.text as NSString).length else { return }
                textView.selectedRange = range
                textView.scrollRangeToVisible(range)
            }
            parent.text = textView.text
            highlight()
        }

        func moveCaret(toLine line: Int, column: Int? = nil) {
            guard let textView else { return }
            let ns = textView.text as NSString
            let start = EditorText.offset(ofLine: line, in: ns)
            let lineRange = ns.lineRange(for: NSRange(location: start, length: 0))
            var range = NSRange(location: start, length: 0)
            if let column, column > 1 {
                let s = min(lineRange.location + column - 1, NSMaxRange(lineRange))
                var end = s
                while end < NSMaxRange(lineRange), let c = Unicode.Scalar(ns.character(at: end)),
                      CharacterSet.alphanumerics.contains(c) || c == "_" || c == "$" || c == "@" { end += 1 }
                range = NSRange(location: s, length: max(0, end - s))
            }
            textView.selectedRange = range
            textView.scrollRangeToVisible(NSRange(location: lineRange.location, length: max(0, lineRange.length - 1)))
        }

        func highlight() {
            guard let textView else { return }
            isHighlighting = true
            defer { isHighlighting = false }
            let storage = textView.textStorage
            let text = textView.text ?? ""
            let full = NSRange(location: 0, length: storage.length)
            let selection = textView.selectedRange
            storage.beginEditing()
            storage.setAttributes([.font: Theme.editorFont, .foregroundColor: UIColor.label], range: full)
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
            for d in diagnostics.sorted(by: { !$0.isError && $1.isError }) where NSMaxRange(d.range) <= storage.length {
                storage.addAttributes([
                    .underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                    .underlineColor: d.isError ? Theme.diagnosticError : Theme.diagnosticWarning,
                ], range: d.range)
            }
            storage.endEditing()
            textView.typingAttributes = [.font: Theme.editorFont, .foregroundColor: UIColor.label]
            if textView.selectedRange != selection { textView.selectedRange = selection }
        }
    }
}

/// Converts pasted cURL commands to `.http` requests (like the macOS editor), hosts the gutter
/// and routes completion keys.
final class EditorUITextView: UITextView {
    weak var coordinator: CodeEditor.Coordinator?
    var gutter: GutterView?

    override func layoutSubviews() {
        super.layoutSubviews()
        // The gutter covers the visible part of the left inset and scrolls with the text.
        if let gutter {
            let frame = CGRect(x: contentOffset.x, y: contentOffset.y, width: GutterView.width, height: bounds.height)
            if gutter.frame != frame {
                gutter.frame = frame
                gutter.setNeedsDisplay()
            }
            if let panel = coordinator?.panel, panel.superview === self { bringSubviewToFront(panel) }
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = [UIKeyCommand(input: " ", modifierFlags: .control, action: #selector(completeManually))]
        if coordinator?.panel.isHidden == false {
            for input in [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, "\r", "\t", UIKeyCommand.inputEscape] {
                let c = UIKeyCommand(input: input, modifierFlags: [], action: #selector(completionKey(_:)))
                c.wantsPriorityOverSystemBehavior = true
                commands.append(c)
            }
        }
        return commands
    }

    @objc private func completeManually() { coordinator?.updateCompletion(afterTyping: false, manual: true) }

    @objc private func completionKey(_ command: UIKeyCommand) {
        guard let input = command.input else { return }
        _ = coordinator?.handleCompletionKey(input)
    }

    override func paste(_ sender: Any?) {
        guard isEditable, let string = UIPasteboard.general.string, let coordinator else { return super.paste(sender) }
        let converted = coordinator.paste(string)
        guard converted != string else { return super.paste(sender) }
        replace(range: selectedRange, with: converted)
        coordinator.textViewDidChange(self)
    }

    /// An undoable replacement of a UTF-16 range.
    func replace(range: NSRange, with text: String) {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length),
              let textRange = textRange(from: start, to: end) else { return }
        replace(textRange, withText: text)
    }
}

/// Line numbers and ▶ markers next to request lines; tapping a marker runs the request.
final class GutterView: UIView {
    static let width: CGFloat = 44
    weak var textView: UITextView?
    var requestLines: Set<Int> = []
    var firstLineNumber = 1
    var onRunLine: ((Int) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Visible lines: (1-based line number, y of the line's first fragment in gutter coordinates, height).
    private func visibleLines() -> [(line: Int, y: CGFloat, height: CGFloat)] {
        guard let textView else { return [] }
        let lm = textView.layoutManager
        let container = textView.textContainer
        let inset = textView.textContainerInset
        let visible = CGRect(x: 0, y: textView.contentOffset.y - inset.top, width: container.size.width, height: textView.bounds.height)
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: container)
        let ns = textView.text as NSString
        var out: [(Int, CGFloat, CGFloat)] = []
        var offset = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil).location
        offset = ns.lineRange(for: NSRange(location: min(offset, ns.length), length: 0)).location
        var line = EditorText.line(at: offset, in: ns)
        let end = NSMaxRange(lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
        while offset < ns.length, offset <= end {
            let glyph = lm.glyphIndexForCharacter(at: offset)
            let rect = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            out.append((line, rect.minY + inset.top - textView.contentOffset.y, rect.height))
            let next = NSMaxRange(ns.lineRange(for: NSRange(location: offset, length: 0)))
            if next <= offset { break }
            offset = next
            line += 1
        }
        // The empty last line after a trailing newline.
        if offset >= ns.length, ns.length == 0 || ns.character(at: ns.length - 1) == 10 {
            let rect = lm.extraLineFragmentRect
            if rect.height > 0 { out.append((line, rect.minY + inset.top - textView.contentOffset.y, rect.height)) }
        }
        return out
    }

    override func draw(_ rect: CGRect) {
        let font = UIFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.tertiaryLabel]
        for (line, y, height) in visibleLines() where y + height >= 0 && y <= bounds.height {
            let number = "\(line + firstLineNumber - 1)" as NSString
            let size = number.size(withAttributes: attributes)
            number.draw(at: CGPoint(x: Self.width - 6 - size.width, y: y + (height - size.height) / 2), withAttributes: attributes)
            if requestLines.contains(line) {
                let side: CGFloat = 9
                let top = y + (height - side) / 2
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 5, y: top))
                path.addLine(to: CGPoint(x: 5 + side * 0.9, y: top + side / 2))
                path.addLine(to: CGPoint(x: 5, y: top + side))
                path.close()
                Theme.gutterRun.setFill()
                path.fill()
            }
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let y = gesture.location(in: self).y
        for (line, top, height) in visibleLines() where y >= top - 4 && y <= top + height + 4 && requestLines.contains(line) {
            onRunLine?(line)
            return
        }
    }
}

/// GraphQL completion suggestions under the caret (tap or ↑ ↓ ⏎ to pick).
final class CompletionPanel: UIView {
    private(set) var items: [GQLCompletionItem] = []
    private var selected = 0
    private let stack = UIStackView()
    private let scroll = UIScrollView()
    var onPick: ((GQLCompletionItem) -> Void)?
    static let rowHeight: CGFloat = 30
    static let maxRows = 8

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 10
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        // A CGColor does not follow Light / Dark by itself (Settings ▸ Appearance can switch live).
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.layer.borderColor = UIColor.separator.resolvedColor(with: self.traitCollection).cgColor
        }
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)
        stack.axis = .vertical
        scroll.addSubview(stack)
        scroll.layer.cornerRadius = 10
        scroll.clipsToBounds = true
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var preferredSize: CGSize { CGSize(width: 340, height: CGFloat(min(items.count, Self.maxRows)) * Self.rowHeight) }
    var selectedItem: GQLCompletionItem? { items.indices.contains(selected) ? items[selected] : nil }

    func show(items: [GQLCompletionItem]) {
        self.items = Array(items.prefix(200))
        selected = 0
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, item) in self.items.enumerated() {
            var config = UIButton.Configuration.plain()
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
            var title = AttributedString(item.label)
            title.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            if item.isDeprecated { title.strikethroughStyle = .single }
            config.attributedTitle = title
            if let detail = item.detail {
                var sub = AttributedString(detail)
                sub.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                sub.foregroundColor = .secondaryLabel
                config.attributedSubtitle = sub
                config.titleAlignment = .leading
            }
            config.baseForegroundColor = .label
            let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                self.onPick?(self.items[i])
            })
            button.contentHorizontalAlignment = .leading
            button.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            stack.addArrangedSubview(button)
        }
        isHidden = false
        highlight()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds
        stack.frame = CGRect(x: 0, y: 0, width: bounds.width, height: CGFloat(items.count) * Self.rowHeight)
        scroll.contentSize = stack.frame.size
    }

    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        selected = max(0, min(items.count - 1, selected + delta))
        highlight()
        let rowRect = CGRect(x: 0, y: CGFloat(selected) * Self.rowHeight, width: 1, height: Self.rowHeight)
        scroll.scrollRectToVisible(rowRect, animated: false)
    }

    private func highlight() {
        for (i, view) in stack.arrangedSubviews.enumerated() {
            view.backgroundColor = i == selected ? UIColor.tintColor.withAlphaComponent(0.18) : .clear
        }
    }
}
