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

        private static let types: [CGEventType: (button: MouseButton, phase: Phase)] = Dictionary(
            uniqueKeysWithValues: [MouseButton.left, .right, .center].flatMap { button in
                let types = button.eventTypes
                return [(types.down, (button, Phase.down)), (types.dragged, (button, .dragged)), (types.up, (button, .up))]
            })

        public init?(_ event: NSEvent) {
            switch (event.type, UInt32(exactly: event.type.rawValue).flatMap(CGEventType.init(rawValue:))) {
            case (.mouseCancelled, _): self = .cancelled
            case (_, let type?): self.init(type, buttonNumber: Int64(event.buttonNumber))
            default: return nil
            }
        }

        public init?(_ event: CGEvent) { self.init(event.type, buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber)) }

        public init?(_ type: CGEventType, buttonNumber: @autoclosure () -> Int64) {
            switch Self.types[type] {
            case (let button, let phase)? where !button.isAuxiliary: self = .button(button, phase)
            case (_, let phase)?:
                switch Int(exactly: buttonNumber()).flatMap(MouseButton.init(rawValue:)) {
                case let button? where button.isAuxiliary: self = .button(button, phase)
                default: return nil
                }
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

    public static let left = Self(cgMouseButton: .left)
    public static let right = Self(cgMouseButton: .right)
    public static let center = Self(cgMouseButton: .center)

    public let cgMouseButton: CGMouseButton

    public init?(_ button: CGMouseButton) {
        switch button.rawValue {
        case 0...31: self.init(cgMouseButton: button)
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
        return 1 << down.rawValue | 1 << dragged.rawValue | 1 << up.rawValue
    }
}
