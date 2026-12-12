public import AppKit
internal import Algorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Synchronization
internal import WindowLayout
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum GestureActivationRegion: Hashable, Sendable {
    case anywhere
    case titlebar(height: Double = 50)
}

extension NSHapticFeedbackManager.FeedbackPattern: @retroactive Codable {}

// --- [MODELS] --------------------------------------------------------------------------

public struct HapticActuation: Hashable, Codable, Sendable {
    public static let generic = Self(fallback: .generic)
    public static let alignment = Self()
    public static let levelChange = Self(actuationID: 6, fallback: .levelChange)

    public var actuationID: Int32 = 1
    public var flags: UInt32 = 0
    public var intensity: Float = 1
    public var duration: Float = 0.01
    public var fallback = NSHapticFeedbackManager.FeedbackPattern.alignment
}

public struct MultitouchPolicy: Equatable, Sendable {
    public static let `default` = Self()

    public var supportedFingerCounts: Set<Int> = [2, 3, 4, 5]
    public var swipeThreshold = 0.06
    public var pinchThreshold = 0.08
    public var maximumPinchRing = 32
    public var rotationThresholdRadians = 0.15
    public var haptic: HapticActuation? = .alignment
    public var builtInTrackpadOnly = false
    public var maxContactMajorAxis = 18.0
    public var edgeExclusionMargin = 0.04
    public var axisLockThreshold = 0.03
    public var requiredStabilityFrames = 1
    public var activationRegion = GestureActivationRegion.anywhere
    public var deviceRefreshInterval: Duration = .seconds(2)
}

struct MultitouchFrame: Equatable, Sendable {
    let deviceID: UInt64
    let contacts: [MultitouchContact]
    let timestamp: Duration
    var frameNumber: Int32 = 0
    var cursorDistanceFromWindowTop: Double?
}

struct MultitouchStateMachine: Sendable {
    // --- [TRACK]

    private struct Track: Sendable {
        let pathIDs: [Int32]
        let anchor: (centroid: CGPoint, span: Double, angle: Double?)
        var last: (centroid: CGPoint, timestamp: Duration)
        var frames = 1
        var pinchRing = 0
        var axis: LayoutAxis?

        static func begin(_ contacts: [MultitouchContact], at timestamp: Duration) -> Self {
            let shape = Self.shape(of: contacts)
            return Self(pathIDs: contacts.map(\.pathID), anchor: shape, last: (shape.centroid, timestamp))
        }

        private static func shape(of contacts: [MultitouchContact]) -> (centroid: CGPoint, span: Double, angle: Double?) {
            let count = Double(max(1, contacts.count))
            let sum = contacts.reduce(CGPoint.zero) { sum, contact in CGPoint(x: sum.x + contact.x, y: sum.y + contact.y) }
            let centroid = CGPoint(x: sum.x / count, y: sum.y / count)
            let span = contacts.reduce(0.0) { span, contact in span + hypot(contact.x - centroid.x, contact.y - centroid.y) } / count
            return (centroid, span, contacts.adjacentPairs().first.map { first, second in atan2(second.y - first.y, second.x - first.x) })
        }

