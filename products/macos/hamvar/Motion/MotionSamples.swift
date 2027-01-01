internal import Algorithms
internal import CoreGraphics
internal import CoreHID
internal import DequeModule
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import InputMapping
internal import Pointer
internal import Tagged
internal import Trackpad
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct MotionSamples: Sendable {
    let capacity: Int
    private var movement: Deque<(centimeters: Double, interval: Duration)> = []
    private var scrollSpeeds: Deque<Double> = []
    private var pressures: Deque<Double> = []
    private var clicks: [TrackpadSettings.Click: Deque<Double>] = [:]
    private var stages: [TrackpadSettings.Click: Deque<SIMD2<Double>>] = [:]
    private var turns: Deque<(count: Double, timestamp: Duration)> = []
    private var thumb: Deque<(count: Double, timestamp: Duration)> = []
    private var notches: Deque<Int> = []
    private var notch: (count: Int, nominal: Int, time: Duration)?
    private var glides: Deque<Double> = []
    private var coast: (start: Duration, speed: Double)?
    private var previousScroll: Duration?
    private let channels: [HIDConnection.ID: [(field: HIDConnection.Descriptor.Field, index: Int, usage: HIDUsage)]]
    private let reported: Set<HIDUsage>
    private var previous: [HIDConnection.ID: HIDConnection.Event.Timestamp] = [:]
    private var previousContact: (registration: UUID, frame: MultitouchDevice.Frame)?
    private(set) var direction: PointerSettings.Direction?

    init(capacity: Int, plan: ScrollDelivery.Plan) {
        self.capacity = capacity
        let axes: Set<HIDUsage> = [.genericDesktop(.x), .genericDesktop(.y), .genericDesktop(.wheel), .consumer(.acPan)]
        channels = plan.descriptors.mapValues { descriptor in
            let numbered = descriptor.fields.filter { $0.type == .input && $0.reportID != nil && $0.isRelative && $0.isVariable && !$0.isConstant }
            return numbered.flatMap { field in (0..<min(field.count, field.usageCount)).compactMap { index in field.usage(at: index).flatMap { axes.contains($0) ? (field, index, $0) : nil } } }
        }
        reported = Set(channels.values.joined().map(\.usage)).union(plan.usages.values)
    }

    mutating func interrupt() {
        notch = nil
        previous.removeAll(keepingCapacity: true)
        previousContact = nil
        previousScroll = nil
        coast = nil
    }

    // --- [SENSORS]

    mutating func collect(_ event: HIDConnection.Event, using plan: ScrollDelivery.Plan) throws(any Error) -> Bool {
        let fields = channels[event.connectionID] ?? []
        switch event.input {
        case .report(let report, let stamp, nil):
            return try sample(stamp, from: event, using: plan) { usage throws(DeviceError) in
                switch fields.first(where: { $0.usage == usage && $0.field.reportID == report.id }) {
                case let channel?: try DeviceError.require(channel.field.value(at: channel.index, in: report), or: .unsupportedReport)
                case nil: 0
                }
            }
        case .elements(let values):
            var changed = false
            try values.lazy.chunked(on: \.timestamp).forEach { stamp, group in
                let recorded = try sample(stamp, from: event, using: plan) { usage throws(DeviceError) in
                    let value = fields.contains { $0.usage == usage } ? nil : group.first { plan.usages[$0.id] == usage }
                    return switch value {
                    case let value?: try DeviceError.require(value.integerValue.flatMap(Int64.init(exactly:)), or: .unsupportedReport)
                    case nil: 0
                    }
                }
                changed = changed || recorded
            }
            return changed
        default: return false
        }
    }

    private mutating func sample(
        _ timestamp: HIDConnection.Event.Timestamp, from event: HIDConnection.Event, using plan: ScrollDelivery.Plan, read: (HIDUsage) throws(DeviceError) -> Int64
    ) throws(any Error) -> Bool {
        let counts: SIMD2<Int64> = try plan.sensor == nil ? .zero : SIMD2(read(.genericDesktop(.x)), read(.genericDesktop(.y)))
        let step = plan.wheel == nil ? try read(.genericDesktop(.wheel)) : 0
        let pan = plan.thumb == nil ? try read(.consumer(.acPan)) : 0
        let moved: Bool
        switch plan.sensor {
        case let sensor? where counts != .zero:
            let start = previous.updateValue(timestamp, forKey: event.connectionID)
            switch start?.duration(to: timestamp, timebase: event.timebase) {
            case let gap? where gap > .zero:
                let travel = try PointerCalibration.measure(counts, horizontal: sensor, vertical: sensor, elapsed: gap).millimeters
                movement.record((hypot(travel.x, travel.y) / 10, gap), limit: capacity)
                moved = true
            default: moved = false
            }
        default: moved = false
        }
        switch (step, pan) {
        case (0, 0): return moved
        default:
            let time = try PointerError.require(timestamp.uptime(timebase: event.timebase), or: .missingInterval)
            turns.record(Double(step), at: time, limit: capacity)
            thumb.record(Double(pan), at: time, limit: capacity)
            return true
        }
    }

    mutating func collect(_ observation: WindowController.ContactObservation, surface: MultitouchDevice.Surface?) {
        let registration = observation.registrationID
        switch observation.update {
        case .cancelled:
            previousContact = nil
            coast = nil
            previousScroll = nil
        case .frame(let frame, _):
            defer { previousContact = (registration, frame) }
            switch frame.totalForce {
            case let force? where observation.device.supportsForce: pressures.record(force, limit: capacity)
            default: ()
            }
            let travel = previousContact.flatMap { $0.registration == registration ? frame.motion(since: $0.frame) : nil }
            switch (travel, surface) {
            case (let travel?, let surface?):
                let distance = surface.millimeters(for: travel.translation)
                switch (distance.dx, distance.dy) {
                case (let dx?, let dy?) where dx != 0 || dy != 0:
                    let distance = hypot(dx, dy) / 10
                    switch frame.touchingCount {
                    case 1: movement.record((distance, travel.elapsed), limit: capacity)
                    case 2: scrollSpeeds.record(distance / (travel.elapsed / .seconds(1)), limit: capacity)
                    default: ()
                    }
                default: ()
                }
            default: ()
            }
        }
    }

    mutating func click(_ first: Double, second: Double?, setting: TrackpadSettings.Click) {
        switch second {
        case let force? where force > first: stages[setting, default: []].record(SIMD2(first, force), limit: capacity)
        case nil: clicks[setting, default: []].record(first, limit: capacity)
        default: ()
        }
    }

    // --- [SCROLLING]

    mutating func collect(_ wheel: WheelEvent.Quartz, at timing: WheelEvent.Timing, using plan: ScrollDelivery.Plan) {
        direction = wheel.isDirectionInvertedFromDevice ? .natural : .reversed
        let trackpad = plan.unit.isTrackpad
        let time = timing.timestamp
        let delta = wheel.displacement(pointsPerLine: Motion.pointsPerLine)
        switch timing.stage {
        case .impulse where !trackpad:
            let pan = plan.thumb == nil && !reported.contains(.consumer(.acPan)) ? wheel.rawDelta.x : 0
            let step = plan.wheel == nil && !reported.contains(.genericDesktop(.wheel)) ? wheel.rawDelta.y : 0
            thumb.record(pan, at: time, limit: capacity)
            turns.record(step, at: time, limit: capacity)
        case .gesture where trackpad:
            previousScroll = nil
            coast = nil
        case .momentum(.began) where trackpad:
            previousScroll = time
            coast = nil
        case .momentum(.changed) where trackpad && delta != .zero:
            switch previousScroll {
            case let last? where time > last && time - last <= WheelRoutingPolicy().momentumHandoff:
                previousScroll = time
                let speed = hypot(delta.x, delta.y) / ((time - last) / .seconds(1))
                switch coast {
                case nil: coast = (time, speed)
                case let start? where speed <= start.speed / 3:
                    glides.record((time - start.start) / .seconds(1), limit: capacity)
                    previousScroll = nil
                    coast = nil
                default: ()
                }
            default:
                previousScroll = nil
                coast = nil
            }
        case .momentum(.ended), .momentum(.cancelled):
            previousScroll = nil
            coast = nil
        default: ()
        }
    }

    mutating func collect(steps: Double, at time: Duration, axis: InputAxis, fineCount: Int16?, nominal: UInt8?) {
        switch axis {
        case .thumb, .horizontal: thumb.record((steps, time), limit: capacity)
        case .vertical:
            turns.record((steps, time), limit: capacity)
            switch (fineCount, nominal) {
            case (let count?, let nominal?) where nominal > 0:
                let increment = Int(count)
                switch notch {
                case let group? where group.nominal == Int(nominal) && time >= group.time && time - group.time < WheelTransfer.gapLimit && group.count.signum() == increment.signum():
                    notch = (group.count + increment, group.nominal, time)
                default:
                    finishNotch()
                    notch = (increment, Int(nominal), time)
                }
            default: notch = nil
            }
        }
    }

    private mutating func finishNotch() {
        switch notch.take() {
        case let group? where (Double(abs(group.count)) / Double(group.nominal)).rounded() == 1: notches.record(abs(group.count), limit: capacity)
        default: ()
        }
    }

    // --- [CHARTS]

    mutating func projection(trackpad: Bool, at now: Duration) throws(PointerError) -> @Sendable (inout Motion.Reading) -> Double? {
        switch notch {
        case let group? where now - group.time >= WheelTransfer.gapLimit: finishNotch()
        default: ()
        }
        let rate = PointerCalibration.reportRate(from: movement.lazy.map(\.interval))
        let motion = SpeedDistribution(
            movement.lazy.map { report in
                let frequency = trackpad ? nil : rate
                return report.centimeters * (frequency ?? Duration.seconds(1) / report.interval)
            })
        let vertical = trackpad ? SpeedDistribution(scrollSpeeds) : SpeedDistribution(SpeedDistribution.stepRates(of: turns))
        let horizontal = SpeedDistribution(SpeedDistribution.stepRates(of: thumb))
        let measured = try notches.isEmpty ? nil : WheelSubdivision(nativePerTurn: notches.count, countsPerTurn: notches.reduce(0, +), delivery: .eachCount)
        let forces = SpeedDistribution(pressures)
        let presses = clicks.compactMapValues { SpeedDistribution($0).quantile(0.5) }
        let thresholds = stages.compactMapValues { pairs -> SIMD2<Double>? in
            let first = SpeedDistribution(pairs.lazy.map(\.x)).quantile(0.5)
            let second = SpeedDistribution(pairs.lazy.map(\.y)).quantile(0.5)
            return first.flatMap { down in second.map { SIMD2(down, $0) } }
        }
        let glide = SpeedDistribution(glides).quantile(0.5).map { Duration.seconds($0) }
        return { [direction] reading in
            reading.motion = motion
            reading.wheelRates = vertical
            reading.thumbRates = horizontal
            reading.measured = measured
            reading.pressures = forces
            reading.clickForces = presses
            reading.thresholds = thresholds
            reading.observed.glide = glide
            reading.observed.padDirection = trackpad ? direction : nil
            reading.observed.wheelDirection = trackpad ? nil : direction
            reading.observed.thumbDirection = reading.observed.wheelDirection
            return rate
        }
    }

    var hasPendingNotch: Bool { notch != nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Deque {
    fileprivate nonisolated mutating func record(_ count: Double, at time: Duration, limit: Int) where Element == (count: Double, timestamp: Duration) {
        switch count {
        case 0: break
        default: record((count, time), limit: limit)
        }
    }

    fileprivate nonisolated mutating func record(_ value: Element, limit: Int) {
        append(value)
        removeFirst(Swift.max(0, count - limit))
    }
}
