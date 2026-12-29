internal import Algorithms
internal import Containers
internal import CoreGraphics
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol Simulated {
    var clock: SimulationClock { get }
    var drivers: EffectDriver { get }
}

public struct Evolved<State: Sendable>: Sendable {
    public let state: State
    public let last: SimulationStep
    public let share: Double
}

private struct SolverLane: Hashable, Sendable { let index: Int }

struct SolverSeat: Hashable, Sendable {
    let slot: ComputeEffectSession.Slot
    let place: ComputeEffectSession.Identity
    let reader: ComputeEffectSession.Slot?
}

struct SolverReader: Sendable {
    let slot: ComputeEffectSession.Slot
    let time: Double
    let takes: Bool
    var isExact = true
}

final class SolverRun: Sendable {
    let identity: ComputeEffectSession.Identity
    let extent: [Int]
    let memory: [any MTLAllocation]
    let kept: [[any MTLAllocation]]
    let courses: Mutex<(submitted: SolverCourse, recorded: SolverCourse)>

    init(_ identity: ComputeEffectSession.Identity, over extent: [Int], in memory: [any MTLAllocation], keeping kept: [[any MTLAllocation]], after earlier: SolverRun?) {
        (self.identity, self.extent, self.memory, self.kept) = (identity, extent, memory, kept)
        let course = earlier.map { earlier in earlier.courses.withLock { courses in courses.submitted }.moved(from: earlier.memory, over: earlier.extent, keeping: kept.count) }
        let start = course ?? SolverCourse(keeping: kept.count)
        courses = Mutex((submitted: start, recorded: start))
    }
}

final class StepNote<Value: Sendable>: Sendable {
    private let held = Mutex<(index: Int, value: Value)?>(nil)

    func keep(_ value: Value, at index: Int) { held.withLock { held in held = (index, value) } }

    func value(at index: Int) -> Value? { held.withLock { held in held.flatMap { held in held.index == index ? held.value : nil } } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEPS]

extension ComputeEffectSession {
    func solver(_ owner: Any.Type, as id: Int, of settings: Identity, in graph: borrowing PassGraph) throws(RenderingError) -> ComputeEffectSession {
        let (own, isOpen) = (shared.instance(id), graph.isPrepared(storage))
        let slot = Slot(scope: own.scope, owner: ObjectIdentifier(owner))
        let known = storage.held.withLock { held in
            held.solvers = isOpen ? held.solvers : [:]
            return exchange(&held.solvers[slot], with: settings)
        }
        try RenderingError.require(
            known.map { known in known == settings } ?? true, .repeated, at: "id",
            stating: "Two solvers of the type \(owner) differ and would share the state of id \(id). Give one of them an id of its own")
        return own
    }

