import AppKit
import SwiftUI
import TeapotCore

/// Colours taken from the Figma mock-ups (light / dark).
enum Theme {
    static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }

    static func methodColor(_ method: String) -> NSColor {
        switch method.uppercased() {
        case "GET": dynamic(light: 0x2F9E44, dark: 0x51CF66)
        case "POST": dynamic(light: 0xE8590C, dark: 0xFF922B)
        case "PUT": dynamic(light: 0x1C7ED6, dark: 0x4DABF7)
        case "PATCH": dynamic(light: 0x9C36B5, dark: 0xDA77F2)
        case "DELETE": dynamic(light: 0xE03131, dark: 0xFF6B6B)
        case "GRAPHQL": graphQLPink
        default: dynamic(light: 0x868E96, dark: 0xADB5BD)
        }
    }

    static let variable = dynamic(light: 0x0A7AFF, dark: 0x4DA3FF)
    static let comment = dynamic(light: 0x8A8F98, dark: 0x7D828A)
    static let tag = dynamic(light: 0x6E7781, dark: 0x9198A1)
    static let headerName = dynamic(light: 0xB02A5B, dark: 0xF06595)
    static let headerValue = NSColor.labelColor
    static let url = NSColor.labelColor
    static let jsonKey = dynamic(light: 0x9C36B5, dark: 0xDA77F2)
    static let jsonString = dynamic(light: 0x2F9E44, dark: 0x8CE99A)
    static let jsonNumber = dynamic(light: 0xD9480F, dark: 0xFFA94D)
    static let jsonLiteral = dynamic(light: 0xD9480F, dark: 0xFFA94D)
    static let scriptDelimiter = dynamic(light: 0x868E96, dark: 0x909296)
    static let script = dynamic(light: 0x343A40, dark: 0xCED4DA)
    static let filePath = dynamic(light: 0x1098AD, dark: 0x66D9E8)
    static let separator = dynamic(light: 0x868E96, dark: 0x909296)
    static let gutterRun = dynamic(light: 0x2F9E44, dark: 0x51CF66)
    static let graphQLPink = dynamic(light: 0xD6336C, dark: 0xF783AC)
    static let diagnosticError = dynamic(light: 0xE03131, dark: 0xFF6B6B)
    static let diagnosticWarning = dynamic(light: 0xE8A10C, dark: 0xFFC94D)

    nonisolated(unsafe) static let editorFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    nonisolated(unsafe) static let editorBoldFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)

    static func color(for kind: SyntaxToken.Kind) -> NSColor {
        switch kind {
        case .separator: separator
        case .comment: comment
        case .tag, .variableDeclaration: tag
        case .method: dynamic(light: 0xE8590C, dark: 0xFF922B)
        case .url: url
        case .httpVersion: comment
        case .headerName: headerName
        case .headerValue: headerValue
        case .variable: variable
        case .jsonKey: jsonKey
        case .jsonString: jsonString
        case .jsonNumber: jsonNumber
        case .jsonLiteral: jsonLiteral
        case .scriptDelimiter: scriptDelimiter
        case .script: script
        case .filePath: filePath
        case .gqlKeyword: dynamic(light: 0xC2255C, dark: 0xF783AC)
        case .gqlType: dynamic(light: 0x1971C2, dark: 0x74C0FC)
        case .gqlField: NSColor.labelColor
        case .gqlArgument: dynamic(light: 0x9C36B5, dark: 0xDA77F2)
        case .gqlVariable: dynamic(light: 0xE8590C, dark: 0xFFA94D)
        case .gqlDirective: dynamic(light: 0x0C8599, dark: 0x66D9E8)
        case .gqlString: jsonString
        case .gqlNumber: jsonNumber
        case .gqlLiteral: dynamic(light: 0x5F3DC4, dark: 0xB197FC)
        case .gqlComment: comment
        case .gqlPunctuation: dynamic(light: 0x868E96, dark: 0x909296)
        }
    }

    static func statusColor(_ code: Int) -> Color {
        switch code {
        case 200..<300: Color(nsColor: dynamic(light: 0x2F9E44, dark: 0x51CF66))
        case 300..<400: Color(nsColor: dynamic(light: 0x1C7ED6, dark: 0x4DABF7))
        case 400..<500: Color(nsColor: dynamic(light: 0xE8590C, dark: 0xFF922B))
        default: Color(nsColor: dynamic(light: 0xE03131, dark: 0xFF6B6B))
        }
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

enum Format {
    static func duration(_ seconds: TimeInterval) -> String {
        seconds < 1 ? "\(Int((seconds * 1000).rounded())) ms" : String(format: "%.2f s", seconds)
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
