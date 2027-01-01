internal import Algorithms
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol Simulated {
    var clock: SimulationClock { get }
    var drivers: EffectDriver { get }
}

extension SurfaceEffect where Self: ComputeEffect & Simulated { public func passes(in _: EffectFrame) -> [EffectPass] { [.drawn(by: self)] } }

public struct Evolved<State: Sendable>: Sendable {
    public let state: State
    public let last: SimulationStep
    public let share: Double
}

private struct SolverTrack: Hashable, Sendable { let index: Int }

struct SolverMemory: Sendable {
    var resources: [any MTLAllocation] = []
    var streams: [Pass.Plan.Stream] = []

    var allocations: [any MTLAllocation] { resources + streams.flatMap(\.allocations) }
}

extension SolverMemory {
    fileprivate func copy(to target: Self, into graph: inout PassGraph) throws(RenderingError) {
        func held(by memory: Self) -> [any MTLAllocation] { memory.resources + memory.streams.flatMap { stream in stream.recorded(in: graph).allocations } }
        let (kept, places) = (held(by: self), held(by: target))
        try RenderingError.require(kept.count == places.count, .matchingExtent)
        let pairs = zip(kept, places).filter { source, target in source !== target }
        let usages = pairs.flatMap { source, target in [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: target, access: .write(stages: .blit))] }
        try graph.computePass(label: "Effects.Simulation.copy", usages: usages) { scope throws(RenderingError) in
            try pairs.forEach { source, target throws(RenderingError) in
                switch (source, target) {
                case (let source as any MTLBuffer, let target as any MTLBuffer) where source.length == target.length:
                    scope.encoder.copy(sourceBuffer: source, sourceOffset: 0, destinationBuffer: target, destinationOffset: 0, size: source.length)
                case (let source as any MTLTexture, let target as any MTLTexture) where source.pixelFormat == target.pixelFormat && source.textureType == target.textureType:
                    let (width, height, depth) = (min(source.width, target.width), min(source.height, target.height), min(source.depth, target.depth))
                    product(0..<min(source.mipmapLevelCount, target.mipmapLevelCount), 0..<min(source.arrayLength, target.arrayLength)).forEach { level, slice in
                        scope.encoder.copy(
                            sourceTexture: source, sourceSlice: slice, sourceLevel: level, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                            sourceSize: MTLSize(width: max(1, width >> level), height: max(1, height >> level), depth: max(1, depth >> level)), destinationTexture: target, destinationSlice: slice,
                            destinationLevel: level, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                    }
                case (_, _): throw .unmet(.matchingExtent)
                }
            }
        }
    }
}

final class SolverRun: Sendable {
    let identity: ComputeEffectSession.Identity
    let extent: [Int]
    let memory: SolverMemory
    let kept: [SolverMemory]
    let submitted: Mutex<SolverCourse>

    init(_ identity: ComputeEffectSession.Identity, over extent: [Int], in memory: SolverMemory, keeping kept: [SolverMemory], after earlier: SolverRun?) {
        (self.identity, self.extent, self.memory, self.kept) = (identity, extent, memory, kept)
        let course = earlier.map { earlier in earlier.submitted.withLock(\.self).moved(from: earlier.memory, over: earlier.extent, keeping: kept.count) }
        submitted = Mutex(course ?? SolverCourse(keeping: kept.count))
    }
}

struct SolverSeat: Hashable, Sendable {
    let slot: ComputeEffectSession.Slot
    let place: ComputeEffectSession.Identity
    let reader: ComputeEffectSession.Slot?
}

struct SolverTurn: Sendable {
    struct Active: Sendable {
        let scope: ComputeEffectSession.Identity
        let run: SolverRun
        let course: SolverCourse
    }

    let revision: UInt64
    var seats: [SolverSeat: (track: Int, moment: Double)] = [:]
    var active: [Active] = []
    var settings: [ComputeEffectSession.Slot: ComputeEffectSession.Identity] = [:]