        func advance(to contacts: [MultitouchContact], at frame: MultitouchFrame, gesture: TrackpadGestureEvent.Kind?, policy: MultitouchPolicy) -> (Phase, TrackpadGestureEvent?) {
            let shape = Self.shape(of: contacts)
            let (dx, dy) = (shape.centroid.x - anchor.centroid.x, shape.centroid.y - anchor.centroid.y)
            let displacement = hypot(dx, dy)
            let stable = frames + 1 >= max(1, policy.requiredStabilityFrames)
            let dominant: LayoutAxis = abs(dx) >= abs(dy) ? .horizontal : .vertical
            let locked: LayoutAxis? = axis ?? (stable && displacement >= max(0.005, policy.axisLockThreshold) ? dominant : nil)
            let scale = anchor.span > 1e-4 ? shape.span / anchor.span : 1
            let rotation: Double? = anchor.angle.flatMap { anchor in shape.angle.map { angle in atan2(sin(angle - anchor), cos(angle - anchor)) } }
            let pinchThreshold = max(0.01, policy.pinchThreshold)
            let direction: DisplayDirection =
                switch locked ?? dominant {
                case .horizontal: dx >= 0 ? .right : .left
                case .vertical: dy >= 0 ? .up : .down
                }
            let kind: TrackpadGestureEvent.Kind? =
                switch gesture {
                case .pinch: .pinch(scale: scale, fingerCount: contacts.count)
                case .rotation: .rotation(radians: rotation ?? 0, fingerCount: contacts.count)
                case .swipe: .swipe(direction: direction, fingerCount: contacts.count)
                case nil where !stable: nil
                case nil where abs(scale - 1) >= pinchThreshold: .pinch(scale: scale, fingerCount: contacts.count)
                case nil where abs(rotation ?? 0) >= max(0.02, policy.rotationThresholdRadians): .rotation(radians: rotation ?? 0, fingerCount: contacts.count)
                case nil where displacement >= max(0.005, policy.swipeThreshold): .swipe(direction: direction, fingerCount: contacts.count)
                case nil: nil
                }
            let bound = Double(min(max(1, policy.maximumPinchRing), Int.max / 4))
            let ring: Int =
                switch kind {
                case .pinch: Int(exactly: min(max((scale - 1) / pinchThreshold, -bound), bound).rounded(.towardZero)) ?? pinchRing
                case .rotation, .swipe, nil: pinchRing
                }
            let velocity = hypot(shape.centroid.x - last.centroid.x, shape.centroid.y - last.centroid.y) / max(1e-4, (frame.timestamp - last.timestamp) / .seconds(1))
            let event: TrackpadGestureEvent? = kind.map { kind in
                TrackpadGestureEvent(
                    deviceID: frame.deviceID, kind: kind, phase: gesture == nil ? .began : .changed, velocity: velocity, centroid: shape.centroid, timestamp: frame.timestamp,
                    pinchSteps: ring - pinchRing)
            }
            let next = Self(pathIDs: pathIDs, anchor: anchor, last: (shape.centroid, frame.timestamp), frames: frames + 1, pinchRing: ring, axis: locked)
            return (.tracking(next, gesture: kind ?? gesture), event)
        }
    }

    // --- [STATE]

    private enum Phase: Sendable {
        case idle
        case tracking(Track, gesture: TrackpadGestureEvent.Kind?)
        case lockedOut
    }

    private var phase = Phase.idle
    private var edgeContacts: Set<Int32> = []

    // --- [PROCESSING]

    mutating func process(_ frame: MultitouchFrame, policy: MultitouchPolicy) -> TrackpadGestureEvent? {
        let touching = frame.contacts.filter(\.state.isTouching)
        let margin = min(max(0, policy.edgeExclusionMargin), 0.25)
        let edges = touching.filter { contact in edgeContacts.contains(contact.pathID) || contact.state == .makeTouch && margin > 0 && min(contact.x, contact.y, 1 - contact.x, 1 - contact.y) <= margin
        }
        edgeContacts = Set(edges.map(\.pathID))
        let contacts = touching.filter { contact in !edgeContacts.contains(contact.pathID) && contact.majorAxis <= max(1, policy.maxContactMajorAxis) }.sorted { first, second in
            first.pathID < second.pathID
        }
        let accepted = !contacts.isEmpty && policy.supportedFingerCounts.contains(contacts.count)
        let activates =
            switch policy.activationRegion {
            case .anywhere: true
            case .titlebar(let height): contacts.count != 2 || frame.cursorDistanceFromWindowTop.map { distance in (0...max(0, height)).contains(distance) } ?? false
            }
        let released = touching.isEmpty ? Phase.idle : .lockedOut
        let (next, event): (Phase, TrackpadGestureEvent?) =
            switch phase {
            case .lockedOut: (released, nil)
            case .tracking(let track, let gesture) where accepted && track.pathIDs == contacts.map(\.pathID): track.advance(to: contacts, at: frame, gesture: gesture, policy: policy)
            case .tracking(let track, let gesture?): (released, TrackpadGestureEvent(deviceID: frame.deviceID, kind: gesture, phase: .ended, centroid: track.last.centroid, timestamp: frame.timestamp))
            case .idle, .tracking: (accepted && activates ? .tracking(.begin(contacts, at: frame.timestamp), gesture: nil) : .idle, nil)
            }
        phase = next
        return event
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct MultitouchClient: Sendable {
    var deviceIDs: @Sendable () -> [UInt64]? = { nil }
    var startDevice: @Sendable (UInt64, @escaping @Sendable (MultitouchFrame) -> Void) throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void = { _, _ in {} }
    var actuateHaptic: @Sendable (HapticActuation, UInt64) -> Void = { _, _ in }

    static func live(connection: ServerConnection, policy: MultitouchPolicy) -> Self {
        let cursor = CursorController(connection: connection)
        return Self(
            deviceIDs: { MultitouchDevice.deviceIDs(builtInOnly: policy.builtInTrackpadOnly) },
            startDevice: { deviceID, handler throws(DomainError<DesktopInputReason>) in
                let touched = Mutex(Set<Int32>())
                return try DomainError<DesktopInputReason>.catching(as: DesktopInputReason.windowServer) { () throws(DomainError<WindowServerReason>) in
                    try MultitouchDevice.startStream(deviceID: deviceID) { contacts, timestamp, frameNumber in
                        let distance: Double? =
                            switch policy.activationRegion {
                            case .anywhere: nil
                            case .titlebar:
                                touched.withLock { touched in
                                    let paths = Set(contacts.filter(\.state.isTouching).map(\.pathID))
                                    return exchange(&touched, with: paths) != paths && paths.count >= 2 ? cursor.cursorLocation() : nil
                                }.flatMap { point in connection.window(at: point).map { window in Double(point.y - window.bounds.minY) } }
                            }
                        handler(MultitouchFrame(deviceID: deviceID, contacts: contacts, timestamp: timestamp, frameNumber: frameNumber, cursorDistanceFromWindowTop: distance))
                    }
                }
            },
            actuateHaptic: { actuation, deviceID in
                let actuated = MultitouchDevice.actuateHaptic(
                    deviceID: deviceID, actuationID: actuation.actuationID, flags: actuation.flags, intensity: actuation.intensity, duration: actuation.duration)
                _ = (actuated ? nil : actuation.fallback).map { pattern in Task { @MainActor in NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now) } }
            })
    }
}

final class MultitouchRecognizer: Sendable {
    // --- [STATE]

