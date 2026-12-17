import Foundation

/// Settings ▸ Appearance: follow the system, or force light or dark. Stored per device
/// (`UserDefaults` key `appearance`), never in the opened folder.
public enum AppearanceSetting: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    public static let defaultsKey = "appearance"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// A stored value; anything unknown (or nothing) follows the system.
    public init(stored: String?) {
        self = stored.flatMap(AppearanceSetting.init(rawValue:)) ?? .system
    }

    /// nil = no override (the system's appearance), else whether the app is forced dark.
    public var forcesDark: Bool? {
        switch self {
        case .system: nil
        case .light: false
        case .dark: true
        }
    }
}