    func course(of run: SolverRun) -> SolverCourse? { active.first { entry in entry.run === run }?.course }

    mutating func keep(_ course: SolverCourse, of run: SolverRun, in scope: ComputeEffectSession.Identity) {
        let place = active.firstIndex { entry in entry.run === run } ?? active.endIndex
        active.replaceSubrange(place..<min(place + 1, active.endIndex), with: CollectionOfOne(Active(scope: scope, run: run, course: course)))
    }

    func without(_ scope: ComputeEffectSession.Identity) -> Self {
        let kept = seats.filter { seat, _ in !seat.slot.scope.lies(in: scope) && seat.reader?.scope.lies(in: scope) != true }
        return Self(revision: revision, seats: kept, active: active.filter { entry in !entry.scope.lies(in: scope) }, settings: settings.filter { slot, _ in !slot.scope.lies(in: scope) })
    }
}

final class SolverSchedule: Sendable {
    final class Recording: Sendable {
        let revision: UInt64
        let turn: Mutex<SolverTurn>

        init(_ initial: SolverTurn) {
            revision = initial.revision
            turn = Mutex(initial)
        }
    }

    private struct Pursuit {
        let screen: Double
        var seen: Set<[SolverCourse.Mark]> = []
        var isStalled = false
    }

    private struct State {
        var submitted = SolverTurn(revision: 0)
        weak var recording: Recording?
        var removed: Set<ComputeEffectSession.Identity> = []
        var pursuit: Pursuit?
    }

    private let held = Mutex(State())

    var submitted: SolverTurn { held.withLock(\.submitted) }

    func bind(to revision: UInt64) {
        held.withLock { held in
            held = held.submitted.revision == revision ? held : State(submitted: SolverTurn(revision: revision), recording: held.recording?.revision == revision ? held.recording : nil)
        }
    }

    func evict(_ scope: ComputeEffectSession.Identity) {
        held.withLock { held in
            held.submitted = held.submitted.without(scope)
            held.pursuit = nil
            held.recording = scope.isEmpty ? nil : held.recording
            held.removed = held.recording == nil ? [] : held.removed.union([scope])
        }
    }

    func recording(in graph: inout PassGraph) throws(RenderingError) -> Recording {
        let revision = graph.historyRevision
        return try held.withLock { held throws(RenderingError) in
            switch held.recording {
            case let recording?:
                try RenderingError.require(graph.isPrepared(recording), .exclusiveFrame)
                return recording
            case nil:
                let recording = Recording(SolverTurn(revision: revision, seats: held.submitted.revision == revision ? held.submitted.seats : [:]))
                held.recording = recording
                held.removed.removeAll()
                graph.onSubmission(of: recording) { [self] in publish(recording) }
                return recording
            }
        }
    }

    private func publish(_ recording: Recording) {
        let turn = recording.turn.withLock(\.self)
        let previous = held.withLock { held -> SolverTurn? in
            switch held.recording {
            case let current? where current === recording && held.submitted.revision == turn.revision:
                held.recording = nil
                let submitted = held.removed.reduce(turn) { turn, scope in turn.without(scope) }
                held.removed.removeAll()
                submitted.active.forEach { entry in entry.run.submitted.withLock { course in course = entry.course } }
                return exchange(&held.submitted, with: submitted)
            case .some, nil: return nil
            }
        }
        extendLifetime(previous)
    }

    func isStalled(toward screen: Double) -> Bool { held.withLock { held in held.pursuit?.screen == screen && held.pursuit?.isStalled == true } }

    func pursue(_ screen: Double, reaching marks: [SolverCourse.Mark], toward next: Double?) {
        held.withLock { held in
            held.pursuit = held.pursuit?.screen == screen ? held.pursuit : Pursuit(screen: screen)
            let advances = held.pursuit?.seen.insert(marks).inserted
            held.pursuit?.isStalled = advances == false && next != nil
        }
    }

    func settle() { held.withLock { held in held.pursuit = nil } }
}

