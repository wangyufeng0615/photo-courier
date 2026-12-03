import SwiftUI

@main
struct PhotoMetadataAgentApp: App {
    @AppStorage(AppearancePreference.storageKey) private var appearance = AppearancePreference.system

    var body: some Scene {
        WindowGroup {
            ExportView()
                .preferredColorScheme(appearance.colorScheme)
        }
    }
}

/// Light or dark, chosen in About. `system` follows the device setting and is the default.
/// Stored in UserDefaults; it is the app's only persisted preference and holds no user data.
enum AppearancePreference: String, CaseIterable, Identifiable {
    case system, light, dark

    static let storageKey = "appearance"

    var id: Self { self }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .system: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}
