public import AppKit
public import CoreGraphics
internal import Foundation
internal import MemberwiseInit
internal import Observation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class Tablet {
    enum Proximity {
        case entering(Tool)
        case exiting(Tool)
    }

    @MainActor final class ExitObservation {
        private weak var tablet: Tablet?
        private let device: Int
        private let id = UUID()

        fileprivate init(_ tablet: Tablet, device: Int, perform: @escaping @MainActor () -> Void) {
            (self.tablet, self.device) = (tablet, device)
            tablet.exits[device, default: [:]][id] = perform
        }

        isolated deinit {
            tablet?.exits[device]?[id] = nil
            tablet?.exits[device] = tablet?.exits[device].flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    @ObservationIgnored private var exits: [Int: OrderedDictionary<UUID, @MainActor () -> Void>] = [:]

    @MemberwiseInit(.public) public struct Tool: Hashable, Sendable {
        public let deviceType: NSEvent.PointingDeviceType
        public var capabilityMask: Int = 0
        public var uniqueID: UInt64? = nil
        public var pointingDeviceID: Int? = nil
        public var systemTabletID: Int? = nil

        fileprivate func matches(_ other: Self) -> Bool {
            func agree<Value: Equatable>(_ field: KeyPath<Self, Value?>) -> Bool { self[keyPath: field] == nil || other[keyPath: field] == nil || self[keyPath: field] == other[keyPath: field] }
            return (deviceType == other.deviceType || deviceType == .unknown || other.deviceType == .unknown) && agree(\.uniqueID) && agree(\.pointingDeviceID) && agree(\.systemTabletID)
        }
    }

    public static let shared = observing()
    private static var live = SharedInstance<Tablet>()

    public private(set) var tools: [Int: Tool] = [:]

    @ObservationIgnored private var monitor: EventMonitor?
    @ObservationIgnored private var resignation: NotificationCenter.ObservationToken?

    init() {}

    static func observing() -> Tablet {
        live.value {
            let tablet = Tablet()
            tablet.listen()
            return tablet
        }
    }

    func receive(_ proximity: Proximity, of device: Int) {
        let current = tools[device]
        let (next, listeners): (Tool?, OrderedDictionary<UUID, @MainActor () -> Void>?) =
            switch proximity {
            case .entering(let tool): (tool, current?.matches(tool) == false ? exits[device] : nil)
            case .exiting(let tool) where current?.matches(tool) == false: (current, nil)
            case .exiting: (nil, exits[device])
            }
        tools[device] = next
        listeners?.keys.forEach { exits[device]?[$0]?() }
    }

    func onExit(of device: Int, perform: @escaping @MainActor () -> Void) -> ExitObservation { ExitObservation(self, device: device, perform: perform) }

    private func listen() {
        monitor = EventMonitor.local(matching: .tabletProximity) { [weak self] event in
            let tool = Tool(
                deviceType: event.pointingDeviceType, capabilityMask: event.capabilityMask, uniqueID: event.uniqueID == 0 ? nil : event.uniqueID, pointingDeviceID: event.pointingDeviceID,
                systemTabletID: event.systemTabletID)
            self?.receive(event.isEnteringProximity ? .entering(tool) : .exiting(tool), of: event.deviceID)
            return event
        }
        resignation = NotificationCenter.default.addObserver(for: NSApplication.WillResignActiveMessage.self) { [weak self] _ in self?.resign() }
    }

    private func resign() {
        tools.removeAll()
        exits.values.flatMap(\.values).forEach { $0() }
    }
}

extension Contact {
    @MemberwiseInit(.public) public struct Pen: Equatable, Sendable {
        public let device: Int
        public var tool: Tablet.Tool? = nil
        public var tilt: CGPoint = .zero
        public var rotation: CGFloat = 0
        public var tangentialPressure: CGFloat = 0
        public var buttons: NSEvent.ButtonMask = []
        public var position: SIMD3<Int> = .zero

        public var altitude: CGFloat { (1 - min(1, hypot(tilt.x, tilt.y))) * .pi / 2 }

        public var azimuth: CGFloat? {
            let angle = atan2(tilt.y, tilt.x)
            return tilt == .zero ? nil : angle < 0 ? angle + 2 * .pi : angle
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Contact.Pen {
    private static let mouseEvents: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp, .otherMouseDown, .otherMouseDragged, .otherMouseUp
    ]

    @MainActor init?(_ event: NSEvent, on tablet: Tablet?) {
        switch event.type {
        case let type where type == .tabletPoint || Self.mouseEvents.contains(NSEvent.EventTypeMask(type: type)) && event.subtype == .tabletPoint:
            self.init(
                device: event.deviceID, tool: tablet?.tools[event.deviceID], tilt: event.tilt, rotation: CGFloat(event.rotation), tangentialPressure: CGFloat(event.tangentialPressure),
                buttons: event.buttonMask, position: SIMD3(event.absoluteX, event.absoluteY, event.absoluteZ))
        default: return nil
        }
    }
}
