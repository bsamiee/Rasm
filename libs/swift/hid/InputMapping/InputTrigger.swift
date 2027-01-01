public import CasePaths
public import CoreGraphics
public import CoreHID
public import Foundation
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum InputTrigger: Codable, Hashable, Sendable {
    case key(page: UInt16, usage: UInt16)
    case keyCode(UInt16)
    case anyKey
    case button(MouseButton)
    case anyButton
    case control(UInt16)
    case movement
    case wheel(InputAxis)
    case gesture(ContactGesture, fingers: Int)
    case axis(UInt16)
    case application(ApplicationEvent)
    case device(DeviceEvent)
    case chord([Self])
    case sequence([Self])
    case stroke([SIMD2<Double>])

    public init(_ usage: HIDUsage) { self = usage.usage.map { .key(page: usage.page, usage: $0) } ?? .anyKey }

    public var usage: HIDUsage? {
        switch self {
        case .key(let page, let usage): HIDUsage(page: page, usage: usage)
        default: nil
        }
    }

    var members: [Self]? {
        switch self {
        case .chord(let members), .sequence(let members): members
        default: nil
        }
    }

    public var leaves: some Sequence<InputTrigger> { leafNodes(of: self, children: \.members) }

    public var controls: Set<UInt16> { Set(leaves.lazy.compactMap(Self.allCasePaths.control.extract(from:))) }

    var wildcard: Self? {
        switch self {
        case .key, .keyCode: .anyKey
        case .button: .anyButton
        default: nil
        }
    }

    var directionThreshold: Double? {
        switch self {
        case .wheel: 1
        default: nil
        }
    }

    func matches(_ trigger: Self) -> Bool { self == trigger || self == trigger.wildcard }
}

public enum InputAxis: String, CaseIterable, Codable, Sendable {
    case horizontal
    case vertical
    case thumb
}

public enum ContactGesture: String, CaseIterable, Codable, Sendable {
    case tap
    case click
    case force
    case rest
    case swipeLeft
    case swipeRight
    case swipeUp
    case swipeDown
    case pinchIn
    case pinchOut
    case clockwise
    case counterclockwise
}

public enum ApplicationEvent: String, CaseIterable, Codable, Sendable {
    case opened
    case closed
    case frontmost
}

public enum DeviceEvent: String, CaseIterable, Codable, Sendable {
    case connected
    case disconnected
    case nearby
    case worn
    case removed
    case lowBattery
    case hostChanged
    case modeChanged
}

public enum InputEdge: String, CaseIterable, Codable, Sendable {
    case down
    case up
    case change
    case pulse
    case cancel
}

public struct NormalizedInput: Codable, Hashable, Sendable {
    public var trigger: InputTrigger
    public var edge: InputEdge
    public var timestamp: Duration
    public var device: UUID?
    public var delta: SIMD2<Double>
    public var location: CGPoint?
    public var instance: UInt64?
    private var flags: UInt64

    public init(
        trigger: InputTrigger, edge: InputEdge, timestamp: Duration, device: UUID? = nil, modifiers: CGEventFlags = [], delta: SIMD2<Double> = .zero, location: CGPoint? = nil, instance: UInt64? = nil
    ) {
        (self.trigger, self.edge, self.timestamp, self.device) = (trigger, edge, timestamp, device)
        (flags, self.delta, self.location, self.instance) = (modifiers.rawValue, delta, location, instance)
    }

    public var modifiers: CGEventFlags {
        get { CGEventFlags(rawValue: flags) }
        set { flags = newValue.rawValue }
    }

    var hasMotion: Bool {
        switch trigger {
        case .movement, .wheel: delta != .zero && delta.x.isFinite && delta.y.isFinite
        default: edge == .change || delta != .zero && delta.x.isFinite && delta.y.isFinite
        }
    }

    public var interruptsPress: Bool {
        switch (trigger, edge) {
        case (.application, _), (.device, _): false
        case (_, .down), (_, .pulse): true
        case (.wheel, .change): hasMotion
        default: false
        }
    }
}

public struct InputSource: Codable, Hashable, Sendable {
    public let device: UUID?
    public let trigger: InputTrigger
    public let instance: UInt64?

    public init(_ event: NormalizedInput) { (device, trigger, instance) = (event.device, event.trigger, event.instance) }

    func follows(_ source: Self) -> Bool {
        switch source.trigger {
        case .axis, .wheel: false
        default: device == source.device && (instance == nil || source.instance == nil || instance == source.instance)
        }
    }
}
