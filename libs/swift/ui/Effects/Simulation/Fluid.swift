internal import Concurrency
internal import Containers
internal import CoreGraphics
private import Dispatch
public import EffectsLayout
internal import Encoding
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import SchedulingLayout
public import ShadingLayout
public import SimulationLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Fluid: SurfaceEffect, ComputeEffect, FieldSource, FieldFollower, Simulated {
    public struct Look: Codable, Equatable, Sendable {
        public static let smoke = unsafe Self(.smoke)
        public static let ink = unsafe Self(.ink)
        public static let steam = unsafe Self(.kettle)

        fileprivate let record: AuthoredRecord

        @safe public init(_ matter: effect_volume) { record = unsafe AuthoredRecord(matter) }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            record = try unsafe fields.record(.record, as: effect_volume.self)
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Playback: Equatable, Sendable {
        public var keys: [simulation_play_key] = []
        public var loop: Bool = false

        fileprivate var isRising: Bool { !loop && zip(keys, keys.dropFirst()).allSatisfy { one, next in one.run <= next.run } }

        public func at(_ shot: Double) throws(RenderingError) -> simulation_play_time {
            let astray = keys.indices.first { index in !(keys[index].shot.isFinite && keys[index].run.isFinite) || index > 0 && keys[index].shot <= keys[index - 1].shot }
            try RenderingError.require(astray == nil, .unfit, at: "playback.keys[\(astray ?? 0)]", stating: "Keys of a playback stand at finite times that grow from one shot to the next")
            let played = moment(shot)
            try RenderingError.require(shot.isFinite && played.time.isFinite && played.rate.isFinite, .parameters)
            return played
        }

        fileprivate func moment(_ shot: Double) -> simulation_play_time {
            keys.withUnsafeBufferPointer { points in
                var play = unsafe simulation_play(keys: simulation_play_key_rows(first: points.baseAddress, count: UInt32(clamping: points.count), offset: 0), loop: loop ? 1 : 0)
                return unsafe simulation_play_at(&play, shot)
            }
        }
    }

    public struct Snapshot: Sendable {
        public let record: simulation_recording
        fileprivate let textures: [(any MTLTexture)?]

        public var time: Double { record.seconds }

        public func field(_ quantity: simulation_quantity) -> Field? {
            var scene = unsafe simulation_fluid_scene()
            unsafe (scene.air.temperature, scene.air.density, scene.fuel.heat) = (record.temperature, record.density, record.heat)
            return withUnsafePointer(to: scene) { given in
                let shape = textures[Int(simulation_fluid_role.velocity.rawValue)]
                let cells = (UInt32(shape?.width ?? 1), UInt32(shape?.height ?? 1), UInt32(shape?.depth ?? 1))
                var step = unsafe simulation_fluid_step(
                    scene: given, domain: record.domain, cells: cells, refinement: 1, steps: 1, parts: 1, cycles: 1, even: 0, scheme: .projection, time: record.seconds - record.step,
                    interval: record.step, sleep: 0, awake: nil)
                var volume = unsafe field_picture()
                let role = unsafe simulation_fluid_field_place(&step, quantity, &volume)
                return textures[Int(role.rawValue)].map { texture in unsafe Field(volume, .picture(.texture(texture), at: \.picture)) }
            }
        }

        public static func open(_ file: URL, on queue: any MTL4CommandQueue, library: URL? = nil) throws(RenderingError) -> Self { try transfer(nil, file: file, queue: queue, library: library) }

        public func keep(at file: URL, on queue: any MTL4CommandQueue, library: URL? = nil) throws(RenderingError) { _ = try Self.transfer(self, file: file, queue: queue, library: library) }

        @concurrent public static func open(_ file: URL, using renderer: Renderer, library: URL? = nil) async throws(RenderingError) -> Self {
            try await withTaskExecutorPreference(DispatchQueue.global()) { () throws(RenderingError) in try open(file, on: renderer.offscreenRing().commandQueue, library: library) }
        }

        @concurrent public func keep(at file: URL, using renderer: Renderer, library: URL? = nil) async throws(RenderingError) {
            try await withTaskExecutorPreference(DispatchQueue.global()) { () throws(RenderingError) in try keep(at: file, on: renderer.offscreenRing().commandQueue, library: library) }
        }

        static func textures(in slots: [AnyObject?]) throws(RenderingError) -> [(any MTLTexture)?] {
            try slots.enumerated().map { index, slot throws(RenderingError) in
                try slot.map { object throws(RenderingError) in
                    try RenderingError.require(object as? any MTLTexture, or: .refused(.init(.malformed, at: "textures", row: index, stating: "This slot of a recording holds no texture")))
                }
            }
        }

        private static func transfer(_ held: Self?, file: URL, queue: any MTL4CommandQueue, library: URL?) throws(RenderingError) -> Self {
            try RenderingError.checkCancellation()
            try RenderingError.require(file.isFileURL && library?.isFileURL != false, .parameters)
            try RenderingError.require(held?.textures.allSatisfy { texture in texture == nil || texture?.device === queue.device } != false, .sameDevice)
            let transfer = "simulation_recording_transfer"
            let verifier = "simulation_interface_verify"
            let resolved = try unsafe NativeLibrary.resolve(transfer, as: simulation_recording_transfer_function.self, in: library?.path(percentEncoded: false), for: .simulation, keepLoaded: true)
            let call = try unsafe RenderingError.require(resolved, or: .functionNotFound([transfer]))
            defer { unsafe extendLifetime((call.library, held, queue)) }
            let verify = try unsafe RenderingError.require(call.library.function(verifier, as: simulation_interface_verifier.self), or: .functionNotFound([verifier]))
            let status = verify(interfaceDigestForSimulationLayout)
            try RenderingError.require(status == .done, .operationFailed(status, nil))
            var record = held?.record ?? simulation_recording()
            func opaque(_ texture: (any MTLTexture)?) -> UnsafeMutableRawPointer? { unsafe texture.map { image in unsafe Unmanaged.passUnretained(image as AnyObject).toOpaque() } }
            var slots: [UnsafeMutableRawPointer?] = unsafe held?.textures.map(opaque) ?? .init(repeating: nil, count: Int(simulation_fluid_role.measures.rawValue))
            try RenderingError.checkCancellation()
            let outcome = Result { () throws(RenderingError) in
                try unsafe RenderingError.settling { error in
                    unsafe file.withUnsafeFileSystemRepresentation { path in unsafe path.map { path in unsafe call.function(queue, path, &record, &slots, held == nil ? 1 : 0, error) } ?? .failed }
                }
            }
            let objects = unsafe held == nil ? slots.map { slot in unsafe slot.map { pointer in unsafe Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue() } } : []
            try outcome.get()
            switch held {
            case let written?: return written
            case nil:
                try RenderingError.checkCancellation()
                let textures = try textures(in: objects)
                try RenderingError.require(textures.allSatisfy { texture in texture == nil || texture?.device === queue.device }, .sameDevice)
                return Self(record: record, textures: textures)
            }
        }
    }

    public final class Recording: Sendable {
        private final class Capture: Sendable {
            let result = Deferred<Snapshot, RenderingError>()

            deinit { result.resolve(with: .failure(.cancelled)) }
        }

        private let result: Deferred<Snapshot, RenderingError>

        fileprivate init(_ captured: Snapshot, activity: FluidActivity?, in graph: inout PassGraph) {
            let capture = Capture()
            result = capture.result
            graph.onCompletion { capture.result.resolve(with: activity?.blocks?.map { _ in captured } ?? .success(captured)) }
        }

        public var snapshot: Snapshot? { result.result?.success }

        public func snapshot(after ticket: GPUSubmission) async throws(RenderingError) -> Snapshot {
            _ = try await ticket.completion()
            return try RenderingError.require(result.result, or: .refused(.init(.missing, at: "snapshot", stating: "The recording has not finished on the supplied submission"))).get()
        }
    }

    fileprivate struct Setup: Hashable, Sendable {
        let sources: [SimulationRow<simulation_fluid_source>]
        let bodies: [SimulationRow<simulation_body>]
        let numbers: AuthoredRecord
        let around: AuthoredRecord
        let levels: [shading_weather_level]
        let elevation: Float
        let quantities: Set<simulation_quantity>
        let renewal: Float
        let space: SimulationSpace
        let refinement: Int
        let steps: Int
        let parts: Int
        let cycles: Int
        let isEven: Bool
        let scheme: simulation_scheme
        let sleep: Float
        let mixture: simulation_mixture
        let vapor: effect_steam
        let clock: SimulationClock

        func hash(into hasher: inout Hasher) {
            (sources.map(\.record) + [numbers]).forEach { record in hasher.combine(record.bytes) }
            hasher.combine(space)
        }
    }

    private struct Flown {
        let grid: SimulationSpace.Grid
        let design: FluidDesign
        let stream: Pass.Plan.Stream.Snapshot
        let last: SimulationStep
        let share: Double
        let played: simulation_play_time
        let earlier: FluidDesign?
        let activity: FluidActivity?

        func blends(_ role: simulation_fluid_role) -> Bool {
            switch role {
            case .picture, .air, .walls: false
            case .velocity, .motion, .vorticity: share < 1 || played.rate != 1
            default: share < 1
            }
        }

        func blend(
            _ role: simulation_fluid_role, from states: (before: any MTLTexture, after: any MTLTexture), writing output: (any MTLTexture)? = nil, making results: Set<simulation_blend_role> = []
        ) throws(RenderingError) -> Pass.Plan {
            let velocity = try stream.textures(of: simulation_fluid_role.velocity, at: last)
            let faces = stream.states(of: simulation_fluid_role.faces, at: last.index)
            let earlier = self.earlier ?? design
            let shift = unsafe earlier.volume(of: .temperature).volume.offset - design.volume(of: .temperature).volume.offset
            let scale = unsafe design.volume(of: .pressure).volume.scale
            let gain = unsafe scale > 0 ? earlier.volume(of: .pressure).volume.scale / scale : 0
            let blend = simulation_fluid_blend(
                domain: grid.domain, cells: grid.counts, refinement: UInt32(design.setup.refinement), role: role, interval: Float(last.seconds), share: Float(share), rate: Float(played.rate),
                rebased: shift, pressure: gain)
            let inputs: [simulation_blend_role: Pass.Plan.Resource?] = [
                .before: .texture(states.before), .after: .texture(states.after), .forward: .texture(velocity.before), .backward: .texture(velocity.after), .earlier_faces: faces.before,
                .later_faces: faces.current
            ]
            return Pass.Plan(unsafe simulation_fluid_blend_plan, blend, reading: inputs, writing: output.map { [.result: .texture($0)] } ?? [:], making: results, library: EffectLibrary.planLibrary)
        }

        func texture(_ role: simulation_fluid_role, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
            let states = try stream.textures(of: role, at: last)
            func blended() throws(RenderingError) -> any MTLTexture {
                let current = states.after
                let target = try graph.texture(.volume(current.pixelFormat, of: SIMD3(current.width, current.height, current.depth)))
                try graph.encode(blend(role, from: states, writing: target))
                return target
            }
            return try blends(role) ? blended() : states.after
        }
    }

    public var sources: [SimulationRow<simulation_fluid_source>]
    public var bodies: [SimulationRow<simulation_body>] = []
    public var fluid: simulation_fluid_parameters = .air
    public var fuel: simulation_fuel = simulation_fuel()
    public var air: simulation_air = .air
    public var levels: [shading_weather_level] = []
    public var elevation: Float = 0
    public var gravity: SIMD3<Float> = SIMD3(0, 9.81, 0)
    public var members: [FieldMember<simulation_fluid_numbers>] = []
    public var airMembers: [FieldMember<simulation_air>] = []
    public var tracked: Set<simulation_quantity> = []
    public var renewal: Float = 0
    public var space: SimulationSpace = SimulationSpace(cells: 192, across: .open, down: .open)
    public var refinement: Int = 2
    public var steps: Int = 2
    public var parts: Int = 3
    public var cycles: Int = 2
    public var isEven: Bool = false
    public var scheme: simulation_scheme = .projection
    public var sleep: Float = 0
    public var mixture: simulation_mixture = simulation_mixture()
    public var look: Look = .smoke
    public var lamps: [SceneLamp] = []
    public var view: effect_volume_view = .daylit
    public var playback: Playback = Playback()
    public var clock: SimulationClock = SimulationClock()
    public var id: Int = 0

    public var drivers: EffectDriver { [.clock, sources.drivers, bodies.drivers, [numbers, around, look.record].drivers, lamps.pictures.drivers] }

    public var authoredColors: [EffectColor] { sources.authoredColors + bodies.authoredColors + [numbers, around, look.record].authoredColors + lamps.pictures.authoredColors }

    private var numbers: AuthoredRecord {
        var falling = fluid
        falling.gravity = packed_float3(gravity)
        return AuthoredRecord(simulation_fluid_numbers(fluid: falling, fuel: fuel), members)
    }

    private var around: AuthoredRecord { AuthoredRecord(air, airMembers) }

    private var setup: Setup {
        let volume = unsafe look.record.stated(as: effect_volume.self)
        let carried = unsafe volume.variation > 0 || volume.billows.turbulence > 0
        return unsafe Setup(
            sources: sources, bodies: bodies, numbers: numbers, around: around, levels: levels, elevation: elevation, quantities: tracked.union(carried ? [.motion, .origin] : [.motion]),
            renewal: renewal, space: space, refinement: refinement, steps: steps, parts: parts, cycles: cycles, isEven: isEven, scheme: scheme, sleep: sleep, mixture: mixture, vapor: volume.vapor,
            clock: clock)
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let records = sources.map(\.record) + bodies.map(\.record) + [numbers, around]
        return unsafe records.flatMap(\.refusals) + RecordRows(levels).refusals + simulation_fluid_scene.refusals(of: elevation, at: \.elevation)
            + simulation_fluid_scene.refusals(of: renewal, at: \.renewal)
    }

    public static func == (left: Self, right: Self) -> Bool {
        (left.setup, left.tracked, left.id) == (right.setup, right.tracked, right.id) && (left.look, left.lamps, left.view, left.playback) == (right.look, right.lamps, right.view, right.playback)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(setup)
        hasher.combine(id)
    }

    // --- [READING]

    public func field(_ reading: simulation_quantity, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let flown = try flown(from: textures, in: frame, into: &graph)
        var (role, volume) = unsafe flown.design.volume(of: reading)
        unsafe (volume.place.basis, volume.extent, volume.time) = (.frame, packed_float3(SIMD3(1, 1, flown.grid.size.z)), 0)
        let texture = try flown.texture(role, into: &graph)
        return unsafe Field(volume, .picture(.texture(texture), at: \.picture))
    }

    // --- [RECORDING]

    public func snapshot(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Recording {
        let flown = try flown(from: textures, in: frame, into: &graph)
        let step = flown.last.seconds / Double(steps)
        let record = unsafe simulation_recording(
            domain: flown.grid.domain, seconds: flown.played.time, temperature: flown.design.volume(of: .temperature).volume.offset,
            density: step > 0 ? flown.design.volume(of: .pressure).volume.scale * Float(step) : air.density, step: step, heat: flown.design.volume(of: .heat).volume.scale)
        let planar = flown.grid.cells.z == 1 && flown.blends(.motion)
        let motion = try planar ? graph.encode(flown.blend(.motion, from: flown.stream.textures(of: simulation_fluid_role.motion, at: flown.last), making: [.result, .picture])) : nil
        let grids = try (0..<simulation_fluid_role.measures.rawValue).map { index throws(RenderingError) -> (any MTLTexture)? in
            try RenderingError.checkCancellation()
            return try simulation_fluid_role(rawValue: index).flatMap { role throws(RenderingError) in
                let pair = flown.stream.states(of: role, at: flown.last.index)
                return try pair.current?.texture.map { source throws(RenderingError) in
                    switch (role, motion) {
                    case (.motion, let motion?): return try RenderingError.require(motion[simulation_blend_role.result]?.texture, or: .unavailable(.plan))
                    case (.picture, let motion?): return try RenderingError.require(motion[simulation_blend_role.picture]?.texture, or: .unavailable(.plan))
                    case _ where flown.blends(role):
                        let result = try graph.encode(flown.blend(role, from: (pair.before?.texture ?? source, source), making: [.result]))
                        return try RenderingError.require(result[simulation_blend_role.result]?.texture, or: .unavailable(.plan))
                    default: break
                    }
                    let descriptor = MTLTextureDescriptor.volume(source.pixelFormat, of: SIMD3(source.width, source.height, source.depth))
                    descriptor.textureType = source.textureType
                    let target = try source.device.texture(descriptor)
                    try graph.encode(.copy(from: source, to: target))
                    return target
                }
            }
        }
        return Recording(Snapshot(record: record, textures: grids), activity: flown.activity, in: &graph)
    }

    // --- [DRAWING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.Fluid", into: &graph) { light, target, graph throws(RenderingError) in
            let flown = try flown(from: textures, in: frame, into: &graph)
            let stated: [(quantity: simulation_quantity, role: simulation_fluid_role?, member: KeyPath<effect_volume, field_picture>)] = unsafe [
                (mixture.density > 0 ? .mixture : .smoke, nil, \.density), (.temperature, .burning, \.temperature), (.burning, .burning, \.burning), (.color, .color, \.color),
                (.origin, .origin, \.origin), (.alternate, .alternate, \.alternate)
            ]
            let shown = unsafe stated.filter { row in unsafe row.role.map { role in flown.stream.states(of: role, at: flown.last.index).current != nil } ?? true }
            var sampled: [simulation_fluid_role: any MTLTexture] = [:]
            let grids = try unsafe shown.map { row throws(RenderingError) in
                var (role, volume) = unsafe flown.design.volume(of: row.quantity)
                unsafe volume.time -= Float((1 - flown.share) * flown.last.seconds)
                let texture =
                    switch sampled[role] {
                    case let known?: known
                    case nil: try flown.texture(role, into: &graph)
                    }
                sampled[role] = texture
                return unsafe (member: row.member, volume: volume, texture: texture)
            }
            let matter = unsafe grids.reduce(look.record) { record, grid in unsafe record.setting(grid.member, to: grid.volume) }
            var form = unsafe matter.stated(as: effect_volume.self)
            unsafe form.renewal = renewal
            let pictures = unsafe grids.map { grid in unsafe FieldMember.picture(.texture(grid.texture), at: grid.member.appending(path: \.picture)) }
            let volumes = Volumes([Volumes.Volume(form, at: .zero, reading: pictures)], lamps: lamps, drawn: view)
            let plan = try volumes.plan(
                seen: .flat(over: target, spanning: flown.grid.size), at: frame.context.time, reading: [.scene: light.map { light in .texture(light) }], writing: [.picture: .texture(target)]
            ) { picture, _ throws(RenderingError) in .texture(try graph.opened(picture, over: textures, in: frame)) }
            try graph.encode(plan)
        }
    }

    // --- [STEPS]

    private func flown(from textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Flown {
        let (grid, setup) = (try space.grid(in: frame, halving: true), setup)
        let finest = min(Int(simulation_most_refinement), Int(simulation_most_side) / grid.cells.max())
        let counts: [(value: Int, limits: ClosedRange<Int>, name: String)] = [
            (refinement, 1...max(1, finest), "refinement"), (steps, 1...Int(simulation_most_steps), "steps"), (parts, 1...Int(simulation_most_parts), "parts"),
            (cycles, 1...Int(simulation_most_cycles), "cycles"), (sources.count, 0...Int(simulation_most_sources), "sources"), (bodies.count, 0...Int(simulation_most_bodies), "bodies")
        ]
        try RenderingError.require(none: counts.compactMap { count in RenderingError.Refusal.count(count.value, within: count.limits, at: count.name) })
        let (size, extent) = (grid.size, SIMD2(grid.size.x, grid.size.y))
        let fed = sources.map { source in source.laid(over: size).entry }
        let obstacles = bodies.map { body in body.laid(over: size).entry }
        let rows: [[(type: UInt32, record: AuthoredRecord)]] = [[(0, setup.numbers)], [(0, setup.around)], fed, obstacles]
        let framed = (fed.map(\.record) + obstacles.map(\.record) + [setup.numbers, setup.around]).framed(over: extent)
        let content = try textures.content(for: framed, in: frame, into: &graph)
        let across = SIMD2(grid.cells.x, grid.cells.y)
        let sides = (across &* refinement).replacing(with: 1, where: across .== 1)
        func design(laying prepared: [Field: Field] = [:]) throws(RenderingError) -> FluidDesign {
            try FluidDesign(lists: FieldLists(stating: rows, under: FieldConditions(extent: extent, prepared: prepared)), setup: setup, domain: grid.domain, cells: grid.cells)
        }
        let steady = try design()
        let played = try playback.at(frame.context.time)
        let session = try textures.session.solver(Self.self, as: id, of: .init(setup), in: &graph).staged { [playback] stage in
            stage.played = playback.keys.isEmpty ? nil : ({ shot in playback.moment(shot).time }, playback.isRising)
        }
        let run = try session.evolve(
            Self.self, for: .init(space.sides), over: grid.extent, keeping: try steady.plan(on: Pass.Plan.Stream()).kept.map(Int.init(truncatingIfNeeded:)), clock: clock, to: played.time,
            into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = try sleep > 0 ? Pass.Plan.Stream() : allocator.stream { stream throws(RenderingError) in try steady.plan(on: stream) }
                return (stream: stream, designs: SubmittedValue<[Int: (design: FluidDesign, activity: FluidActivity)]>([:]))
            },
            step: { state, step, graph throws(RenderingError) in
                let laid = try graph.lay(framed, cells: sides, over: extent, at: step, showing: content, of: textures, in: frame)
                switch SolverReader.current?.action {
                case .seek?: return []
                case .start?, .advance?, nil:
                    let shown = frame.context.looped(step)
                    let moving = try laid.isEmpty ? steady : design(laying: laid)
                    var design = moving.at(shown)
                    let prior = state.designs.value(in: graph)[step.index - 1]?.activity
                    let activity = FluidActivity()
                    design.awake = try prior?.awake(before: step) ?? []
                    let measures = try shown.seconds > 0 ? design.measure(step, into: &graph, keeping: activity, after: prior) : nil
                    state.designs.keep((steady.at(shown), activity), at: step.index, in: &graph)
                    return [.plan(try design.plan(on: state.stream, showing: graph.commandQueue.device, measures: measures))]
                }
            })
        let designs = run.state.designs.value(in: graph)
        let current = designs[run.last.index]
        try current?.activity.blocks?.failure?.raise()
        return Flown(
            grid: grid, design: current?.design ?? steady.at(frame.context.looped(run.last)), stream: run.state.stream.recorded(in: graph), last: run.last, share: run.share, played: played,
            earlier: designs[run.last.index - 1]?.design, activity: current?.activity)
    }
}

