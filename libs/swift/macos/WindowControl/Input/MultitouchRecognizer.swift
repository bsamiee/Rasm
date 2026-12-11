public import Errors
internal import AppKit
internal import Concurrency
public import CoreGraphics
internal import Foundation
internal import Synchronization
internal import WindowLayout
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum TouchContactState: UInt32, Hashable, Codable, Sendable, CaseIterable {
    case notTracking = 0
    case startInRange = 1
    case hoverInRange = 2
    case makeTouch = 3
    case touching = 4
    case breakTouch = 5
    case lingerInRange = 6
    case outOfRange = 7
}

public enum GestureActivationRegion: Equatable, Hashable, Sendable {
    case anywhere
    case titlebar
}

public enum SwipeLockAxis: Equatable, Hashable, Sendable {
    case horizontal
    case vertical
}

public enum HapticFallbackPattern: Hashable, Codable, Sendable, CaseIterable {
    case generic
    case alignment
    case levelChange

    fileprivate var appKitPattern: NSHapticFeedbackManager.FeedbackPattern {
        switch self {
            case .generic: .generic
            case .alignment: .alignment
            case .levelChange: .levelChange
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct HapticActuation: Equatable, Hashable, Codable, Sendable {
    public let actuationID: Int32
    public let flags: UInt32
    public let intensity: Float
    public let duration: Float
    public let fallback: HapticFallbackPattern

    public static let generic = Self(actuationID: 1, flags: 0, intensity: 1.0, duration: 0.01, fallback: .generic)
    public static let alignment = Self(actuationID: 1, flags: 0, intensity: 1.0, duration: 0.01, fallback: .alignment)
    public static let levelChange = Self(actuationID: 6, flags: 0, intensity: 1.0, duration: 0.01, fallback: .levelChange)

    public init(
        actuationID: Int32,
        flags: UInt32 = 0,
        intensity: Float = 1.0,
        duration: Float = 0.01,
        fallback: HapticFallbackPattern = .alignment,
    ) {
        self.actuationID = actuationID
        self.flags = flags
        self.intensity = intensity
        self.duration = duration
        self.fallback = fallback
    }
}

public struct HIDKeyUsage: RawRepresentable, Equatable, Hashable, Codable, Sendable {
    public static let keyboardPage: UInt64 = 0x7_0000_0000

    public static let escape = Self(keyboardUsage: 0x29)
    public static let capsLock = Self(keyboardUsage: 0x39)
    public static let f18 = Self(keyboardUsage: 0x6D)
    public static let f19 = Self(keyboardUsage: 0x6E)
    public static let f20 = Self(keyboardUsage: 0x6F)
    public static let rightControl = Self(keyboardUsage: 0xE4)

    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(keyboardUsage: UInt32) {
        self.rawValue = Self.keyboardPage | UInt64(keyboardUsage)
    }
}

public struct TouchPoint: Equatable, Hashable, Sendable {
    public let pathID: Int32
    public let fingerID: Int32
    public let state: TouchContactState
    public let x: Double
    public let y: Double
    public let majorAxis: Double
    public let minorAxis: Double
    public let angle: Double
    public let pressure: Double

    public var point: CGPoint { CGPoint(x: x, y: y) }

    public var isTouching: Bool {
        switch state {
            case .makeTouch, .touching: true
            case .notTracking, .startInRange, .hoverInRange, .breakTouch, .lingerInRange, .outOfRange: false
        }
    }

    public init(
        pathID: Int32,
        fingerID: Int32,
        state: TouchContactState,
        x: Double,
        y: Double,
        majorAxis: Double = 0,
        minorAxis: Double = 0,
        angle: Double = 0,
        pressure: Double = 1,
    ) {
        self.pathID = pathID
        self.fingerID = fingerID
        self.state = state
        self.x = x
        self.y = y
        self.majorAxis = majorAxis
        self.minorAxis = minorAxis
        self.angle = angle
        self.pressure = pressure
    }

    fileprivate init(_ contact: MultitouchContact) {
        pathID = contact.pathID
        fingerID = contact.fingerID
        state = TouchContactState(rawValue: contact.rawState) ?? .notTracking
        x = contact.x
        y = contact.y
        majorAxis = contact.majorAxis
        minorAxis = contact.minorAxis
        angle = contact.angle
        pressure = contact.pressure
    }
}

public struct MultitouchFrame: Equatable, Sendable {
    public let deviceID: UInt64
    public let senderID: UInt64?
    public let contacts: [TouchPoint]
    public let timestamp: Double
    public let frameNumber: Int32
    public let cursorDistanceFromWindowTop: Double?

    public init(
        deviceID: UInt64,
        contacts: [TouchPoint],
        timestamp: Double,
        frameNumber: Int32 = 0,
        cursorDistanceFromWindowTop: Double? = nil,
        senderID: UInt64? = nil,
    ) {
        self.deviceID = deviceID
        self.senderID = senderID
        self.contacts = contacts
        self.timestamp = timestamp
        self.frameNumber = frameNumber
        self.cursorDistanceFromWindowTop = cursorDistanceFromWindowTop
    }
}

public struct MultitouchPolicy: Equatable, Sendable {
    public let supportedFingerCounts: Set<Int>
    public let swipeThreshold: Double
    public let pinchThreshold: Double
    public let maximumPinchRing: Int
    public let rotationThresholdRadians: Double
    public let hapticOnRecognition: Bool
    public let hapticActuation: HapticActuation
    public let builtInTrackpadOnly: Bool
    public let maxContactMajorAxis: Double
    public let edgeExclusionMargin: Double
    public let axisLockThreshold: Double
    public let requiredStabilityFrames: Int
    public let activationRegion: GestureActivationRegion
    public let titlebarHeight: Double
    public let deviceRefreshInterval: Duration

    public static let `default` = Self()

    public init(
        supportedFingerCounts: Set<Int> = [2, 3, 4, 5],
        swipeThreshold: Double = 0.06,
        pinchThreshold: Double = 0.08,
        maximumPinchRing: Int = 32,
        rotationThresholdRadians: Double = 0.15,
        hapticOnRecognition: Bool = true,
        hapticActuation: HapticActuation = .alignment,
        builtInTrackpadOnly: Bool = false,
        maxContactMajorAxis: Double = 18.0,
        edgeExclusionMargin: Double = 0.04,
        axisLockThreshold: Double = 0.03,
        requiredStabilityFrames: Int = 1,
        activationRegion: GestureActivationRegion = .anywhere,
        titlebarHeight: Double = 50,
        deviceRefreshInterval: Duration = .seconds(2),
    ) {
        self.supportedFingerCounts = supportedFingerCounts
        self.swipeThreshold = max(0.005, swipeThreshold)
        self.pinchThreshold = max(0.01, pinchThreshold)
        self.maximumPinchRing = min(max(1, maximumPinchRing), Int.max / 4)
        self.rotationThresholdRadians = max(0.02, rotationThresholdRadians)
        self.hapticOnRecognition = hapticOnRecognition
        self.hapticActuation = hapticActuation
        self.builtInTrackpadOnly = builtInTrackpadOnly
        self.maxContactMajorAxis = max(1, maxContactMajorAxis)
        self.edgeExclusionMargin = min(max(0, edgeExclusionMargin), 0.25)
        self.axisLockThreshold = max(0.005, axisLockThreshold)
        self.requiredStabilityFrames = max(1, requiredStabilityFrames)
        self.activationRegion = activationRegion
        self.titlebarHeight = max(0, titlebarHeight)
        self.deviceRefreshInterval = max(.zero, deviceRefreshInterval)
    }
}

public struct SystemGestureFilter: Equatable, Sendable {
    public static let gestureEventRawValue: UInt32 = 30
    public static let dockControlSubtypes: Set<Int64> = [110, 123, 124, 129, 132, 134]

    public let holdDuration: Duration
    private var lastGestureAt: Duration?

    public init(holdDuration: Duration = SystemGestureFilterPolicy.default.holdDuration) {
        self.holdDuration = max(.zero, holdDuration)
    }

    public mutating func recordAppGesture(at timestamp: Duration) {
        lastGestureAt = timestamp
    }

    public func shouldSuppressSystemEvent(rawType: UInt32, subtype: Int64, at timestamp: Duration) -> Bool {
        guard rawType == Self.gestureEventRawValue, Self.dockControlSubtypes.contains(subtype), let lastGestureAt else {
            return false
        }
        return timestamp >= lastGestureAt && timestamp - lastGestureAt <= holdDuration
    }
}

public struct MultitouchStateMachine: Equatable, Sendable {
    // --- [STATE]

    private struct Tracking: Equatable, Sendable {
        let pathIDs: [Int32]
        let anchorCentroid: CGPoint
        let anchorSpan: Double
        let anchorAngle: Double?
        var lastCentroid: CGPoint
        var lastTimestamp: Double
        var activeKind: TrackpadGestureEvent.Kind?
        var pinchRing = 0
        var stableFingerFrames = 1
        var lockedAxis: SwipeLockAxis?
    }

    private enum Phase: Equatable, Sendable {
        case idle
        case tracking(Tracking)
        case lockedOut
    }

    private var phase: Phase = .idle
    private var edgeExclusionByPathID: [Int32: Bool] = [:]

    // --- [PROCESSING]

    public init() {}

    public mutating func process(_ frame: MultitouchFrame, policy: MultitouchPolicy) -> [TrackpadGestureEvent] {
        guard frame.timestamp.isFinite else { return [] }
        let touching = frame.contacts.filter(\.isTouching)
        edgeExclusionByPathID = Dictionary(
            touching.map { contact in
                (
                    contact.pathID,
                    edgeExclusionByPathID[contact.pathID]
                        ?? (contact.state == .makeTouch && isEdgeContact(contact, margin: policy.edgeExclusionMargin)),
                )
            },
            uniquingKeysWith: { first, second in first || second },
        )
        let validContacts = touching.filter { contact in
            edgeExclusionByPathID[contact.pathID] != true && contact.majorAxis <= policy.maxContactMajorAxis
        }.sorted { lhs, rhs in lhs.pathID < rhs.pathID }
        let pathIDs = validContacts.map(\.pathID)
        let count = pathIDs.count
        let supported = count > 0 && policy.supportedFingerCounts.contains(count)

        switch phase {
            case .lockedOut:
                phase = touching.isEmpty ? .idle : .lockedOut
                return []
            case .tracking(let tracking) where supported && tracking.pathIDs == pathIDs:
                let (updated, emitted) = advance(tracking, contacts: validContacts, frame: frame, policy: policy)
                phase = .tracking(updated)
                return emitted
            case .tracking(let tracking) where tracking.activeKind != nil:
                phase = touching.isEmpty ? .idle : .lockedOut
                return finishActiveGesture(tracking, deviceID: frame.deviceID, timestamp: frame.timestamp)
            case .idle, .tracking:
                phase =
                    if supported, allowsActivation(fingerCount: count, frame: frame, policy: policy) {
                        .tracking(beginTracking(contacts: validContacts, timestamp: frame.timestamp))
                    } else {
                        .idle
                    }
                return []
        }
    }

    private func beginTracking(contacts: [TouchPoint], timestamp: Double) -> Tracking {
        let centroid = computeCentroid(of: contacts)
        return Tracking(
            pathIDs: contacts.map(\.pathID),
            anchorCentroid: centroid,
            anchorSpan: computeSpan(of: contacts, around: centroid),
            anchorAngle: computeAngle(of: contacts),
            lastCentroid: centroid,
            lastTimestamp: timestamp,
        )
    }

    private func advance(
        _ tracking: Tracking,
        contacts: [TouchPoint],
        frame: MultitouchFrame,
        policy: MultitouchPolicy,
    ) -> (Tracking, [TrackpadGestureEvent]) {
        let centroid = computeCentroid(of: contacts)
        let span = computeSpan(of: contacts, around: centroid)
        let angle = computeAngle(of: contacts)
        let dt = max(1e-4, frame.timestamp - tracking.lastTimestamp)
        let velocity = hypot(centroid.x - tracking.lastCentroid.x, centroid.y - tracking.lastCentroid.y) / dt
        let stableFrames = tracking.stableFingerFrames + 1
        let dx = centroid.x - tracking.anchorCentroid.x
        let dy = centroid.y - tracking.anchorCentroid.y
        let displacement = hypot(dx, dy)
        let axis: SwipeLockAxis? =
            if stableFrames >= policy.requiredStabilityFrames, tracking.lockedAxis == nil, displacement >= policy.axisLockThreshold {
                abs(dx) >= abs(dy) ? .horizontal : .vertical
            } else {
                tracking.lockedAxis
            }
        let count = contacts.count
        let anchorSpan = tracking.anchorSpan
        let anchorAngle = tracking.anchorAngle

        let scale = anchorSpan > 1e-4 ? span / anchorSpan : 1
        let rotation = anchorAngle.flatMap { anchor in angle.map { normalizedAngleDelta($0 - anchor) } }
        let direction = dominantDirection(dx: dx, dy: dy, lockedAxis: axis)
        let detectedKind: TrackpadGestureEvent.Kind? =
            switch tracking.activeKind {
                case .pinch: .pinch(scale: scale, fingerCount: count)
                case .rotation: .rotation(radians: rotation ?? 0, fingerCount: count)
                case .swipe: .swipe(direction: direction, fingerCount: count)
                case nil where stableFrames < policy.requiredStabilityFrames: nil
                case nil where abs(scale - 1) >= policy.pinchThreshold: .pinch(scale: scale, fingerCount: count)
                case nil where rotation.map({ abs($0) >= policy.rotationThresholdRadians }) == true:
                    .rotation(radians: rotation ?? 0, fingerCount: count)
                case nil where displacement >= policy.swipeThreshold: .swipe(direction: direction, fingerCount: count)
                case nil: nil
            }
        let pinchRing: Int =
            if case .pinch = detectedKind, scale.isFinite {
                Int(min(max((scale - 1) / policy.pinchThreshold, -Double(policy.maximumPinchRing)), Double(policy.maximumPinchRing)))
            } else {
                tracking.pinchRing
            }
        let phase: InputTriggerPhase = tracking.activeKind == nil ? .began : .changed
        let events =
            detectedKind.map { kind in
                [
                    TrackpadGestureEvent(
                        deviceID: frame.deviceID,
                        kind: kind,
                        phase: phase,
                        velocity: velocity,
                        centroid: centroid,
                        timestamp: .seconds(frame.timestamp),
                        pinchSteps: pinchRing - tracking.pinchRing,
                    )
                ]
            } ?? []
        return (
            Tracking(
                pathIDs: tracking.pathIDs,
                anchorCentroid: tracking.anchorCentroid,
                anchorSpan: anchorSpan,
                anchorAngle: anchorAngle,
                lastCentroid: centroid,
                lastTimestamp: frame.timestamp,
                activeKind: detectedKind ?? tracking.activeKind,
                pinchRing: pinchRing,
                stableFingerFrames: stableFrames,
                lockedAxis: axis,
            ),
            events,
        )
    }

    private func finishActiveGesture(_ tracking: Tracking, deviceID: UInt64, timestamp: Double) -> [TrackpadGestureEvent] {
        tracking.activeKind.map { kind in
            [
                TrackpadGestureEvent(
                    deviceID: deviceID,
                    kind: kind,
                    phase: .ended,
                    velocity: 0,
                    centroid: tracking.lastCentroid,
                    timestamp: .seconds(timestamp),
                )
            ]
        } ?? []
    }

    private func isEdgeContact(_ contact: TouchPoint, margin: Double) -> Bool {
        margin > 0 && (contact.x <= margin || contact.x >= (1 - margin) || contact.y <= margin || contact.y >= (1 - margin))
    }

    private func allowsActivation(fingerCount: Int, frame: MultitouchFrame, policy: MultitouchPolicy) -> Bool {
        switch policy.activationRegion {
            case .anywhere:
                true
            case .titlebar:
                fingerCount != 2 || frame.cursorDistanceFromWindowTop.map { distance in distance >= 0 && distance <= policy.titlebarHeight } ?? false
        }
    }

    private func computeCentroid(of contacts: [TouchPoint]) -> CGPoint {
        let count = Double(max(1, contacts.count))
        let sum = contacts.reduce(CGPoint.zero) { acc, contact in
            CGPoint(x: acc.x + contact.x, y: acc.y + contact.y)
        }
        return CGPoint(x: sum.x / count, y: sum.y / count)
    }

    private func computeSpan(of contacts: [TouchPoint], around centroid: CGPoint) -> Double {
        guard contacts.count >= 2 else { return 0 }
        let sum = contacts.reduce(0.0) { acc, contact in
            acc + hypot(contact.x - centroid.x, contact.y - centroid.y)
        }
        return sum / Double(contacts.count)
    }

    private func computeAngle(of contacts: [TouchPoint]) -> Double? {
        guard contacts.count >= 2 else { return nil }
        return atan2(contacts[1].y - contacts[0].y, contacts[1].x - contacts[0].x)
    }

    private func dominantDirection(dx: Double, dy: Double, lockedAxis: SwipeLockAxis?) -> DisplayDirection {
        switch lockedAxis {
            case .horizontal:
                dx >= 0 ? .right : .left
            case .vertical:
                dy >= 0 ? .up : .down
            case .none:
                if abs(dx) >= abs(dy) {
                    dx >= 0 ? .right : .left
                } else {
                    dy >= 0 ? .up : .down
                }
        }
    }

    private func normalizedAngleDelta(_ delta: Double) -> Double {
        atan2(sin(delta), cos(delta))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct MultitouchClient: Sendable {
    package var isAvailable: @Sendable () -> Bool
    package var deviceIDs: @Sendable (Bool) -> [UInt64]
    package var senderID: @Sendable (UInt64) -> UInt64?
    package var startDevice: @Sendable (UInt64, @escaping @Sendable (MultitouchFrame) -> Void) throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void
    package var actuateHaptic: @Sendable (UInt64) -> Void

    package init(
        isAvailable: @escaping @Sendable () -> Bool = { false },
        deviceIDs: @escaping @Sendable (Bool) -> [UInt64] = { _ in [] },
        senderID: @escaping @Sendable (UInt64) -> UInt64? = { _ in nil },
        startDevice:
            @escaping @Sendable (
                UInt64,
                @escaping @Sendable (MultitouchFrame) -> Void,
            ) throws(DomainError<DesktopInputReason>) -> @Sendable () -> Void = { _, _ in {} },
        actuateHaptic: @escaping @Sendable (UInt64) -> Void = { _ in },
    ) {
        self.isAvailable = isAvailable
        self.deviceIDs = deviceIDs
        self.senderID = senderID
        self.startDevice = startDevice
        self.actuateHaptic = actuateHaptic
    }

    package static func live(connection: ServerConnection, policy: MultitouchPolicy) -> Self {
        let catalog = WindowCatalog(connection: connection)
        let cursor = CursorController(connection: connection)
        return Self(
            isAvailable: {
                MultitouchDevice.isAvailable
            },
            deviceIDs: { builtInOnly in
                MultitouchDevice.deviceIDs(builtInOnly: builtInOnly)
            },
            senderID: { deviceID in
                MultitouchDevice.senderID(for: deviceID)
            },
            startDevice: { deviceID, handler throws(DomainError<DesktopInputReason>) in
                let senderID = MultitouchDevice.senderID(for: deviceID)
                let previousPaths = Mutex(Set<Int32>())
                do throws(DomainError<WindowServerReason>) {
                    return try MultitouchDevice.startStream(deviceID: deviceID) { streamDeviceID, contacts, timestamp, frameNumber in
                        let points = contacts.map(TouchPoint.init)
                        let cursorDistance: Double? = {
                            guard case .titlebar = policy.activationRegion else { return nil }
                            let paths = Set(points.filter(\.isTouching).map(\.pathID))
                            let changed = previousPaths.withLock { previous in
                                exchange(&previous, with: paths) != paths
                            }
                            guard changed, paths.count >= 2, let point = cursor.cursorLocation() else { return nil }
                            return catalog.window(at: point).map { window in Double(point.y - window.bounds.minY) }
                        }()
                        handler(
                            MultitouchFrame(
                                deviceID: streamDeviceID,
                                contacts: points,
                                timestamp: timestamp,
                                frameNumber: frameNumber,
                                cursorDistanceFromWindowTop: cursorDistance,
                                senderID: senderID,
                            )
                        )
                    }
                } catch {
                    throw DomainError<DesktopInputReason>(subject: "MTDeviceStart(\(deviceID))", reason: .deviceStartFailed(deviceID))
                }
            },
            actuateHaptic: { deviceID in
                performHapticActuation(policy.hapticActuation, on: deviceID)
            },
        )
    }
}

public struct HyperKeyPolicy: Equatable, Sendable {
    public let source: HIDKeyUsage
    public let destination: HIDKeyUsage

    public init(source: HIDKeyUsage = .capsLock, destination: HIDKeyUsage = .f18) {
        self.source = source
        self.destination = destination
    }
}

public final class HyperKeyRemapper: Sendable {
    public let source: HIDKeyUsage
    public let destination: HIDKeyUsage
    private let setMapping: @Sendable (UInt64, UInt64) -> Bool
    private let removeMapping: @Sendable (UInt64) -> Bool
    private let active = Mutex(false)

    public convenience init(source: HIDKeyUsage = .capsLock, destination: HIDKeyUsage = .f18) {
        self.init(
            setMapping: MultitouchDevice.setUserKeyMapping(source:destination:),
            removeMapping: MultitouchDevice.removeUserKeyMapping(source:),
            source: source,
            destination: destination,
        )
    }

    package init(
        setMapping: @escaping @Sendable (UInt64, UInt64) -> Bool,
        removeMapping: @escaping @Sendable (UInt64) -> Bool,
        source: HIDKeyUsage = .capsLock,
        destination: HIDKeyUsage = .f18,
    ) {
        self.source = source
        self.destination = destination
        self.setMapping = setMapping
        self.removeMapping = removeMapping
    }

    deinit {
        _ = disable()
    }

    public var isActive: Bool {
        active.withLock { $0 }
    }

    @discardableResult
    public func enable() -> Bool {
        let applied = setMapping(source.rawValue, destination.rawValue)
        if applied {
            active.withLock { $0 = true }
        }
        return applied
    }

    @discardableResult
    public func disable() -> Bool {
        let wasActive = active.withLock { current in
            let prior = current
            current = false
            return prior
        }
        guard wasActive else { return true }
        let removed = removeMapping(source.rawValue)
        if !removed {
            active.withLock { $0 = true }
        }
        return removed
    }
}

public final class MultitouchRecognizer: Sendable {
    // --- [STATE]

    private struct RecognizerState: Sendable {
        var machinesByDevice: [UInt64: MultitouchStateMachine] = [:]
        var stopHandles: [UInt64: @Sendable () -> Void] = [:]
        var senderIDsByDevice: [UInt64: UInt64] = [:]
    }

    // --- [PROPERTIES]

    public let policy: MultitouchPolicy
    public let latestFrames = LatestSampleMailbox<MultitouchFrame>()
    private let client: MultitouchClient
    private let state = Mutex(RecognizerState())
    private let lifecycle = Mutex(())
    private let broadcaster = Broadcast<InputEvent>()

    // --- [INITIALIZATION]

    public convenience init(connection: ServerConnection, policy: MultitouchPolicy = .default) {
        self.init(client: .live(connection: connection, policy: policy), policy: policy)
    }

    package init(client: MultitouchClient, policy: MultitouchPolicy = .default) {
        self.policy = policy
        self.client = client
    }

    deinit {
        stop()
    }

    // --- [LIFECYCLE]

    public func start() throws(DomainError<DesktopInputReason>) {
        try lifecycle.withLock { _ throws(DomainError<DesktopInputReason>) in
            guard client.isAvailable() else {
                throw DomainError<DesktopInputReason>(subject: "MultitouchSupport", reason: .multitouchUnavailable)
            }
            let devices = Set(client.deviceIDs(policy.builtInTrackpadOnly))
            let existing = state.withLock { current in Set(current.stopHandles.keys) }
            var started: [UInt64: @Sendable () -> Void] = [:]
            do throws(DomainError<DesktopInputReason>) {
                for deviceID in devices.subtracting(existing).sorted() {
                    started[deviceID] = try client.startDevice(deviceID) { [weak self] frame in
                        self?.process(frame)
                    }
                }
            } catch {
                started.values.forEach { stop in stop() }
                throw error
            }
            let senderIDs = Dictionary(
                uniqueKeysWithValues: devices.compactMap { deviceID in
                    client.senderID(deviceID).map { senderID in (deviceID, senderID) }
                }
            )
            let removed = state.withLock { current -> [@Sendable () -> Void] in
                let detached = existing.subtracting(devices)
                let removed = detached.compactMap { deviceID in current.stopHandles.removeValue(forKey: deviceID) }
                current.stopHandles.merge(started) { existing, _ in existing }
                current.machinesByDevice = current.machinesByDevice.filter { deviceID, _ in devices.contains(deviceID) }
                current.senderIDsByDevice = senderIDs
                return removed
            }
            removed.forEach { stop in stop() }
        }
    }

    public func stop() {
        lifecycle.withLock { _ in
            let handles = state.withLock { current -> [@Sendable () -> Void] in
                let drained = Array(current.stopHandles.values)
                current.stopHandles.removeAll()
                current.machinesByDevice.removeAll()
                current.senderIDsByDevice.removeAll()
                return drained
            }
            handles.forEach { stop in stop() }
        }
    }

    public var activeSenderIDs: [UInt64: UInt64] {
        state.withLock { current in current.senderIDsByDevice }
    }

    public func senderID(for deviceID: UInt64) -> UInt64? {
        state.withLock { current in current.senderIDsByDevice[deviceID] } ?? client.senderID(deviceID)
    }

    // --- [PROCESSING]

    @discardableResult
    public func process(_ frame: MultitouchFrame) -> [TrackpadGestureEvent] {
        latestFrames.post(frame)
        let policy = policy
        let emitted = state.withLock { current -> [TrackpadGestureEvent] in
            var machine = current.machinesByDevice[frame.deviceID] ?? MultitouchStateMachine()
            let events = machine.process(frame, policy: policy)
            current.machinesByDevice[frame.deviceID] = machine
            return events
        }
        if policy.hapticOnRecognition, emitted.contains(where: { event in event.phase == .began }) {
            client.actuateHaptic(frame.deviceID)
        }
        emitted.map(InputEvent.trackpadGesture).forEach(broadcaster.yield)
        return emitted
    }

    public func events() -> AsyncStream<InputEvent> {
        broadcaster.stream()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func performHapticActuation(_ actuation: HapticActuation, on deviceID: UInt64) {
    guard
        !MultitouchDevice.actuateHaptic(
            deviceID: deviceID,
            actuationID: actuation.actuationID,
            flags: actuation.flags,
            intensity: actuation.intensity,
            duration: actuation.duration,
        )
    else { return }
    let pattern = actuation.fallback.appKitPattern
    Task { @MainActor in
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
