#if DEBUG
import AppKit
import TeapotCore

/// Debug builds only: `-TeapotM13Check secret|undo|keychain` drives the running app the way a
/// person would, from inside the process (no Accessibility / Automation permission needed, as
/// XCUITest on macOS would): key events go through `NSApp.sendEvent` (field editor, key
/// equivalents, the Edit menu), buttons are pressed through their accessibility elements.
/// Each step logs `M13CHECK PASS|FAIL|INFO …`; the app quits at the end.
@MainActor
enum DebugM13Checks {
    private static var failures = 0

    static func run(_ check: String, workspace: Workspace, file: HTTPFileDocument, request: HTTPRequestDefinition) async {
        try? await Task.sleep(for: .seconds(2))
        switch check {
        case "secret": await secret(workspace, file, request)
        case "undo": await undo(workspace, file, request)
        case "keychain": keychainSwitch()
        default: log("FAIL unknown check \(check)")
        }
        log(failures == 0 ? "DONE all passed" : "DONE \(failures) failed")
        try? await Task.sleep(for: .milliseconds(300))
        NSApp.terminate(nil)
    }

    // MARK: Secret field: Return, then Cancel / Move

    private static func secret(_ workspace: Workspace, _ file: HTTPFileDocument, _ request: HTTPRequestDefinition) async {
        let literal = "PLAINsecret/42+x"
        let before = file.text
        guard let window else { return fail("no window") }

        // 1. Type a literal into Secret key and press Return.
        guard await typeIntoSecretField(literal, window) else { return }
        key(window, "\r", code: 36)
        try? await Task.sleep(for: .milliseconds(800))
        expect(DebugProbe.secretProposal == "secretKey", "Return opens the proposal (open: \(DebugProbe.secretProposal ?? "none"))")
        expect(file.text == before, ".http unchanged while the proposal is open")
        info("first responder after Return: \(describe(window.firstResponder))")

        // 2. Cancel (its shortcut, Esc, with the focus still in the field): the proposal closes
        // and does not come back (a second Return in the new field, focus lost).
        activate("Cancel", shortcut: ("\u{1b}", 53), in: window)
        try? await Task.sleep(for: .milliseconds(800))
        expect(DebugProbe.secretProposal == nil, "Cancel closes the proposal")
        info("first responder after Cancel: \(describe(window.firstResponder))")
        key(window, "\r", code: 36)
        window.makeFirstResponder(nil)
        try? await Task.sleep(for: .milliseconds(1200))
        expect(DebugProbe.secretProposal == nil, "the proposal does not come back after Cancel (Return, focus lost)")
        expect(file.text == before && !file.text.contains(literal), ".http unchanged after Cancel")

        // 3. The field gives up the focus first (click elsewhere), then Cancel: still closed after.
        guard await typeIntoSecretField(literal, window) else { return }
        key(window, "\r", code: 36)
        try? await Task.sleep(for: .milliseconds(800))
        window.makeFirstResponder(nil)
        try? await Task.sleep(for: .milliseconds(600))
        expect(DebugProbe.secretProposal == "secretKey", "losing focus keeps the proposal open (no second commit)")
        activate("Cancel", shortcut: ("\u{1b}", 53), in: window)
        try? await Task.sleep(for: .milliseconds(1000))
        expect(DebugProbe.secretProposal == nil, "Cancel after the focus moved closes it")
        expect(file.text == before, ".http unchanged")

        // 4. Return, then Move to secrets: {{awsSecretKey}} in the file, the value in the Keychain only.
        guard await typeIntoSecretField(literal, window) else { return }
        key(window, "\r", code: 36)
        try? await Task.sleep(for: .milliseconds(800))
        expect(DebugProbe.secretProposal == "secretKey", "Return opens the proposal again")
        // Move to secrets is the default button: Return, with the focus still in the field.
        activate("Move to secrets", shortcut: ("\r", 36), in: window)
        try? await Task.sleep(for: .milliseconds(1200))
        let env = workspace.secretEnvironment
        let store = workspace.envStore(for: env)
        let account = store.account(env: env, name: "awsSecretKey")
        let kept = try? workspace.secrets.read(account: account)
        expect(DebugProbe.secretProposal == nil, "the proposal closes after Move")
        expect(file.text.contains("secretKey={{awsSecretKey}}") && !file.text.contains(literal), ".http has {{awsSecretKey}} and no literal")
        expect(kept == literal, "the value is in the Keychain (\(kept == nil ? "missing" : "present"))")
        let onDisk = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
        expect(!onDisk.contains(literal), "the saved .http file has no literal")
        for doc in [store.publicDocument?.text, store.privateDocument?.text] {
            expect(!(doc ?? "").contains(literal), "the env files have no literal")
        }
        try? workspace.secrets.delete(account: account)
    }

