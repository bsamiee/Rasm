@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct SteppedPlan<Made: Sendable>: Sendable {
    public let stream: Pass.Plan.Stream
    public let made: [Made]
    public let last: SimulationStep
    public let share: Double

    public var pair: (before: Made, after: Made) { last.states(in: made) }

    public func holds(_ role: some RawRepresentable<UInt32>) -> Bool { stream.states(of: role, at: last.index).current != nil }

    public func states(of role: some RawRepresentable<UInt32>) throws(RenderingError) -> (before: any MTLTexture, after: any MTLTexture) {
        let kept = stream.states(of: role, at: last.index)
        switch (kept.before?.texture ?? kept.current?.texture, kept.current?.texture) {
        case (let before?, let after?): return (before, after)
        case (nil, _), (_, nil): throw .refused(.init(.missing, at: "tracked", stating: "This solver keeps no such quantity, as nothing asks for it. Name it among those it tracks"))
        }
    }
}

internal final class StepNote<Value: Sendable>: Sendable {
    private let held = Mutex<(index: Int, value: Value)?>(nil)

    func keep(_ value: Value, at index: Int) { held.withLock { held in held = (index, value) } }

    func value(at index: Int) -> Value? { held.withLock { held in held.flatMap { held in held.index == index ? held.value : nil } } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ComputeEffectSession {
    public func evolve<each Key: Hashable & Sendable, Made: Sendable>(
        _ owner: Any.Type, for key: (repeat each Key), over extent: [Int] = [], keeping parts: [Int] = [], clock: SimulationClock, to time: Double, retakes: Bool = false,
        decidedBy past: (@Sendable (SimulationStep) -> Pass.Plan.Past?)? = nil, into graph: inout PassGraph, making make: (Allocator) throws(RenderingError) -> Made,
        opening open: (Made, Pass.Plan.Stream) throws(RenderingError) -> Pass.Plan,
        plan: (SimulationStep, (before: Made, after: Made), Pass.Plan.Stream, inout PassGraph) throws(RenderingError) -> Pass.Plan
    ) throws(RenderingError) -> SteppedPlan<Made> {
        let (state, last, share) = try evolve(
            owner, for: key, over: extent, keeping: parts, clock: clock, to: time, retakes: retakes, decidedBy: past, into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = Pass.Plan.Stream()
                let made = try (0..<2).map { _ throws(RenderingError) in try make(allocator) }
                try stream.allocate(open(made[0], stream), on: allocator.device, reusing: allocator.earlier)
                allocator.track(stream.allocations)
                return (stream: stream, made: made)
            },
            step: { state, step, graph throws(RenderingError) in
                let next = try plan(step, step.states(in: state.made), state.stream, &graph)
                try graph.encode(next)
            }, waiting: { state, step, graph throws(RenderingError) in _ = try plan(step, step.states(in: state.made), state.stream, &graph) })
        return SteppedPlan(stream: state.stream, made: state.made, last: last, share: share)
    }
}
