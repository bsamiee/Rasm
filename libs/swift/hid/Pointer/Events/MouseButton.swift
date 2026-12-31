public import AppKit
public import CoreGraphics
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct MouseButton: RawRepresentable, Codable, Hashable, Sendable {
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

        private static let quartzTypes: [NSEvent.EventType: CGEventType] = [
            .leftMouseDown: .leftMouseDown, .leftMouseDragged: .leftMouseDragged, .leftMouseUp: .leftMouseUp, .rightMouseDown: .rightMouseDown, .rightMouseDragged: .rightMouseDragged,
            .rightMouseUp: .rightMouseUp, .otherMouseDown: .otherMouseDown, .otherMouseDragged: .otherMouseDragged, .otherMouseUp: .otherMouseUp
        ]

        public init?(_ event: NSEvent) {
            switch Self.quartzTypes[event.type] {
            case let type?: self.init(type, buttonNumber: Int64(event.buttonNumber))
            case nil where event.type == .mouseCancelled: self = .cancelled
            case nil: return nil
            }
        }

        public init?(_ event: CGEvent) { self.init(event.type, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber)) }

        public init?(_ type: CGEventType, buttonNumber: @autoclosure () -> Int64) {
            let auxiliary: MouseButton? =
                switch type {
                case .otherMouseDown, .otherMouseDragged, .otherMouseUp: Int(exactly: buttonNumber()).flatMap(MouseButton.init(rawValue:)).flatMap { button in button.isAuxiliary ? button : nil }
                default: nil
                }
            switch (type, auxiliary) {
            case (.leftMouseDown, _): self = .button(.left, .down)
            case (.leftMouseDragged, _): self = .button(.left, .dragged)
            case (.leftMouseUp, _): self = .button(.left, .up)
            case (.rightMouseDown, _): self = .button(.right, .down)
            case (.rightMouseDragged, _): self = .button(.right, .dragged)
            case (.rightMouseUp, _): self = .button(.right, .up)
            case (.otherMouseDown, let button?): self = .button(button, .down)
            case (.otherMouseDragged, let button?): self = .button(button, .dragged)
            case (.otherMouseUp, let button?): self = .button(button, .up)
            default: return nil
            }
        }

        public var button: MouseButton? {
            switch self {
            case .button(let button, _): button
            case .cancelled: nil
            }
        }
    }

    public static let left = Self(cgMouseButton: .left)
    public static let right = Self(cgMouseButton: .right)
    public static let center = Self(cgMouseButton: .center)

    public let cgMouseButton: CGMouseButton

    public init?(_ button: CGMouseButton) {
        switch button.rawValue {
        case 0..<32: self.init(cgMouseButton: button)
        default: return nil
        }
    }

    public init?(rawValue: Int) {
        switch UInt32(exactly: rawValue).flatMap(CGMouseButton.init(rawValue:)).flatMap(Self.init(_:)) {
        case let button?: self = button
        case nil: return nil
        }
    }

    public var rawValue: Int { Int(cgMouseButton.rawValue) }
    public var isAuxiliary: Bool { rawValue >= Self.center.rawValue }

    public var eventTypes: (down: CGEventType, dragged: CGEventType, up: CGEventType) {
        switch self {
        case .left: (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
        default: (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
        }
    }

    public var eventMask: CGEventMask {
        let (down, dragged, up) = eventTypes
        return [down, dragged, up].reduce(CGEventMask.zero) { mask, type in mask | 1 << type.rawValue }
    }
}
