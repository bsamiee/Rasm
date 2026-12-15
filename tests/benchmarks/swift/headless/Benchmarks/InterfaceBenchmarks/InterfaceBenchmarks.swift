internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Foundation
internal import Interface

// --- [CONSTANTS] -----------------------------------------------------------------------

private let frameTimes: [TimeInterval] = (1...240).map { frame in Double(frame) / 120 }
private let targets: [Double] = frameTimes.map { time in 640 * sin(time * 2.4) + 180 * sin(time * 9.1) }
private let scrollDeltas: [CGFloat] = frameTimes.map { time in CGFloat(14 * cos(time * 5.3) + 3) }
private let presets: [(label: String, parameters: SecondOrderDynamicsParameters)] = [("snappy", .snappy), ("smooth", .smooth), ("bouncy", .bouncy)]

// --- [OPERATIONS] ----------------------------------------------------------------------

private func overlayEvents(overlays: Int) -> [OverlayEvent] {
    let lanes = OverlayLane.allCases
    let mount = UUID()
    let lease = UUID()
    let origin = OverlayInstant()
    let lifetime = Duration.seconds(2)
    let lifecycle = (0..<overlays).flatMap { index -> [OverlayEvent] in
        let lane = lanes[index % lanes.count]
        let defaults = lane.defaults
        let start = origin.advanced(by: lifetime * index)
        let end = start.advanced(by: lifetime)
        let hoverEnd = start.advanced(by: lifetime / 2)
        let id = UUID()
        let request = OverlayRequestState(
            id: id, lane: lane, band: defaults.band, backend: defaults.backend, placement: defaults.placement, priority: 0, queue: defaults.queue, interaction: defaults.interaction,
            timeout: defaults.band == .toast ? hoverEnd.duration(to: end) : nil, hasCloseVeto: defaults.interaction.isModal)
        let close: [OverlayEvent] =
            switch request.backend {
            case _ where request.queue.preemptsLowerPriority: [.acquireLease(id: lease, lane: lane, priority: request.priority + 1, now: end), .releaseLease(id: lease, now: end)]
            case .inWindow where request.timeout != nil:
                [.hoverChanged(id: id, isHovered: true, mountID: mount, now: start), .hoverChanged(id: id, isHovered: false, mountID: mount, now: hoverEnd), .wakeupFired(now: end)]
            case .inWindow where request.hasCloseVeto: [.escapePressed(mountID: mount, now: end), .closeVetoResolved(id: id, reason: .escape, decision: .allow, now: end)]
            case .inWindow: [.escapePressed(mountID: mount, now: end)]
            case .panel where request.interaction.acceptsInput: [.panelEscapePressed(id: id, now: end)]
            case .panel: [.requestDismiss(id: id, reason: .programmatic, disablesAnimations: false, now: end)]
            }
        return [.submit(request, now: start), .install(id: id, mountID: mount, now: start), .didPresent(id: id, mountID: mount, now: start)] + close + [.didRemove(id: id, mountID: mount, now: end)]
    }
    return [.attach(mountID: mount, isActive: true, clickThrough: false, now: origin)] + lifecycle + [.detach(mountID: mount, now: origin.advanced(by: lifetime * overlays))]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = Measurement.current.configuration()
    let trajectory = ["frames": "\(frameTimes.count)"]
    presets.forEach { label, parameters in
        Benchmark("SecondOrderDynamics.sample", configuration: .init(tags: trajectory.merging(["preset": label]) { _, stated in stated })) { _, system in
            blackHole(zip(frameTimes, targets).reduce(SecondOrderDynamics.State<Double>()) { state, frame in system.sample(target: frame.1, at: frame.0, from: state) })
        } setup: {
            SecondOrderDynamics(parameters: parameters)
        }
    }
    Benchmark("BallisticSpring.sample", configuration: .init(tags: trajectory)) { _, spring in
        blackHole(zip(frameTimes, targets).reduce(BallisticSpring.State<Double>()) { state, frame in spring.sample(target: frame.1, at: frame.0, from: state) })
    } setup: {
        BallisticSpring(initialVelocity: 4.5)
    }
    Benchmark("QuarticMomentum.sample", configuration: .init(tags: trajectory)) { _, momentum in
        blackHole(frameTimes.map(momentum.sample))
    } setup: {
        QuarticMomentum(initialVelocity: 1_800)
    }
    Benchmark("ResidualScrollCurve.residual", configuration: .init(tags: trajectory)) { _, curve in
        blackHole(frameTimes.map(curve.residual))
    } setup: {
        ResidualScrollCurve(delta: 64)
    }
    Benchmark("RubberBand.offset", configuration: .init(tags: trajectory)) { _, band in
        blackHole(targets.map { overscroll in band.offset(for: overscroll, dimension: 800) })
    } setup: {
        RubberBand.standard
    }
    Benchmark("PixelStepAccumulator.accumulate", configuration: .init(tags: trajectory)) { _, accumulator in
        blackHole(
            accumulator.map { start in
                scrollDeltas.reduce(into: (accumulator: start, steps: 0)) { state, delta in
                    let stepped = state.accumulator.accumulate(delta)
                    state.steps += stepped
                }.steps
            })
    } setup: {
        PixelStepAccumulator(stepSize: 8)
    }
    [16, 256].forEach { overlays in
        Benchmark("OverlayReducer.reduce", configuration: .init(tags: ["overlays": "\(overlays)"])) { _, events in
            blackHole(events.reduce(into: OverlayReducerState()) { state, event in blackHole(OverlayReducer.reduce(&state, event: event)) })
        } setup: {
            overlayEvents(overlays: overlays)
        }
    }
}
