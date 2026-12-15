public import AppKit
public import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

public struct MouseButton: RawRepresentable, Codable, Hashable, Sendable {
    // --- [MASK]

    public struct Mask: OptionSet, Hashable, Sendable {
        public static let left = Self(MouseButton.left)
        public static let right = Self(MouseButton.right)
        public static let center = Self(MouseButton.center)

        public let rawValue: Int

        public init(rawValue: Int) { self.rawValue = rawValue }

        public init(_ button: MouseButton) { self.init(rawValue: button.mask) }

        public init(appKitPressedButtons: Int) { self.init(rawValue: appKitPressedButtons) }

        public func contains(_ button: MouseButton) -> Bool { contains(Self(button)) }
    }

    // --- [BUTTON]

    public static let left = Self(index: Int(CGMouseButton.left.rawValue))
    public static let right = Self(index: Int(CGMouseButton.right.rawValue))
    public static let center = Self(index: Int(CGMouseButton.center.rawValue))

    public let rawValue: Int

    public init?(rawValue: Int) {
        switch rawValue {
        case 0..<CGMouseButton.RawValue.bitWidth: self.init(index: rawValue)
        default: return nil
        }
    }

    public init?(_ button: CGMouseButton) { self.init(rawValue: Int(button.rawValue)) }

    private init(index: Int) { rawValue = index }

    public var mask: Int { 1 << rawValue }
    public var isAuxiliary: Bool { rawValue >= Self.center.rawValue }

    // --- [EVENTS]

    public enum Change: Equatable, Sendable {
        case down(MouseButton)
        case dragged(MouseButton)
        case up(MouseButton)
        case cancelled

        public var button: MouseButton? {
            switch self {
            case .down(let button), .dragged(let button), .up(let button): button
            case .cancelled: nil
            }
        }

        public init?(_ event: NSEvent) {
            switch event.type {
            case .mouseCancelled: self = .cancelled
            case .leftMouseDown: self = .down(.left)
            case .rightMouseDown: self = .down(.right)
            case .leftMouseDragged: self = .dragged(.left)
            case .rightMouseDragged: self = .dragged(.right)
            case .leftMouseUp: self = .up(.left)
            case .rightMouseUp: self = .up(.right)
            case .otherMouseDown: self.init(.otherMouseDown, buttonNumber: Int64(event.buttonNumber))
            case .otherMouseDragged: self.init(.otherMouseDragged, buttonNumber: Int64(event.buttonNumber))
            case .otherMouseUp: self.init(.otherMouseUp, buttonNumber: Int64(event.buttonNumber))
            default: return nil
            }
        }

        public init?(_ type: CGEventType, buttonNumber: Int64) {
            let auxiliary = buttonNumber >= MouseButton.center.rawValue ? MouseButton(rawValue: Int(buttonNumber)) : nil
            switch (type, auxiliary) {
            case (.leftMouseDown, _): self = .down(.left)
            case (.rightMouseDown, _): self = .down(.right)
            case (.otherMouseDown, let button?): self = .down(button)
            case (.leftMouseDragged, _): self = .dragged(.left)
            case (.rightMouseDragged, _): self = .dragged(.right)
            case (.otherMouseDragged, let button?): self = .dragged(button)
            case (.leftMouseUp, _): self = .up(.left)
            case (.rightMouseUp, _): self = .up(.right)
            case (.otherMouseUp, let button?): self = .up(button)
            default: return nil
            }
        }
    }
}
