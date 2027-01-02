internal import Algorithms
private import CasePaths
public import CoreGraphics
public import Encoding
private import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct TouchRecognizer: Sendable {
    public enum Gesture: String, CaseIterable, Codable, Sendable {
        case pinch
        case rotation
        case swipe

        fileprivate var threshold: WritableKeyPath<Configuration, Double> {
            switch self {
            case .pinch: \.pinchThreshold
            case .rotation: \.rotationThresholdRadians
            case .swipe: \.swipeThreshold
            }
        }
    }

    @MemberwiseInit(.public) public struct Margins: Codable, Hashable, Sendable {
        public var left: Double = 0
        public var right: Double = 0
        public var top: Double = 0
        public var bottom: Double = 0

        public init(every margin: Double) { self.init(left: margin, right: margin, top: margin, bottom: margin) }

        package func map(_ transform: (Double) -> Double) -> Self { Self(left: transform(left), right: transform(right), top: transform(top), bottom: transform(bottom)) }

        fileprivate var isUsable: Bool { [left, right, top, bottom].allSatisfy { margin in margin.isFinite && margin >= 0 } }

        fileprivate func excludes(_ point: CGPoint) -> Bool {
            let (x, y) = (Double(point.x), Double(point.y))
            func inside(_ margin: Double, _ distance: Double) -> Bool { margin > 0 && distance <= margin }
            return inside(left, x) || inside(right, 1 - x) || inside(bottom, y) || inside(top, 1 - y)
        }
    }

    @DefaultedCodable public struct Configuration: Equatable, Sendable {
        public var supportedFingerCounts: Set<Int> = [2, 3, 4, 5]
        public var recognitionOrder: [Gesture] = Gesture.allCases
        public var swipeThreshold: Double = 0.06
        public var pinchThreshold: Double = 0.08
        public var rotationThresholdRadians: Double = 0.15
        public var maxContactMajorAxis: Double = 18
        public var edgeMargins = Margins(every: 0.04)
        public var axisLockThreshold: Double = 0.03
        public var requiredStabilityFrames: Int = 1
        public var minimumSpanEpsilon: Double = 0.0001
        @Seconds public var minimumElapsed: Duration = .microseconds(100)

        public init() {}

        package var normalized: Self {
            func magnitude(_ value: Double) -> Double { value.isFinite && value > 0 ? value : 0 }
            var result = self
            let limits = [maxContactMajorAxis, axisLockThreshold, minimumSpanEpsilon]
            let enabled = minimumElapsed > .zero && edgeMargins.isUsable && limits.allSatisfy { $0.isFinite && $0 >= 0 }
            result.supportedFingerCounts = enabled ? supportedFingerCounts.filter { $0 > 0 } : []
            result.requiredStabilityFrames = max(1, requiredStabilityFrames)
            result.minimumElapsed = max(.zero, minimumElapsed)
            result.maxContactMajorAxis = magnitude(maxContactMajorAxis)
            result.edgeMargins = edgeMargins.map(magnitude)
            result.axisLockThreshold = magnitude(axisLockThreshold)
            result.minimumSpanEpsilon = magnitude(minimumSpanEpsilon)
            Gesture.allCases.forEach { gesture in result[keyPath: gesture.threshold] = magnitude(self[keyPath: gesture.threshold]) }
            result.recognitionOrder = recognitionOrder.uniqued().filter { result[keyPath: $0.threshold] > 0 }
            return result
        }
    }

    public enum Axis: Hashable, Sendable {
        case horizontal
        case vertical
    }

    public enum Direction: String, CaseIterable, Codable, Sendable {
        case left
        case right
        case up
        case down
        case inward
        case outward
        case clockwise
        case counterclockwise
    }

    public enum Transition: Hashable, Sendable {
        case began
        case changed
        case ended(End)
        case cancelled(Cancellation)

        public var phase: GesturePhase {
            switch self {
            case .began: .began
            case .changed: .changed
            case .ended: .ended
            case .cancelled: .cancelled
            }
        }
    }

    public enum End: Hashable, Sendable {
        case lifted
        case contactCountChanged(to: Int)
    }

    public enum Cancellation: Hashable, Sendable {
        case contactReplaced
        case selectionChanged
        case gap
        case policyChanged
        case deviceRemoved
        case interrupted
    }

    public struct Velocity: Hashable, Sendable {
        public let vector: CGVector
        public let measuredAt: Duration
    }

    public struct Event: Hashable, Sendable {
        public let deviceID: MultitouchDevice.ID
        public fileprivate(set) var number: UInt64
        public let startedAt: Duration
        public fileprivate(set) var timestamp: Duration
        public let fingerCount: Int
        public let gesture: Gesture
        public fileprivate(set) var transition: Transition
        public let centroid: CGPoint
        public let translation: CGVector
        public let axis: Axis
        public let scale: Double
        public let rotation: Double?
        public fileprivate(set) var velocity: Velocity?

        public var phase: GesturePhase { transition.phase }

        public var displacement: SIMD2<Double> {
            switch gesture {
            case .swipe: SIMD2(translation.dx, translation.dy)
            case .pinch: SIMD2(scale - 1, 0)
            case .rotation: SIMD2(rotation ?? 0, 0)
            }
        }

        public var direction: Direction {
            switch (gesture, axis) {
            case (.pinch, _): scale < 1 ? .inward : .outward
            case (.rotation, _): (rotation ?? 0) < 0 ? .clockwise : .counterclockwise
            case (.swipe, .horizontal): translation.dx < 0 ? .left : .right
            case (.swipe, .vertical): translation.dy < 0 ? .down : .up
            }
        }
        public var releaseVelocity: Velocity? { transition == .ended(.lifted) ? velocity : nil }

        fileprivate func ending(_ transition: Transition, at frame: MultitouchDevice.Frame? = nil) -> Self {
            var event = self
            event.transition = transition
            (event.number, event.timestamp) = frame.map { frame in (frame.number, frame.timestamp) } ?? (number, timestamp)
            event.velocity = event.releaseVelocity
            return event
        }
    }

    private struct Finger: Sendable {
        let state: MultitouchContact.State
        let first: MultitouchContact
        let observedAt: Duration?
        let maximumDrift: Double
        let peakForce: Double?
        let isExcluded: Bool
        let isSelected: Bool
        let wasSelected: Bool?

        init(_ contact: MultitouchContact, at time: Duration?, after previous: Self?, configuration: Configuration) {
            state = contact.state
            switch previous {
            case let prior? where state.continues(prior.state):
                (first, observedAt, isExcluded, wasSelected) = (prior.first, prior.observedAt, prior.isExcluded, prior.isSelected)
                maximumDrift = max(prior.maximumDrift, hypot(contact.position.x - first.position.x, contact.position.y - first.position.y))
                peakForce = contact.force.map { max(prior.peakForce ?? $0, $0) } ?? prior.peakForce
            default:
                (first, observedAt, maximumDrift, peakForce, wasSelected) = (contact, time, 0, contact.force, nil)
                isExcluded = state == .makeTouch && configuration.edgeMargins.excludes(contact.position)
            }
            let eligible = wasSelected ?? true
            isSelected = !isExcluded && (contact.majorAxis.map { $0 <= configuration.maxContactMajorAxis } ?? eligible)
        }
    }

    @CasePathable @dynamicMemberLookup fileprivate enum Phase: Sendable {
        case idle
        case pending
        case active(Event)
        case lockedOut

        var isTracking: Bool {
            switch self {
            case .pending, .active: true
            case .idle, .lockedOut: false
            }
        }

        func restarting(when allowed: @autoclosure () -> Bool) -> Self {
            switch self {
            case .lockedOut, .active: .lockedOut
            case .idle, .pending: allowed() ? .pending : .idle
            }
        }

        func advancing(with event: Event?) -> Self { event.map { next in next.phase.isTerminal ? .lockedOut : .active(next) } ?? self }
    }

    private struct Track: Sendable {
        let anchor: (centroid: CGPoint, span: Double)
        let offsets: [SIMD2<Double>]
        let startedAt: Duration
        var last: (centroid: CGPoint, timestamp: Duration)
        var remainingFrames: Int
        var axis: Axis?

        init(_ contacts: [MultitouchContact], at time: Duration, stabilityFrames: Int) {
            remainingFrames = stabilityFrames - 1
            anchor = contacts.shape
            offsets = contacts.offsets(from: anchor.centroid)
            startedAt = time
            last = (anchor.centroid, time)
        }

        func advance(
            _ contacts: [MultitouchContact], at frame: MultitouchDevice.Frame, configuration: Configuration, physical: Phase, admission: Phase, admitting: (Event) -> Bool
        ) -> (track: Self, observed: Event?, admitted: Event?)? {
            var next = self
            let shape = contacts.shape
            next.last = (shape.centroid, frame.timestamp)
            let translation = CGVector(dx: shape.centroid.x - anchor.centroid.x, dy: shape.centroid.y - anchor.centroid.y)
            let distance: Double = hypot(translation.dx, translation.dy)
            let scale = anchor.span > configuration.minimumSpanEpsilon ? shape.span / anchor.span : 1
            let rotation = contacts.offsets(from: shape.centroid).rotation(since: offsets)
            let dominant: Axis = abs(translation.dx) >= abs(translation.dy) ? .horizontal : .vertical
            next.axis = axis ?? (distance >= configuration.axisLockThreshold ? dominant : nil)
            let direction = next.axis ?? dominant
            lazy var velocity: Velocity? = {
                switch frame.timestamp - last.timestamp {
                case let elapsed where elapsed >= configuration.minimumElapsed:
                    let seconds = elapsed / .seconds(1)
                    let vector = CGVector(dx: (shape.centroid.x - last.centroid.x) / seconds, dy: (shape.centroid.y - last.centroid.y) / seconds)
                    return vector.dx.isFinite && vector.dy.isFinite ? Velocity(vector: vector, measuredAt: frame.timestamp) : nil
                default: return nil
                }
            }()
            func event(_ gesture: Gesture, _ transition: Transition) -> Event {
                Event(
                    deviceID: frame.deviceID, number: frame.number, startedAt: startedAt, timestamp: frame.timestamp, fingerCount: contacts.count, gesture: gesture, transition: transition,
                    centroid: shape.centroid, translation: translation, axis: direction, scale: scale, rotation: rotation, velocity: velocity)
            }
            func qualifies(_ gesture: Gesture) -> Bool {
                switch gesture {
                case .pinch: abs(scale - 1) >= configuration.pinchThreshold
                case .rotation: abs(rotation ?? 0) >= configuration.rotationThresholdRadians
                case .swipe: distance >= configuration.swipeThreshold
                }
            }
            func advance(_ phase: Phase, beginning: () -> Event? = { nil }) -> Event? {
                switch phase {
                case .idle, .lockedOut: nil
                case .pending: beginning()
                case .active(let current) where current.gesture == .rotation && rotation == nil: current.ending(.cancelled(.selectionChanged), at: frame)
                case .active(let current): event(current.gesture, .changed)
                }
            }
            switch (physical, admission) {
            case _ where !distance.isFinite || !shape.span.isFinite || !scale.isFinite: return nil
            case (.active(let observed), .active(let admitted)) where observed.gesture == admitted.gesture:
                let transition = advance(physical)
                return (next, transition, transition)
            case (.pending, _), (_, .pending):
                var candidates = configuration.recognitionOrder.lazy.filter(qualifies).map { event($0, .began) }.makeIterator()
                let first = candidates.next()
                let observed = advance(physical) { first }
                let admitted = advance(admission) { first.flatMap { admitting($0) ? $0 : IteratorSequence(candidates).first(where: admitting) } }
                return (next, observed, admitted)
            default: return (next, advance(physical), advance(admission))
            }
        }
    }

    public let deviceID: MultitouchDevice.ID
    public private(set) var configuration: Configuration
    public private(set) var contacts: [MultitouchContact] = []
    public private(set) var observedEvent: Event?
    package private(set) var lastFrame: (timestamp: Duration, number: UInt64)?
    package private(set) var hasLostSelection = false
    private var fingers: [Finger] = []
    private var track: Track?
    private var physical = Phase.idle
    private var admission = Phase.idle

    public init(deviceID: MultitouchDevice.ID, configuration: Configuration) {
        self.deviceID = deviceID
        self.configuration = configuration.normalized
    }

    package var isTracking: Bool { admission.isTracking }
    public var maximumDrift: Double? {
        let selected = fingers.lazy.filter(\.isSelected)
        return selected.allSatisfy { $0.observedAt != nil } ? selected.map(\.maximumDrift).max() : nil
    }

    private func finger(_ identity: MultitouchContact.Identity) -> Finger? {
        let index = fingers.partitioningIndex { $0.first.identity >= identity }
        return index < fingers.count && fingers[index].first.identity == identity ? fingers[index] : nil
    }

    // --- [TRACKING]

    public func motion(of identity: MultitouchContact.Identity) -> (first: MultitouchContact, observedAt: Duration, maximumDrift: Double, peakForce: Double?, duration: Duration)? {
        switch (finger(identity), lastFrame) {
        case (let finger?, let frame?) where finger.isSelected: finger.observedAt.map { (finger.first, $0, finger.maximumDrift, finger.peakForce, frame.timestamp - $0) }
        default: nil
        }
    }

    public var isResting: Bool { maximumDrift.map { $0 <= configuration.axisLockThreshold } == true }

    public mutating func process(_ frame: MultitouchDevice.Frame, allowsStart: ([MultitouchContact]) -> Bool = { _ in true }, admitting: (Event) -> Bool = { _ in true }) -> Event? {
        observedEvent = nil
        let order = (frame.timestamp, frame.number)
        switch lastFrame {
        case _ where frame.deviceID != deviceID || frame.timestamp < .zero: return nil
        case let previous? where order <= previous: return nil
        default: lastFrame = order
        }
        let origin = hasLostSelection ? nil : frame.timestamp
        hasLostSelection = false
        let previousCount = contacts.count
        switch frame.orderedTouches {
        case nil: return loseSelection(at: frame)
        case let touching? where touching.isEmpty:
            let terminal = finish(.ended(.lifted), at: frame)
            (fingers, contacts, track, physical, admission) = ([], [], nil, .idle, .idle)
            return terminal
        case let touching?:
            fingers = touching.indexed().map { index, contact in
                let previous = index < fingers.count && fingers[index].first.identity == contact.identity ? fingers[index] : finger(contact.identity)
                return Finger(contact, at: origin, after: previous, configuration: configuration)
            }
            switch fingers.first(where: { !$0.isSelected || !$0.maximumDrift.isFinite }) {
            case nil: contacts = touching
            case .some where fingers.contains(where: { !$0.maximumDrift.isFinite }): return loseSelection(at: frame)
            case .some: contacts = zip(touching, fingers).compactMap { contact, finger in finger.isSelected ? contact : nil }
            }
        }
        return advance(frame, since: previousCount, allowsStart: allowsStart, admitting: admitting)
    }

    private mutating func advance(_ frame: MultitouchDevice.Frame, since previousCount: Int, allowsStart: ([MultitouchContact]) -> Bool, admitting: (Event) -> Bool) -> Event? {
        switch (change(from: previousCount), track) {
        case (let change?, _):
            let supported = !configuration.recognitionOrder.isEmpty && configuration.supportedFingerCounts.contains(contacts.count)
            let observing = physical.restarting(when: supported)
            let routing = admission.restarting(when: supported && allowsStart(contacts))
            let next = observing.isTracking || routing.isTracking ? Track(contacts, at: frame.timestamp, stabilityFrames: configuration.requiredStabilityFrames) : nil
            switch next {
            case let next? where !next.anchor.span.isFinite: return loseSelection(at: frame)
            default:
                let terminal = finish(change, at: frame)
                (physical, admission, track) = (observing, routing, next)
                return terminal
            }
        case (nil, nil): return nil
        case (nil, .some) where !physical.isTracking && !admission.isTracking: return nil
        case (nil, var current?) where current.remainingFrames > 1:
            current.remainingFrames -= 1
            current.last = (contacts.centroid, frame.timestamp)
            track = current
            return current.last.centroid.x.isFinite && current.last.centroid.y.isFinite ? nil : loseSelection(at: frame)
        case (nil, let current?):
            switch current.advance(contacts, at: frame, configuration: configuration, physical: physical, admission: admission, admitting: admitting) {
            case let next?:
                physical = physical.advancing(with: next.observed)
                admission = admission.advancing(with: next.admitted)
                track = physical.isTracking || admission.isTracking ? next.track : nil
                observedEvent = next.observed
                return next.admitted
            case nil: return loseSelection(at: frame)
            }
        }
    }

    private func change(from previousCount: Int) -> Transition? {
        switch fingers.first(where: { ($0.wasSelected ?? false) != $0.isSelected }) {
        case nil where contacts.count == previousCount: return nil
        case .some where fingers.contains(where: { $0.isSelected && $0.wasSelected == nil }) && previousCount != fingers.count(where: { $0.wasSelected == true }): return .cancelled(.contactReplaced)
        case .some where fingers.contains(where: { finger in finger.wasSelected.map { $0 != finger.isSelected } ?? false }): return .cancelled(.selectionChanged)
        default: return .ended(.contactCountChanged(to: contacts.count))
        }
    }

    private mutating func finish(_ transition: Transition, at frame: MultitouchDevice.Frame? = nil) -> Event? {
        observedEvent = physical.active?.ending(transition, at: frame)
        return admission.active?.ending(transition, at: frame)
    }

    private mutating func loseSelection(at frame: MultitouchDevice.Frame) -> Event? {
        let terminal = finish(.cancelled(.selectionChanged), at: frame)
        hasLostSelection = true
        (fingers, contacts, track, physical, admission) = ([], [], nil, .lockedOut, .lockedOut)
        return terminal
    }

    // --- [CONTROL]

    package mutating func cancelAdmission() -> Event? {
        let terminal = admission.active?.ending(.cancelled(.interrupted))
        admission = fingers.isEmpty ? admission : .lockedOut
        return terminal
    }

    public mutating func configure(_ configuration: Configuration) -> Event? {
        observedEvent = nil
        let next = configuration.normalized
        defer { self.configuration = next }
        return next == self.configuration ? nil : cancel(.policyChanged)
    }

    public mutating func cancel(_ reason: Cancellation = .interrupted) -> Event? {
        let terminal = finish(.cancelled(reason))
        track = nil
        let resets = reason != .gap && fingers.isEmpty && !physical.is(\.lockedOut) && !admission.is(\.lockedOut)
        hasLostSelection = hasLostSelection || reason == .gap
        (fingers, contacts) = reason == .gap ? ([], []) : (fingers, contacts)
        (physical, admission) = resets ? (.idle, .idle) : (.lockedOut, .lockedOut)
        return terminal
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [MultitouchContact] {
    fileprivate var shape: (centroid: CGPoint, span: Double) {
        let center = centroid
        let span: Double = reduce(0.0) { span, contact in span + hypot(contact.position.x - center.x, contact.position.y - center.y) } / Double(count)
        return (center, span)
    }

    fileprivate func offsets(from center: CGPoint) -> [SIMD2<Double>] { map { contact in SIMD2(contact.position.x - center.x, contact.position.y - center.y) } }
}

extension [SIMD2<Double>] {
    fileprivate func rotation(since start: Self) -> Double? {
        let (cross, dot) = zip(start, self).reduce((0.0, 0.0)) { sums, pair in
            let (before, after) = pair
            return (sums.0 + before.x * after.y - before.y * after.x, sums.1 + (before * after).sum())
        }
        return cross == 0 && dot == 0 ? nil : atan2(cross, dot)
    }
}
