public import CoreGraphics
public import EffectsLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SimulationLayout
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ShapedRecord { static var plain: Self { get } }

public struct Shaped<Record: ShapedRecord & BitwiseCopyable>: Equatable, Sendable {
    internal private(set) var record: AuthoredRecord
    private var region: CGRect?

    public init(_ stated: Record, _ members: FieldMember<Record>...) { record = AuthoredRecord(stated, members) }

    public init(in region: CGRect, _ stated: Record = .plain, _ members: FieldMember<Record>...) { (record, self.region) = (AuthoredRecord(stated, members), region.standardized) }

    internal var stated: Record { record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) } }

    fileprivate func placed(over size: SIMD3<Float>) -> (type: UInt32, record: AuthoredRecord) {
        (
            0,
            region.map { region -> AuthoredRecord in
                let half = SIMD3(Float(region.width) * size.x, Float(region.height) * size.y, size.z) / 2
                let corner = SIMD3(Float(region.minX) * size.x, Float(region.minY) * size.y, 0)
                return record.setting(\simulation_shape.center, to: packed_float3(corner + half)).setting(\simulation_shape.extent, to: packed_float3(half)).setting(\simulation_shape.radius, to: Float.zero)
            } ?? record
        )
    }
}

@MemberwiseInit(.public) public struct Fluid: SurfaceEffect, ComputeEffect, FieldSource, FieldFollower, Simulated {
    public enum Reading: Hashable, Sendable {
        case velocity
        case displacement(seconds: Double)
        case divergence
        case vorticity
        case pressure
        case temperature
        case fuel
        case smoke
        case products
        case burning
        case heat
        case color
        case age
        case openness

        fileprivate var quantity: simulation_quantity {
            switch self {
            case .velocity, .displacement: .motion
            case .divergence: .divergence
            case .vorticity: .vorticity
            case .pressure: .pressure
            case .temperature: .temperature
            case .fuel: .fuel
            case .smoke: .smoke
            case .products: .products
            case .burning: .burning
            case .heat: .heat
            case .color: .color
            case .age: .age
            case .openness: .openness
            }
        }
    }

    fileprivate final class State: Sendable {
        let stream = Pass.Plan.Stream()
        let results: [simulation_fluid_role: [any MTLTexture]]
        private let airs = Mutex<[(step: Int, temperature: Float)]>([])

        init(results: [simulation_fluid_role: [any MTLTexture]]) { self.results = results }

        func air(before step: Int, now temperature: Float) -> Float {
            airs.withLock { airs in
                airs.removeAll { air in air.step >= step }
                let before = airs.last?.temperature
                airs += before == temperature ? [] : [(step: step, temperature: temperature)]
                return before ?? temperature
            }
        }
    }

    public struct Look: Equatable, Sendable {
        fileprivate let record: AuthoredRecord

        @safe public init(_ matter: effect_volume) { record = AuthoredRecord(matter) }

        public static let smoke = Self(.smoke)
        public static let ink = Self(.ink)
    }

    private struct Flown {
        let grid: SimulationSpace.Grid
        let design: FluidDesign
        let state: State
        let last: SimulationStep
        let share: Double
    }

    public var sources: [Shaped<simulation_fluid_source>]
    public var bodies: [Shaped<simulation_body>] = []
    public var fluid: simulation_fluid_parameters = .air
    public var fuel: simulation_fuel = simulation_fuel()
    public var air: simulation_air = .air
    public var gravity: SIMD3<Float> = SIMD3(0, 9.81, 0)
    public var members: [FieldMember<simulation_fluid_numbers>] = []
    public var airMembers: [FieldMember<simulation_air>] = []
    public var tracked: Set<Reading> = []
    public var space: SimulationSpace = SimulationSpace(cells: 192, across: .open, down: .open)
    public var refinement: Int = 2
    public var steps: Int = 2
    public var parts: Int = 3
    public var cycles: Int = 2
    public var isEven: Bool = false
    public var look: Look = .smoke
    public var lamps: [SceneLamp] = []
    public var view: effect_volume_view = .daylit
    public var clock: SimulationClock = SimulationClock()
    public var id: Int = 0

    private var numbers: AuthoredRecord {
        var falling = fluid
        falling.gravity = packed_float3(gravity)
        return AuthoredRecord(simulation_fluid_numbers(fluid: falling, fuel: fuel), members)
    }

    private var around: AuthoredRecord { AuthoredRecord(air, airMembers) }
    private var records: [AuthoredRecord] { sources.map(\.record) + bodies.map(\.record) + [numbers, around] }

