internal import Atomics
internal import Concurrency
internal import CoreGraphics
internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import InputMapping
internal import Pointer
internal import Synchronization
internal import Tagged
internal import Trackpad
internal import WindowControl
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

actor ScrollDelivery {
    nonisolated enum Change: Sendable {
        case used(MotionInput.Unit, CGPoint?)
        case samples(MotionInput.Unit, @Sendable (inout Motion.Reading) -> Double?)
        case failed(MotionInput.Unit, any Error)
        case lost(MotionInput.Unit, Deferred<UInt64, DeviceError>, any Error)
    }

    nonisolated struct Plan: Sendable {
        let claim: MotionDevice.Diversion
        let unit: MotionInput.Unit
        let target: HIDConnection.Target?
        let descriptors: [HIDConnection.ID: HIDConnection.Descriptor]
        let usages: [HIDConnection.Element.ID: HIDUsage]
        let sensor: PointerCalibration?
        let surface: MultitouchDevice.Surface?
        let wheel: WheelMotion?
        let thumb: WheelMotion?
        let multiplier: UInt8?
        let wheelSmoothing: WheelSmoothing?
        let thumbSmoothing: WheelSmoothing?

        @MainActor init(_ device: MotionDevice, settings: PointerSettings, claim: MotionDevice.Diversion) throws(PointerError) {
            self.claim = claim
            unit = MotionInput.Unit(device, settings: settings)
            target = device.device.hidpp?.target
            descriptors = device.device.descriptors
            usages = device.device.usages
            let reading = device.reading
            sensor = reading.isTrackpad ? nil : reading.calibration
            surface = device.surface
            multiplier = claim.fine ? reading.wheel?.multiplier : nil

            func smoothing(_ duration: Duration?, _ easing: Double?) throws(PointerError) -> WheelSmoothing? {
                try duration.map { value throws(PointerError) in try WheelSmoothing(duration: value, easing: easing ?? 1) }
            }
            func motion(_ axis: PointerFilter.Snapshot.Axis, fine: Bool) throws(PointerError) -> WheelMotion {
                let thumb = axis == .horizontal
                let steps = try PointerError.require(reading.subdivision(thumb: thumb, fine: fine), or: .missingInterval)
                switch axis {
                case .horizontal where settings.thumb == .custom:
                    let calibration = try PointerError.require(reading.thumbCalibration(fine: fine), or: .unsupportedDomain)
                    let curve = try reading.response(settings.thumbCurve ?? reading.observed.thumbCurve, using: calibration)
                    return try WheelMotion(steps, thumbReference: calibration.slow, using: curve)
                default:
                    var transfer = try PointerError.require(reading.scrolling?.wheelTransfer(along: axis), or: .unsupportedDomain)
                    switch axis {
                    case .vertical: transfer.curve = try .parametric(reading.response(settings.wheelCurve ?? reading.observed.wheelCurve, using: reading.scrollCalibration()))
                    default: break
                    }
                    return try WheelMotion(steps, wheel: transfer, pointsPerLine: Motion.pointsPerLine, minimumLines: Motion.minimumLines)
                }
            }
            wheel = claim.wheel ? try motion(.vertical, fine: claim.fine) : nil
            thumb = claim.thumb ? try motion(.horizontal, fine: settings.thumbFineSteps == true) : nil
            wheelSmoothing = claim.wheel ? try smoothing(settings.wheelDuration, settings.wheelEasing) : nil
            thumbSmoothing = claim.thumb && settings.thumb == .custom ? try smoothing(settings.thumbDuration, settings.thumbEasing) : nil
        }
    }

    private nonisolated final class Stream {
        var plan: Plan
        var boundary: Deferred<UInt64, DeviceError>?
        var samples: MotionSamples
        var changed = false
        var wheel: WheelMotion?
        var thumb: WheelMotion?
        var previous: [InputAxis: HIDConnection.Event] = [:]
        var synthesis: ScrollSynthesis
        var time = Duration.zero
        var direct: (axis: InputAxis, end: Duration)?
        var began = false
        var last: (location: CGPoint, flags: CGEventFlags)?

        init(_ plan: Plan, capacity: Int) throws(PointerError) {
            self.plan = plan
            samples = MotionSamples(capacity: capacity, plan: plan)
            wheel = plan.wheel
            thumb = plan.thumb
            synthesis = try ScrollSynthesis(capacity: capacity)
        }

        var pending: Bool { !synthesis.isIdle || direct != nil || began }
        var unit: MotionInput.Unit { plan.unit }
    }

    nonisolated let changes = AsyncStream<Change>.makeStream()
    nonisolated let frames = AsyncStream<(UUID, Duration)>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let input: MotionInput
    private let capacity: Int
    private let source = MotionInput.source()
    private var epoch: UInt64 = 0
    private var generation: UUID?
    private var link: DisplayLink?
    private var streams: [Device.ID: Stream] = [:]
    private var active: Device.ID?

    init(input: MotionInput, capacity: Int) {
        self.input = input
        self.capacity = capacity
    }

    // --- [LIFETIME]

    func attach(_ link: DisplayLink?, generation: UUID) {
        self.generation = generation
        self.link = link
        streams.values.forEach { stream in
            updateGlide(stream.unit)
            switch link {
            case nil where stream.pending: cancel(stream)
            default: break
            }
        }
        link?.setPaused(!streams.values.contains(where: \.pending))
    }

    private func updateGlide(_ unit: MotionInput.Unit) {
        let enabled = unit.settings.glide.map { $0 == .zero || ($0 > .zero && link != nil && source != nil) } ?? false
        unit.contacts.glide.store(enabled, ordering: .releasing)
    }

    func install(_ plan: Plan, after boundary: Deferred<UInt64, DeviceError>?) throws(PointerError) {
        let unit = plan.unit
        try PointerError.require(boundary == nil || source != nil, .eventCreation)
        switch streams[unit.id] {
        case let stream? where stream.unit.contacts === unit.contacts:
            switch stream.boundary {
            case _ where stream.boundary !== boundary || stream.unit.settings.glide != unit.settings.glide: cancel(stream)
            default: break
            }
            switch stream.plan.wheel {
            case plan.wheel: break
            default:
                stream.previous[.vertical] = nil
                stream.wheel = plan.wheel
            }
            switch stream.plan.thumb {
            case plan.thumb: break
            default:
                stream.previous[.thumb] = nil
                stream.thumb = plan.thumb
            }
            stream.plan = plan
            stream.boundary = boundary
        default:
            remove(unit.id)
            let stream = try Stream(plan, capacity: capacity)
            stream.boundary = boundary
            streams[unit.id] = stream
        }
        updateGlide(unit)
    }

    func remove(_ id: Device.ID) {
        switch streams.removeValue(forKey: id) {
        case let stream?: cancel(stream)
        case nil: break
        }
        active = active == id ? nil : active
    }

    func suspend() {
        epoch = input.generation.load(ordering: .acquiring)
        streams.values.forEach { stream in
            stream.samples.interrupt()
            cancel(stream)
        }
        link?.setPaused(true)
    }

    private func synchronize() {
        switch input.generation.load(ordering: .acquiring) {
        case epoch: break
        default: suspend()
        }
    }

    // --- [REPORTS]

    func lost(_ connection: HIDConnection.ID, error: DeviceError) { streams.values.filter { $0.plan.descriptors[connection] != nil }.forEach { failed(error, in: $0) } }

    func run(_ reports: AsyncStream<(id: Device.ID, event: HIDConnection.Event)>) async {
        await reports.prefix { _ in !Task.isCancelled }.forEach { id, event in
            synchronize()
            switch streams[id] {
            case let stream? where stream.plan.descriptors[event.connectionID] != nil && stream.unit.contacts.live.load(ordering: .acquiring) && input.routes.load(ordering: .acquiring) != nil:
                let plan = stream.plan
                do {
                    switch event.input {
                    case .elements, .report(_, _, nil):
                        do { stream.changed = try stream.samples.collect(event, using: plan) || stream.changed } catch { changes.continuation.yield(.failed(stream.unit, error)) }
                    case .report(_, let stamp, let decoded?) where decoded.target == plan.target:
                        switch (decoded.kind, stream.boundary) {
                        case (.wheel, let boundary?) where stream.wheel != nil, (.thumbwheel, let boundary?) where stream.thumb != nil:
                            let received = epoch
                            let start = if let result = boundary.result { result } else { await boundary.outcome() }
                            synchronize()
                            switch start {
                            case .success(let through)? where received == epoch && event.ordinal > through && streams[id]?.boundary === boundary && input.routes.load(ordering: .acquiring) != nil:
                                let time = try PointerError.require(stamp.uptime(timebase: event.timebase), or: .missingInterval)
                                try receive(decoded.kind, from: event, at: time, in: stream)
                            default: break
                            }
                        default: break
                        }
                    case .seized, .unseized: lost(event.connectionID, error: .accessChanged(event))
                    default: break
                    }
                } catch { failed(error, in: stream) }
            default: break
            }
        }
    }

    private func receive(_ kind: HIDPP.Event.Kind, from event: HIDConnection.Event, at now: Duration, in stream: Stream) throws(any Error) {
        let plan = stream.plan
        let unit = plan.unit
        let axis: InputAxis
        let count: Int16
        let ticks: Duration?
        switch kind {
        case .wheel(let movement) where movement.vertical != 0:
            try PointerError.require(movement.highResolution == (plan.multiplier != nil), .unsupportedDomain)
            (axis, count, ticks) = (.vertical, movement.vertical, nil)
        case .thumbwheel(let movement):
            (axis, count, ticks) = (.thumb, movement.rotation, movement.elapsed)
            switch movement.phase {
            case .stop where count == 0 && stream.direct?.axis == axis:
                stream.direct = (axis, now)
                try emit(stream, at: now)
                return
            case _ where count == 0: return
            default: break
            }
        default: return
        }
        let previous = stream.previous.updateValue(event, forKey: axis)
        let elapsed = previous?.duration(to: event)
        let gap: Duration?
        switch (previous, elapsed) {
        case (nil, _): gap = nil
        case (_, let elapsed?) where elapsed >= .zero: gap = ticks.flatMap { $0 > .zero ? $0 : nil } ?? elapsed
        default:
            switch axis {
            case .thumb: stream.thumb?.cancel()
            case .vertical: stream.wheel?.cancel()
            case .horizontal: break
            }
            gap = nil
        }
        let horizontal = axis == .thumb
        let output = horizontal ? try stream.thumb?.receive(Int64(count), elapsed: gap) : try stream.wheel?.receive(Int64(count), elapsed: gap)
        switch (output, input.routes.load(ordering: .acquiring)) {
        case (let output?, let routes?) where output.steps != 0 && unit.contacts.live.load(ordering: .acquiring):
            let native = CGEvent(source: nil)
            let delta = horizontal ? SIMD2(output.steps, 0) : SIMD2(0, output.steps)
            let sample = NormalizedInput(trigger: .wheel(axis), edge: .pulse, timestamp: now, device: unit.id.rawValue, modifiers: native?.flags ?? [], delta: delta, location: native?.location)
            stream.samples.collect(steps: output.steps, at: now, axis: axis, fineCount: plan.multiplier == nil ? nil : count, nominal: plan.multiplier)
            stream.changed = true
            used(unit)
            switch routes.router.route(sample, intercept: routes.intercept) {
            case .consume, .replay, .deferInput: return
            case .pass: break
            }
            let direction = horizontal ? unit.settings.thumbDirection : unit.settings.wheelDirection
            let points = (direction ?? stream.samples.direction) == .natural ? -output.points : output.points
            let smoothing = link == nil ? nil : horizontal ? plan.thumbSmoothing : plan.wheelSmoothing
            stream.time = max(stream.time, now)
            stream.direct = (axis, now + WheelTransfer.gapLimit)
            stream.last = native.map { ($0.location, $0.flags) }
            let motion = horizontal ? SIMD2(points, 0) : SIMD2(0, points)
            do throws(PointerError) { try stream.synthesis.receive(points: motion, at: stream.time, smoothing: smoothing) } catch .capacity {
                try stream.synthesis.receive(points: motion, at: stream.time)
            }
            switch smoothing {
            case let smoothing? where smoothing.duration > .zero: break
            default: try emit(stream, at: stream.time)
            }
            link?.setPaused(false)
        default: break
        }
    }

    // --- [NATIVE INPUT]

    private func current(_ unit: MotionInput.Unit) -> Stream? { streams[unit.id].flatMap { $0.unit.contacts === unit.contacts && unit.contacts.live.load(ordering: .acquiring) ? $0 : nil } }

    func observe(_ item: (UInt64, MotionInput.Unit, WindowController.ContactObservation)) {
        synchronize()
        let (received, unit, observation) = item
        switch current(unit) {
        case let stream? where received == epoch:
            stream.samples.collect(observation, surface: stream.plan.surface)
            stream.changed = true
            switch observation.update {
            case .cancelled: cancel(stream)
            case .frame: break
            }
        default: break
        }
    }

    func drain() {
        synchronize()
        let pending = sequence(state: input.notices) { $0.popFirst() }
        let live = pending.lazy.compactMap { [self] received, unit, notice -> (Stream, MotionInput.Notice)? in
            synchronize()
            return received == epoch ? current(unit).map { ($0, notice) } : nil
        }
        live.forEach { stream, notice in
            switch notice {
            case .activity(let point): used(stream.unit, at: point)
            case .click(let setting, let first, let second, let point):
                stream.samples.click(first, second: second, setting: setting)
                stream.changed = true
                used(stream.unit, at: point)
            case .interrupted: cancel(stream)
            case .scroll(let wheel, let timing, let velocity):
                used(stream.unit)
                stream.samples.collect(wheel, at: timing, using: stream.plan)
                stream.changed = true
                switch (timing.stage, velocity, stream.unit.settings.glide, link) {
                case (.gesture(.began), _, _, _), (.gesture(.cancelled), _, _, _): cancel(stream)
                case (.gesture(.ended), let speed?, let duration?, let link?) where duration > .zero:
                    stream.time = max(stream.time, timing.timestamp)
                    stream.last = (wheel.location, wheel.flags)
                    do {
                        try stream.synthesis.beginMomentum(velocity: speed, at: stream.time, timeToOneThird: duration)
                        link.setPaused(false)
                    } catch { failed(error, in: stream) }
                default: break
                }
            }
        }
    }

    private func used(_ unit: MotionInput.Unit, at point: CGPoint? = nil) {
        switch active {
        case unit.id where point == nil: break
        default:
            active = unit.id
            changes.continuation.yield(.used(unit, point))
        }
    }

    func publish() {
        let now = SuspendingClock().systemEpoch.duration(to: .now)
        streams.values.lazy.filter(\.changed).forEach { stream in
            do {
                let apply = try stream.samples.projection(trackpad: stream.unit.isTrackpad, at: now)
                changes.continuation.yield(.samples(stream.unit, apply))
            } catch { changes.continuation.yield(.failed(stream.unit, error)) }
            stream.changed = stream.samples.hasPendingNotch
        }
    }

    // --- [DISPLAY CLOCK]

    func advance(_ frame: (UUID, Duration)) {
        synchronize()
        switch generation {
        case frame.0:
            streams.values.lazy.filter(\.pending).forEach { stream in do { try emit(stream, at: frame.1) } catch { failed(error, in: stream) } }
            link?.setPaused(!streams.values.contains(where: \.pending))
        default: break
        }
    }

    private func emit(_ stream: Stream, at target: Duration) throws(any Error) {
        let source = try PointerError.require(source, or: .eventCreation)
        stream.time = max(stream.time, target)
        let delta = try stream.synthesis.advance(to: stream.time)
        let finished = stream.synthesis.isIdle && (link == nil || stream.direct.map { stream.time >= $0.end } != false)
        switch delta {
        case .zero: break
        default:
            let phase: CGEventSource.ScrollPhase = stream.direct == nil ? .momentum(stream.began ? .continuous : .begin) : .direct(stream.began ? .changed : .began)
            try source.postScroll(delta, phase: phase, at: stream.last?.location, flags: stream.last?.flags)
            stream.began = true
        }
        switch stream.direct {
        case _ where finished:
            let ending = stream.began ? source : nil
            try ending?.postScroll(.zero, phase: stream.direct == nil ? .momentum(.end) : .direct(.ended), at: stream.last?.location, flags: stream.last?.flags)
            stream.began = false
            stream.direct = nil
        default: break
        }
    }

    private func failed(_ error: any Error, in stream: Stream) {
        stream.samples.interrupt()
        cancel(stream)
        switch stream.boundary.take() {
        case let boundary?:
            stream.unit.contacts.wheel.store(false, ordering: .releasing)
            stream.unit.contacts.thumb.store(false, ordering: .releasing)
            changes.continuation.yield(.lost(stream.unit, boundary, error))
        case nil: changes.continuation.yield(.failed(stream.unit, error))
        }
    }

    private func cancel(_ stream: Stream) {
        let ending = stream.began ? source : nil
        let phase: CGEventSource.ScrollPhase = stream.direct == nil ? .cancelMomentum : .direct(.cancelled)
        do { try ending?.postScroll(.zero, phase: phase, at: stream.last?.location, flags: stream.last?.flags) } catch { changes.continuation.yield(.failed(stream.unit, error)) }
        stream.synthesis.cancel()
        stream.thumb?.cancel()
        stream.wheel?.cancel()
        stream.previous.removeAll(keepingCapacity: true)
        stream.began = false
        stream.last = nil
        stream.direct = nil
        stream.time = .zero
    }
}
