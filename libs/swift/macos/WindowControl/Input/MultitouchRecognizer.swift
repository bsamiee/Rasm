internal import Algorithms
public import AppKit
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Synchronization
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum GestureActivationRegion: Codable, Hashable, Sendable {
    case anywhere
    case titlebar(height: Double = MultitouchPolicy.Defaults.standard.titlebarHeight)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct HapticActuation: Hashable, Codable, Sendable {
    public static let generic = Self(fallback: .generic)
    public static let alignment = Self()
    public static let levelChange = Self(actuationID: 6, fallback: .levelChange)

    public var actuationID: Int32
    public var flags: UInt32
    public var intensity: Float
    public var duration: Float
    public var fallback: NSHapticFeedbackManager.FeedbackPattern

    private enum CodingKeys: String, CodingKey {
        case actuationID
        case flags
        case intensity
        case duration
        case fallback
    }

    public init(actuationID: Int32 = 1, flags: UInt32 = 0, intensity: Float = 1, duration: Float = 0.01, fallback: NSHapticFeedbackManager.FeedbackPattern = .alignment) {
        self.actuationID = actuationID
        self.flags = flags
        self.intensity = intensity
        self.duration = duration
        self.fallback = fallback
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let container = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        actuationID = try container.decodeField(forKey: .actuationID, as: Int32.self)
        flags = try container.decodeField(forKey: .flags, as: UInt32.self)
        intensity = try container.decodeField(forKey: .intensity, as: Float.self)
        duration = try container.decodeField(forKey: .duration, as: Float.self)
        let rawFallback = try container.decodeField(forKey: .fallback, as: Int.self)
        fallback =
            switch NSHapticFeedbackManager.FeedbackPattern(rawValue: rawFallback) {
            case let pattern?: pattern
            case nil: throw DecodingError.dataCorruptedError(forKey: .fallback, in: container, debugDescription: "Unknown feedback pattern rawValue \(rawFallback)")
            }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(actuationID, forKey: .actuationID)
            try container.encode(flags, forKey: .flags)
            try container.encode(intensity, forKey: .intensity)
            try container.encode(duration, forKey: .duration)
            try container.encode(fallback.rawValue, forKey: .fallback)
        }
    }
}

public struct MultitouchPolicy: Codable, Equatable, Sendable {
    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var titlebarHeight = 50.0
        public var swipeThreshold = 0.06
        public var minimumSwipeThreshold = 0.005
        public var pinchThreshold = 0.08
        public var minimumPinchThreshold = 0.01
        public var maximumPinchRing = 32
        public var rotationThresholdRadians = 0.15
        public var minimumRotationThresholdRadians = 0.02
        public var maxContactMajorAxis = 18.0
        public var edgeExclusionMargin = 0.04
        public var maximumEdgeExclusionMargin = 0.25
        public var axisLockThreshold = 0.03
        public var minimumAxisLockThreshold = 0.005
        public var requiredStabilityFrames = 1
        public var deviceRefreshInterval = Duration.seconds(2)
        public var minimumSpanEpsilon = 1e-4
        public var minimumElapsedSeconds = 1e-4

