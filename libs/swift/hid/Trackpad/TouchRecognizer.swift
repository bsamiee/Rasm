internal import Algorithms
public import CoreGraphics
public import Encoding
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct TouchRecognizer: Sendable {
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

        package var normalized: Self {
            func magnitude(_ value: Double) -> Double { value.isFinite && value > 0 ? value : 0 }
            var result = self
            let limits = [maxContactMajorAxis, edgeExclusionMargin, axisLockThreshold, minimumSpanEpsilon]
            let enabled = minimumElapsed > .zero && limits.allSatisfy { $0.isFinite && $0 >= 0 }
            result.supportedFingerCounts = enabled ? supportedFingerCounts.filter { $0 > 0 } : []
            result.requiredStabilityFrames = max(1, requiredStabilityFrames)
            result.minimumElapsed = max(.zero, minimumElapsed)
            result.maxContactMajorAxis = magnitude(maxContactMajorAxis)
            result.edgeExclusionMargin = magnitude(edgeExclusionMargin)
            result.axisLockThreshold = magnitude(axisLockThreshold)
            result.minimumSpanEpsilon = magnitude(minimumSpanEpsilon)
            result.swipeThreshold = magnitude(swipeThreshold)
            result.pinchThreshold = magnitude(pinchThreshold)
            result.rotationThresholdRadians = magnitude(rotationThresholdRadians)
            result.recognitionOrder = recognitionOrder.uniqued().filter { result.threshold(for: $0) > 0 }
            return result
        }

        fileprivate func threshold(for gesture: Gesture) -> Double {
            switch gesture {
            case .swipe: swipeThreshold
            case .pinch: pinchThreshold
            case .rotation: rotationThresholdRadians
            }
        }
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
            maximumDrift = max(prior?.maximumDrift ?? 0, drift.isFinite ? drift : 0)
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
        var remainingFrames: Int
        var axis: Axis?
        var accepted: Event?

        init(_ contacts: [MultitouchContact], at time: Duration, stabilityFrames: Int) {
            remainingFrames = stabilityFrames - 1
            anchor = Shape(contacts)
            startedAt = time
            last = (anchor.centroid, time)
        }

        func advance(_ contacts: [MultitouchContact], at frame: MultitouchDevice.Frame, configuration: Configuration, admitting: (Event) -> Bool) -> (Phase, Event?) {
            let shape = Shape(contacts)
            let translation = CGVector(dx: shape.centroid.x - anchor.centroid.x, dy: shape.centroid.y - anchor.centroid.y)
            let distance: Double = hypot(translation.dx, translation.dy)
            let scale = anchor.span > configuration.minimumSpanEpsilon ? shape.span / anchor.span : 1
            let rotation = anchor.angle.flatMap { origin in shape.angle.map { angle in (angle - origin).remainder(dividingBy: 2 * .pi) } }
            let dominant: Axis = abs(translation.dx) >= abs(translation.dy) ? .horizontal : .vertical
            var next = self
            next.last = (shape.centroid, frame.timestamp)
            next.remainingFrames = max(0, remainingFrames - 1)
            let isStable = next.remainingFrames == 0
            next.axis = axis ?? (isStable && distance >= configuration.axisLockThreshold ? dominant : nil)
            let elapsed = max(configuration.minimumElapsed, frame.timestamp - last.timestamp) / .seconds(1)
            let vector = CGVector(dx: (shape.centroid.x - last.centroid.x) / elapsed, dy: (shape.centroid.y - last.centroid.y) / elapsed)
            let velocity = frame.timestamp > last.timestamp && vector.dx.isFinite && vector.dy.isFinite ? Velocity(vector: vector, measuredAt: frame.timestamp) : nil
            func event(_ gesture: Gesture, _ transition: Transition) -> Event {
                Event(
                    deviceID: frame.deviceID, number: frame.number, startedAt: startedAt, timestamp: frame.timestamp, fingerCount: contacts.count, gesture: gesture, transition: transition,
                    centroid: shape.centroid, translation: translation, axis: next.axis ?? dominant, scale: scale, rotation: rotation, velocity: velocity)
            }
            func proposal(for gesture: Gesture) -> Event? {
                let extent: Double =
                    switch gesture {
                    case .pinch: abs(scale - 1)
                    case .rotation: abs(rotation ?? 0)
                    case .swipe: distance
                    }
                let proposal = extent >= configuration.threshold(for: gesture) ? event(gesture, .began) : nil
                return proposal.flatMap { admitting($0) ? $0 : nil }
            }
            let valid = distance.isFinite && scale.isFinite && (accepted?.gesture != .rotation || rotation != nil)
            next.accepted = valid && isStable ? accepted.map { event($0.gesture, .changed) } ?? configuration.recognitionOrder.firstNonNil(proposal(for:)) : nil
            return valid ? (.tracking(next), next.accepted) : (.lockedOut, accepted?.ending(.cancelled(.selectionChanged), at: frame))
        }
    }

    private enum Phase: Sendable {
        case idle
        case tracking(Track)
        case rejected
        case lockedOut
    }

    public let deviceID: MultitouchDevice.ID
    public private(set) var configuration: Configuration
    public private(set) var contacts: [MultitouchContact] = []
    private var fingers: [MultitouchContact.Identity: Finger] = [:]
    private var lastFrame: (timestamp: Duration, number: UInt64)?
    private var phase = Phase.idle

    public init(deviceID: MultitouchDevice.ID, configuration: Configuration) {
        self.deviceID = deviceID
        self.configuration = configuration.normalized
    }

    package var isTracking: Bool { track != nil }

    private var track: Track? {
        switch phase {
        case .tracking(let track): track
        case .idle, .rejected, .lockedOut: nil
        }
    }

    // --- [TRACKING]

    public func motion(of identity: MultitouchContact.Identity) -> (first: MultitouchContact, observedAt: Duration, maximumDrift: Double)? {
        fingers[identity].flatMap { finger in finger.isSelected ? (finger.first, finger.observedAt, finger.maximumDrift) : nil }
    }

    public mutating func process(_ frame: MultitouchDevice.Frame, allowsStart: ([MultitouchContact]) -> Bool = { _ in true }, admitting: (Event) -> Bool = { _ in true }) -> Event? {
        let order = (frame.timestamp, frame.number)
        switch lastFrame {
        case _ where frame.deviceID != deviceID || frame.timestamp < .zero: return nil
        case let previous? where order <= previous: return nil
        default: lastFrame = order
        }
        let ordered = frame.contacts.sorted { first, second in first.identity < second.identity }
        let isAmbiguous = !ordered.allSatisfy(\.state.isKnown) || ordered.adjacentPairs().contains { first, second in first.identity == second.identity }
        let touching = (isAmbiguous ? [] : ordered).lazy.filter(\.state.isTouching)
        let readings = Dictionary(
            uniqueKeysWithValues: touching.map { [fingers, configuration] contact in
                (contact.identity, Finger(contact, at: frame.timestamp, after: fingers[contact.identity], configuration: configuration))
            })
        let selected = Array(touching.filter { readings[$0.identity]?.isSelected == true })
        let hasLost = contacts.contains { readings[$0.identity]?.wasSelected == nil }
        let isReselected = readings.values.contains { finger in finger.wasSelected.map { $0 != finger.isSelected } ?? false }
        let isSteady = !hasLost && !isReselected && selected.count == contacts.count
        let rest: Phase = readings.isEmpty ? .idle : .lockedOut
        let accepted = track?.accepted
        let (next, event): (Phase, Event?) =
            switch (phase, accepted) {
            case _ where isAmbiguous: (.lockedOut, accepted?.ending(.cancelled(.selectionChanged), at: frame))
            case (.lockedOut, _): (rest, nil)
            case (.tracking(let track), _) where isSteady: track.advance(selected, at: frame, configuration: configuration, admitting: admitting)
            case (_, let event?) where hasLost && readings.values.contains(where: { $0.isSelected && $0.wasSelected == nil }): (rest, event.ending(.cancelled(.contactReplaced), at: frame))
            case (_, let event?) where isReselected: (rest, event.ending(.cancelled(.selectionChanged), at: frame))
            case (_, let event?): (rest, event.ending(.ended(readings.isEmpty ? .lifted : .contactCountChanged(to: selected.count)), at: frame))
            case (.rejected, _) where isSteady: (.rejected, nil)
            case _ where selected.isEmpty || !configuration.supportedFingerCounts.contains(selected.count): (.idle, nil)
            case (_, nil): (allowsStart(selected) ? .tracking(Track(selected, at: frame.timestamp, stabilityFrames: configuration.requiredStabilityFrames)) : .rejected, nil)
            }
        (fingers, contacts, phase) = (readings, selected, next)
        return event
    }

    // --- [CONTROL]

    public mutating func configure(_ configuration: Configuration) -> Event? {
        let next = configuration.normalized
        defer { self.configuration = next }
        return next == self.configuration ? nil : cancel(.policyChanged)
    }

    public mutating func cancel(_ reason: Cancellation = .interrupted) -> Event? {
        let terminal = track?.accepted?.ending(.cancelled(reason))
        switch (reason, phase) {
        case (.gap, _): (fingers, contacts, phase) = ([:], [], .lockedOut)
        case (_, .lockedOut): break
        default: phase = fingers.isEmpty ? .idle : .lockedOut
        }
        return terminal
    }
}