    public var drivers: EffectDriver { EffectDriver(records.map(\.drivers)).union(.clock) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { records.flatMap(\.refusals) }

    public static func == (left: Self, right: Self) -> Bool {
        (left.sources, left.bodies, left.numbers, left.around, left.tracked) == (right.sources, right.bodies, right.numbers, right.around, right.tracked)
            && (left.space, left.refinement, left.steps, left.parts, left.cycles, left.isEven) == (right.space, right.refinement, right.steps, right.parts, right.cycles, right.isEven)
            && (left.clock, left.id, left.look, left.view) == (right.clock, right.id, right.look, right.view)
            && left.lamps.map { lamp in AuthoredRecord(lamp.record) } == right.lamps.map { lamp in AuthoredRecord(lamp.record) }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(numbers.bytes)
        hasher.combine(sources.map(\.record.bytes))
        hasher.combine(space)
        hasher.combine(id)
    }

    // --- [READING]

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let flown = try flown(from: textures, in: frame, into: &graph)
        let held = try held(reading.quantity, in: flown)
        let field = { (texture: any MTLTexture) in
            flown.grid.field(
                texture, lanes: held.stated.lanes, unit: held.stated.unit, scale: held.stated.scale, offset: held.stated.offset, weight: held.stated.weight, isStaggered: held.stated.isStaggered)
        }
        let shown = flown.share < 1 ? field(held.before).combined(.over, with: field(held.after), share: Float(flown.share)) : field(held.after)
        return switch reading {
        case .displacement(let seconds): shown.combined(.product, with: .value(Float(seconds) / space.metersAcross))
        case .velocity, .divergence, .vorticity, .pressure, .temperature, .fuel, .smoke, .products, .burning, .heat, .color, .age, .openness: shown
        }
    }

    private func held(_ quantity: simulation_quantity, in flown: Flown) throws(RenderingError) -> (before: any MTLTexture, after: any MTLTexture, stated: FluidDesign.Stated) {
        let stated = flown.design.stated(quantity, at: flown.last)
        let kept = flown.state.stream.states(of: stated.role, at: flown.last.index)
        let made = flown.state.results[stated.role].map { pair in flown.last.states(in: pair) }
        switch (made?.before ?? kept.before?.texture ?? kept.current?.texture, made?.after ?? kept.current?.texture) {
        case (let before?, let after?): return (before, after, stated)
        case (nil, _), (_, nil): throw .refused(.init(.missing, at: "tracked", stating: "This flow holds no such quantity. Name the reading in tracked"))
        }
    }