        public init() {}
    }

    public enum Gesture: String, CaseIterable, Codable, Sendable {
        case pinch
        case rotation
        case swipe
    }

    public static let `default` = Self()

    public var supportedFingerCounts: Set<Int> = [2, 3, 4, 5]
    /// The first eligible gesture wins. An omitted order uses pinch, rotation, then swipe.
    public var recognitionOrder: [Gesture]?
    public var swipeThreshold = Defaults.standard.swipeThreshold
    public var pinchThreshold = Defaults.standard.pinchThreshold
    public var maximumPinchRing = Defaults.standard.maximumPinchRing
    public var rotationThresholdRadians = Defaults.standard.rotationThresholdRadians
    public var haptic: HapticActuation? = .alignment
    public var builtInTrackpadOnly = false
    public var maxContactMajorAxis = Defaults.standard.maxContactMajorAxis
    public var edgeExclusionMargin = Defaults.standard.edgeExclusionMargin
    public var axisLockThreshold = Defaults.standard.axisLockThreshold
    public var requiredStabilityFrames = Defaults.standard.requiredStabilityFrames
    public var activationRegion = GestureActivationRegion.anywhere
    public var deviceRefreshInterval = Defaults.standard.deviceRefreshInterval

    mutating func clamp() {
        let defaults = Defaults.standard
        supportedFingerCounts = supportedFingerCounts.filter { count in count > 0 }
        recognitionOrder = recognitionOrder.map { Array($0.uniqued()) }
        swipeThreshold = max(defaults.minimumSwipeThreshold, swipeThreshold)
        pinchThreshold = max(defaults.minimumPinchThreshold, pinchThreshold)
        maximumPinchRing = min(max(1, maximumPinchRing), Int.max / 4)
        rotationThresholdRadians = max(defaults.minimumRotationThresholdRadians, rotationThresholdRadians)
        maxContactMajorAxis = max(1, maxContactMajorAxis)
        edgeExclusionMargin = min(max(0, edgeExclusionMargin), defaults.maximumEdgeExclusionMargin)
        axisLockThreshold = max(defaults.minimumAxisLockThreshold, axisLockThreshold)
        requiredStabilityFrames = max(1, requiredStabilityFrames)
        deviceRefreshInterval = max(.zero, deviceRefreshInterval)
    }

    fileprivate func differsInRecognition(from previous: Self) -> Bool {
        var previous = previous
        previous.haptic = haptic
        previous.builtInTrackpadOnly = builtInTrackpadOnly
        previous.deviceRefreshInterval = deviceRefreshInterval
        return previous != self
    }
}

struct MultitouchFrame: Equatable, Sendable {
    let deviceID: UInt64
    let contacts: [MultitouchContact]
    let timestamp: Duration
    var frameNumber: UInt64?
    var cursorDistanceFromWindowTop: Double?
    var senderID: UInt64?
}

struct MultitouchStateMachine: Sendable {
    // --- [TRACK]

    private struct Identity: Hashable, Comparable, Sendable {
        let path: Int32
        let finger: Int32