    private static func typeIntoSecretField(_ text: String, _ window: NSWindow) async -> Bool {
        let fields = views(NSSecureTextField.self, in: window.contentView)
        guard let field = fields.first else {
            fail("no secure field in the Auth tab")
            return false
        }
        window.makeFirstResponder(field)
        try? await Task.sleep(for: .milliseconds(300))
        // Select all and replace (⌘A, then the characters).
        key(window, "a", code: 0, flags: .command)
        for ch in text { key(window, String(ch), code: 0) }
        try? await Task.sleep(for: .milliseconds(300))
        return true
    }

    // MARK: Replace Body, then ⌘Z in the editor

    private static func undo(_ workspace: Workspace, _ file: HTTPFileDocument, _ request: HTTPRequestDefinition) async {
        guard let window else { return fail("no window") }
        let before = file.text
        guard let change = try? RequestBodyType.none.change(text: file.text, requestIndex: request.index), change.discardsBody else {
            return fail("request \(request.index) has no body to replace")
        }
        // What "Remove Body" in the confirmation does.
        let ref = RequestReference(fileURL: file.url, request: request)
        expect(workspace.applyForm(change.edits, to: ref) == nil, "body removed")
        expect(file.parsed.requests[safeIndex: request.index]?.body == nil, "the request has no body")
        // The .http editor, focused; ⌘Z through the Edit menu.
        workspace.editorTab = .request
        try? await Task.sleep(for: .milliseconds(1000))
        // The Request tab's editor shows this request's part of the file.
        guard let editor = views(NSTextView.self, in: window.contentView).first(where: { $0.isEditable && !$0.isFieldEditor }) else {
            let tvs = views(NSTextView.self, in: window.contentView)
            info("text views: \(tvs.map { "\(type(of: $0)) editable=\($0.isEditable) len=\($0.string.count)" }), file len \(file.text.count), tab \(workspace.editorTab.rawValue)")
            return fail("no .http editor")
        }
        window.makeFirstResponder(editor)
        try? await Task.sleep(for: .milliseconds(300))
        let um = workspace.undoManager
        expect(um != nil && um === window.undoManager && um === editor.undoManager,
               "Form edits are registered with the window's undo manager, which the editor uses ('\(um?.undoActionName ?? "")')")
        // ⌘Z → Edit ▸ Undo → `undo:` through the responder chain from the focused editor. The
        // menu step needs the app active, which a background launch cannot be (macOS asks the
        // user); the key event is sent anyway, then `undo:` / `redo:` the way the menu sends them.
        key(window, "z", code: 6, flags: .command)
        try? await Task.sleep(for: .milliseconds(600))
        if file.text == before {
            info("⌘Z reached Undo through the menu")
        } else {
            info("⌘Z did not reach the menu (key window: \(NSApp.keyWindow === window)); sending undo: from the editor")
            expect(editor.tryToPerform(Selector(("undo:")), with: nil), "undo: handled in the editor's responder chain")
            try? await Task.sleep(for: .milliseconds(600))
        }
        expect(file.text == before, "Undo brings the body back")
        let onDisk = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
        expect(onDisk == before, "and saves it")
        expect(editor.tryToPerform(Selector(("redo:")), with: nil), "redo: handled")
        try? await Task.sleep(for: .milliseconds(600))
        expect(file.parsed.requests[safeIndex: request.index]?.body == nil, "Redo removes it again")
        expect(editor.tryToPerform(Selector(("undo:")), with: nil), "undo: handled again")
        try? await Task.sleep(for: .milliseconds(600))
        expect(file.text == before, "Undo once more restores it")
    }