final class SolverReader: Sendable {
    enum Action { case seek, start, advance }

    @TaskLocal static var current: SolverReader?

    let schedule: SolverSchedule
    let slot: ComputeEffectSession.Slot
    let time: Double
    let action: Action
    private let within: SolverReader?
    private let exact = Atomic(true)

    init(of schedule: SolverSchedule, in slot: ComputeEffectSession.Slot, at time: Double, for action: Action, within: SolverReader?) {
        (self.schedule, self.slot, self.time, self.action, self.within) = (schedule, slot, time, action, within)
    }

    var takes: Bool { action == .advance }
    var isExact: Bool { exact.load(ordering: .relaxed) }

    func combine(_ isExact: Bool) { exact.logicalAnd(isExact, ordering: .relaxed) }

    func steps(_ slot: ComputeEffectSession.Slot) -> Bool { self.slot == slot || within?.steps(slot) == true }
}

private struct SoughtScreen: Sendable {
    @TaskLocal static var current: SoughtScreen?

    let time: Double
    let schedule: SolverSchedule
}

final class SubmittedValue<Value: Sendable>: Sendable {
    private let held: Mutex<(submitted: Value, recorded: Value)>

    init(_ value: Value) { held = Mutex((value, value)) }

    func value(in graph: borrowing PassGraph) -> Value {
        let isOpen = graph.isPrepared(self)
        return held.withLock { held in isOpen ? held.recorded : held.submitted }
    }

    func keep(_ value: Value, in graph: inout PassGraph) {
        held.withLock { held in held.recorded = value }
        graph.onSubmission(of: self) { [self] in held.withLock { held in held.submitted = value } }
    }