extension Fluid {
    public func varying(_ member: KeyPath<simulation_air, some FieldNumber>, following: Following) -> Self { with { fluid in fluid.airMembers.append(.varying(member, following: following)) } }

    public func displacement(over seconds: Double) -> Field { reading(.velocity, unit: .meter_per_second).combined(.product, with: .value(Float(seconds) / space.metersAcross)) }

    public func pushed(by velocity: Field, within cover: Following? = nil, perSecond rate: Double = 60) -> Self {
        var push = simulation_fluid_source.plain
        push.push = Float(rate)
        let moved = Following(velocity.combined(.product, with: .value(space.metersAcross)), lane: .each)
        let held: [FieldMember<simulation_fluid_source>] = cover.map { cover in [.varying(\.push, following: cover.scaled(from: 0, to: rate))] } ?? []
        let whole = SimulationRow<simulation_fluid_source>.Place(outline: .box, region: CGRect(x: 0, y: 0, width: 1, height: 1))
        return with { fluid in fluid.sources.append(SimulationRow(push, [.varying(\.velocity, following: moved)] + held, in: whole)) }
    }
}

final class FluidActivity: Sendable {
    private let held = Mutex<(step: SimulationStep, blocks: Result<[UInt32], RenderingError>?)?>(nil)

    fileprivate var blocks: Result<[UInt32], RenderingError>? { held.withLock { $0?.blocks } }

