import Foundation

/// File ▸ New HTTP File: name validation and the commented starter template.
public enum NewHTTPFile {
    public enum NameError: Error, Hashable, Sendable, CustomStringConvertible {
        case empty
        case invalidCharacters
        case hidden
        case tooLong
        case exists(String)

        public var description: String {
            switch self {
            case .empty: "Enter a name."
            case .invalidCharacters: "A name cannot contain / \\ : or control characters."
            case .hidden: "A name cannot start with a dot."
            case .tooLong: "The name is too long."
            case .exists(let path): "\(path) already exists."
            }
        }
    }

    /// `orders` → `orders.http`; names that already end in `.http` / `.rest` are kept.
    public static func fileName(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        return lower.hasSuffix(".http") || lower.hasSuffix(".rest") ? trimmed : trimmed + ".http"
    }

    /// The folder-relative path of the new file, or why it cannot be created.
    /// - Parameters:
    ///   - folder: subfolder relative to the opened folder ("" = the folder itself).
    ///   - existing: folder-relative paths that exist (compared case-insensitively: APFS).
    public static func validate(_ name: String, folder: String = "", existing: Set<String>) -> Result<String, NameError> {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".http" else { return .failure(.empty) }
        if trimmed.contains(where: { "/\\:".contains($0) || $0.isNewline || $0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }) {
            return .failure(.invalidCharacters)
        }
        if trimmed.hasPrefix(".") { return .failure(.hidden) }
        let file = fileName(for: trimmed)
        if file.utf8.count > 200 { return .failure(.tooLong) }
        let dir = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let path = dir.isEmpty ? file : dir + "/" + file
        let lowered = Set(existing.map { $0.lowercased() })
        if lowered.contains(path.lowercased()) { return .failure(.exists(path)) }
        return .success(path)
    }

    public static let syntaxURL = "https://www.jetbrains.com/help/idea/exploring-http-syntax.html"

    /// The starter text. The commented handler sits in the header section (no blank line before
    /// it), so it stays a comment for the JetBrains client and for Teapot.
    public static func template(name: String, baseVariable: String = "baseUrl") -> String {
        """
        # \(fileName(for: name)) — HTTP requests (JetBrains HTTP Client format)
        # Syntax: \(syntaxURL)
        # {{\(baseVariable)}} comes from http-client.env.json; pick an environment in the toolbar.

        ### Example
        GET {{\(baseVariable)}}/
        Accept: application/json
        # Uncomment to check the response (a response handler with a test):
        # > {%
        #     client.test("Status is 200", function () {
        #         client.assert(response.status === 200, "Expected 200, got " + response.status);
        #     });
        # %}

        """
    }
}
