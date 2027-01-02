public import CasePaths
public import CoreGraphics
public import CoreHID
public import Foundation
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum Trigger: Codable, Hashable, Sendable {
    case key(page: UInt16, usage: UInt16)
    case keyCode(UInt16)
    case anyKey
    case anyUsage(page: UInt16)
    case button(MouseButton)
    case anyButton
    case control(UInt16)
    case movement
    case wheel(ScrollAxis)
    case anyWheel
    case gesture(ContactGesture, fingers: Int)
    case axis(UInt16)
    case application(ApplicationEvent)
    case device(DeviceEvent)
    case chord([Self])
    case sequence([Self])
    case stroke([SIMD2<Double>])

    private struct Traits {
        var isKey = false
        var isUsage = false
        var isPointing = false
        var isPassive = false
        var isWheel = false
        var isStroke = false
        var reportsChanges = false
        var wildcard: Trigger?
        var members: [Trigger]?
    }

    public init(_ usage: HIDUsage) { self = usage.usage.map { .key(page: usage.page, usage: $0) } ?? .anyKey }

    private var traits: Traits {
        switch self {
        case .key: Traits(isKey: true, isUsage: true, wildcard: .anyKey)
        case .keyCode: Traits(isKey: true, wildcard: .anyKey)
        case .anyKey, .anyUsage: Traits(isKey: true, isUsage: true)
        case .button: Traits(isPointing: true, wildcard: .anyButton)
        case .anyButton: Traits(isPointing: true)
        case .movement: Traits(isPointing: true, isPassive: true, reportsChanges: true)
        case .wheel: Traits(isPointing: true, isWheel: true, reportsChanges: true, wildcard: .anyWheel)
        case .anyWheel: Traits(isPointing: true, isWheel: true, reportsChanges: true)
        case .application, .device: Traits(isPassive: true)
        case .chord(let members), .sequence(let members): Traits(members: members)
        case .control, .gesture, .axis: Traits(reportsChanges: true)
        case .stroke: Traits(isStroke: true)
        }
    }

    public var isKeyboardKey: Bool { traits.isKey }
    public var usage: HIDUsage? { self[case: \.key].map { HIDUsage(page: $0.page, usage: $0.usage) } }
    public var leaves: some Sequence<Trigger> { leafNodes(of: self, children: \.members) }
    public var controls: Set<UInt16> { Set(leaves.lazy.compactMap(Self.allCasePaths.control.extract(from:))) }

    public var isKeyboardInput: Bool {
        let own = traits
        return own.members.map { members in !members.isEmpty && leaves.allSatisfy(\.traits.isUsage) } ?? own.isUsage
    }

    var members: [Self]? { traits.members }
    var isPointing: Bool { traits.isPointing }
    var isPassive: Bool { traits.isPassive }
    var isWheel: Bool { traits.isWheel }
    var isStroke: Bool { traits.isStroke }
    var reportsChanges: Bool { traits.reportsChanges }
    var wildcard: Self? { traits.wildcard }
    var pageWildcard: Self? { self[case: \.key].map { .anyUsage(page: $0.page) } }

    func matches(_ trigger: Self) -> Bool { self == trigger || self == trigger.wildcard || self == trigger.pageWildcard }

    public func regrouped(as chord: Bool) -> Self { members.map { chord ? .chord($0) : .sequence($0) } ?? self }
}

public enum ScrollAxis: String, CaseIterable, Codable, Sendable {
    case horizontal
    case vertical
    case depth

    init(dominantIn travel: SIMD2<Double>) { self = abs(travel.x) > abs(travel.y) ? .horizontal : .vertical }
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

    public func fingerCounts(recognized counts: [Int]) -> [Int]? {
        switch self {
        case .tap, .click, .force, .rest: nil
        case .swipeLeft, .swipeRight, .swipeUp, .swipeDown, .pinchIn, .pinchOut, .clockwise, .counterclockwise: counts
        }
    }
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

public struct PhysicalEvent: Codable, Hashable, Sendable {
    public enum Edge: String, CaseIterable, Codable, Sendable {
        case down
        case up
        case change
        case pulse
        case cancel
    }

    public struct Source: Codable, Hashable, Sendable {
        public let device: UUID?
        public let trigger: Trigger
        public let instance: UInt64?
        public let press: UUID?

        public init(_ event: PhysicalEvent) { (device, trigger, instance, press) = (event.device, event.trigger, event.instance, event.press) }

        func follows(_ source: Self) -> Bool {
            switch source.trigger {
            case .axis, .wheel, .anyWheel: false
            case .key, .keyCode, .anyKey, .anyUsage, .button, .anyButton, .control, .movement, .gesture, .application, .device, .chord, .sequence, .stroke:
                device == source.device && (instance == nil || source.instance == nil || instance == source.instance)
            }
        }
    }

    public var trigger: Trigger
    public var edge: PhysicalEvent.Edge
    public var timestamp: Duration
    public var device: UUID?
    public var delta: SIMD2<Double>
    public var location: CGPoint?
    public var instance: UInt64?
    public var integerValue: Int
    public internal(set) var press: UUID?
    private var flags: UInt64

    public init(
        trigger: Trigger, edge: PhysicalEvent.Edge, timestamp: Duration, device: UUID? = nil, modifiers: CGEventFlags = [], delta: SIMD2<Double> = .zero, location: CGPoint? = nil,
        instance: UInt64? = nil, integerValue: Int = 1
    ) {
        (self.trigger, self.edge, self.timestamp, self.device) = (trigger, edge, timestamp, device)
        self.integerValue = integerValue
        (flags, self.delta, self.location, self.instance) = (modifiers.rawValue, delta, location, instance)
    }

    public var modifiers: CGEventFlags {
        get { CGEventFlags(rawValue: flags) }
        set { flags = newValue.rawValue }
    }

    var hasMotion: Bool {
        let moved = delta != .zero && delta.x.isFinite && delta.y.isFinite
        return switch trigger {
        case .movement, .wheel: moved
        case .key, .keyCode, .anyKey, .anyUsage, .button, .anyButton, .control, .anyWheel, .gesture, .axis, .application, .device, .chord, .sequence, .stroke: moved || edge == .change
        }
    }

    public var interruptsPress: Bool {
        switch (trigger, edge) {
        case (.application, _), (.device, _): false
        case (_, .down), (_, .pulse): true
        case (.wheel, .change): hasMotion
        case (_, .change), (_, .up), (_, .cancel): false
        }
    }
}