    // --- [DRAWING]

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let linear = shading_color_encoding()
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: linear, of: frame, into: &graph).picture }
        let flown = try flown(from: textures, in: frame, into: &graph)
        let target = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Fluid")
        let burns = !tracked.isDisjoint(with: [.burning, .heat])
        let shown: [(quantity: simulation_quantity, member: KeyPath<effect_volume, field_picture>)] =
            unsafe [(.smoke, \.density)] + (burns ? [(.temperature, \.temperature), (.burning, \.burning)] : []) + (isDyed ? [(.color, \.color)] : [])
        let grids = try unsafe shown.map { row throws(RenderingError) in (row.member, unsafe flown.design.volume(row.quantity, at: flown.last), try held(row.quantity, in: flown).after) }
        let volume = unsafe grids.reduce(look.record) { record, grid in unsafe record.setting(grid.0, to: grid.1) }
        let form = unsafe volume.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_volume.self) }
        let pictures = unsafe grids.map { grid in unsafe FieldMember.picture(.texture(grid.2), at: grid.0.appending(path: \.picture)) }
        let volumes = unsafe Volumes([Volumes.Volume(form, at: .zero, reading: pictures)], lamps: lamps, drawn: view)
        let camera = shading_camera_view.flat(over: target, spanning: flown.grid.size)
        _ = try graph.encode(volumes.plan(seen: camera, at: frame.context.time, reading: [.scene: light.map { light in .texture(light) }], writing: [.picture: .texture(target)]))
        try textures.present(target, as: metal_pixel_encoding(encoding: linear, alpha: .premultiplied), in: frame, into: &graph)
    }

    private var isDyed: Bool {
        tracked.contains(.color)
            || sources.contains { source in
                let stated = source.stated
                return stated.rates.color > 0 || (stated.rates.smoke > 0 && SIMD3(stated.matter.color.x, stated.matter.color.y, stated.matter.color.z) != .one) || source.record.follows(\simulation_fluid_source.matter.color)
                    || source.record.follows(\simulation_fluid_source.rates.color)
            }
    }

    // --- [STEPS]

    private func flown(from textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Flown {
        var grid = try space.grid(in: frame)
        let domain = grid.domain
        grid = grid.with(cells: domain.cells(near: space.metersAcross / Float(max(space.cells, 1))))
        let rows: [[(type: UInt32, record: AuthoredRecord)]] = [[(type: 0, record: numbers)], [(type: 0, record: around)], sources.map { source in source.placed(over: grid.size) }, bodies.map { body in body.placed(over: grid.size) }]
        let extent = SIMD2(grid.size.x, grid.size.y)
        let framed = rows.joined().flatMap { row in row.record.fields + row.record.controls.map(\.following.field) }.framed(over: extent)
        let content = try textures.content(for: framed, in: frame, into: &graph)
        let bits = tracked.map { reading in UInt32(1) << reading.quantity.rawValue }.reduce(UInt32(1) << simulation_quantity.motion.rawValue | UInt32(1) << simulation_quantity.divergence.rawValue, |)
        let division = FluidDesign.Division(refinement: UInt32(max(1, refinement)), steps: UInt32(max(1, steps)), parts: UInt32(max(1, parts)), cycles: UInt32(max(1, cycles)), isEven: isEven)
        func design(laying prepared: [Field: Field] = [:]) throws(RenderingError) -> FluidDesign {
            let conditions = FieldConditions(extent: extent, prepared: prepared)
            let lists = try Result { () throws(FieldRefusal) in try FieldLists(rows, under: conditions) }.mapError { refusal in RenderingError(refusal) }.get()
            return FluidDesign(lists: lists, tracked: bits, domain: domain, cells: grid.cells, division: division)
        }
        let still = try design()
        let matter = (grid.cells &* max(1, refinement)).replacing(with: 1, where: grid.cells .== 1)
        let results: [(role: simulation_fluid_role, format: MTLPixelFormat, cells: SIMD3<Int>)] =
            [(.motion, .rgba16Float, grid.cells)] + (tracked.contains(.vorticity) ? [(.vorticity, .rgba16Float, grid.cells)] : [])
            + (tracked.isDisjoint(with: [.burning, .heat]) ? [] : [(.burning, .rg16Float, matter)])
        let (state, last, share) = try textures.session.shared.instance(id).evolve(
            Self.self, for: (space.across, space.down, space.inward), over: grid.extent, keeping: [Int(bits), refinement, isDyed ? 1 : 0, bodies.isEmpty ? 0 : 1], clock: clock, to: frame.context.time,
            into: &graph,
            make: { allocator throws(RenderingError) in
                let pairs = try results.map { result throws(RenderingError) in
                    let label = "Effects.Fluid.\(result.role.rawValue)"
                    return (
                        result.role,
                        try (0..<2).map { _ throws(RenderingError) in
                            try allocator.texture(width: result.cells.x, height: result.cells.y, pixelFormat: result.format, label: label, depth: result.cells.z)
                        }
                    )
                }
                let state = State(results: Dictionary(uniqueKeysWithValues: pairs))
                try state.stream.allocate(still.plan(of: .first, on: state, reading: [:]), on: allocator.device, reusing: allocator.earlier)
                allocator.track(state.stream.allocations)
                return state
            },
            step: { state, step, graph throws(RenderingError) in
                let shown = frame.context.looped(step)
                let laid = try framed.map { field throws(RenderingError) in (field, try grid.laid(field, cells: matter, at: step, showing: content, of: textures, in: frame, into: &graph)) }
                let design = try laid.isEmpty ? still : design(laying: Dictionary(uniqueKeysWithValues: laid))
                _ = try graph.encode(design.plan(of: shown, on: state, reading: try design.pictures(at: shown).bound(on: graph.commandQueue.device, from: PlanRole(simulation_fluid_role.pictures))))
            })
        return Flown(grid: grid, design: still, state: state, last: frame.context.looped(last), share: share)
    }
}

// --- [DESIGN]

private struct FluidDesign: Sendable {
    struct Division: Sendable {
        let refinement: UInt32
        let steps: UInt32
        let parts: UInt32
        let cycles: UInt32
        let isEven: Bool
    }

    struct Stated: Sendable {
        let role: simulation_fluid_role
        let lanes: Range<Int>
        let unit: parameter_unit
        let scale: Float
        let offset: Float
        let weight: Int?
        let isStaggered: Bool
    }

    let lists: FieldLists
    let tracked: UInt32
    let domain: simulation_domain
    let cells: SIMD3<Int>
    let division: Division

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