    func awake(before step: SimulationStep) throws(RenderingError) -> [UInt32] {
        let blocks = held.withLock { reading in reading.flatMap { reading in step.follows(reading.step) ? reading.blocks : nil } }
        return try blocks?.get() ?? []
    }

    func expect(_ step: SimulationStep) { held.withLock { $0 = (step, nil) } }

    func answer(_ step: SimulationStep, with awake: [UInt32]) { answer(step, with: .success(awake)) }

    func answer(_ step: SimulationStep, with blocks: Result<[UInt32], RenderingError>) { held.withLock { held in held = held?.step == step ? (step, blocks) : held } }
}

private struct FluidDesign: @unsafe RecordOverRows, Sendable {
    let lists: FieldLists
    let setup: Fluid.Setup
    let domain: simulation_domain
    let cells: SIMD3<Int>
    private let places: (air: Int, sources: Int, bodies: Int)
    var moment = SimulationStep.first
    var awake: [UInt32] = []

    init(lists: FieldLists, setup: Fluid.Setup, domain: simulation_domain, cells: SIMD3<Int>) throws(RenderingError) {
        func place(of member: PartialKeyPath<simulation_fluid_scene>, named name: String) throws(RenderingError) -> Int {
            try RenderingError.require(unsafe MemoryLayout<simulation_fluid_scene>.offset(of: member), or: .refused(.init(.missing, at: name, stating: "A scene of fluid stores no \(name)")))
        }
        (self.lists, self.setup, self.domain, self.cells) = (lists, setup, domain, cells)
        places = unsafe (try place(of: \.air, named: "air"), try place(of: \.sources, named: "sources"), try place(of: \.bodies, named: "bodies"))
    }

