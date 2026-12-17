import SwiftUI
import TeapotCore
import UIKit

/// `.http` source editor on iPad: `UITextView` (TextKit 1) with the same syntax highlighting
/// as the macOS editor (`TeapotCore.SyntaxHighlighter`), caret-line tracking, programmatic
/// caret moves and edits, Find (⌘F), cURL paste conversion and *Inspect JWT* in the edit menu.
///
/// Same interface as the macOS `CodeEditor` so the shared views use either. Not on iPad:
/// the line-number gutter with ▶ markers (use Send / ⌘↩) and the completion popup.
struct CodeEditor: UIViewRepresentable {
    enum Mode { case http, json, plain }

    @Binding var text: String
    var mode: Mode = .http
    var isEditable = true
    var requestLines: [Int] = []
    var revealLine: (line: Int, token: Int)?
    var onCursorLine: ((Int) -> Void)?
    var onRunLine: ((Int) -> Void)?
    var onInspectJWT: ((String) -> Void)?
    var revealColumn: Int?
    var diagnostics: [EditorDiagnostic] = []
    var command: (command: EditorCommand, token: Int)?
    var completion: ((_ text: String, _ offset: Int, _ manual: Bool) -> EditorCompletion?)?
    var onPasteText: ((String) -> String?)?
    var showsGutter = true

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
        context.coordinator.textView = view
        context.coordinator.diagnostics = diagnostics
        context.coordinator.lastCommandToken = command?.token ?? 0
        context.coordinator.highlight()
        return view
    }

    func updateUIView(_ view: EditorUITextView, context: Context) {
        let c = context.coordinator
        c.parent = self
        view.isEditable = isEditable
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
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodeEditor
        weak var textView: EditorUITextView?
        var lastRevealToken = 0
        var lastCommandToken = 0
        var diagnostics: [EditorDiagnostic] = []
        private var isHighlighting = false

        init(_ parent: CodeEditor) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            highlight()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isHighlighting else { return }
            parent.onCursorLine?(EditorText.line(at: textView.selectedRange.location, in: textView.text as NSString))
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let inspect = parent.onInspectJWT else { return nil }
            let ns = textView.text as NSString
            var token = JWT.candidates(in: ns.substring(with: range)).first
            if token == nil {
                let line = ns.substring(with: ns.lineRange(for: NSRange(location: range.location, length: 0)))
                token = JWT.candidates(in: line).first
            }
            guard let token else { return nil }
            let action = UIAction(title: "Inspect JWT", image: UIImage(systemName: "key.viewfinder")) { _ in inspect(token) }
            return UIMenu(children: [action] + suggestedActions)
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

/// Converts pasted cURL commands to `.http` requests (like the macOS editor).
final class EditorUITextView: UITextView {
    weak var coordinator: CodeEditor.Coordinator?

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
