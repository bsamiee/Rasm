internal import CoreGraphics
internal import Encoding
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

public struct ContactRecognizer: Sendable {
    public struct Event: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case tap
            case rest
            case force
            case gesture(TouchRecognizer.Event)
        }

        public let kind: Kind
        public let fingerCount: Int
        public let phase: GesturePhase?
        public let displacement: SIMD2<Double>

        init(_ kind: Kind, fingers: Int, _ phase: GesturePhase? = nil, displacement: SIMD2<Double> = .zero) {
            (self.kind, self.phase, self.displacement) = (kind, phase, displacement)
            fingerCount = fingers
        }
    }

    private struct Tap: Sendable {
        let start: Duration
        let fingerCount: Int
    }

    public var tapDuration: Duration
    public private(set) var fingerCount = 0
    public private(set) var stage = 0
    public var isPressing: Bool { pressingFingers > 0 }
    private var frame: MultitouchDevice.Frame?
    private var received: (at: Duration, gap: Duration)?
    private var tap: Tap?
    private var restingFingers = 0
    private var pressingFingers = 0
    private var gesture: (opening: TouchRecognizer.Event, moved: SIMD2<Double>)?

    public var activeGesture: TouchRecognizer.Event? { gesture?.opening }

    public init(tapDuration: Duration) { self.tapDuration = tapDuration }

    // --- [CONTACTS]

    public mutating func receive(_ next: MultitouchDevice.Frame, at receivedAt: Duration, isResting: Bool, gesture recognized: TouchRecognizer.Event?) -> [Event] {
        let isContinuous = frame.flatMap { frame in next.motion(since: frame) } != nil
        let (previous, fingers) = (fingerCount, next.touchingCount)
        let resting = recognized == nil && isResting ? fingers : 0
        let tapped = fingers == 0 && recognized == nil ? tap.flatMap { tap in lifted(tap, at: next.timestamp) } : nil
        let isPressEnding = pressingFingers > 0 && !isContinuous
        let press = isPressEnding ? Event(.force, fingers: pressingFingers, fingers == 0 ? .ended : .cancelled) : nil
        let rests = restingFingers != resting || restingFingers > 0 && !isContinuous ? [(restingFingers, GesturePhase.ended), (resting, .began)] : []
        let movement = recognized.flatMap { event in advance(to: event) }
        tap = tracking(previous: previous, resting: resting, isContinuous: isContinuous, at: next.timestamp)
        received = (receivedAt, isContinuous ? received.map { last in receivedAt - last.at } ?? .zero : .zero)
        (frame, fingerCount, restingFingers) = (next, fingers, resting)
        (pressingFingers, stage) = (isPressEnding ? 0 : pressingFingers, fingers == 0 ? 0 : stage)
        return [tapped, press].compactMap(\.self) + rests.filter { count, _ in count > 0 }.map { count, phase in Event(.rest, fingers: count, phase) } + [movement].compactMap(\.self)
    }

    private func lifted(_ tap: Tap, at time: Duration) -> Event? { time > tap.start && time - tap.start < tapDuration ? Event(.tap, fingers: tap.fingerCount) : nil }

    private func tracking(previous: Int, resting: Int, isContinuous: Bool, at time: Duration) -> Tap? {
        switch tap {
        case _ where resting == 0: nil
        case let held? where (isContinuous || resting != previous) && time >= held.start: Tap(start: held.start, fingerCount: max(held.fingerCount, resting))
        case nil where previous == 0: Tap(start: time, fingerCount: resting)
        case .some, nil: nil
        }
    }

    private mutating func advance(to event: TouchRecognizer.Event) -> Event? {
        let held: (opening: TouchRecognizer.Event, moved: SIMD2<Double>)? = event.phase == .began ? (event, .zero) : gesture
        gesture = event.phase.isTerminal ? nil : held.map { held in (held.opening, event.displacement) }
        return held.map { held in Event(.gesture(held.opening), fingers: held.opening.fingerCount, event.phase, displacement: event.phase.isTerminal ? .zero : event.displacement - held.moved) }
    }

    public mutating func cancel() { self = Self(tapDuration: tapDuration) }

    // --- [PRESSES]

    public mutating func click() -> Int? {
        tap = nil
        return fingerCount > 0 ? fingerCount : nil
    }

    public mutating func press(to next: Int) -> Event? {
        let (prior, held) = (stage, pressingFingers)
        let pressing = next == 2 ? fingerCount : 0
        (stage, tap) = (next, next == prior ? tap : nil)
        switch (next, pressing) {
        case (prior, _): return nil
        case (_, 1...):
            pressingFingers = pressing
            return Event(.force, fingers: pressing, .began)
        default:
            pressingFingers = 0
            return held > 0 ? Event(.force, fingers: held, .ended) : nil
        }
    }

    public func force(at timestamp: Duration) -> Double? {
        received.flatMap { last in last.gap > .zero && (timestamp - last.at).attoseconds.magnitude <= last.gap.attoseconds.magnitude ? frame?.totalForce : nil }
    }
}

