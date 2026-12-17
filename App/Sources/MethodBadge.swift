import SwiftUI

/// Fixed-width (36 pt) monospaced method label; DELETE is abbreviated to "DEL".
struct MethodBadge: View {
    let method: String
    /// On a selected (accent) row the colours would vanish: use the row's selected foreground.
    @Environment(\.backgroundProminence) private var prominence

    static func label(for method: String) -> String {
        let m = method.uppercased()
        switch m {
        case "DELETE": return "DEL"
        case "OPTIONS": return "OPT"
        case "GRAPHQL": return "GQL"
        case "WEBSOCKET": return "WS"
        default: return m.count > 5 ? String(m.prefix(4)) : m
        }
    }

    var body: some View {
        Text(Self.label(for: method))
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(Color(nsColor: Theme.methodColor(method))))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: 36, alignment: .leading)
            .accessibilityLabel(method)
    }
}