    public func evolve<State: Sendable>(
        _ owner: Any.Type, for key: Identity, over extent: [Int] = [], keeping parts: [Int] = [], clock: SimulationClock, to time: Double, retakes: Bool = false,
        decidedBy past: (@Sendable (SimulationStep) -> Pass.Plan.Past?)? = nil, into graph: inout PassGraph, make: (Allocator) throws(RenderingError) -> State,
        step: (State, SimulationStep, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) -> Evolved<State> {
        let (reader, sought, seat, taken) = storage.held.withLock { held in
            let seat = SolverSeat(slot: Slot(scope: scope, owner: ObjectIdentifier(owner)), place: stage.place, reader: held.reader?.slot)
            return (held.reader, held.sought, seat, held.seats[seat])
        }
        let (shown, aim) = (reader?.time ?? time, sought.map { screen in stage.time(at: screen) })
        try RenderingError.require(clock.reaches(time) && (aim.map(clock.reaches) ?? true), .parameters)
        let lane = taken?.lane ?? 0
        let own = sought == nil || lane == 0 ? self : instance(SolverLane(index: lane))
        let (state, run) = try own.running(owner, for: key, over: extent, keeping: parts, snapshots: clock.mostSnapshots, in: graph, make: make)
        let (isOpen, again) = (graph.isPrepared(storage), graph.isPrepared(run))
        var course = run.courses.withLock { courses in again ? courses.recorded : courses.submitted }
        let (goal, moment) = (aim ?? shown, aim ?? time)
        let isBack: Bool = moment < (taken?.moment ?? course.aim)
        let isAwaited: Bool = aim.map { aim in reader?.takes ?? (clock.tick(reaching: time) >= clock.tick(reaching: aim)) } ?? false
        let isPassed: Bool = isAwaited && !isBack && course.isAhead(of: time, by: clock)
        let isShared = storage.held.withLock { held in
            held.seats[seat] = (lane: lane, moment: moment)
            return held.seats.contains { other, held in other.slot == seat.slot && other != seat && held.lane == lane }
        }
        switch isPassed && isShared {
        case true:
            storage.held.withLock { held in
                let lanes = held.seats.compactMap { other, held in other.slot == seat.slot ? held.lane : nil }
                held.seats[seat] = (lane: (lanes.max() ?? 0) + 1, moment: moment)
            }
            return try evolve(owner, for: key, over: extent, keeping: parts, clock: clock, to: time, retakes: retakes, decidedBy: past, into: &graph, make: make, step: step)
        case false: ()
        }
        storage.held.withLock { held in
            let earlier: [(scope: ComputeEffectSession.Identity, run: SolverRun)] = isOpen ? held.evolved : []
            held.evolved = again ? earlier : earlier + [(scope: own.scope, run: run)]
        }
        graph.onSubmission(of: storage) { [storage] in withExtendedLifetime(storage) {} }
        graph.onSubmission(of: run) { run.courses.withLock { courses in courses.submitted = courses.recorded } }
        let isStill = !again && course.aim == goal
        func passes(of next: SimulationStep, takes: Bool = true) throws(RenderingError) -> (passes: [Pass], isExact: Bool) {
            let asking = SolverReader(slot: Slot(scope: own.scope, owner: ObjectIdentifier(owner)), time: shown, takes: takes)
            let outer = storage.held.withLock { held in exchange(&held.reader, with: asking) }
            defer { storage.held.withLock { held in held.reader = outer } }
            let passes = try step(state, next, &graph)
            return (passes, storage.held.withLock { held in held.reader?.isExact ?? true })
        }
        func take(_ next: SimulationStep, along way: SolverCourse.Way? = nil) throws(RenderingError) {
            let read = try passes(of: next, takes: way?.counts ?? true)
            try EffectLibrary.encode(read.passes, into: &graph, label: String(describing: owner))
            course.take(next, along: way, isExact: read.isExact)
        }
        _ = try course.origin.map { origin throws(RenderingError) in
            let start = course.reached?.step.time ?? time
            let whole = [SimulationStep(index: 0, time: start, seconds: 0), SimulationStep(index: 1, time: start, seconds: 1 / clock.stepsPerSecond)]
            _ = try (origin.extent == extent ? [] : whole).map { next throws(RenderingError) in try EffectLibrary.encode(passes(of: next).passes, into: &graph) }
            try Self.copy(origin.memory, to: run.memory, into: &graph)
        }
        course.origin = nil
        let latest: Double? =
            switch (isBack, isAwaited, isPassed) {
            case (true, true, _), (false, _, true): time
            case (true, false, _): max(time, goal)
            case (false, _, false): nil
            }
        course.begin(at: time, aiming: goal, by: clock, on: stage, toward: sought, again: again, backTo: latest)
        let way = course.way(to: time, needed: isAwaited && reader != nil, remembering: past)
        let steps = way.map { way in course.steps(along: way, until: time, needed: sought == nil ? nil : reader?.takes) }
        switch (way?.begins, way?.slot) {
        case (true?, _): course.leave()
        case (_, let slot?):
            try Self.copy(run.kept[slot], to: run.memory, into: &graph)
            course.restore(slot)
        case (_, nil): ()
        }
        _ = try steps?.map { next throws(RenderingError) in
            try take(next, along: way)
            _ = try course.slot(for: next).map { slot throws(RenderingError) in
                try Self.copy(run.memory, to: run.kept[slot], into: &graph)
                course.keep(in: slot)
            }
        }
        let isWaiting: Bool = sought != nil && !course.isExact(at: time) && !course.isAhead(of: time, by: clock)
        switch (steps?.isEmpty ?? true, isWaiting, course.reached) {
        case (true, true, _): _ = try passes(of: clock.step(reaching: time), takes: false)
        case (true, false, let state?) where retakes && isStill: try take(state.step)
        case _: ()
        }
        let isExact = course.isExact(at: time)
        run.courses.withLock { [course] courses in courses.recorded = course }
        storage.held.withLock { held in
            let wasExact = held.reader?.isExact == true
            held.reader?.isExact = isExact && wasExact
        }
        return Evolved(state: state, last: course.reached?.step ?? SimulationStep(index: 0, time: time, seconds: 0), share: course.share(at: time))
    }

    private func running<State: Sendable>(
        _ owner: Any.Type, for identity: Identity, over extent: [Int], keeping parts: [Int], snapshots: Int, in graph: borrowing PassGraph, make: (Allocator) throws(RenderingError) -> State
    ) throws(RenderingError) -> (state: State, run: SolverRun) {
        let (slot, revision) = (Slot(scope: scope, owner: ObjectIdentifier(owner)), graph.historyRevision)
        let (prior, history) = storage.held.withLock { held in (held.revision == revision ? held.resources[slot]?.value : nil, held.history) }
        let earlier = (prior as? (state: State, run: SolverRun)).flatMap { prior in prior.run.identity == identity && !prior.run.memory.isEmpty ? prior.run : nil }
        return try resources(of: owner, for: .init(identity, extent, parts, history, snapshots), in: graph) { allocator throws(RenderingError) in
            let running = Allocator(on: device, continuing: earlier.flatMap { earlier in earlier.extent == extent ? earlier.memory : nil } ?? [])
            let state = try make(running)
            let memory = running.memory
            let bytes = memory.reduce(0) { total, allocation in total + allocation.allocatedSize }
            let kept = try (0..<(bytes > 0 ? min(history / bytes, snapshots) : 0)).map { _ throws(RenderingError) -> [any MTLAllocation] in
                let copy = Allocator(on: device)
                _ = try make(copy)
                return copy.memory
            }
            allocator.track(memory + kept.flatMap(\.self))
            return (state: state, run: SolverRun(identity, over: extent, in: memory, keeping: kept, after: earlier))
        }
    }

    private static func copy(_ sources: [any MTLAllocation], to targets: [any MTLAllocation], into graph: inout PassGraph) throws(RenderingError) {
        func label(of allocation: any MTLAllocation) -> String? { (allocation as? any MTLResource)?.label }
        let held = Dictionary(grouping: sources, by: label)
        let pairs = Dictionary(grouping: targets, by: label).flatMap { label, targets in zip(held[label] ?? [], targets) }.filter { source, target in source !== target }
        let usages = pairs.flatMap { source, target in [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: target, access: .write(stages: .blit))] }
        try graph.computePass(label: "Effects.Simulation.copy", usages: usages) { scope throws(RenderingError) in
            pairs.forEach { source, target in
                switch (source, target) {
                case (let source as any MTLBuffer, let target as any MTLBuffer) where source.length == target.length:
                    scope.encoder.copy(sourceBuffer: source, sourceOffset: 0, destinationBuffer: target, destinationOffset: 0, size: source.length)
                case (let source as any MTLTexture, let target as any MTLTexture) where source.pixelFormat == target.pixelFormat:
                    let (width, height, depth) = (min(source.width, target.width), min(source.height, target.height), min(source.depth, target.depth))
                    product(0..<min(source.mipmapLevelCount, target.mipmapLevelCount), 0..<min(source.arrayLength, target.arrayLength)).forEach { level, slice in
                        scope.encoder.copy(
                            sourceTexture: source, sourceSlice: slice, sourceLevel: level, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                            sourceSize: MTLSize(width: max(1, width >> level), height: max(1, height >> level), depth: max(1, depth >> level)), destinationTexture: target, destinationSlice: slice,
                            destinationLevel: level, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                    }
                default: ()
                }
            }
        }
    }

    // --- [SEEKING]

    private var evolved: [SolverRun] { storage.held.withLock { state in state.evolved.compactMap { entry in entry.scope.lies(in: scope) ? entry.run : nil } } }

    public var isBehind: Bool { evolved.contains { run in run.courses.withLock { courses in courses.submitted.behind > 0 } } }

    public func nextStep(toward time: Double, looping seconds: Double? = nil, after shown: Double? = nil) -> Double? {
        evolved.compactMap { run in run.courses.withLock { courses in courses.submitted.next(toward: time, looping: seconds, after: shown) } }.min()
    }

    @discardableResult public func render<Value, Failure: Error>(_ frame: EffectFrame, _ submit: (EffectFrame) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let (time, loop) = (frame.context.time, frame.context.loop)
        let outer = storage.held.withLock { state in exchange(&state.sought, with: time) }
        defer { storage.held.withLock { state in state.sought = outer } }
        func following(_ shown: Double) async throws(Failure) -> (time: Double, value: Value)? {
            switch nextStep(toward: time, looping: loop, after: shown) ?? (shown == time ? nil : time) {
            case let next?: (time: next, value: try await submit(frame.at(next)))
            case nil: nil
            }
        }
        let first = nextStep(toward: time, looping: loop) ?? time
        var shown = (time: first, value: try await submit(frame.at(first)))
        while let next = try await following(shown.time) { shown = next }
        return shown.value
    }
}

extension Pass.Plan.Stream.Snapshot {
    public func textures(of role: some RawRepresentable<UInt32>, at step: SimulationStep) throws(RenderingError) -> (before: any MTLTexture, after: any MTLTexture) {
        let kept = states(of: role, at: step.index)
        switch (kept.before?.texture ?? kept.current?.texture, kept.current?.texture) {
        case (let before?, let after?): return (before, after)
        case (nil, _), (_, nil): throw .refused(.init(.missing, at: "tracked", stating: "This solver keeps no such quantity, as nothing asks for it. Name it among those it tracks"))
        }
    }
}

// --- [LOOPS]

extension [(field: Field, share: Float)] { fileprivate var mixed: Field { dropFirst().reduce(self[0].field) { shown, next in shown.combined(.over, with: next.field, share: next.share) } } }

extension EffectFrame {
    var inClip: Self { context.overlap == nil ? self : with { frame in (frame.context.time, frame.context.overlap) = (context.looped(context.time), nil) } }

