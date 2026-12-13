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

// --- [FIXTURES]

private func overlayEvents(overlays: Int) -> [OverlayEvent] {
    let lanes: [OverlayLane] = [.toast, .banner, .popover, .hud, .dialog, .floatingPanel]
    let mount = UUID(uuid: (0x10, 0x20, 0x30, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    let lease = UUID(uuid: (0xCC, 0xDD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3))
    let origin = OverlayInstant()
    let instants = (0...overlays + 64).map { frame in origin.advanced(by: .milliseconds(16 * frame)) }
    let requests: [OverlayRequestState] = (0..<overlays).map { index in
        let lane = lanes[index % lanes.count]
        let defaults = lane.defaults
        let debounceKey: String? = index.isMultiple(of: 7) ? "group-\(index % 4)" : nil
        return OverlayRequestState(
            id: UUID(uuid: (0xAA, 0xBB, UInt8(index >> 8 & 0xFF), UInt8(index & 0xFF), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2)), lane: lane, band: defaults.band, backend: defaults.backend,
            placement: defaults.placement, priority: index * 7 % 11, queue: defaults.queue, interaction: defaults.interaction, debounceKey: debounceKey,
            debounce: debounceKey == nil ? .zero : .milliseconds(40), timeout: index.isMultiple(of: 3) ? .seconds(2) : nil, requiresTwoStageEscape: index.isMultiple(of: 5),
            hasCloseVeto: index.isMultiple(of: 9))
    }
    let lifecycle: [OverlayEvent] = requests.enumerated().flatMap { index, request -> [OverlayEvent] in
        let now = instants[index + 1]
        let installed: [OverlayEvent] = request.backend == .inWindow ? [.install(id: request.id, mountID: mount, now: now)] : []
        let hovered: [OverlayEvent] =
            index.isMultiple(of: 4) ? [.hoverChanged(id: request.id, isHovered: true, mountID: mount, now: now), .hoverChanged(id: request.id, isHovered: false, mountID: mount, now: now)] : []
        let leased: [OverlayEvent] = index.isMultiple(of: 8) ? [.acquireLease(id: lease, lane: request.lane, priority: 5, now: now), .releaseLease(id: lease, now: now)] : []
        let escaped: [OverlayEvent] = index.isMultiple(of: 5) ? [.escapePressed(mountID: mount, now: now)] : []
        let vetoed: [OverlayEvent] = request.hasCloseVeto ? [.closeVetoResolved(id: request.id, reason: .programmatic, decision: .allow, now: now)] : []
        return [.submit(request, now: now)] + installed + [.didPresent(id: request.id, mountID: mount, now: now)] + hovered + leased + escaped + [
            .requestDismiss(id: request.id, reason: .programmatic, disablesAnimations: false, now: now)
        ] + vetoed + [.didRemove(id: request.id, mountID: mount, now: now)]
    }
    let idle: [OverlayEvent] = instants.suffix(64).map { now in .wakeupFired(now: now) }
    return [.attach(mountID: mount, isActive: true, clickThrough: false, now: instants[0])] + lifecycle + [
        .dismissAll(lane: nil, now: instants[overlays]), .setRenderActivity(.paused, now: instants[overlays])
    ] + idle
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
