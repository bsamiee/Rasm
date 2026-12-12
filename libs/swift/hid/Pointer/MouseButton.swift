public import AppKit
public import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

public struct MouseButton: RawRepresentable, Hashable, Sendable {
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
        case 0..<Int.bitWidth: self.init(index: rawValue)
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

        public init?(_ event: NSEvent) {
            let change: Self? =
                switch event.type {
                case .leftMouseDown: .down(.left)
                case .rightMouseDown: .down(.right)
                case .otherMouseDown: MouseButton(rawValue: event.buttonNumber).map(Self.down)
                case .leftMouseDragged: .dragged(.left)
                case .rightMouseDragged: .dragged(.right)
                case .otherMouseDragged: MouseButton(rawValue: event.buttonNumber).map(Self.dragged)
                case .leftMouseUp: .up(.left)
                case .rightMouseUp: .up(.right)
                case .otherMouseUp: MouseButton(rawValue: event.buttonNumber).map(Self.up)
                case .mouseCancelled: Self.cancelled
                default: nil
                }
            switch change {
            case let change?: self = change
            case nil: return nil
            }
        }
    }
}