public struct PressMeasurement: Sendable {
    public struct Reading: Sendable {
        public let pressures: SpeedDistribution
        public let clicks: [TrackpadSettings.Click: Double]
        public let first: [TrackpadSettings.Click: Double]
        public let second: [TrackpadSettings.Click: Double]
    }

    private let capacity: Int
    private var pressures: Recent<Double>
    private var clicks: [TrackpadSettings.Click?: Recent<Double>] = [:]
    private var openings: [TrackpadSettings.Click?: Recent<Double>] = [:]
    private var completions: [TrackpadSettings.Click?: Recent<Double>] = [:]
    private var first: (level: TrackpadSettings.Click?, force: Double)?

    public init(capacity: Int) { (self.capacity, pressures) = (capacity, Recent(capacity: capacity)) }

    public mutating func receive(_ frame: MultitouchDevice.Frame) { pressures.record(frame.totalForce ?? 0) }

    public mutating func click(_ force: Double?, at level: TrackpadSettings.Click?) { clicks[level, default: Recent(capacity: capacity)].record(force ?? 0) }

    public mutating func press(_ force: Double?, at level: TrackpadSettings.Click?, second: TrackpadSettings.Click? = nil, stage: Int) {
        let opening = first.flatMap { first in first.level == level ? first.force : nil } ?? 0
        let closing = force ?? 0
        let complete = stage == 2 && opening > 0 && closing.isFinite && closing > opening
        openings[level, default: Recent(capacity: capacity)].record(complete ? opening : 0)
        completions[second ?? level, default: Recent(capacity: capacity)].record(complete ? closing : 0)
        first = stage == 1 ? force.map { force in (level, force) } : nil
    }

    public var reading: Reading {
        func medians(_ held: [TrackpadSettings.Click?: Recent<Double>]) -> [TrackpadSettings.Click: Double] {
            Dictionary(uniqueKeysWithValues: TrackpadSettings.Click.allCases.compactMap { level in held[level].flatMap { SpeedDistribution($0.values).median }.map { (level, $0) } })
        }
        return Reading(pressures: SpeedDistribution(pressures.values), clicks: medians(clicks), first: medians(openings), second: medians(completions))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerMeasurement {
    public mutating func receive(_ frame: MultitouchDevice.Frame, after previous: MultitouchDevice.Frame?, on surface: MultitouchDevice.Surface?) {
        let travel = previous.flatMap { previous in frame.motion(since: previous) } ?? (.zero, .zero)
        let (distance, fingers) = (surface?.millimeters(for: travel.translation) ?? .zero, frame.touchingCount)
        move(fingers == 1 ? distance : .zero, over: travel.elapsed)
        scroll(fingers == 2 ? distance : .zero, over: travel.elapsed)
    }
}
