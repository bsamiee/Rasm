public import AppKit
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum DisplayChoice: RawRepresentable, Hashable, Codable, Sendable {
    case notched
    case focused
    case menuBar
    case id(UUID)

    public init(rawValue: String) { self = [Self.focused, .menuBar].first { $0.rawValue == rawValue } ?? UUID(uuidString: rawValue).map(Self.id) ?? .notched }

    public var rawValue: String {
        switch self {
        case .notched: "notched"
        case .focused: "focused"
        case .menuBar: "menuBar"
        case .id(let id): id.uuidString
        }
    }

    @MainActor public func screen(orElse fallback: NSScreen? = nil) -> NSScreen? {
        let screens = NSScreen.screens
        lazy var notched = screens.first { screen in screen.safeAreaInsets.top > 0 }
        let chosen: NSScreen? =
            switch self {
            case .notched: notched
            case .focused: .main
            case .menuBar: screens.first
            case .id(let id): screens.first { screen in screen.displayID?.uuid == id }
            }
        return chosen ?? fallback ?? notched ?? NSScreen.main ?? screens.first
    }
}
