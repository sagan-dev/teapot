import SwiftUI
import TeapotCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Applies Settings ▸ Appearance to the whole app: every window, sheet and popover, and the
/// AppKit / UIKit views SwiftUI's `preferredColorScheme` does not reach (the NSTextView editor,
/// its gutter ruler, menus, alerts).
@MainActor
enum Appearance {
    static var current: AppearanceSetting {
        AppearanceSetting(stored: UserDefaults.standard.string(forKey: AppearanceSetting.defaultsKey))
    }

    static func apply(_ setting: AppearanceSetting = current) {
        #if os(macOS)
        NSApp.appearance = switch setting.forcesDark {
        case nil: nil
        case false?: NSAppearance(named: .aqua)
        case true?: NSAppearance(named: .darkAqua)
        }
        #else
        let style: UIUserInterfaceStyle = switch setting.forcesDark {
        case nil: .unspecified
        case false?: .light
        case true?: .dark
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.overrideUserInterfaceStyle = style }
        }
        #endif
    }

    /// For SwiftUI roots on iOS (a new scene's first frame, before `apply` reaches its window).
    static func colorScheme(_ setting: AppearanceSetting) -> ColorScheme? {
        switch setting.forcesDark {
        case nil: nil
        case false?: .light
        case true?: .dark
        }
    }
}

/// System / Light / Dark.
struct AppearancePicker: View {
    @AppStorage(AppearanceSetting.defaultsKey) private var stored = AppearanceSetting.system.rawValue

    var body: some View {
        Picker("Appearance", selection: $stored) {
            ForEach(AppearanceSetting.allCases) { Text($0.title).tag($0.rawValue) }
        }
        .pickerStyle(.segmented)
        .onChange(of: stored, initial: false) { _, new in Appearance.apply(AppearanceSetting(stored: new)) }
    }
}