    @safe private func stating<Value>(_ moment: SimulationStep, after former: Float = 0, _ read: (UnsafePointer<simulation_fluid_step>, FieldNodes) -> Value) -> Value {
        lists.withNodes { nodes in
            let arena = RecordArena()
            func place(of member: PartialKeyPath<simulation_fluid_scene>) -> Int { unsafe MemoryLayout<simulation_fluid_scene>.offset(of: member) ?? 0 }
            let numbers = unsafe Self.entries(nodes.lists[0], as: simulation_fluid_numbers.self, at: 0)
            let around = unsafe Self.entries(nodes.lists[1], as: simulation_air.self, at: 0, from: place(of: \.air))
            let fed = unsafe Self.entries(nodes.lists[2], as: simulation_fluid_source.self, at: place(of: \.sources) + 1)
            let standing = unsafe Self.entries(nodes.lists[3], as: simulation_body.self, at: place(of: \.bodies) + 1)
            let controls = unsafe numbers.controls + around.controls + fed.controls + standing.controls
            let scene = unsafe simulation_fluid_scene(
                fluid: numbers.rows[0].fluid, fuel: numbers.rows[0].fuel, air: around.rows[0], tracked: tracked, passing: 0,
                sources: simulation_fluid_source_rows(first: arena.list(fed.rows).map { first in unsafe UnsafePointer(first) }, count: UInt32(fed.rows.count), offset: 0),
                bodies: simulation_body_rows(first: arena.list(standing.rows).map { first in unsafe UnsafePointer(first) }, count: UInt32(standing.rows.count), offset: 0),
                follows: simulation_fields(
                    fields: nodes.fields.first, field_count: nodes.fields.count, controls: arena.list(controls).map { first in unsafe UnsafePointer(first) }, control_count: controls.count))
            return unsafe withExtendedLifetime(arena) {
                unsafe withUnsafePointer(to: scene) { scene in
                    let step = unsafe simulation_fluid_step(
                        scene: scene, domain: domain, cells: (UInt32(cells.x), UInt32(cells.y), UInt32(cells.z)), refinement: division.refinement, steps: division.steps, parts: division.parts,
                        cycles: division.cycles, even: division.isEven ? 1 : 0, air: former, reserved: 0, time: moment.time - moment.seconds, interval: moment.seconds)
                    return unsafe withUnsafePointer(to: step) { step in unsafe read(step, nodes) }
                }
            }
        }
    }

    func pictures(at step: SimulationStep) -> [FieldPicture] {
        stating(step) { step, nodes in unsafe nodes.pictures { slots, count in unsafe simulation_fluid_pictures_read(step, slots, count) } }
    }

    func plan(of step: SimulationStep, on state: Fluid.State, reading pictures: [PlanRole: Pass.Plan.Resource?]) -> Pass.Plan {
        let writing = state.results.map { role, pair in (PlanRole(role), Pass.Plan.Resource.texture(step.states(in: pair).after)) }
        let former = state.air(before: step.index, now: stated(.temperature, at: step).offset)
        return Pass.Plan(
            size: .one, reading: pictures, writing: Dictionary(uniqueKeysWithValues: writing), stream: state.stream, step: step.index, library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in stating(step, after: former) { step, _ in unsafe simulation_fluid_plan(step, request, storage, bytes, refusal) } }
    }

    @unsafe func volume(_ quantity: simulation_quantity, at step: SimulationStep) -> field_picture {
        var volume = unsafe field_picture()
        _ = stating(step) { step, _ in unsafe simulation_fluid_field_place(step, quantity, &volume) }
        return unsafe volume
    }

    @safe func stated(_ quantity: simulation_quantity, at step: SimulationStep) -> Stated {
        var volume = unsafe field_picture()
        let role = stating(step) { step, _ in unsafe simulation_fluid_field_place(step, quantity, &volume) }
        let first = unsafe Int(volume.first)
        return unsafe Stated(
            role: role, lanes: first..<(first + max(1, Int(volume.lanes))), unit: volume.unit, scale: volume.scale == 0 ? 1 : volume.scale, offset: volume.offset,
            weight: volume.weight == 0 ? nil : Int(volume.weight) - 1, isStaggered: volume.staggered == 1)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension simulation_fluid_source: ShapedRecord {}
extension simulation_body: ShapedRecord { public static let plain = Self() }

extension effect_volume_view {
    public static let daylit = {
        var view = Self.standard
        (view.up, view.sky.above, view.sky.below) = (packed_float3(SIMD3(0, -1, 0)), packed_float3(.one), packed_float3(.one))
        return view
    }()
}

extension Fluid {
    public func varying(_ member: KeyPath<simulation_air, some FieldNumber>, following: Following) -> Self { with { fluid in fluid.airMembers.append(.varying(member, following: following)) } }
}

extension AuthoredRecord {
    fileprivate func follows<Record: BitwiseCopyable, Value>(_ member: KeyPath<Record, Value>) -> Bool {
        let place = MemoryLayout<Record>.offset(of: member).map { first in first..<(first + MemoryLayout<Value>.size) } ?? 0..<0
        return controls.contains { control in place.contains(control.offset) }
    }
}

extension simulation_domain {
    fileprivate func cells(near side: Float) -> SIMD3<Int> {
        var counts = [UInt32](repeating: 1, count: 3)
        withUnsafePointer(to: self) { domain in unsafe simulation_domain_cells_read(domain, side, &counts) }
        return SIMD3(Int(counts[0]), Int(counts[1]), Int(counts[2]))
    }
}