    func keep<Entry: Sendable>(_ entry: Entry, at step: Int, in graph: inout PassGraph) where Value == [Int: Entry] {
        let before = value(in: graph).filter { index, _ in index == step - 1 }
        keep(before.merging([step: entry]) { _, entry in entry }, in: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOLVERS]

extension ComputeEffectSession {
    public var isBehind: Bool { active.contains { entry in entry.course.behind > 0 } }
    private var active: some Sequence<SolverTurn.Active> { storage.solvers.submitted.active.lazy.filter { [scope] entry in entry.scope.lies(in: scope) } }

    func solver(_ owner: Any.Type, as id: Int, of settings: Identity, in graph: inout PassGraph) throws(RenderingError) -> ComputeEffectSession {
        let own = shared.instance(id)
        let slot = Slot(scope: own.scope, owner: ObjectIdentifier(owner))
        let recording = try storage.solvers.recording(in: &graph)
        let known = recording.turn.withLock { $0.settings[slot] }
        try RenderingError.require(
            known.map { known in known == settings } ?? true, .repeated, at: "id",
            stating: "Two solvers of the type \(owner) differ and would share the state of id \(id). Give one of them an id of its own")
        recording.turn.withLock { turn in turn.settings[slot] = settings }
        return own
    }

    public func evolve<State: Sendable>(
        _ owner: Any.Type, for key: Identity, over extent: [Int] = [], keeping parts: [Int] = [], clock: SimulationClock, to time: Double, retakes: Bool = false,
        decidedBy past: (@Sendable (SimulationStep) throws(RenderingError) -> Pass.Plan.Past)? = nil, into graph: inout PassGraph, make: (Allocator) throws(RenderingError) -> State,
        step: (State, SimulationStep, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) -> Evolved<State> {
        try RenderingError.checkCancellation()
        let schedule = storage.solvers
        let reader = SolverReader.current.flatMap { reader in reader.schedule === schedule ? reader : nil }
        let sought = SoughtScreen.current.flatMap { screen in screen.schedule === schedule ? screen.time : nil }
        let slot = Slot(scope: scope, owner: ObjectIdentifier(owner))
        let (shown, aim) = (reader?.time ?? time, sought.map { screen in stage.time(at: screen) })
        let (goal, moment) = (aim ?? shown, aim ?? time)
        try RenderingError.require(clock.reaches(time) && (aim.map(clock.reaches) ?? true), .parameters)
        try RenderingError.require(reader?.steps(slot) != true, .circular, at: "id", stating: "The solver \(owner) waits for a field that waits for the same solver")
        try RenderingError.require(
            sought.map(schedule.isStalled) != true, .unfit, at: "time", stating: "The solvers of this picture ask for the same moments again without coming closer to \(sought ?? time) s")

        let seat = SolverSeat(slot: slot, place: stage.place, reader: reader?.slot)
        let recording = try schedule.recording(in: &graph)
        let turn = recording.turn.withLock(\.self)
        let taken = turn.seats[seat]
        let track = taken?.track ?? 0
        let own = sought == nil || track == 0 ? self : instance(SolverTrack(index: track))
        let (state, run) = try own.running(owner, for: key, over: extent, keeping: parts, snapshots: clock.mostSnapshots, in: graph, make: make)
        let again = turn.course(of: run)
        let course = again ?? run.submitted.withLock(\.self)

        let isBack: Bool = moment < (taken?.moment ?? course.aim)
        let isAwaited: Bool = aim.map { aim in reader?.takes ?? (clock.tick(reaching: time) >= clock.tick(reaching: aim)) } ?? false
        let isPassed: Bool = isAwaited && !isBack && course.isAhead(of: time, by: clock)
        let beside = turn.seats.lazy.compactMap { other, position in other.slot == slot && other != seat ? position.track : nil }
        switch beside.max() {
        case let last? where isPassed && beside.contains(track):
            recording.turn.withLock { turn in turn.seats[seat] = (track: max(last, track) + 1, moment: moment) }
            return try evolve(owner, for: key, over: extent, keeping: parts, clock: clock, to: time, retakes: retakes, decidedBy: past, into: &graph, make: make, step: step)
        case .some, nil:
            recording.turn.withLock { turn in
                turn.seats[seat] = (track: track, moment: moment)
                turn.keep(course, of: run, in: own.scope)
            }
        }

        let latest: Double? =
            switch (isBack, isAwaited, isPassed) {
            case (true, true, _), (false, _, true): time
            case (true, false, _): max(time, goal)
            case (false, _, false): nil
            }
        func passes(of next: SimulationStep, for action: SolverReader.Action = .advance) throws(RenderingError) -> (passes: [Pass], isExact: Bool) {
            try RenderingError.checkCancellation()
            let asking = SolverReader(of: schedule, in: slot, at: shown, for: action, within: reader)
            let passes = try SolverReader.$current.withValue(asking) { Result { () throws(RenderingError) in try step(state, next, &graph) } }.get()
            return (passes, asking.isExact)
        }
        func taking(_ next: SimulationStep, along way: SolverCourse.Way? = nil, in course: inout SolverCourse) throws(RenderingError) {
            let read = try passes(of: next, for: way?.action ?? .advance)
            try EffectLibrary.encode(read.passes, into: &graph, label: String(describing: owner))
            course.take(next, along: way, isExact: read.isExact)
        }
        func advanced(_ held: SolverCourse) throws(RenderingError) -> SolverCourse {
            var course = held
            switch course.origin {
            case let origin?:
                let start = course.reached?.step.time ?? time
                try (0..<(origin.extent == extent ? 0 : 2)).forEach { index throws(RenderingError) in
                    let next = SimulationStep(index: index, time: start, seconds: index == 0 ? 0 : 1 / clock.stepsPerSecond)
                    try EffectLibrary.encode(passes(of: next).passes, into: &graph)
                }
                try origin.memory.copy(to: run.memory, into: &graph)
                course.origin = nil
            case nil: break
            }
            course.begin(at: time, aiming: goal, by: clock, on: stage, toward: sought, again: again != nil, backTo: latest)
            let way = try course.way(to: time, needed: isAwaited && reader != nil, remembering: past)
            let steps = way.map { way in course.steps(along: way, until: time, needed: sought == nil ? nil : reader?.takes) }
            switch (way?.begins, way?.slot) {
            case (true?, _): course.leave()
            case (_, let slot?):
                try run.kept[slot].copy(to: run.memory, into: &graph)
                course.restore(slot)
            case (_, nil): break
            }
            try steps?.forEach { next throws(RenderingError) in
                try taking(next, along: way, in: &course)
                switch course.slot(for: next) {
                case let slot?:
                    try run.memory.copy(to: run.kept[slot], into: &graph)
                    course.keep(in: slot)
                case nil: break
                }
            }
            let isWaiting: Bool = sought != nil && !course.isExact(at: time) && !course.isAhead(of: time, by: clock)
            switch (steps?.isEmpty ?? true, isWaiting, course.reached) {
            case (true, true, _): _ = try passes(of: clock.step(reaching: time), for: .seek)
            case (true, false, let reached?) where retakes && again == nil && held.aim == goal: try taking(reached.step, in: &course)
            case _: break
            }
            return course
        }
        let settled = try advanced(course)
        recording.turn.withLock { turn in turn.keep(settled, of: run, in: own.scope) }
        reader?.combine(settled.isExact(at: time))
        return Evolved(state: state, last: settled.reached?.step ?? SimulationStep(index: 0, time: time, seconds: 0), share: settled.share(at: time))
    }

    private func running<State: Sendable>(
        _ owner: Any.Type, for identity: Identity, over extent: [Int], keeping parts: [Int], snapshots: Int, in graph: borrowing PassGraph, make: (Allocator) throws(RenderingError) -> State
    ) throws(RenderingError) -> (state: State, run: SolverRun) {
        let history = history
        let prior = (held(by: owner, in: graph) as? (state: State, run: SolverRun))?.run
        let earlier = prior.flatMap { prior in prior.identity == identity && !prior.memory.allocations.isEmpty ? prior : nil }
        return try resources(of: owner, for: .init(identity, extent, parts, history, snapshots), in: graph) { allocator throws(RenderingError) in
            let running = Allocator(on: device, continuing: earlier.flatMap { earlier in earlier.extent == extent ? earlier.memory : nil })
            let state = try make(running)
            let memory = running.memory
            let allocations = memory.allocations
            let bytes = allocations.reduce(0) { total, allocation in total + allocation.allocatedSize }
            let kept = try (0..<(bytes > 0 ? min(history / bytes, snapshots) : 0)).map { _ throws(RenderingError) in
                try RenderingError.checkCancellation()
                let copy = Allocator(on: device)
                _ = try make(copy)
                return copy.memory
            }
            allocator.track(allocations + kept.flatMap(\.allocations))
            return (state: state, run: SolverRun(identity, over: extent, in: memory, keeping: kept, after: earlier))
        }
    }

    public func nextStep(toward time: Double, looping seconds: Double? = nil) -> Double? {
        active.compactMap { entry in entry.run.submitted.withLock { course in course.next(toward: time, looping: seconds) } }.min()
    }

    @discardableResult public func render<Value, Failure: Error>(_ frame: EffectFrame, _ submit: (EffectFrame) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let (time, loop, schedule) = (frame.context.time, frame.context.loop, storage.solvers)
        func following(_ shown: Double) async throws(Failure) -> (time: Double, value: Value)? {
            let next = nextStep(toward: time, looping: loop)
            schedule.pursue(time, reaching: active.map { entry in entry.run.submitted.withLock(\.mark) }, toward: next)
            return switch next ?? (shown == time ? nil : time) {
            case let next?: (time: next, value: try await submit(frame.at(next)))
            case nil: nil
            }
        }
        func rendered() async throws(Failure) -> Value {
            let first = nextStep(toward: time, looping: loop) ?? time
            var shown = (time: first, value: try await submit(frame.at(first)))
            while let next = try await following(shown.time) { shown = next }
            return shown.value
        }
        defer { schedule.settle() }
        return try await SoughtScreen.$current.withValue(SoughtScreen(time: time, schedule: schedule)) { await Result(catching: rendered) }.get()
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

extension EffectFrame {
    var inClip: Self { context.overlap == nil ? self : with { frame in (frame.context.time, frame.context.overlap) = (context.looped(context.time), nil) } }

    fileprivate func parts(
        of effect: Any, reading textures: EffectTextures
    ) throws(RenderingError) -> (current: (textures: EffectTextures, frame: Self), next: (textures: EffectTextures, frame: Self)?, share: Float) {
        let clock = (effect as? any Simulated).flatMap { simulated in simulated.drivers.contains(.clock) ? simulated.clock : nil }
        switch (clock, context.loop) {
        case (let clock?, let seconds?) where context.overlap == nil && seconds > 0:
            let overlap = min(max(clock.loopOverlap, 0), seconds)
            let turn = EffectClock.periods(through: context.time, every: seconds)
            func start(of turn: Double) -> Double { seconds * turn - overlap }
            func part(_ turn: Double) throws(RenderingError) -> (textures: EffectTextures, frame: Self) {
                let index = try RenderingError.require(Int(exactly: turn), or: .unmet(.parameters))
                let shift = start(of: turn)
                return (
                    textures.with { held in held.session = textures.session.staged { stage in (stage.shift, stage.turn) = (shift, index) } },
                    with { frame in (frame.context.time, frame.context.overlap) = (context.time - shift, overlap) }
                )
            }
            let current = try part(turn)
            let next = try overlap > 0 && context.time >= start(of: turn + 1) ? part(turn + 1) : nil
            let share = next.map { incoming in Float(incoming.frame.context.time / overlap).eased } ?? 0
            return (current, next, share)
        case (.some, _): return ((textures, self), nil, 0)
        case (nil, _): return ((textures, inClip), nil, 0)
        }
    }
}

extension FieldSource {
    func looped(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let (current, next, share) = try frame.parts(of: self, reading: textures)
        let shown = try field(reading, of: current.textures, in: current.frame, into: &graph)
        return try next.map { next throws(RenderingError) in try shown.combined(.over, with: field(reading, of: next.textures, in: next.frame, into: &graph), share: share) } ?? shown
    }
}

extension PassGraph {
    mutating func looped(_ effect: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        let (current, next, share) = try frame.parts(of: effect, reading: textures)
        func picture(_ part: (textures: EffectTextures, frame: EffectFrame)) throws(RenderingError) -> Field {
            let target = try effectTexture(like: textures.destination, label: "Effects.Loop")
            try draw(effect, part.textures.with { held in held.destination = target }, in: part.frame)
            return .picture(.texture(target), sampling: .nearest)
        }
        switch next {
        case nil: try draw(effect, current.textures, in: current.frame)
        case let next?:
            let drawn = try picture(current).combined(.over, with: picture(next), share: share)
            try encode(Pass.fields([FieldTarget(drawn, into: textures.destination)], over: FieldBox(SIMD2(1, 1))).passes)
        }
    }

    private mutating func draw(_ effect: some ComputeEffect, _ textures: EffectTextures, in frame: EffectFrame) throws(RenderingError) {
        switch (effect is any LayerEffect ? frame.layer : nil, textures.source) {
        case (let layer?, let source?):
            let (light, size) = (try cut(source, to: layer), SIMD2(layer.size.width, layer.size.height))
            let drawn = try effectTexture(like: textures.destination, size: size, label: "Effects.Layer", usage: [.shaderRead, .shaderWrite, .renderTarget])
            let own = frame.with { own in (own.bounds.origin, own.canvas, own.raster) = (.zero, nil, size) }
            try effect.encode(textures.with { held in (held.source, held.destination) = (light, drawn) }, in: own, into: &self)
            try transferEffect(source, into: textures.destination, context: frame.context)
            try encode(.copy(from: drawn, to: textures.destination, at: layer.origin))
        case (_, _): try effect.encode(textures, in: frame, into: &self)
        }
    }
}