    fileprivate func parts(of effect: Any, reading textures: EffectTextures) throws(RenderingError) -> [(textures: EffectTextures, frame: Self, share: Float)] {
        let clock = (effect as? any Simulated).flatMap { simulated in simulated.drivers.contains(.clock) ? simulated.clock : nil }
        switch (clock, context.loop) {
        case (let clock?, let seconds?) where context.overlap == nil && seconds > 0:
            let overlap = min(max(clock.loopOverlap, 0), seconds)
            let turn = (context.time / seconds).rounded(.down)
            let left = seconds * (turn + 1) - context.time
            let isOver = left <= overlap + 1e-9
            let rising = Float(max(0, 1 - left / max(overlap, .leastNormalMagnitude))).eased
            return try (isOver ? [turn, turn + 1] : [turn]).map { part throws(RenderingError) in
                let index =
                    switch Int(exactly: part) {
                    case let number?: number
                    case nil: throw RenderingError.unmet(.parameters)
                    }
                let shift = seconds * part - overlap
                return (
                    textures.with { held in held.session = textures.session.staged { stage in (stage.shift, stage.turn) = (shift, index) } },
                    with { frame in (frame.context.time, frame.context.overlap) = (context.time - shift, overlap) }, part == turn ? 1 : rising
                )
            }
        case (.some, _): return [(textures, self, 1)]
        case (nil, _): return [(textures, inClip, 1)]
        }
    }
}

extension FieldSource {
    func looped(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        try frame.parts(of: self, reading: textures).map { part throws(RenderingError) in (field: try field(reading, of: part.textures, in: part.frame, into: &graph), share: part.share) }.mixed
    }
}

extension PassGraph {
    mutating func looped(_ effect: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        let parts = try frame.parts(of: effect, reading: textures)
        switch parts.count {
        case 1: try draw(effect, parts[0].textures, in: parts[0].frame)
        default:
            let drawn = try parts.map { part throws(RenderingError) in
                let picture = try effectTexture(like: textures.destination, label: "Effects.Loop")
                try draw(effect, part.textures.with { held in held.destination = picture }, in: part.frame)
                return (field: Field.picture(.texture(picture), sampling: .nearest), share: part.share)
            }
            try encode(Pass.fields([FieldTarget(drawn.mixed, into: textures.destination)], over: FieldBox(SIMD2(1, 1))).passes)
        }
    }

    private mutating func draw(_ effect: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        switch (effect is any LayerEffect ? frame.layer : nil, textures.source) {
        case (let layer?, let source?):
            let (light, size) = (try cut(source, to: layer), SIMD2(layer.size.width, layer.size.height))
            let drawn = try effectTexture(like: textures.destination, size: size, label: "Effects.Layer", usage: [.shaderRead, .shaderWrite, .renderTarget])
            let own = frame.with { own in (own.bounds.origin, own.canvas) = (.zero, nil) }
            try effect.encode(textures.with { held in (held.source, held.destination) = (light, drawn) }, in: own, into: &self)
            try transferEffect(source, into: textures.destination, context: frame.context)
            try encode(.copy(from: drawn, to: textures.destination, at: layer.origin))
        case (_, _): try effect.encode(textures, in: frame, into: &self)
        }
    }
}
