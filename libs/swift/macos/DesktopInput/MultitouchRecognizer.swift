internal import AppKit
public import CoreGraphics
internal import Foundation
internal import PrivateSPI.Multitouch
internal import Synchronization
internal import WindowLayout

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
    case titlebar(height: Double = 50)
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

    fileprivate init(_ contact: MTContact) {
        pathID = contact.path_id
        fingerID = contact.finger_id
        state = TouchContactState(rawValue: contact.state) ?? .notTracking
        x = Double(contact.x)
        y = Double(contact.y)
        majorAxis = Double(contact.major_axis)
        minorAxis = Double(contact.minor_axis)
        angle = Double(contact.angle)
        pressure = Double(contact.pressure)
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
    public let rotationThresholdRadians: Double
    public let hapticOnRecognition: Bool
    public let hapticActuation: HapticActuation
    public let builtInTrackpadOnly: Bool
    public let maxContactMajorAxis: Double
    public let edgeExclusionMargin: Double
    public let axisLockThreshold: Double
    public let requiredStabilityFrames: Int
    public let activationRegion: GestureActivationRegion

    public static let `default` = Self()

    public init(
        supportedFingerCounts: Set<Int> = [2, 3, 4],
        swipeThreshold: Double = 0.06,
        pinchThreshold: Double = 0.08,
        rotationThresholdRadians: Double = 0.15,
        hapticOnRecognition: Bool = true,
        hapticActuation: HapticActuation = .alignment,
        builtInTrackpadOnly: Bool = false,
        maxContactMajorAxis: Double = 18.0,
        edgeExclusionMargin: Double = 0.04,
        axisLockThreshold: Double = 0.03,
        requiredStabilityFrames: Int = 1,
        activationRegion: GestureActivationRegion = .anywhere,
    ) {
        self.supportedFingerCounts = supportedFingerCounts
        self.swipeThreshold = max(0.005, swipeThreshold)
        self.pinchThreshold = max(0.01, pinchThreshold)
        self.rotationThresholdRadians = max(0.02, rotationThresholdRadians)
        self.hapticOnRecognition = hapticOnRecognition
        self.hapticActuation = hapticActuation
        self.builtInTrackpadOnly = builtInTrackpadOnly
        self.maxContactMajorAxis = max(1, maxContactMajorAxis)
        self.edgeExclusionMargin = min(max(0, edgeExclusionMargin), 0.25)
        self.axisLockThreshold = max(0.005, axisLockThreshold)
        self.requiredStabilityFrames = max(1, requiredStabilityFrames)
        self.activationRegion = activationRegion
    }
}

public struct SystemGestureFilter: Equatable, Sendable {
    public static let gestureEventRawValue: UInt32 = 30
    public static let dockControlSubtypes: Set<Int64> = [110, 123, 124, 129, 132, 134]

    public let holdDuration: Duration
    private var lastGestureAt: Duration?

    public init(holdDuration: Duration = .milliseconds(40)) {
        self.holdDuration = max(.zero, holdDuration)
    }

    public mutating func recordAppGesture(at timestamp: Duration) {
        lastGestureAt = timestamp
    }

    public func shouldSuppressSystemEvent(rawType: UInt32, subtype: Int64, at timestamp: Duration) -> Bool {
        guard rawType == Self.gestureEventRawValue, Self.dockControlSubtypes.contains(subtype), let lastGestureAt else {
            return false
        }
        return timestamp - lastGestureAt <= holdDuration
    }
}

public struct MultitouchStateMachine: Equatable, Sendable {
    private var anchorCentroid: CGPoint?
    private var anchorSpan: Double?
    private var anchorAngle: Double?
    private var lastCentroid: CGPoint?
    private var lastTimestamp: Double?
    private var activeKind: TrackpadGestureEvent.Kind?
    private var activeFingerCount: Int?
    private var stableFingerFrames = 0
    private var lockedAxis: SwipeLockAxis?

    public init() {}

