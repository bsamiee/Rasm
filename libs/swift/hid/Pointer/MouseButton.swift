public import AppKit
public import CoreGraphics
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct MouseButton: RawRepresentable, Codable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Mask: OptionSet, Hashable, Sendable {
        public static let left = Self(MouseButton.left)
        public static let right = Self(MouseButton.right)
        public static let center = Self(MouseButton.center)

        public let rawValue: Int

        public init(_ button: MouseButton) { self.init(rawValue: 1 << button.rawValue) }

        public func contains(_ button: MouseButton) -> Bool { contains(Self(button)) }
    }

    public enum Phase: Equatable, Sendable {
        case down
        case dragged
        case up
    }

    public enum Change: Equatable, Sendable {
        case button(MouseButton, Phase)
        case cancelled

        public init?(_ event: NSEvent) {
            switch event.type {
            case .mouseCancelled: self = .cancelled
            case .otherMouseDown, .otherMouseDragged, .otherMouseUp: self.init(event, buttonNumber: event.buttonNumber)
            default: self.init(event, buttonNumber: 0)
            }
        }

        private init?(_ event: NSEvent, buttonNumber: Int) {
            switch CGEventType(rawValue: UInt32(event.type.rawValue)) {
            case let type?: self.init(type, buttonNumber: Int64(buttonNumber))
            case nil: return nil
            }
        }

        public init?(_ type: CGEventType, buttonNumber: Int64) {
            let auxiliary = Int(exactly: buttonNumber).flatMap(MouseButton.init(rawValue:)).flatMap { button in button.isAuxiliary ? button : nil }
            let (button, phase): (MouseButton?, Phase) =
                switch type {
                case .leftMouseDown: (.left, .down)
                case .leftMouseDragged: (.left, .dragged)
                case .leftMouseUp: (.left, .up)
                case .rightMouseDown: (.right, .down)
                case .rightMouseDragged: (.right, .dragged)
                case .rightMouseUp: (.right, .up)
                case .otherMouseDown: (auxiliary, .down)
                case .otherMouseDragged: (auxiliary, .dragged)
                case .otherMouseUp: (auxiliary, .up)
                default: (nil, .up)
                }
            switch button {
            case let button?: self = .button(button, phase)
            case nil: return nil
            }
        }

        public var button: MouseButton? {
            switch self {
            case .button(let button, _): button
            case .cancelled: nil
            }
        }
    }

    public static let left = Self(index: CGMouseButton.left.rawValue)
    public static let right = Self(index: CGMouseButton.right.rawValue)
    public static let center = Self(index: CGMouseButton.center.rawValue)

    public let rawValue: Int

    public init?(rawValue: Int) {
        switch rawValue {
        case 0..<CGMouseButton.RawValue.bitWidth: self.rawValue = rawValue
        default: return nil
        }
    }

    public init?(_ button: CGMouseButton) { self.init(rawValue: Int(button.rawValue)) }

    private init(index: CGMouseButton.RawValue) { rawValue = Int(index) }

    public var isAuxiliary: Bool { rawValue >= Self.center.rawValue }
}
