import SwiftUI
import CryptoKit
import Foundation
import TeapotCore
import UniformTypeIdentifiers

/// Cookies, network settings, code export and import (M6).
extension Workspace {
    // MARK: Cookie jar

    /// Cookie jars are kept per folder, outside the folder itself (like globals).
    static func cookiesDirectory(for folder: URL) -> URL {
        let key = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory
            .appendingPathComponent("Cookies", isDirectory: true)
            .appendingPathComponent("\(folder.lastPathComponent)-\(key)", isDirectory: true)
    }

    /// The jar of the selected environment.
    var currentCookieJar: CookieJar? { cookieJar(for: selectedEnvironment) }

    func cookieJar(for environment: String?) -> CookieJar? {
        guard let store = cookieStore else { return nil }
        let jar = store.jar(for: environment)
        if jar.onChange == nil {
            jar.onChange = { [weak self] in
                Task { @MainActor in self?.cookieRevision += 1 }
            }
        }
        return jar
    }

    func cookiesChanged(_ jar: CookieJar) {
        jar.save()
        cookieRevision += 1
    }

    func exportCookies(environment: String?) {
        guard let jar = cookieJar(for: environment) else { return }
        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "http-client.cookies"
        panel.message = "Cookies in the JetBrains http-client.cookies format"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? jar.jetBrainsText().write(to: url, atomically: true, encoding: .utf8)
        #else
        // iPad: the cookies go to the pasteboard (they are secrets; never into the folder).
        Platform.copy(jar.jetBrainsText())
        #endif
    }

    func importCookies(environment: String?) {
        guard let jar = cookieJar(for: environment) else { return }
        pickFile(types: [.item], message: "Choose an http-client.cookies file (JetBrains format)") { [weak self] url in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            _ = jar.importJetBrains(text)
            self?.cookiesChanged(jar)
        }
    }

    // MARK: Network settings

    /// Proxy and TLS settings of the selected environment (certificates loaded).
    var networkConfiguration: NetworkConfiguration {
        envStore.networkConfiguration(for: selectedEnvironment, secrets: secrets).0
    }

    func refreshNetworkWarnings() {
        networkWarnings = envStore.networkConfiguration(for: selectedEnvironment, secrets: secrets).1
    }

    /// Saves `SSLConfiguration` / `Proxy` of `env` to the private env file, secrets to the Keychain.
    func saveNetworkSettings(env: String, ssl: SSLConfigurationSpec, proxy: ProxySettings,
                             passphrase: String?, proxyPassword: String?) {
        mutateEnvironments(env: env) { store in
            store.setNetworkSettings(ssl: ssl, proxy: proxy, env: env)
            if let passphrase {
                if passphrase.isEmpty { try? secrets.delete(account: store.passphraseAccount(env: env)) }
                else { try secrets.write(passphrase, account: store.passphraseAccount(env: env), synchronizable: false) }
            }
            if let proxyPassword {
                if proxyPassword.isEmpty { try? secrets.delete(account: store.proxyPasswordAccount(env: env)) }
                else { try secrets.write(proxyPassword, account: store.proxyPasswordAccount(env: env), synchronizable: false) }
            }
        }
        refreshNetworkWarnings()
    }

    // MARK: Code export

    /// The request at the cursor as code (secrets masked unless `includeSecrets`).
    func copyCurrentRequest(as language: CodeLanguage, includeSecrets: Bool) {
        guard let req = currentRequest, let file = selectedFile else { return }
        let builder = RequestBuilder(resolver: resolver, baseDirectory: file.url.deletingLastPathComponent())
        guard var prepared = try? builder.build(req) else { return }
        addJarCookies(to: &prepared)
        copy(CodeExporter.generate(prepared, language: language, redactor: redactor, includeSecrets: includeSecrets))
    }

    func copy(_ text: String) {
        Platform.copy(text)
    }

    /// Exported code sends the jar's cookies too (merged with a manual `Cookie` header).
    private func addJarCookies(to prepared: inout PreparedRequest) {
        guard let jar = currentCookieJar else { return }
        let fromJar = jar.cookies(for: prepared.url)
        guard !fromJar.isEmpty else { return }
        let manual = prepared.headers.filter { $0.name.caseInsensitiveCompare("Cookie") == .orderedSame }
            .flatMap { CookieHeader.pairs($0.value) }
        let merged = CookieHeader.merge(manual: manual, jar: fromJar)
        prepared.headers.removeAll { $0.name.caseInsensitiveCompare("Cookie") == .orderedSame }
        prepared.headers.append(HTTPHeader(name: "Cookie", value: merged.joined(separator: "; ")))
    }

    // MARK: Import

    /// "+" ▸ Paste cURL / Import…: Import with the clipboard already detected.
    func showImportFromClipboard() {
        let model = ImportModel(workspace: self)
        model.ingestPasteboard()
        importModel = model
    }

    func showImport(data: Data? = nil, fileName: String? = nil) {
        let model = ImportModel(workspace: self)
        if let data { model.ingest(data: data, name: fileName ?? "Dropped file") }
        importModel = model
    }

    /// Paste in the editor: a cURL command becomes a request; a Postman / HAR / OpenAPI blob
    /// opens Import with it instead of landing in the file as raw JSON ("Paste as Text" there
    /// still inserts it).
    func httpTextForPaste(_ text: String) -> String? {
        if CurlImporter.looksLikeCurl(text), let result = try? CurlImporter.parse(text) {
            return result.httpText + "\n"
        }
        guard text.count > 40, !isCompactLayout else { return nil }
        switch ImportDetector.detect(text: text).kind {
        case .postmanCollection, .postmanEnvironment, .postmanGlobals, .har, .openAPI:
            let model = ImportModel(workspace: self)
            model.ingest(text: text, name: nil)
            model.pastedInEditor = text
            importModel = model
            return ""
        default:
            return nil
        }
    }

    /// A Server-Sent Events response or a WebSocket is streaming right now.
    var isLiveHTTPStream: Bool {
        isRunning && (isWebSocketRunning || !liveEvents.isEmpty)
    }
}