    private let policy: MultitouchPolicy
    private let client: MultitouchClient
    private let broadcast: Broadcast<InputEvent>
    private let streams = Mutex<[UInt64: @Sendable () -> Void]>([:])
    private let machines = Mutex<[UInt64: MultitouchStateMachine]>([:])

    convenience init(connection: ServerConnection, policy: MultitouchPolicy = .default, broadcast: Broadcast<InputEvent> = Broadcast()) {
        self.init(client: .live(connection: connection, policy: policy), policy: policy, broadcast: broadcast)
    }

    init(client: MultitouchClient, policy: MultitouchPolicy = .default, broadcast: Broadcast<InputEvent> = Broadcast()) {
        self.policy = policy
        self.client = client
        self.broadcast = broadcast
    }

    deinit { stop() }

    // --- [LIFECYCLE]

    func start() throws(DomainError<DesktopInputReason>) {
        let devices: [UInt64] =
            switch client.deviceIDs() {
            case let devices?: devices
            case nil: throw .init(subject: "MultitouchSupport", reason: .multitouchUnavailable)
            }
        try reconcile(Set(devices)).get()
    }

    func stop() { _ = reconcile([]) }

    private func reconcile(_ devices: Set<UInt64>) -> Result<Void, DomainError<DesktopInputReason>> {
        streams.withLock { streams -> Result<Void, DomainError<DesktopInputReason>> in
            let attempts = devices.subtracting(streams.keys).sorted().map { deviceID in
                (deviceID: deviceID, attempt: Result { () throws(DomainError<DesktopInputReason>) in try client.startDevice(deviceID) { [weak self] frame in self?.process(frame) } })
            }
            streams.filter { device, _ in !devices.contains(device) }.values.forEach { stop in stop() }
            machines.withLock { machines in machines = machines.filter { device, _ in devices.contains(device) } }
            streams = streams.filter { device, _ in devices.contains(device) }.merging(attempts.compactMap { deviceID, attempt in attempt[case: \.success].map { stop in (deviceID, stop) } }) {
                _, started in started
            }
            return attempts.lazy.compactMap { started in started.attempt[case: \.failure] }.first.map { failure in .failure(failure) } ?? .success(())
        }
    }

    // --- [PROCESSING]

    @discardableResult func process(_ frame: MultitouchFrame) -> TrackpadGestureEvent? {
        let event = machines.withLock { machines in machines[frame.deviceID, default: MultitouchStateMachine()].process(frame, policy: policy) }
        _ = event.flatMap { event in event.phase == .began ? policy.haptic : nil }.map { actuation in client.actuateHaptic(actuation, frame.deviceID) }
        _ = event.map(InputEvent.trackpadGesture).map(broadcast.yield)
        return event
    }
}
