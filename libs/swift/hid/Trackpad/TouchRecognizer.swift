internal import Algorithms
public import CoreGraphics
internal import Darwin
public import Encoding
internal import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TouchRecognizer: Sendable {
    public enum Gesture: String, CaseIterable, Codable, Sendable {
        case pinch
        case rotation
        case swipe
    }

    @DefaultedCodable public struct Configuration: Equatable, Sendable {
        public var supportedFingerCounts: Set<Int> = [2, 3, 4, 5]
        public var recognitionOrder: [Gesture] = Gesture.allCases
        public var swipeThreshold: Double = 0.06
        public var pinchThreshold: Double = 0.08
        public var rotationThresholdRadians: Double = 0.15
        public var maxContactMajorAxis: Double = 18
        public var edgeExclusionMargin: Double = 0.04
        public var axisLockThreshold: Double = 0.03
        public var requiredStabilityFrames: Int = 1
        public var minimumSpanEpsilon: Double = 0.0001
        @Seconds public var minimumElapsed: Duration = .microseconds(100)

        public init() {}
    }

    public enum Axis: Hashable, Sendable {
        case horizontal
        case vertical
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
        let observedAt: Duration
        let maximumDrift: Double
        let isExcluded: Bool
        let isSelected: Bool
        let wasSelected: Bool?

        init(_ contact: MultitouchContact, at time: Duration, after previous: Self?, configuration: Configuration) {
            let prior = contact.state == .makeTouch && previous?.state == .touching ? nil : previous
            let (x, y, margin) = (contact.position.x, contact.position.y, configuration.edgeExclusionMargin)
            state = contact.state
            first = prior?.first ?? contact
            observedAt = prior?.observedAt ?? time
            let drift: Double = hypot(x - first.position.x, y - first.position.y)
            maximumDrift = max(prior?.maximumDrift ?? 0, drift)
            isExcluded = prior?.isExcluded ?? (contact.state == .makeTouch && margin > 0 && min(x, y, 1 - x, 1 - y) <= margin)
            isSelected = !isExcluded && x.isFinite && y.isFinite && contact.majorAxis.isFinite && contact.majorAxis <= configuration.maxContactMajorAxis
            wasSelected = prior?.isSelected
        }
    }

    private struct Track: Sendable {
        struct Shape: Sendable {
            let centroid: CGPoint
            let span: Double
            let angle: Double?

            init(_ contacts: [MultitouchContact]) {
                let count = Double(contacts.count)
                let sum = contacts.reduce(CGPoint.zero) { sum, contact in CGPoint(x: sum.x + contact.position.x, y: sum.y + contact.position.y) }
                let centroid = CGPoint(x: sum.x / count, y: sum.y / count)
                self.centroid = centroid
                span = contacts.reduce(0.0) { span, contact in span + hypot(contact.position.x - centroid.x, contact.position.y - centroid.y) } / count
                angle = contacts.adjacentPairs().first.flatMap { first, second in
                    first.position == second.position ? nil : atan2(second.position.y - first.position.y, second.position.x - first.position.x)
                }
            }
        }

        let anchor: Shape
        let startedAt: Duration
        var last: (centroid: CGPoint, timestamp: Duration)
        var frames = 1
        var axis: Axis?

        init(_ contacts: [MultitouchContact], at time: Duration) {
            anchor = Shape(contacts)
            startedAt = time
            last = (anchor.centroid, time)
        }

        func advance(_ contacts: [MultitouchContact], at frame: MultitouchDevice.Frame, accepted: Event?, configuration: Configuration, admitting: (Event) -> Bool) -> (Phase, Event?) {
            let shape = Shape(contacts)
            let translation = CGVector(dx: shape.centroid.x - anchor.centroid.x, dy: shape.centroid.y - anchor.centroid.y)
            let distance: Double = hypot(translation.dx, translation.dy)
            let scale = anchor.span > configuration.minimumSpanEpsilon ? shape.span / anchor.span : 1
            let rotation = anchor.angle.flatMap { origin in shape.angle.map { angle in atan2(sin(angle - origin), cos(angle - origin)) } }
            let dominant: Axis = abs(translation.dx) >= abs(translation.dy) ? .horizontal : .vertical
            var next = self
            next.last = (shape.centroid, frame.timestamp)
            next.frames = min(frames, configuration.requiredStabilityFrames) + 1
            let isStable = next.frames >= configuration.requiredStabilityFrames
            next.axis = axis ?? (isStable && distance >= configuration.axisLockThreshold ? dominant : nil)
            let elapsed = CGFloat(max(configuration.minimumElapsed, frame.timestamp - last.timestamp) / .seconds(1))
            let vector = CGVector(dx: (shape.centroid.x - last.centroid.x) / elapsed, dy: (shape.centroid.y - last.centroid.y) / elapsed)
            let velocity = frame.timestamp > last.timestamp ? Velocity(vector: vector, measuredAt: frame.timestamp) : nil
            func event(_ gesture: Gesture, _ transition: Transition) -> Event {
                Event(
                    deviceID: frame.deviceID, number: frame.number, startedAt: startedAt, timestamp: frame.timestamp, fingerCount: contacts.count, gesture: gesture, transition: transition,
                    centroid: shape.centroid, translation: translation, axis: next.axis ?? dominant, scale: scale, rotation: rotation, velocity: velocity)
            }
            let candidates = accepted == nil && isStable ? Array(configuration.recognitionOrder.uniqued()) : []
            let recognized =
                accepted.map { event($0.gesture, .changed) }
                ?? candidates.firstNonNil { gesture in
                    let (extent, threshold): (Double, Double) =
                        switch gesture {
                        case .pinch: (abs(scale - 1), configuration.pinchThreshold)
                        case .rotation: (abs(rotation ?? 0), configuration.rotationThresholdRadians)
                        case .swipe: (distance, configuration.swipeThreshold)
                        }
                    let proposal = event(gesture, .began)
                    return threshold > 0 && extent >= threshold && admitting(proposal) ? proposal : nil
                }
            return accepted?.gesture == .rotation && rotation == nil ? (.lockedOut, accepted?.ending(.cancelled(.selectionChanged), at: frame)) : (.tracking(next, recognized), recognized)
        }
    }

    private enum Phase: Sendable {
        case idle
        case tracking(Track, Event?)
        case rejected
        case lockedOut
    }

    public let deviceID: MultitouchDevice.ID
    @Init(.public) public private(set) var configuration: Configuration
    @Init(.ignore) public private(set) var contacts: [MultitouchContact] = []
    @Init(.ignore) private var fingers: [MultitouchContact.Identity: Finger] = [:]
    @Init(.ignore) private var lastFrame: (timestamp: Duration, number: UInt64)?
    @Init(.ignore) private var phase = Phase.idle

    private var accepted: Event? {
        switch phase {
        case .tracking(_, let event): event
        case .idle, .rejected, .lockedOut: nil
        }
    }

    // --- [TRACKING]

    public func motion(of identity: MultitouchContact.Identity) -> (first: MultitouchContact, observedAt: Duration, maximumDrift: Double)? {
        fingers[identity].flatMap { finger in finger.isSelected ? (finger.first, finger.observedAt, finger.maximumDrift) : nil }
    }

    public mutating func process(_ frame: MultitouchDevice.Frame, allowsStart: ([MultitouchContact]) -> Bool = { _ in true }, admitting: (Event) -> Bool = { _ in true }) -> Event? {
        switch lastFrame {
        case _ where frame.deviceID != deviceID: return nil
        case let previous? where (frame.timestamp, frame.number) <= previous: return nil
        default: lastFrame = (frame.timestamp, frame.number)
        }
        let touching = frame.contacts.filter(\.state.isTouching)
        let readings = touching.keyed(by: \.identity).mapValues { contact in Finger(contact, at: frame.timestamp, after: fingers[contact.identity], configuration: configuration) }
        let selected = touching.filter { readings[$0.identity]?.isSelected == true }.sorted { first, second in first.identity < second.identity }
        let hasLost = contacts.contains { readings[$0.identity]?.wasSelected == nil }
        let hasLanded = readings.values.contains { $0.wasSelected == nil }
        let isReselected = readings.values.contains { finger in finger.wasSelected.map { $0 != finger.isSelected } ?? false }
        let isAmbiguous = readings.count != touching.count || !frame.contacts.allSatisfy(\.state.isKnown)
        let isSteady = !hasLost && !isReselected && selected.count == contacts.count
        let rest: Phase = readings.isEmpty ? .idle : .lockedOut
        let (next, event): (Phase, Event?) =
            switch phase {
            case _ where isAmbiguous: (.lockedOut, accepted?.ending(.cancelled(.selectionChanged), at: frame))
            case .lockedOut: (rest, nil)
            case .tracking(let track, let accepted) where isSteady: track.advance(selected, at: frame, accepted: accepted, configuration: configuration, admitting: admitting)
            case .tracking(_, let accepted?) where hasLost && hasLanded: (rest, accepted.ending(.cancelled(.contactReplaced), at: frame))
            case .tracking(_, let accepted?) where isReselected: (rest, accepted.ending(.cancelled(.selectionChanged), at: frame))
            case .tracking(_, let accepted?): (rest, accepted.ending(.ended(readings.isEmpty ? .lifted : .contactCountChanged(to: selected.count)), at: frame))
            case .rejected where isSteady: (.rejected, nil)
            case _ where selected.isEmpty || !configuration.supportedFingerCounts.contains(selected.count): (.idle, nil)
            case .idle, .tracking, .rejected: (allowsStart(selected) ? .tracking(Track(selected, at: frame.timestamp), nil) : .rejected, nil)
            }
        (fingers, contacts, phase) = isAmbiguous ? ([:], [], next) : (readings, selected, next)
        return event
    }

    // --- [CONTROL]

    public mutating func configure(_ configuration: Configuration) -> Event? {
        let terminal = configuration == self.configuration ? nil : cancel(.policyChanged)
        self.configuration = configuration
        return terminal
    }

    public mutating func cancel(_ reason: Cancellation = .interrupted) -> Event? {
        let terminal = accepted?.ending(.cancelled(reason))
        switch (reason, phase) {
        case (.gap, _): (fingers, contacts, phase) = ([:], [], .lockedOut)
        case (_, .lockedOut): break
        default: phase = fingers.isEmpty ? .idle : .lockedOut
        }
        return terminal
    }
}
