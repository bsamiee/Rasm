internal import Algorithms
internal import Darwin
package import DequeModule
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

package struct Recent<Element: Sendable>: Sendable {
    private let capacity: Int
    private let isUsable: @Sendable (Element) -> Bool
    package private(set) var values: Deque<Element> = []

    package init(capacity: Int, where isUsable: @escaping @Sendable (Element) -> Bool) { (self.capacity, self.isUsable) = (max(1, capacity), isUsable) }

    package init(capacity: Int) where Element == Double { self.init(capacity: capacity) { value in value > 0 && value.isFinite } }

    @discardableResult package mutating func record(_ value: Element) -> Bool {
        let isUsable = isUsable(value)
        values.append(value)
        values.removeLast(isUsable ? 0 : 1)
        values.removeFirst(max(0, values.count - capacity))
        return isUsable
    }
}

public struct PointerMeasurement: Sendable {
    public struct Reading: Equatable, Sendable {
        public fileprivate(set) var speeds = SpeedDistribution([])
        public fileprivate(set) var scrolling: [WheelEvent.Axis: SpeedDistribution] = [:]
        public fileprivate(set) var subdivision: WheelSubdivision?
        public fileprivate(set) var direction: WheelEvent.Direction?
        public fileprivate(set) var timeConstant: Duration?
        public fileprivate(set) var reportRate: Double?

        public init() {}

        public func rates(along axis: WheelEvent.Axis) -> SpeedDistribution { scrolling[axis] ?? SpeedDistribution([]) }
    }

    private struct Notch: Sendable {
        let nominal: Int
        let count: Int128
        let timestamp: Duration

        var measured: Double { (Double(count.magnitude) / Double(nominal)).rounded() == 1 ? Double(count.magnitude) : 0 }

        func continues(with turn: WheelTurn, gap: Duration) -> Bool {
            turn.countsPerStep == nominal && turn.timestamp >= timestamp && turn.timestamp - timestamp < gap && count.signum() == Int128(turn.count.signum())
        }
    }

    private struct Coast: Sendable {
        let last: Duration
        var opening: (start: Duration, speed: Double)?

        func following(_ delta: SIMD3<Double>, at timestamp: Duration) throws(PointerError) -> (coast: Self?, seconds: Double) {
            let speed = hypot(hypot(delta.x, delta.y), delta.z) / ((timestamp - last) / .seconds(1))
            let opening = opening ?? (timestamp, speed)
            return speed <= opening.speed / M_E
                ? (nil, try ScrollSynthesis.timeConstant(slowingFrom: opening.speed, to: speed, over: timestamp - opening.start) / .seconds(1)) : (Self(last: timestamp, opening: opening), 0)
        }
    }

    private static let millimetersPerCentimeter = 10.0

    private let policy: WheelRoutingPolicy
    private var travel: Recent<(centimeters: Double, elapsed: Duration)>
    private var turns: [WheelEvent.Axis: Recent<(count: Double, timestamp: Duration)>]
    private var speeds: [WheelEvent.Axis: Recent<Double>]
    private var notches: Recent<Double>
    private var timeConstants: Recent<Double>
    private let gap: Duration
    private var notch: Notch?
    private var previousMove: Duration?
    private var coast: Coast?
    private var direction: WheelEvent.Direction?
    private var countsReports = false

    public init(capacity: Int, policy: WheelRoutingPolicy = WheelRoutingPolicy(), gap: Duration = WheelTransfer.Timing().gap) throws(PointerError) {
        self.gap = try gap.forward
        try PointerError.require(capacity > 0, .capacity(capacity))
        self.policy = policy
        travel = Recent(capacity: capacity) { sample in sample.centimeters > 0 && sample.centimeters.isFinite && sample.elapsed > .zero }
        turns = Dictionary(uniqueKeysWithValues: WheelEvent.Axis.allCases.map { axis in (axis, Recent(capacity: capacity) { turn in turn.count != 0 }) })
        speeds = Dictionary(uniqueKeysWithValues: WheelEvent.Axis.allCases.map { axis in (axis, Recent(capacity: capacity)) })
        (notches, timeConstants) = (Recent(capacity: capacity), Recent(capacity: capacity))
    }

    // --- [POINTING]

    public mutating func move(_ counts: SIMD2<Int64>, at timestamp: Duration, sensor: PointerCalibration?) throws(PointerError) {
        let start = previousMove ?? timestamp
        (previousMove, countsReports) = (counts == .zero ? previousMove : timestamp, true)
        let travel = try sensor.map { sensor throws(PointerError) in try PointerCalibration.measure(counts, horizontal: sensor, vertical: sensor, elapsed: nil).millimeters }
        move(travel ?? .zero, over: timestamp - start)
    }

