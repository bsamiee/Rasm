internal import AppKit
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum AppearanceChoice: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case system, light, dark

    public var id: Self { self }

    public var title: LocalizedStringResource {
        switch self {
        case .system: LocalizedStringResource("System", bundle: .module)
        case .light: LocalizedStringResource("Light", bundle: .module)
        case .dark: LocalizedStringResource("Dark", bundle: .module)
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func appAppearance(_ choice: AppearanceChoice) -> some View { onChange(of: choice, initial: true) { NSApplication.shared.appearance = choice.appearance } } }
