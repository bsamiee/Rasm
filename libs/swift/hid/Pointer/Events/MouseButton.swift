public import AppKit
public import CasePaths
public import CoreGraphics
public import CoreHID
public import HIDDevices
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct MouseButton: RawRepresentable, Codable, Comparable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Mask: OptionSet, Hashable, Sendable {
        public static let left = Self(MouseButton.left)
        public static let right = Self(MouseButton.right)
        public static let center = Self(MouseButton.center)

        public let rawValue: Int

        public init(_ button: MouseButton) { self.init(rawValue: button.cgMouseButton.map { 1 << $0.rawValue } ?? 0) }

        public func contains(_ button: MouseButton) -> Bool { !intersection(Self(button)).isEmpty }
    }

    public enum Phase: Equatable, Sendable {
        case down
        case dragged
        case up
    }

    @CasePathable @dynamicMemberLookup public enum Change: Equatable, Sendable {
        case button(MouseButton, Phase)
        case cancelled

        private static let types: [CGEventType: (button: MouseButton, phase: Phase)] = Dictionary(
            uniqueKeysWithValues: MouseButton.standard.flatMap { button in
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
                case let button? where button.isAuxiliary && button.cgMouseButton != nil: self = .button(button, phase)
                default: return nil
                }
            case nil where type.rawValue == NSEvent.EventType.mouseCancelled.rawValue: self = .cancelled
            case nil: return nil
            }
        }
    }

    public static let left = Self(cgMouseButton: .left)
    public static let right = Self(cgMouseButton: .right)
    public static let center = Self(cgMouseButton: .center)

    public static let standard: [Self] = [left, right, center]
    public static let quartzButtons = (0..<UInt32.bitWidth).compactMap(Self.init(rawValue:))

    public static let eventMask: CGEventMask = standard.reduce(1 << CGEventMask(NSEvent.EventType.mouseCancelled.rawValue)) { mask, button in mask | button.eventMask }

    public let rawValue: Int
    public var cgMouseButton: CGMouseButton? { rawValue < UInt32.bitWidth ? CGMouseButton(rawValue: UInt32(rawValue)) : nil }

    private init(cgMouseButton: CGMouseButton) { rawValue = Int(cgMouseButton.rawValue) }

    public init?(_ button: CGMouseButton) {
        switch Int(button.rawValue) {
        case 0..<UInt32.bitWidth: self.init(cgMouseButton: button)
        default: return nil
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
        case 0..<Int(UInt16.max): self.rawValue = rawValue
        default: return nil
        }
    }

    public init?(_ usage: HIDUsage) {
        switch usage.usage {
        case let number? where usage.page == HIDUsage.ButtonUsage.page: self.init(rawValue: Int(number) - 1)
        default: return nil
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var isAuxiliary: Bool { rawValue >= Self.center.rawValue }

    public var eventTypes: (down: CGEventType, dragged: CGEventType, up: CGEventType) {
        switch self {
        case .left: (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
        default: (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
        }
    }

    public func eventType(for phase: Phase) -> CGEventType {
        switch phase {
        case .down: eventTypes.down
        case .dragged: eventTypes.dragged
        case .up: eventTypes.up
        }
    }

    public var eventMask: CGEventMask {
        let (down, dragged, up) = eventTypes
        return 1 << down.rawValue | 1 << dragged.rawValue | 1 << up.rawValue
    }

    public static func reported(by descriptors: some Sequence<HIDConnection.Descriptor>) -> [Self] {
        let fields = descriptors.flatMap(\.fields).filter { field in field.type == .input && !field.isConstant }
        let usages = fields.flatMap { field in (0..<field.usageCount).compactMap(field.usage(at:)) }
        return Set(standard).union(usages.compactMap(Self.init(_:))).sorted()
    }
}