    public mutating func process(_ frame: MultitouchFrame, policy: MultitouchPolicy) -> [TrackpadGestureEvent] {
        let validContacts = frame.contacts.filter { contact in
            contact.isTouching && !isPalmContact(contact, policy: policy)
        }
        let count = validContacts.count

        guard
            policy.supportedFingerCounts.contains(count),
            allowsActivation(fingerCount: count, frame: frame, policy: policy)
        else {
            return finishActiveGesture(deviceID: frame.deviceID)
        }

        let centroid = computeCentroid(of: validContacts)
        let span = computeSpan(of: validContacts, around: centroid)
        let angle = computeAngle(of: validContacts)

        if activeFingerCount != count || anchorCentroid == nil {
            let emitted = finishActiveGesture(deviceID: frame.deviceID)
            anchorCentroid = centroid
            anchorSpan = span
            anchorAngle = angle
            lastCentroid = centroid
            lastTimestamp = frame.timestamp
            activeFingerCount = count
            stableFingerFrames = 1
            return emitted
        }

        stableFingerFrames += 1
        let dt = max(1e-4, frame.timestamp - (lastTimestamp ?? frame.timestamp))
        let prevCentroid = lastCentroid ?? centroid
        let velocity = hypot(centroid.x - prevCentroid.x, centroid.y - prevCentroid.y) / dt
        lastCentroid = centroid
        lastTimestamp = frame.timestamp

        guard stableFingerFrames >= policy.requiredStabilityFrames, let anchorCentroid else { return [] }
        let dx = centroid.x - anchorCentroid.x
        let dy = centroid.y - anchorCentroid.y
        let displacement = hypot(dx, dy)

        if lockedAxis == nil, displacement >= policy.axisLockThreshold {
            lockedAxis = abs(dx) >= abs(dy) ? .horizontal : .vertical
        }

        let detectedKind: TrackpadGestureEvent.Kind? =
            if let anchorSpan, anchorSpan > 1e-4, abs((span / anchorSpan) - 1) >= policy.pinchThreshold {
                .pinch(scale: span / anchorSpan, fingerCount: count)
            } else if let anchorAngle, let angle, abs(normalizedAngleDelta(angle - anchorAngle)) >= policy.rotationThresholdRadians {
                .rotation(radians: normalizedAngleDelta(angle - anchorAngle), fingerCount: count)
            } else if displacement >= policy.swipeThreshold {
                .swipe(direction: dominantDirection(dx: dx, dy: dy, lockedAxis: lockedAxis), fingerCount: count)
            } else {
                activeKind
            }

        guard let detectedKind else { return [] }
        let phase: InputTriggerPhase = activeKind == nil ? .began : .changed
        activeKind = detectedKind
        return [
            TrackpadGestureEvent(
                deviceID: frame.deviceID,
                kind: detectedKind,
                phase: phase,
                velocity: velocity,
                centroid: centroid,
            )
        ]
    }

    private mutating func finishActiveGesture(deviceID: UInt64) -> [TrackpadGestureEvent] {
        defer {
            self = Self()
        }
        guard let activeKind else { return [] }
        return [
            TrackpadGestureEvent(
                deviceID: deviceID,
                kind: activeKind,
                phase: .ended,
                velocity: 0,
                centroid: lastCentroid ?? .zero,
            )
        ]
    }

    private func isPalmContact(_ contact: TouchPoint, policy: MultitouchPolicy) -> Bool {
        if contact.majorAxis > policy.maxContactMajorAxis {
            return true
        }
        let margin = policy.edgeExclusionMargin
        guard margin > 0 else { return false }
        return contact.x <= margin || contact.x >= (1 - margin) || contact.y <= margin || contact.y >= (1 - margin)
    }