    public mutating func move(_ millimeters: SIMD2<Double>, over elapsed: Duration) { travel.record((hypot(millimeters.x, millimeters.y) / Self.millimetersPerCentimeter, elapsed)) }

    // --- [SCROLLING]

    public mutating func scroll(_ millimeters: SIMD2<Double>, over elapsed: Duration) {
        let axis: WheelEvent.Axis = abs(millimeters.x) > abs(millimeters.y) ? .horizontal : .vertical
        speeds[axis]?.record(hypot(millimeters.x, millimeters.y) / Self.millimetersPerCentimeter / (elapsed / .seconds(1)))
    }

    public mutating func turn(_ steps: Double, along axis: WheelEvent.Axis, at timestamp: Duration) { turns[axis]?.record((steps, timestamp)) }

    public mutating func receive(_ turn: WheelTurn, steps: Double) {
        self.turn(steps, along: turn.axis, at: turn.timestamp)
        let next = counting(turn)
        notch = next.notch
        notches.record(next.finished)
    }

    private func counting(_ turn: WheelTurn) -> (notch: Notch?, finished: Double) {
        let held = notch.flatMap { notch in notch.continues(with: turn, gap: gap) ? notch : nil }
        return switch turn.countsPerStep {
        case let nominal? where nominal > 0: (Notch(nominal: nominal, count: (held?.count ?? 0) + Int128(turn.count), timestamp: turn.timestamp), held == nil ? notch?.measured ?? 0 : 0)
        case .some, nil: (notch, 0)
        }
    }

    public mutating func receive(_ wheel: WheelEvent.Quartz, at timing: WheelEvent.Timing, pointsPerLine: Double, countingStepsAlong axes: WheelEvent.Axes) throws(PointerError) {
        direction = wheel.isDirectionInvertedFromDevice ? .natural : .reversed
        let steps = timing.stage == .impulse ? wheel.steps : .zero
        WheelEvent.Axis.allCases.filter(axes.contains).forEach { axis in turn(steps[axis.index], along: axis, at: timing.timestamp) }
        let next = try coasting(by: wheel.displacement(pointsPerLine: pointsPerLine), at: timing)
        coast = next.coast
        timeConstants.record(next.seconds)
    }

    private func coasting(by delta: SIMD3<Double>, at timing: WheelEvent.Timing) throws(PointerError) -> (coast: Coast?, seconds: Double) {
        switch (timing.stage, coast) {
        case (.impulse, _): (coast, 0)
        case (.momentum(.began), _): (Coast(last: timing.timestamp), 0)
        case (.momentum(.changed), let held?) where delta == .zero: (held, 0)
        case (.momentum(.changed), let held?) where timing.timestamp > held.last && timing.timestamp - held.last <= policy.momentumHandoff: try held.following(delta, at: timing.timestamp)
        case (.momentum, _), (.gesture, _), (.ignored, _), (.preview, _): (nil, 0)
        }
    }

    public mutating func interrupt() { (notch, previousMove, coast) = (nil, nil, nil) }

    // --- [READING]

    public mutating func reading(at now: Duration) throws(PointerError) -> Reading {
        let isNotchOver = notch.map { notch in now - notch.timestamp >= gap } == true
        notches.record(isNotchOver ? notch.take()?.measured ?? 0 : 0)
        let rate = PointerCalibration.reportRate(from: travel.values.lazy.map(\.elapsed))
        let frequency = countsReports ? rate : nil
        var reading = Reading()
        reading.speeds = SpeedDistribution(travel.values.lazy.map { sample in sample.centimeters * (frequency ?? Duration.seconds(1) / sample.elapsed) })
        reading.scrolling = speeds.mapKeyedValues { axis, speeds in
            speeds.values.isEmpty ? SpeedDistribution(SpeedDistribution.stepRates(of: turns[axis]?.values ?? [])) : SpeedDistribution(speeds.values)
        }
        reading.subdivision = try SpeedDistribution(notches.values).median.map { counts throws(PointerError) in
            try WheelSubdivision(stepsPerTurn: 1, countsPerTurn: PointerError.require(Int(exactly: counts), or: .unrepresentable(counts)), delivery: .eachCount)
        }
        reading.timeConstant = SpeedDistribution(timeConstants.values).median.map { seconds in .seconds(seconds) }
        (reading.direction, reading.reportRate) = (direction, rate)
        return reading
    }
}
