public import AppKit
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum DisplayChoice: Hashable, Sendable {
    case housing
    case focused
    case menuBar
    case id(UUID)

    @MainActor public func screen(orElse fallback: NSScreen? = nil) -> NSScreen? {
        let screens = NSScreen.screens
        let housing = screens.first { $0.safeAreaInsets.top > 0 }
        let chosen: NSScreen? =
            switch self {
            case .housing: housing
            case .focused: .main
            case .menuBar: screens.first
            case .id(let id): screens.first { $0.display()?.uuid == id }
            }
        return [chosen, fallback, housing, .main, screens.first].compactMap(\.self).first
    }
}

extension DisplayChoice: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let text = try decoder.singleValueContainer().decode(String.self)
        self =
            switch text {
            case "focused": .focused
            case "menuBar": .menuBar
            default: UUID(uuidString: text).map(Self.id) ?? .housing
            }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let text =
            switch self {
            case .housing: "housing"
            case .focused: "focused"
            case .menuBar: "menuBar"
            case .id(let id): id.uuidString
            }
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}