    // MARK: Keychain: local ↔ iCloud

    /// Under a test-only service: local "v1", then iCloud "v2", then local "v3".
    private static func keychainSwitch() {
        let store = KeychainSecretStore(service: "dev.sagan.teapot.tests")
        let account = "m13-check-\(UUID().uuidString)"
        defer { try? store.delete(account: account) }
        do {
            try store.write("v1", account: account, synchronizable: false)
        } catch {
            return fail("local write: \(error)")
        }
        do {
            try store.write("v2", account: account, synchronizable: true)
            expect((try? store.read(account: account)) == "v2", "local → iCloud: the new value is read")
            try store.write("v3", account: account, synchronizable: false)
            expect((try? store.read(account: account)) == "v3", "iCloud → local: the new value is read")
        } catch {
            info("iCloud Keychain write refused in this build: \(error)")
            expect((try? store.read(account: account)) == "v1", "a refused switch keeps the local value")
        }
    }

    // MARK: Helpers

    private static var window: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.frame.width > 600 && $0.contentView != nil }
    }

    private static func key(_ window: NSWindow, _ chars: String, code: UInt16, flags: NSEvent.ModifierFlags = []) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { continue }
            NSApp.sendEvent(e)
        }
    }

    private static func views<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        return ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
    }

    /// Presses the button: through accessibility when SwiftUI exposes it, else with its keyboard
    /// shortcut (which runs the same Button action).
    private static func activate(_ title: String, shortcut: (String, UInt16), in window: NSWindow) {
        if press(title, in: window) {
            info("\(title): pressed through accessibility")
        } else {
            key(window, shortcut.0, code: shortcut.1)
            info("\(title): its keyboard shortcut")
        }
    }

    /// Presses the accessibility element whose label or title is `title`.
    private static func press(_ title: String, in window: NSWindow) -> Bool {
        var seen = 0
        func walk(_ o: AnyObject, _ depth: Int) -> Bool {
            seen += 1
            guard depth < 80, seen < 20_000 else { return false }
            let label = o.accessibilityLabel?() ?? nil
            let t = o.accessibilityTitle?() ?? nil
            if label == title || t == title, o.accessibilityRole?() == .button {
                return o.accessibilityPerformPress?() ?? false
            }
            for child in (o.accessibilityChildren?() ?? nil) ?? [] {
                if walk(child as AnyObject, depth + 1) { return true }
            }
            return false
        }
        if walk(window, 0) { return true }
        // Diagnostics: what the tree has.
        var found: [String] = []
        seen = 0
        func dump(_ o: AnyObject, _ depth: Int) {
            seen += 1
            guard depth < 80, seen < 20_000 else { return }
            let label = (o.accessibilityLabel?() ?? nil) ?? ""
            let t = (o.accessibilityTitle?() ?? nil) ?? ""
            if label.contains(title) || t.contains(title) {
                found.append("\(type(of: o)) role=\(o.accessibilityRole?()?.rawValue ?? "-") label=\(label) title=\(t)")
            }
            for child in (o.accessibilityChildren?() ?? nil) ?? [] { dump(child as AnyObject, depth + 1) }
        }
        dump(window, 0)
        info("AX search for \(title): \(seen) elements, matches: \(found.prefix(5))")
        return false
    }

    private static func describe(_ r: NSResponder?) -> String {
        guard let r else { return "none" }
        if let v = r as? NSTextView, v.isFieldEditor { return "field editor of \(String(describing: type(of: v.delegate as AnyObject)))" }
        return String(describing: type(of: r))
    }

    private static func expect(_ ok: Bool, _ what: String) {
        if ok { log("PASS \(what)") } else { fail(what) }
    }

    private static func fail(_ what: String) {
        failures += 1
        log("FAIL \(what)")
    }

    private static func info(_ what: String) { log("INFO \(what)") }

    private static func log(_ s: String) {
        print("M13CHECK \(s)")
        fflush(stdout)
    }
}
#endif