        init(_ contact: MultitouchContact) { (path, finger) = (contact.pathID, contact.fingerID) }

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.path, lhs.finger) < (rhs.path, rhs.finger) }
    }

    private struct Track: Sendable {
        let session: TrackpadGestureEvent.Session
        let identities: [Identity]
        let anchor: (centroid: CGPoint, span: Double, angle: Double?)
        var last: (centroid: CGPoint, timestamp: Duration)
        var frames = 1
        var pinchRing = 0
        var axis: LayoutAxis?

        static func begin(_ contacts: [MultitouchContact], at frame: MultitouchFrame) -> Self {
            let shape = Self.shape(of: contacts)
            return Self(
                session: .init(id: UUID(), senderID: frame.senderID, startedAt: frame.timestamp), identities: contacts.map(Identity.init), anchor: shape, last: (shape.centroid, frame.timestamp))
        }

        private static func shape(of contacts: [MultitouchContact]) -> (centroid: CGPoint, span: Double, angle: Double?) {
            let count = Double(max(1, contacts.count))
            let sum = contacts.reduce(CGPoint.zero) { sum, contact in CGPoint(x: sum.x + contact.x, y: sum.y + contact.y) }
            let centroid = CGPoint(x: sum.x / count, y: sum.y / count)
            let span = contacts.reduce(0.0) { span, contact in span + hypot(contact.x - centroid.x, contact.y - centroid.y) } / count
            return (centroid, span, contacts.adjacentPairs().first.map { first, second in atan2(second.y - first.y, second.x - first.x) })
        }

        func advance(
            to contacts: [MultitouchContact], at frame: MultitouchFrame, gesture: TrackpadGestureEvent.Kind?, policy: MultitouchPolicy, admitting: (TrackpadGestureEvent.Kind) -> Bool
        ) -> (Phase, TrackpadGestureEvent?) {
            let defaults = MultitouchPolicy.Defaults.standard
            let shape = Self.shape(of: contacts)
            let (dx, dy) = (shape.centroid.x - anchor.centroid.x, shape.centroid.y - anchor.centroid.y)
            let displacement = hypot(dx, dy)
            let stable = frames >= policy.requiredStabilityFrames - 1
            let dominant: LayoutAxis = abs(dx) >= abs(dy) ? .horizontal : .vertical
            let locked: LayoutAxis? = axis ?? (stable && displacement >= policy.axisLockThreshold ? dominant : nil)
            let scale = anchor.span > defaults.minimumSpanEpsilon ? shape.span / anchor.span : 1
            let rotation: Double? = anchor.angle.flatMap { anchor in shape.angle.map { angle in atan2(sin(angle - anchor), cos(angle - anchor)) } }
            let pinchThreshold = policy.pinchThreshold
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
                case nil:
                    (policy.recognitionOrder ?? MultitouchPolicy.Gesture.allCases).firstNonNil { candidate in
                        let eligible: TrackpadGestureEvent.Kind? =
                            switch candidate {
                            case .pinch where abs(scale - 1) >= pinchThreshold: .pinch(scale: scale, fingerCount: contacts.count)
                            case .rotation where abs(rotation ?? 0) >= policy.rotationThresholdRadians: .rotation(radians: rotation ?? 0, fingerCount: contacts.count)
                            case .swipe where displacement >= policy.swipeThreshold: .swipe(direction: direction, fingerCount: contacts.count)
                            case .pinch, .rotation, .swipe: nil
                            }
                        return eligible.flatMap { admitting($0) ? $0 : nil }
                    }
                }
            let bound = Double(policy.maximumPinchRing)
            let ring: Int =
                switch kind {
                case .pinch: Int(exactly: min(max((scale - 1) / pinchThreshold, -bound), bound).rounded(.towardZero)) ?? pinchRing
                case .rotation, .swipe, nil: pinchRing
                }
            let velocity = hypot(shape.centroid.x - last.centroid.x, shape.centroid.y - last.centroid.y) / max(defaults.minimumElapsedSeconds, (frame.timestamp - last.timestamp) / .seconds(1))
            let event: TrackpadGestureEvent? = kind.map { kind in
                TrackpadGestureEvent(
                    deviceID: frame.deviceID, kind: kind, phase: gesture == nil ? .began : .changed, velocity: velocity, centroid: shape.centroid, timestamp: frame.timestamp,
                    pinchSteps: ring - pinchRing, session: session)
            }
            let next = Self(
                session: session, identities: identities, anchor: anchor, last: (shape.centroid, frame.timestamp), frames: stable ? policy.requiredStabilityFrames : frames + 1, pinchRing: ring,
                axis: locked)
            return (.tracking(next, gesture: kind ?? gesture), event)
        }

        func terminal(_ phase: InputTriggerPhase, deviceID: UInt64, kind: TrackpadGestureEvent.Kind, timestamp: Duration) -> TrackpadGestureEvent {
            TrackpadGestureEvent(deviceID: deviceID, kind: kind, phase: phase, centroid: last.centroid, timestamp: timestamp, session: session)
        }
    }

    // --- [STATE]

    private enum Phase: Sendable {
        case idle
        case tracking(Track, gesture: TrackpadGestureEvent.Kind?)
        case rejected([Identity])
        case lockedOut
    }

    private var phase = Phase.idle
    private var excludedContacts: Set<Identity> = []
    private var lastFrame: (timestamp: Duration, sequence: UInt64?)?

    func recognizes(_ sessionID: UUID) -> Bool {
        switch phase {
        case .tracking(let track, .some): track.session.id == sessionID
        case .idle, .tracking, .rejected, .lockedOut: false
        }
    }

    // --- [PROCESSING]

    mutating func process(_ frame: MultitouchFrame, policy: MultitouchPolicy, titlebarDistance: () -> Double?, admitting: (TrackpadGestureEvent.Kind) -> Bool) -> TrackpadGestureEvent? {
        switch lastFrame {
        case let previous? where frame.timestamp < previous.timestamp: return nil
        case (let timestamp, let sequence?)? where frame.timestamp == timestamp && frame.frameNumber.map({ $0 <= sequence }) == true: return nil
        case .some, nil: lastFrame = (frame.timestamp, frame.frameNumber)
        }
        let touching = frame.contacts.lazy.filter(\.state.isTouching)
        let margin = policy.edgeExclusionMargin
        let excluded = excludedContacts
        let (admitted, ignored) = touching.partitioned { contact in
            excluded.contains(Identity(contact)) || contact.state == .makeTouch && margin > 0 && min(contact.x, contact.y, 1 - contact.x, 1 - contact.y) <= margin
        }
        excludedContacts = Set(ignored.map(Identity.init))
        let contacts = admitted.filter { $0.x.isFinite && $0.y.isFinite && $0.majorAxis.isFinite && $0.majorAxis <= policy.maxContactMajorAxis }.sorted { first, second in
            Identity(first) < Identity(second)
        }
        let accepted = policy.supportedFingerCounts.contains(contacts.count)
        func begin() -> Phase {
            let track = Track.begin(contacts, at: frame)
            return switch (policy.activationRegion, contacts.count) {
            case (.titlebar(let height), 2):
                (frame.cursorDistanceFromWindowTop ?? titlebarDistance()).map { (0...max(0, height)).contains($0) } == true ? .tracking(track, gesture: nil) : .rejected(track.identities)
            case (.anywhere, _), (.titlebar, _): .tracking(track, gesture: nil)
            }
        }
        let released = touching.isEmpty ? Phase.idle : .lockedOut
        let identities = contacts.lazy.map(Identity.init)
        let (next, event): (Phase, TrackpadGestureEvent?) =
            switch phase {
            case .lockedOut: (released, nil)
            case .tracking(let track, let gesture) where accepted && track.identities.elementsEqual(identities):
                track.advance(to: contacts, at: frame, gesture: gesture, policy: policy, admitting: admitting)
            case .tracking(let track, let gesture?): (released, track.terminal(.ended, deviceID: frame.deviceID, kind: gesture, timestamp: frame.timestamp))
            case .rejected(let rejected) where rejected.elementsEqual(identities): (phase, nil)
            case .idle, .tracking, .rejected: (accepted ? begin() : .idle, nil)
            }
        phase = next
        return event
    }

    mutating func cancel(deviceID: UInt64) -> TrackpadGestureEvent? {
        switch phase {
        case .tracking(let track, let gesture):
            phase = .lockedOut
            return gesture.map { track.terminal(.cancelled, deviceID: deviceID, kind: $0, timestamp: track.last.timestamp) }
        case .idle, .rejected, .lockedOut: return nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct MultitouchClient: Sendable {
    var attachedDevices: @Sendable (_ builtInOnly: Bool) -> [MultitouchDevice.Attachment]? = { _ in nil }
    var startDevice: @Sendable (MultitouchDevice.Attachment, @escaping @Sendable (MultitouchFrame) -> Void) throws(WindowControlError) -> @Sendable () -> Void = { _, _ in {} }
    var actuateHaptic: @Sendable (HapticActuation, UInt64) -> Void = { _, _ in }
    var windowDistanceAtCursor: @Sendable () -> Double? = { nil }

    static func live(connection: ServerConnection) -> Self {
        Self(
            attachedDevices: { builtInOnly in MultitouchDevice.attachedDevices(builtInOnly: builtInOnly) },
            startDevice: { attachment, handler throws(WindowControlError) in
                try WindowControlError.catching(as: WindowControlError.Reason.trackpad) { () throws(TrackpadError) in
                    try MultitouchDevice.startStream(for: attachment) { contacts, timestamp, frameNumber in
                        handler(MultitouchFrame(deviceID: attachment.id, contacts: contacts, timestamp: timestamp, frameNumber: frameNumber))
                    }
                }
            },
            actuateHaptic: { actuation, deviceID in
                let actuated = MultitouchDevice.actuateHaptic(
                    deviceID: deviceID, actuationID: actuation.actuationID, flags: actuation.flags, intensity: actuation.intensity, duration: actuation.duration)
                switch actuated ? nil : actuation.fallback {
                case let pattern?: Task { @MainActor in NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now) }
                case nil: ()
                }
            }, windowDistanceAtCursor: { (CGEvent(source: nil)?.location).flatMap { point in connection.window(at: point).map { window in Double(point.y - window.bounds.minY) } } })
    }
}

final class MultitouchRecognizer: Sendable {
    // --- [DEVICES]

    private final class DeviceSession: Sendable {
        private struct Active {
            var policy: MultitouchPolicy
            var machine = MultitouchStateMachine()
        }

        private let attachment: MultitouchDevice.Attachment
        private let client: MultitouchClient
        private let broadcast: Broadcast<InputEvent>
        private let admitting: @Sendable (TrackpadGestureEvent.Kind) -> Bool
        private let observe: @Sendable (MultitouchFrame) -> Void
        private let active: Mutex<Active?>

        init(
            attachment: MultitouchDevice.Attachment, policy: MultitouchPolicy, client: MultitouchClient, broadcast: Broadcast<InputEvent>,
            admitting: @escaping @Sendable (TrackpadGestureEvent.Kind) -> Bool, observe: @escaping @Sendable (MultitouchFrame) -> Void
        ) {
            self.attachment = attachment
            self.client = client
            self.broadcast = broadcast
            self.admitting = admitting
            self.observe = observe
            self.active = Mutex(Active(policy: policy))
        }

        func update(_ policy: MultitouchPolicy?) {
            active.withLock { active in
                switch (active?.policy, policy) {
                case (let previous?, let next?) where next.differsInRecognition(from: previous):
                    switch active?.machine.cancel(deviceID: attachment.id) {
                    case let cancelled?: broadcast.yield(.trackpadGesture(cancelled))
                    case nil: ()
                    }
                    active?.policy = next
                case (_?, let next?): active?.policy = next
                case (nil, let next?): active = Active(policy: next)
                case (_, nil):
                    switch active?.machine.cancel(deviceID: attachment.id) {
                    case let cancelled?: broadcast.yield(.trackpadGesture(cancelled))
                    case nil: ()
                    }
                    active = nil
                }
            }
        }

        func recognizes(_ sessionID: UUID) -> Bool { active.withLock { $0?.machine.recognizes(sessionID) == true } }

        @discardableResult func process(_ frame: consuming MultitouchFrame) -> TrackpadGestureEvent? {
            var frame = frame
            frame.senderID = frame.senderID ?? attachment.senderID
            let (event, haptic): (TrackpadGestureEvent?, HapticActuation?) = active.withLock { active in
                let policy = frame.deviceID == attachment.id ? active?.policy : nil
                let event = policy.flatMap { policy in
                    observe(frame)
                    return active?.machine.process(frame, policy: policy, titlebarDistance: client.windowDistanceAtCursor, admitting: admitting)
                }
                switch event {
                case let emitted?: broadcast.yield(.trackpadGesture(emitted))
                case nil: ()
                }
                return (event, event?.phase == .began ? policy?.haptic : nil)
            }
            switch haptic {
            case let actuation?: client.actuateHaptic(actuation, attachment.id)
            case nil: ()
            }
            return event
        }
    }

    private struct Stream {
        let session: DeviceSession
        let close: @Sendable () -> Void
    }

    // --- [STATE]

    private struct State {
        var policy: MultitouchPolicy
        var streams: [MultitouchDevice.Attachment: Stream] = [:]
        var gestureSenders: [UInt64: UInt64] = [:]
    }

    private let client: MultitouchClient
    private let broadcast: Broadcast<InputEvent>
    private let admitting: @Sendable (TrackpadGestureEvent.Kind) -> Bool
    private let state: Mutex<State>
    private let latest = Mutex<MultitouchFrame?>(nil)

    var latestFrame: MultitouchFrame? { latest.withLock { $0 } }
    var activeDeviceCount: Int { state.withLock { $0.streams.count } }
    var senderIDs: [UInt64: UInt64] { state.withLock { state in Dictionary(uniqueKeysWithValues: state.streams.keys.compactMap { attachment in attachment.senderID.map { (attachment.id, $0) } }) } }

    func takeLatestFrame() -> MultitouchFrame? { latest.withLock { $0.take() } }

    func canClaimSystemGesture(_ gesture: TrackpadGestureEvent) -> Bool {
        switch (gesture.session, gesture.session?.senderID) {
        case (let session?, let sender?):
            state.withLock { state in
                state.gestureSenders[gesture.deviceID] == sender && state.streams.first { $0.key.id == gesture.deviceID && $0.key.senderID == sender }?.value.session.recognizes(session.id) == true
            }
        default: false
        }
    }

    convenience init(
        connection: ServerConnection, policy: MultitouchPolicy = .default, broadcast: Broadcast<InputEvent> = Broadcast(), admitting: @escaping @Sendable (TrackpadGestureEvent.Kind) -> Bool
    ) { self.init(client: .live(connection: connection), policy: policy, broadcast: broadcast, admitting: admitting) }

    init(
        client: MultitouchClient, policy: MultitouchPolicy = .default, broadcast: Broadcast<InputEvent> = Broadcast(),
        admitting: @escaping @Sendable (TrackpadGestureEvent.Kind) -> Bool = { _ in true }
    ) {
        var policy = policy
        policy.clamp()
        self.client = client
        self.broadcast = broadcast
        self.admitting = admitting
        self.state = Mutex(State(policy: policy))
    }

    deinit { stop() }

    // --- [LIFECYCLE]

    func start() throws(WindowControlError) { try refresh() }

    func configure(_ policy: MultitouchPolicy) throws(WindowControlError) {
        var policy = policy
        policy.clamp()
        try refresh(with: policy)
    }

    func stop() { state.withLock { state in retire(Set(state.streams.keys), from: &state) } }

    private func refresh(with configured: MultitouchPolicy? = nil) throws(WindowControlError) {
        try state.withLock { state throws(WindowControlError) in
            let previous = state.policy
            state.policy = configured ?? previous
            let builtInOnly = state.policy.builtInTrackpadOnly
            let available = client.attachedDevices(builtInOnly)
            let all = builtInOnly ? client.attachedDevices(false) : available
            let byDevice = Dictionary(grouping: all ?? [], by: \.id)
            let bySender = Dictionary(grouping: all ?? [], by: \.senderID)
            state.gestureSenders = Dictionary(
                uniqueKeysWithValues: bySender.compactMap { sender, devices in
                    switch (sender, devices.first) {
                    case (let sender?, let device?) where sender != 0 && devices.count == 1 && byDevice[device.id]?.count == 1: (device.id, sender)
                    default: nil
                    }
                })
            let devices: Set<MultitouchDevice.Attachment>
            switch available {
            case let current?:
                let ordered = current.sorted { lhs, rhs in (lhs.registryID == nil ? 1 : 0, lhs.registryID ?? 0) < (rhs.registryID == nil ? 1 : 0, rhs.registryID ?? 0) }
                devices = Set(ordered.uniqued(on: \.id))
            case nil where builtInOnly && !previous.builtInTrackpadOnly:
                retire(Set(state.streams.keys), from: &state)
                throw .init(.trackpad(TrackpadError(.unavailable)))
            case nil:
                state.streams.values.forEach { $0.session.update(state.policy) }
                throw .init(.trackpad(TrackpadError(.unavailable)))
            }
            retire(Set(state.streams.keys).subtracting(devices), from: &state)
            switch configured {
            case let policy? where policy != previous: state.streams.values.forEach { $0.session.update(policy) }
            case .some, nil: ()
            }
            let failures = devices.subtracting(state.streams.keys).sorted(using: KeyPathComparator(\.id)).compactMap { attachment -> WindowControlError? in
                let session = DeviceSession(attachment: attachment, policy: state.policy, client: client, broadcast: broadcast, admitting: admitting) { [weak self] frame in
                    self?.latest.withLock { $0 = frame }
                }
                do throws(WindowControlError) {
                    let close = try client.startDevice(attachment) { frame in session.process(frame) }
                    state.streams[attachment] = Stream(session: session, close: close)
                    return nil
                } catch {
                    session.update(nil)
                    return error
                }
            }
            try failures.first.map(Result<Void, WindowControlError>.failure)?.get()
        }
    }

    private func retire(_ devices: Set<MultitouchDevice.Attachment>, from state: inout State) {
        let retired = devices.sorted(using: KeyPathComparator(\.id)).compactMap { state.streams.removeValue(forKey: $0) }
        retired.forEach { $0.session.update(nil) }
        retired.forEach { $0.close() }
    }

    // --- [PROCESSING]

    @discardableResult func process(_ frame: MultitouchFrame) -> TrackpadGestureEvent? { state.withLock { $0.streams.first { $0.key.id == frame.deviceID }?.value.session }?.process(frame) }
}