    func at(_ step: SimulationStep) -> Self {
        var design = self
        design.moment = step
        return design
    }

    func measure(_ step: SimulationStep, into graph: inout PassGraph, keeping activity: FluidActivity, after prior: FluidActivity?) throws(RenderingError) -> any MTLBuffer {
        let side = Int(simulation_block_side)
        let blocks = (cells &+ (side - 1)) / side
        let readings = Int(simulation_measure_count)
        let count = readings + (setup.sleep > 0 ? blocks.x * blocks.y * blocks.z : 0)
        let buffer = try graph.commandQueue.device.buffer(of: UInt32.self, count: count, options: .storageModeShared)
        activity.expect(step)
        graph.onCompletion {
            let answer = Result { () throws(RenderingError) -> [UInt32] in
                _ = try prior?.awake(before: step)
                return try unsafe buffer.withRows(of: UInt32.self, count: count) { words throws(RenderingError) in
                    try RenderingError.require((0..<readings).allSatisfy { index in Float(bitPattern: words[index]).isFinite }, .operationFailed(.diverged, nil))
                    let values = words.extracting(droppingFirst: readings)
                    return values.indices.map { values[$0] }
                }
            }
            activity.answer(step, with: answer)
        }
        return buffer
    }

    func plan(on stream: Pass.Plan.Stream, showing device: (any MTLDevice)? = nil, measures: (any MTLBuffer)? = nil) throws(RenderingError) -> Pass.Plan {
        try plan(
            unsafe simulation_fluid_plan, showing: unsafe simulation_fluid_pictures_read, from: simulation_fluid_role.pictures, on: device,
            writing: measures.map { [.measures: .buffer($0, accesses: [])] } ?? [:], stream: stream, step: moment.index)
    }

