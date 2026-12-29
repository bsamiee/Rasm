internal import Containers
internal import CoreGraphics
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

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Fluid: SurfaceEffect, ComputeEffect, FieldSource, FieldFollower, Simulated {
    public struct Look: Codable, Equatable, Sendable {
        fileprivate let record: AuthoredRecord

        @safe public init(_ matter: effect_volume) { record = unsafe AuthoredRecord(matter) }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            record = try DesignParts.of(decoder.userInfo).record(fields.decode(forKey: .record), as: effect_volume.self)
        }

        fileprivate var lift: Self {
            var form = unsafe effect_volume.smoke
            unsafe form.vapor = record.stated(as: effect_volume.self).vapor
            return Self(form)
        }

        public static let smoke = unsafe Self(.smoke)
        public static let ink = unsafe Self(.ink)
        public static let steam = unsafe Self(.kettle)
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Playback: Equatable, Sendable {
        public var keys: [simulation_play_key] = []
        public var loop: Bool = false

        public func at(_ shot: Double) -> simulation_play_time {
            keys.withUnsafeBufferPointer { points in
                var play = unsafe simulation_play(keys: simulation_play_key_rows(first: points.baseAddress, count: UInt32(points.count), offset: 0), loop: loop ? 1 : 0)
                return unsafe simulation_play_at(&play, shot)
            }
        }
    }

    private struct Flown {
        let grid: SimulationSpace.Grid
        let design: FluidDesign
        let stream: Pass.Plan.Stream.Snapshot
        let last: SimulationStep
        let share: Double
        let rate: Double
        let earlier: FluidDesign?

        func texture(_ role: simulation_fluid_role, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
            let states = try stream.textures(of: role, at: last)
            let moving = role == .velocity || role == .motion || role == .vorticity
            func blended() throws(RenderingError) -> any MTLTexture {
                let velocity = try stream.textures(of: simulation_fluid_role.velocity, at: last)
                let faces = stream.states(of: simulation_fluid_role.faces, at: last.index)
                let earlier = self.earlier ?? design
                let shift = unsafe earlier.volume(of: .temperature).volume.offset - design.volume(of: .temperature).volume.offset
                let scale = unsafe design.volume(of: .pressure).volume.scale
                let gain = unsafe scale > 0 ? earlier.volume(of: .pressure).volume.scale / scale : 0
                let blend = simulation_fluid_blend(
                    domain: grid.domain, cells: grid.counts, refinement: UInt32(clamping: design.fluid.refinement), role: role, interval: Float(last.seconds), share: Float(share), rate: Float(rate),
                    rebased: shift, pressure: gain)
                let inputs: [simulation_blend_role: Pass.Plan.Resource?] = [
                    .before: .texture(states.before), .after: .texture(states.after), .forward: .texture(velocity.before), .backward: .texture(velocity.after), .earlier_faces: faces.before,
                    .later_faces: faces.current
                ]
                let cells = SIMD3(states.after.width, states.after.height, states.after.depth)
                let target = try graph.texture(.volume(states.after.pixelFormat, of: cells))
                try graph.encode(Pass.Plan(unsafe simulation_fluid_blend_plan, blend, reading: inputs, writing: [.result: .texture(target)], library: .bundle(EffectLibrary.bundle)))
                return target
            }
            return share < 1 || (moving && rate != 1) ? try blended() : states.after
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

    private var numbers: AuthoredRecord {
        var falling = fluid
        falling.gravity = packed_float3(gravity)
        return AuthoredRecord(simulation_fluid_numbers(fluid: falling, fuel: fuel), members)
    }

    private var around: AuthoredRecord { AuthoredRecord(air, airMembers) }
    private var records: [AuthoredRecord] { records(of: sources, bodies) }

    private func records(of sources: [SimulationRow<simulation_fluid_source>], _ bodies: [SimulationRow<simulation_body>]) -> [AuthoredRecord] {
        let rows: [[AuthoredRecord]] = [sources.map(\.record), bodies.map(\.record), [numbers, around]]
        return Array(rows.joined())
    }

    public var drivers: EffectDriver { EffectDriver(records.map(\.drivers)).union(.clock) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        unsafe records.flatMap(\.refusals) + RecordRows(levels).refusals + simulation_fluid_scene.refusals(of: elevation, at: \.elevation) + simulation_fluid_scene.refusals(of: renewal, at: \.renewal)
    }

    public static func == (left: Self, right: Self) -> Bool {
        (left.sources, left.bodies, left.numbers, left.around, left.tracked) == (right.sources, right.bodies, right.numbers, right.around, right.tracked)
            && (left.space, left.refinement, left.steps, left.parts, left.cycles, left.isEven) == (right.space, right.refinement, right.steps, right.parts, right.cycles, right.isEven)
            && (left.clock, left.id, left.look, left.view) == (right.clock, right.id, right.look, right.view) && (left.levels, left.elevation) == (right.levels, right.elevation)
            && AuthoredRecord(left.mixture) == AuthoredRecord(right.mixture)
            && (left.lamps, left.renewal, left.playback, left.scheme, left.sleep) == (right.lamps, right.renewal, right.playback, right.scheme, right.sleep)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(numbers.bytes)
        hasher.combine(sources.map(\.record.bytes))
        hasher.combine(space)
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

    public struct Snapshot: Sendable {
        fileprivate let record: simulation_recording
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

        private static func transfer(_ held: Self?, file: URL, queue: any MTL4CommandQueue, library: URL?) throws(RenderingError) -> Self {
            let name = "simulation_recording_transfer"
            let call =
                switch unsafe NativeLibrary.resolve(
                    name,
                    as: (@convention(c) @Sendable (
                        UnsafeMutableRawPointer, UnsafePointer<CChar>, UnsafeMutablePointer<simulation_recording>, UnsafeMutablePointer<UnsafeMutableRawPointer?>, UInt32,
                        UnsafeMutablePointer<UnsafeMutableRawPointer?>
                    ) -> scheduling_status).self, in: library?.path(percentEncoded: false), keepLoaded: true)
                {
                case let found?: unsafe found
                case nil: throw RenderingError.functionNotFound([name])
                }
            var record = held?.record ?? simulation_recording()
            var slots: [UnsafeMutableRawPointer?] =
                unsafe held?.textures.map { texture in unsafe texture.map { image in unsafe Unmanaged.passUnretained(image as AnyObject).toOpaque() } }
                ?? Array(repeating: nil, count: Int(simulation_fluid_role.measures.rawValue))
            defer { unsafe withExtendedLifetime((call.library, held, queue)) {} }
            try unsafe RenderingError.settling { error in
                file.path(percentEncoded: false).withCString { path in unsafe call.function(Unmanaged.passUnretained(queue as AnyObject).toOpaque(), path, &record, &slots, held == nil ? 1 : 0, error)
                }
            }
            return unsafe held
                ?? Self(record: record, textures: slots.map { slot in unsafe slot.flatMap { pointer in unsafe Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue() as? any MTLTexture } })
        }

        public static func open(_ file: URL, on queue: any MTL4CommandQueue, library: URL? = nil) throws(RenderingError) -> Self { try transfer(nil, file: file, queue: queue, library: library) }

        public func keep(at file: URL, on queue: any MTL4CommandQueue, library: URL? = nil) throws(RenderingError) { _ = try Self.transfer(self, file: file, queue: queue, library: library) }
    }

    public func snapshot(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Snapshot {
        let flown = try flown(from: textures, in: frame, into: &graph)
        let step = flown.last.seconds / Double(max(1, steps))
        let record = unsafe simulation_recording(
            domain: flown.grid.domain, seconds: playback.at(frame.context.time).time, temperature: flown.design.volume(of: .temperature).volume.offset,
            density: step > 0 ? flown.design.volume(of: .pressure).volume.scale * Float(step) : air.density, step: step, heat: flown.design.volume(of: .heat).volume.scale)
        let grids = try (0..<simulation_fluid_role.measures.rawValue).map { index throws(RenderingError) -> (any MTLTexture)? in
            switch simulation_fluid_role(rawValue: index) {
            case let role?:
                switch flown.stream.states(of: role, at: flown.last.index).current?.texture {
                case let current?:
                    let source = try role == .air || role == .walls || role == .picture ? current : flown.texture(role, into: &graph)
                    let descriptor = MTLTextureDescriptor.volume(source.pixelFormat, of: SIMD3(source.width, source.height, source.depth))
                    descriptor.textureType = source.textureType
                    let target = try source.device.texture(descriptor)
                    try graph.encode(.copy(from: source, to: target))
                    return target
                case nil: return nil
                }
            case nil: return nil
            }
        }
        return Snapshot(record: record, textures: grids)
    }

    // --- [DRAWING]

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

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

    fileprivate var quantities: Set<simulation_quantity> {
        let volume = unsafe look.record.stated(as: effect_volume.self)
        let carried = unsafe volume.variation > 0 || volume.billows.turbulence > 0
        return tracked.union(carried ? [.motion, .origin] : [.motion])
    }

    private func flown(from textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Flown {
        var grid = try space.grid(in: frame)
        grid = grid.with(cells: grid.domain.cells(near: space.metersAcross / Float(max(space.cells, 1))))
        let (size, extent) = (grid.size, SIMD2(grid.size.x, grid.size.y))
        let (sources, bodies) = (sources.map { source in source.laid(over: size) }, bodies.map { body in body.laid(over: size) })
        let framed = records(of: sources, bodies).framed(over: extent)
        let content = try textures.content(for: framed, in: frame, into: &graph)
        func design(laying prepared: [Field: Field] = [:]) throws(RenderingError) -> FluidDesign {
            let rows: [[(type: UInt32, record: AuthoredRecord)]] = [[(type: 0, record: numbers)], [(type: 0, record: around)], sources.map(\.entry), bodies.map(\.entry)]
            return FluidDesign(lists: try FieldLists(stating: rows, under: FieldConditions(extent: extent, prepared: prepared)), fluid: self, domain: grid.domain, cells: grid.cells)
        }
        let steady = try design()
        let played = playback.at(frame.context.time)
        let settings = with { fluid in (fluid.look, fluid.lamps, fluid.view, fluid.tracked, fluid.playback) = (look.lift, [], .daylit, quantities, Playback()) }
        let run = try textures.session.solver(Self.self, as: id, of: .init(settings), in: graph).evolve(
            Self.self, for: .init(space.sides), over: grid.extent, keeping: try steady.plan(on: Pass.Plan.Stream()).kept.map(Int.init(truncatingIfNeeded:)), clock: clock, to: played.time,
            into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = try sleep > 0 ? Pass.Plan.Stream() : allocator.stream { stream throws(RenderingError) in try steady.plan(on: stream) }
                return unsafe (stream: stream, designs: [StepNote<FluidDesign>(), StepNote<FluidDesign>()], activity: StepNote<[UInt32]>())
            },
            step: { state, step, graph throws(RenderingError) in
                let shown = frame.context.looped(step)
                unsafe step.states(in: state.designs).after.keep(steady.at(shown), at: step.index)
                let across = SIMD2(grid.cells.x, grid.cells.y)
                let sides = (across &* max(1, refinement)).replacing(with: 1, where: across .== 1)
                let laid = try graph.lay(framed, cells: sides, over: extent, at: step, showing: content, of: textures, in: frame)
                let moving = try laid.isEmpty ? steady : design(laying: laid)
                var design = moving.at(shown)
                design.awake = state.activity.value(at: step.index - 1) ?? []
                let measures = try sleep > 0 && shown.seconds > 0 ? design.measure(into: &graph, keeping: state.activity) : nil
                return [.plan(try design.plan(on: state.stream, showing: graph.commandQueue.device, measures: measures))]
            })
        let notes = run.last.states(in: run.state.designs)
        let kept = unsafe notes.after.value(at: run.last.index)
        return unsafe Flown(
            grid: grid, design: kept ?? steady.at(frame.context.looped(run.last)), stream: run.state.stream.recorded(in: graph), last: run.last, share: run.share, rate: played.rate,
            earlier: notes.before.value(at: run.last.index - 1))
    }
}

// --- [DESIGN]

private struct FluidDesign: @unsafe RecordOverRows {
    let lists: FieldLists
    let fluid: Fluid
    let domain: simulation_domain
    let cells: SIMD3<Int>
    var moment = SimulationStep.first
    var awake: [UInt32] = []

    func at(_ step: SimulationStep) -> Self {
        var design = self
        design.moment = step
        return design
    }

    func measure(into graph: inout PassGraph, keeping activity: StepNote<[UInt32]>) throws(RenderingError) -> any MTLBuffer {
        let side = Int(simulation_block_side)
        let blocks = (cells &+ (side - 1)) / side
        let readings = Int(simulation_measure_count)
        let count = readings + blocks.x * blocks.y * blocks.z
        let buffer = try graph.commandQueue.device.buffer(of: UInt32.self, count: count, options: .storageModeShared)
        graph.onCompletion { [index = moment.index] in
            let words = unsafe UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt32.self), count: count)
            activity.keep(unsafe Array(words.dropFirst(readings)), at: index)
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

    @unsafe private static func entries<Record: BitwiseCopyable>(
        _ list: (first: UnsafePointer<field_node>?, count: Int), as _: Record.Type, at place: Int, from start: Int = 0
    ) -> (rows: [Record], controls: [field_control]) {
        let nodes = unsafe Array(UnsafeBufferPointer(start: list.first, count: list.count))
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

    @safe func stating<Value>(_ read: (UnsafePointer<simulation_fluid_step>, FieldNodes) -> Value) -> Value {
        lists.withNodes { nodes in
            let arena = RecordArena()
            func place(of member: PartialKeyPath<simulation_fluid_scene>) -> Int { unsafe MemoryLayout<simulation_fluid_scene>.offset(of: member) ?? 0 }
            let numbers = unsafe Self.entries(nodes.lists[0], as: simulation_fluid_numbers.self, at: 0)
            let around = unsafe Self.entries(nodes.lists[1], as: simulation_air.self, at: 0, from: place(of: \.air))
            let fed = unsafe Self.entries(nodes.lists[2], as: simulation_fluid_source.self, at: place(of: \.sources) + 1)
            let standing = unsafe Self.entries(nodes.lists[3], as: simulation_body.self, at: place(of: \.bodies) + 1)
            let controls = unsafe numbers.controls + around.controls + fed.controls + standing.controls
            let tracked = fluid.quantities.reduce(UInt32.zero) { bits, quantity in bits | 1 << quantity.rawValue }
            let scene = unsafe simulation_fluid_scene(
                fluid: numbers.rows[0].fluid, fuel: numbers.rows[0].fuel, air: around.rows[0], tracked: tracked, passing: 0,
                sources: simulation_fluid_source_rows(first: arena.list(fed.rows).map { first in unsafe UnsafePointer(first) }, count: UInt32(fed.rows.count), offset: 0),
                bodies: simulation_body_rows(first: arena.list(standing.rows).map { first in unsafe UnsafePointer(first) }, count: UInt32(standing.rows.count), offset: 0),
                follows: simulation_fields(
                    fields: nodes.fields.first, field_count: nodes.fields.count, controls: arena.list(controls).map { first in unsafe UnsafePointer(first) }, control_count: controls.count),
                levels: shading_weather_level_rows(first: arena.list(fluid.levels).map { first in unsafe UnsafePointer(first) }, count: UInt32(fluid.levels.count), offset: 0),
                elevation: fluid.elevation, renewal: fluid.renewal, vapor: fluid.look.record.stated(as: effect_volume.self).vapor, mixture: fluid.mixture)
            return withExtendedLifetime(arena) {
                withUnsafePointer(to: scene) { scene in
                    let step = unsafe simulation_fluid_step(
                        scene: scene, domain: domain, cells: (UInt32(cells.x), UInt32(cells.y), UInt32(cells.z)), refinement: UInt32(clamping: fluid.refinement), steps: UInt32(clamping: fluid.steps),
                        parts: UInt32(clamping: fluid.parts), cycles: UInt32(clamping: fluid.cycles), even: fluid.isEven ? 1 : 0, scheme: fluid.scheme, time: moment.time - moment.seconds,
                        interval: moment.seconds, sleep: fluid.sleep, awake: arena.list(awake).map { first in unsafe UnsafePointer(first) })
                    return withUnsafePointer(to: step) { step in unsafe read(step, nodes) }
                }
            }
        }
    }
}

extension Fluid {
    public func varying(_ member: KeyPath<simulation_air, some FieldNumber>, following: Following) -> Self { with { fluid in fluid.airMembers.append(.varying(member, following: following)) } }

    public func displacement(over seconds: Double) -> Field { reading(.velocity, unit: parameter_unit_meter_per_second).combined(.product, with: .value(Float(seconds) / space.metersAcross)) }

    public func pushed(by velocity: Field, within cover: Following? = nil, perSecond rate: Double = 60) -> Self {
        var push = simulation_fluid_source.plain
        push.push = Float(rate)
        let moved = Following(velocity.combined(.product, with: .value(space.metersAcross)), lane: .each)
        let held: [FieldMember<simulation_fluid_source>] = cover.map { cover in [.varying(\.push, following: cover.scaled(from: 0, to: rate))] } ?? []
        let whole = SimulationRow<simulation_fluid_source>.Place(outline: .box, region: CGRect(x: 0, y: 0, width: 1, height: 1))
        return with { fluid in fluid.sources.append(SimulationRow(push, [.varying(\.velocity, following: moved)] + held, in: whole)) }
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

extension simulation_domain {
    func cells(near side: Float) -> SIMD3<Int> {
        var counts = [UInt32](repeating: 1, count: 3)
        withUnsafePointer(to: self) { domain in unsafe simulation_domain_cells_read(domain, side, &counts) }
        return SIMD3(Int(counts[0]), Int(counts[1]), Int(counts[2]))
    }
}
