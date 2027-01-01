public import AppKit
public import CoreGraphics
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum DisplayChoice: RawRepresentable, Hashable, Codable, Sendable {
    case notched
    case focused
    case menuBar
    case id(UUID)

    public init(rawValue: String) {
        self =
            switch rawValue {
            case Self.focused.rawValue: .focused
            case Self.menuBar.rawValue: .menuBar
            case Self.notched.rawValue: .notched
            default: UUID(uuidString: rawValue).map(Self.id) ?? .notched
            }
    }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection<NSScreen> {
    @MainActor public func screen(at point: CGPoint) -> NSScreen? { first { screen in screen.frame.contains(point) } }

    @MainActor public func screen(holding rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return lazy.compactMap { screen -> (screen: NSScreen, rank: (Int, CGFloat, Int))? in
            let frame = screen.frame
            let area = frame.intersection(rect).areaMagnitude
            let centered = frame.contains(center)
            return area.significand > 0 || centered ? (screen, (area.exponent, area.significand, centered ? 1 : 0)) : nil
        }.max { lhs, rhs in lhs.rank < rhs.rank }?.screen
    }

    @MainActor public func screen(matching id: CGDirectDisplayID?, orElse fallback: NSScreen? = nil) -> NSScreen? {
        func current(_ previous: NSScreen) -> NSScreen? {
            let previousID = previous.cgDirectDisplayID
            return first { screen in screen === previous || (previousID != nil && screen.cgDirectDisplayID == previousID) }
        }
        return id.flatMap { id in first { screen in screen.cgDirectDisplayID == id } } ?? fallback.flatMap(current) ?? NSScreen.main.flatMap(current) ?? first
    }
}