    @unsafe func volume(of quantity: simulation_quantity) -> (role: simulation_fluid_role, volume: field_picture) {
        var volume = unsafe field_picture()
        let role = stating { step, _ in unsafe simulation_fluid_field_place(step, quantity, &volume) }
        return unsafe (role, volume)
    }

    @safe func stating<Value>(_ read: (UnsafePointer<simulation_fluid_step>, FieldNodes) -> Value) -> Value {
        lists.withNodes { nodes in
            let arena = RecordArena()
            let numbers = unsafe Self.entries(nodes.lists[0], as: simulation_fluid_numbers.self, at: 0)
            let around = unsafe Self.entries(nodes.lists[1], as: simulation_air.self, at: 0, from: places.air)
            let fed = unsafe Self.entries(nodes.lists[2], as: simulation_fluid_source.self, at: places.sources + 1)
            let standing = unsafe Self.entries(nodes.lists[3], as: simulation_body.self, at: places.bodies + 1)
            let controls = unsafe numbers.controls + around.controls + fed.controls + standing.controls
            let tracked = setup.quantities.reduce(UInt32.zero) { bits, quantity in bits | 1 << quantity.rawValue }
            let scene = unsafe simulation_fluid_scene(
                fluid: numbers.rows[0].fluid, fuel: numbers.rows[0].fuel, air: around.rows[0], tracked: tracked, passing: 0,
                sources: simulation_fluid_source_rows(first: arena.buffer(fed.rows), count: UInt32(fed.rows.count), offset: 0),
                bodies: simulation_body_rows(first: arena.buffer(standing.rows), count: UInt32(standing.rows.count), offset: 0),
                follows: simulation_fields(fields: nodes.fields.first, field_count: nodes.fields.count, controls: arena.buffer(controls), control_count: controls.count),
                levels: shading_weather_level_rows(first: arena.buffer(setup.levels), count: UInt32(setup.levels.count), offset: 0), elevation: setup.elevation, renewal: setup.renewal,
                vapor: setup.vapor, mixture: setup.mixture)
            return withExtendedLifetime(arena) {
                withUnsafePointer(to: scene) { scene in
                    let step = unsafe simulation_fluid_step(
                        scene: scene, domain: domain, cells: (UInt32(cells.x), UInt32(cells.y), UInt32(cells.z)), refinement: UInt32(setup.refinement), steps: UInt32(setup.steps),
                        parts: UInt32(setup.parts), cycles: UInt32(setup.cycles), even: setup.isEven ? 1 : 0, scheme: setup.scheme, time: moment.time - moment.seconds, interval: moment.seconds,
                        sleep: setup.sleep, awake: arena.buffer(awake))
                    return withUnsafePointer(to: step) { step in unsafe read(step, nodes) }
                }
            }
        }
    }