    private func allowsActivation(fingerCount: Int, frame: MultitouchFrame, policy: MultitouchPolicy) -> Bool {
        switch policy.activationRegion {
            case .anywhere:
                true
            case .titlebar(let height):
                fingerCount != 2 || frame.cursorDistanceFromWindowTop.map { distance in distance >= 0 && distance <= height } ?? false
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
    package var startDevice: @Sendable (UInt64, @escaping @Sendable (MultitouchFrame) -> Void) throws(DesktopInputError) -> @Sendable () -> Void
    package var actuateHaptic: @Sendable (UInt64) -> Void

    package init(
        isAvailable: @escaping @Sendable () -> Bool = { false },
        deviceIDs: @escaping @Sendable (Bool) -> [UInt64] = { _ in [] },
        senderID: @escaping @Sendable (UInt64) -> UInt64? = { _ in nil },
        startDevice:
            @escaping @Sendable (
                UInt64,
                @escaping @Sendable (MultitouchFrame) -> Void,
            ) throws(DesktopInputError) -> @Sendable () -> Void = { _, _ in {} },
        actuateHaptic: @escaping @Sendable (UInt64) -> Void = { _ in },
    ) {
        self.isAvailable = isAvailable
        self.deviceIDs = deviceIDs
        self.senderID = senderID
        self.startDevice = startDevice
        self.actuateHaptic = actuateHaptic
    }

    package static let live = live()

    package static func live(actuation: HapticActuation = .alignment) -> Self {
        Self(
            isAvailable: {
                rasm_mt_available_check()
            },
            deviceIDs: { builtInOnly in
                guard rasm_mt_available_check() else { return [] }
                let discovered = readMultitouchDeviceIDs()
                return builtInOnly ? discovered.filter(rasm_mt_device_is_built_in_check) : discovered
            },
            senderID: { deviceID in
                readDeviceSenderID(deviceID)
            },
            startDevice: { deviceID, handler throws(DesktopInputError) in
                try LiveMultitouchRegistry.startDevice(deviceID, handler: handler)
            },
            actuateHaptic: { deviceID in
                performHapticActuation(actuation, on: deviceID)
            },
        )
    }
}

package struct UserKeyMappingClient: Sendable {
    package var setMapping: @Sendable (UInt64, UInt64) -> Bool
    package var removeMapping: @Sendable (UInt64) -> Bool

    package init(
        setMapping: @escaping @Sendable (UInt64, UInt64) -> Bool = { _, _ in false },
        removeMapping: @escaping @Sendable (UInt64) -> Bool = { _ in false },
    ) {
        self.setMapping = setMapping
        self.removeMapping = removeMapping
    }

    package static let live = Self(
        setMapping: { source, destination in
            rasm_mt_user_key_mapping_set(source, destination)
        },
        removeMapping: { source in
            rasm_mt_user_key_mapping_remove(source)
        },
    )
}

public final class HyperKeyRemapper: Sendable {
    public let source: HIDKeyUsage
    public let destination: HIDKeyUsage
    private let client: UserKeyMappingClient
    private let active = Mutex(false)

    public convenience init(source: HIDKeyUsage = .capsLock, destination: HIDKeyUsage = .f18) {
        self.init(client: .live, source: source, destination: destination)
    }

    package init(client: UserKeyMappingClient, source: HIDKeyUsage = .capsLock, destination: HIDKeyUsage = .f18) {
        self.source = source
        self.destination = destination
        self.client = client
    }

    deinit {
        _ = disable()
    }

    public var isActive: Bool {
        active.withLock { $0 }
    }

    @discardableResult
    public func enable() -> Bool {
        let applied = client.setMapping(source.rawValue, destination.rawValue)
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
        let removed = client.removeMapping(source.rawValue)
        if !removed {
            active.withLock { $0 = true }
        }
        return removed
    }
}

private enum LiveMultitouchRegistry {
    private struct Registration: Sendable {
        let deviceID: UInt64
        let senderID: UInt64?
        let handler: @Sendable (MultitouchFrame) -> Void
    }

    private struct RegistryState: Sendable {
        var nextToken: UInt = 1
        var registrations: [UInt: Registration] = [:]
    }

    private final class StreamBox: Sendable {
        private let slot: Mutex<MTStream?>

        init(_ stream: consuming MTStream) {
            self.slot = Mutex(stream)
        }

        func stop() {
            slot.withLock { current in
                current = nil
            }
        }
    }

    private static let state = Mutex(RegistryState())

    static func startDevice(
        _ deviceID: UInt64,
        handler: @escaping @Sendable (MultitouchFrame) -> Void,
    ) throws(DesktopInputError) -> @Sendable () -> Void {
        let senderID = readDeviceSenderID(deviceID)
        let token = state.withLock { current in
            let assigned = current.nextToken
            current.nextToken &+= 1
            current.registrations[assigned] = Registration(deviceID: deviceID, senderID: senderID, handler: handler)
            return assigned
        }
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        var stream = MTStream(handle: 0)
        guard unsafe rasm_mt_stream_create(deviceID, multitouchFrameTrampoline, context, &stream) else {
            _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
            throw DesktopInputError(subject: "MTDeviceStart(\(deviceID))", reason: .deviceStartFailed(deviceID))
        }
        let box = StreamBox(stream)
        return { @Sendable in
            box.stop()
            _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
        }
    }

    @unsafe
    static func dispatch(
        deviceID: UInt64,
        contacts: UnsafePointer<MTContact>?,
        count: Int,
        timestamp: Double,
        frameNumber: Int32,
        context: UnsafeMutableRawPointer?,
    ) {
        guard let context = unsafe context else { return }
        let token = UInt(bitPattern: context)
        let registration = state.withLock { current in current.registrations[token] }
        guard let registration else { return }
        let points: [TouchPoint] =
            if let contacts = unsafe contacts, count > 0 {
                unsafe UnsafeBufferPointer(start: contacts, count: count).map(TouchPoint.init)
            } else {
                []
            }
        registration.handler(
            MultitouchFrame(
                deviceID: deviceID,
                contacts: points,
                timestamp: timestamp,
                frameNumber: frameNumber,
                senderID: registration.senderID,
            )
        )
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
    private let broadcaster = InputEventBroadcaster()

    // --- [INITIALIZATION]

    public convenience init(policy: MultitouchPolicy = .default) {
        self.init(client: .live(actuation: policy.hapticActuation), policy: policy)
    }

    package init(client: MultitouchClient, policy: MultitouchPolicy = .default) {
        self.policy = policy
        self.client = client
    }

    deinit {
        stop()
    }

    // --- [LIFECYCLE]

    public func start() throws(DesktopInputError) {
        guard client.isAvailable() else {
            throw DesktopInputError(subject: "MultitouchSupport", reason: .multitouchUnavailable)
        }
        let devices = client.deviceIDs(policy.builtInTrackpadOnly)
        var started: [UInt64: @Sendable () -> Void] = [:]
        var resolvedSenders: [UInt64: UInt64] = [:]
        do throws(DesktopInputError) {
            for deviceID in devices {
                let stopHandle = try client.startDevice(deviceID) { [weak self] frame in
                    self?.process(frame)
                }
                started[deviceID] = stopHandle
                if let sender = client.senderID(deviceID) {
                    resolvedSenders[deviceID] = sender
                }
            }
        } catch {
            for handle in started.values {
                handle()
            }
            throw error
        }
        let priorHandles = state.withLock { current -> [@Sendable () -> Void] in
            let prior = Array(current.stopHandles.values)
            current.stopHandles = started
            current.senderIDsByDevice = resolvedSenders
            return prior
        }
        for prior in priorHandles {
            prior()
        }
    }

    public func stop() {
        let handles = state.withLock { current -> [@Sendable () -> Void] in
            let drained = Array(current.stopHandles.values)
            current.stopHandles.removeAll()
            current.machinesByDevice.removeAll()
            current.senderIDsByDevice.removeAll()
            return drained
        }
        for handle in handles {
            handle()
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
        broadcaster.yield(emitted.map(InputEvent.trackpadGesture))
        return emitted
    }

    public func events() -> AsyncStream<InputEvent> {
        broadcaster.events()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readMultitouchDeviceIDs() -> [UInt64] {
    var storage = [UInt64](repeating: 0, count: 16)
    var span: MutableSpan<UInt64>? = storage.mutableSpan
    var total = rasm_mt_device_ids_read(&span)
    _ = consume span
    if total > storage.count {
        storage = [UInt64](repeating: 0, count: total)
        var resized: MutableSpan<UInt64>? = storage.mutableSpan
        total = rasm_mt_device_ids_read(&resized)
        _ = consume resized
    }
    return storage.prefix(min(total, storage.count)).filter { id in id != 0 }
}

private func readDeviceSenderID(_ deviceID: UInt64) -> UInt64? {
    var senderID: UInt64 = 0
    return unsafe rasm_mt_device_sender_id_get(deviceID, &senderID) ? senderID : nil
}

private func performHapticActuation(_ actuation: HapticActuation, on deviceID: UInt64) {
    guard !rasm_mt_actuator_actuate(deviceID, actuation.actuationID, actuation.flags, actuation.intensity, actuation.duration) else {
        return
    }
    let pattern = actuation.fallback.appKitPattern
    Task { @MainActor in
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}

private let multitouchFrameTrampoline: @Sendable @convention(c) (UInt64, UnsafePointer<MTContact>?, Int, Double, Int32, UnsafeMutableRawPointer?) -> Void = {
    deviceID,
    contacts,
    count,
    timestamp,
    frameNumber,
    context in
    unsafe LiveMultitouchRegistry.dispatch(
        deviceID: deviceID,
        contacts: contacts,
        count: count,
        timestamp: timestamp,
        frameNumber: frameNumber,
        context: context,
    )
}
