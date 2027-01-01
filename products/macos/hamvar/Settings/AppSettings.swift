internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct AppSettings: Equatable, Sendable {
    enum Battery: String, CaseIterable, Codable, Sendable {
        case never
        case whenLow
        case always

        var title: LocalizedStringResource {
            switch self {
            case .never: "Never"
            case .whenLow: "When low"
            case .always: "Always"
            }
        }
    }

    var openAtLogin = true
    var checksForUpdates = true
    var installsUpdates = false
    var battery = Battery.whenLow
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Preferences {
    var menuBattery: AppSettings.Battery {
        get { devices.menu == .off ? .never : app.battery }
        set {
            app.battery = newValue
            devices.menu = newValue != .never && devices.menu == .off ? .lastUsed : devices.menu
        }
    }
}