    @unsafe private static func entries<Record: BitwiseCopyable>(
        _ list: (first: UnsafePointer<field_node>?, count: Int), as _: Record.Type, at place: Int, from start: Int = 0
    ) -> (rows: [Record], controls: [field_control]) {
        let nodes = unsafe UnsafeBufferPointer(start: list.first, count: list.count)
        let rows = unsafe nodes.map { node in unsafe node.record.loadUnaligned(as: Record.self) }
        let controls = unsafe nodes.enumerated().flatMap { index, node in
            unsafe UnsafeBufferPointer(start: node.controls, count: Int(node.control_count)).map { control in
                var held = unsafe control
                unsafe (held.rows, held.row, held.offset) = (UInt32(place), UInt32(index), held.offset + UInt32(start))
                return unsafe held
            }
        }
        return unsafe (rows, controls)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension simulation_fluid_source: ShapedRecord { public static var kind: Self { plain } }

extension simulation_body: ShapedRecord {
    public static let plain = Self()

    public static var kind: Self { plain }
}

extension effect_volume_view {
    public static let daylit = {
        var view = Self.standard
        (view.up, view.sky.above, view.sky.below) = (packed_float3(SIMD3(0, -1, 0)), packed_float3(.one), packed_float3(.one))
        return view
    }()
}
