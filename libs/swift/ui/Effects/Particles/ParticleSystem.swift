public import CoreGraphics
public import EffectsLayout
internal import Algorithms
internal import Imaging
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SimulationLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ParticleSystem: SurfaceEffect, FiniteSurfaceEffect, ComputeEffect {
    @MemberwiseInit(.public) public struct Sides: Equatable, Sendable {
        public static let open = Self()
        public static let floor = Self(bottom: .closed)

        public var left: simulation_side = .open
        public var top: simulation_side = .open
        public var right: simulation_side = .open
        public var bottom: simulation_side = .open
    }

    internal static let mostParticles = 1 << 21
    private static let mostPictures = 64

    public var sources: [ParticleSource]
    public var forces: [ParticleRow<simulation_particle_force>] = [.init(simulation_particle_move.plain)]
    public var looks: [ParticleLook] = [.init(.dust, colors: [[]])]
    public var pictures: [CGImage] = []
    public var fluid: simulation_medium = .air
    public var sides: Sides = .open
    public var pointer: ParticleRow<simulation_particle_force>? = nil
    public var overflow: simulation_particle_overflow = .oldest
    public var capacity: Int? = nil
    public var lead: Double? = nil
    public var shutter: Double = 0
    public var seed: UInt32 = 1
    public var clock: SimulationClock = .init(mostSteps: 8, mostLag: 0)
}

private struct ParticleState: Sendable {
    let particles: any MTLBuffer
    let homes: any MTLBuffer
    let order: any MTLBuffer
    let store: any MTLBuffer

    init(of capacity: Int, by room: (Int, String) throws(RenderingError) -> any MTLBuffer) throws(RenderingError) {
        particles = try room(capacity * MemoryLayout<simulation_particle>.stride, "Effects.Particles")
        homes = try room(capacity * MemoryLayout<simulation_particle_home>.stride, "Effects.ParticleHomes")
        order = try room((capacity / 4 + 1) * MemoryLayout<SIMD4<UInt32>>.stride, "Effects.ParticleOrder")
        store = try room(MemoryLayout<simulation_particle_store>.stride, "Effects.ParticleStore")
    }
}

private struct ParticleDesign: Sendable {
    let lists: FieldLists
    let system: ParticleSystem
    let domain: simulation_domain
    let capacity: Int
    let lead: Double
    let origin: Double

    @safe private func stating<Value>(_ moment: SimulationStep, _ read: (UnsafePointer<simulation_particle_step>, FieldNodes) -> Value) -> Value {
        let interval = moment.index == 0 ? lead : moment.seconds
        let time = moment.time + origin - interval
        return lists.withNodes { nodes in
            let (fields, sources, forces) = unsafe (nodes.fields, nodes.lists[0], nodes.lists[1])
            let design = unsafe simulation_particle_design(
                medium: system.fluid, overflow: system.overflow, flat: 1, seed: system.seed, passing: 0, fields: fields.first, field_count: fields.count, sources: sources.first,
                source_count: sources.count, forces: forces.first, force_count: forces.count, fluid: nil)
            return withUnsafePointer(to: design) { design in
                let step = unsafe simulation_particle_step(design: design, domain: domain, capacity: UInt32(capacity), reserved: 0, time: time, interval: interval)
                return withUnsafePointer(to: step) { step in unsafe read(step, nodes) }
            }
        }
    }

    @safe private func drawing<Value>(_ sight: simulation_particle_sight, at time: Double, _ read: (UnsafePointer<simulation_particle_drawing>, FieldNodes) -> Value) -> Value {
        lists.withNodes { nodes in
            let (fields, looks) = unsafe (nodes.fields, nodes.lists[2])
            let drawing = unsafe simulation_particle_drawing(
                fields: fields.first, field_count: fields.count, looks: looks.first.unsafelyUnwrapped, look_count: looks.count, capacity: UInt32(capacity), sight: sight, time: time)
            return withUnsafePointer(to: drawing) { drawing in unsafe read(drawing, nodes) }
        }
    }

    func plan(from before: ParticleState?, into after: ParticleState, at moment: SimulationStep) throws(RenderingError) -> Pass.Plan {
        let pictures = stating(moment) { step, nodes in unsafe nodes.pictures { slots, count in unsafe simulation_particles_pictures_read(step, slots, count) } }
        let held: [PlanRole: Pass.Plan.Resource?] = [
            .init(simulation_particles_role.before): before.map { state in .buffer(state.particles) }, .init(simulation_particles_role.homes_before): before.map { state in .buffer(state.homes) },
            .init(simulation_particles_role.order_before): before.map { state in .buffer(state.order) }, .init(simulation_particles_role.store_before): before.map { state in .buffer(state.store) }
        ]
        return Pass.Plan(
            size: .one, reading: held.merging(try pictures.bound(on: after.particles.device, from: .init(simulation_particles_role.pictures))) { held, _ in held },
            writing: [
                .init(simulation_particles_role.particles): .buffer(after.particles), .init(simulation_particles_role.homes): .buffer(after.homes),
                .init(simulation_particles_role.order): .buffer(after.order), .init(simulation_particles_role.store): .buffer(after.store)
            ], library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in stating(moment) { step, _ in unsafe simulation_particles_plan(step, request, storage, bytes, refusal) } }
    }

    func sprites(of state: ParticleState, seen sight: simulation_particle_sight, at moment: SimulationStep) throws(RenderingError) -> Pass.Plan {
        let time = moment.time + origin
        let pictures = drawing(sight, at: time) { drawing, nodes in
            unsafe nodes.pictures { slots, count in unsafe simulation_particle_sprites_pictures_read(drawing, slots, count) }
        }
        let held: [PlanRole: Pass.Plan.Resource?] = [
            .init(simulation_particle_sprites_role.particles): .buffer(state.particles), .init(simulation_particle_sprites_role.homes): .buffer(state.homes),
            .init(simulation_particle_sprites_role.order): .buffer(state.order), .init(simulation_particle_sprites_role.store): .buffer(state.store)
        ]
        return Pass.Plan(
            size: .one, reading: held.merging(try pictures.bound(on: state.particles.device, from: .init(simulation_particle_sprites_role.pictures))) { held, _ in held },
            making: [.init(simulation_particle_sprites_role.sprites)], library: .bundle(EffectLibrary.bundle)
        ) { request, storage, bytes, refusal in drawing(sight, at: time) { drawing, _ in unsafe simulation_particle_sprites_plan(drawing, request, storage, bytes, refusal) } }
    }
}

// --- [SYSTEM] --------------------------------------------------------------------------

extension ParticleSystem {
    private static let margin: Float = 0.25

    private func parents(of source: ParticleSource) -> [Int] {
        source.row.stated(as: simulation_particle_child_source.self).map { child in sources.indices.filter { index in child.parents >> UInt32(index) & 1 == 1 } } ?? []
    }

    private func children(of parent: ParticleSource, from source: ParticleSource) -> Double {
        source.row.stated(as: simulation_particle_child_source.self).map { child in
            Double(child.count) * (child.occasion == .flight && child.every > 0 ? parent.birth.longest / Double(child.every) : 1)
        } ?? 0
    }

    private var reaches: [Double] {
        sources.indices.reduce(into: []) { reached, index in
            let before = parents(of: sources[index]).filter { parent in parent < index }.map { parent in reached[parent] }.max() ?? 0
            reached.append(before + sources[index].birth.longest)
        }
    }

    private var longest: Double { reaches.max() ?? 0 }
    private var run: Double { lead ?? (sources.contains(where: \.isGrid) ? 0 : longest) }

    internal func most(over bounds: SIMD2<Float> = .one, in context: EffectContext = .idle) -> Int {
        let births = sources.indices.reduce(into: [Double]()) { counts, index in
            let source = sources[index]
            let born = parents(of: source).filter { parent in parent < index }.map { parent in counts[parent] * children(of: sources[parent], from: source) }
            counts.append(source.emission.map { emission in emission.begun(after: 0, in: context).births(within: source.birth.longest) } ?? source.cells(over: bounds) ?? born.reduce(0, +))
        }
        return Int(min(max(1, births.reduce(0, +).rounded(.up) + Double(sources.count)), Double(Self.mostParticles)))
    }

    public var drivers: EffectDriver {
        let asked = EffectDriver(sources.map(\.row.record.drivers) + forces.map(\.record.drivers) + looks.map(\.drivers))
        let touched: EffectDriver = pointer == nil ? [] : [.hover, .drag]
        return animation?.isEmpty == true ? [] : asked.union(touched).union(.clock)
    }

    public var authoredColors: [EffectColor] { Array(looks.compactMap(\.colors).joined().joined()) }

    private var animation: [Range<Double>]? {
        let emissions = sources.compactMap(\.emission).filter { emission in emission.births(within: 1) > 0 }
        let windows = emissions.compactMap { emission in emission.end.map { end in Double(emission.start)..<max(Double(emission.start), end) + longest } }
        return windows.count == emissions.count && !sources.contains(where: \.isGrid) ? windows : nil
    }

    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { animation == nil || !frame.budget.prefersTransitionCrossfade ? animation : [] }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let time = context.looped(context.time)
        let windows = animationWindows(in: EffectFrame(size: .zero, budget: budget))
        let isShown = windows.map { windows in windows.contains { window in window.contains(time) || window.contains(time + (context.loop ?? 0)) } } ?? true
        return isShown ? [.drawn(by: self)] : []
    }

    // --- [ENCODING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (context, target) = (frame.context, textures.destination)
        try RenderingError.require(target.device === graph.commandQueue.device && textures.session.device === target.device, .sameDevice)
        try RenderingError.require(target.textureType == .type2D, .textureType(target.textureType))
        try RenderingError.require(!looks.isEmpty && (lead ?? 0) >= 0 && (lead ?? 0).isFinite && shutter >= 0, .parameters)
        let space = context.working(for: target)
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: space.displayEncoding, of: frame, into: &graph).picture }
        let bounds = SIMD2(Float(target.width), Float(target.height)) / Float(min(target.width, target.height))
        let rows = rows(over: bounds, after: run, in: context, as: space)
        let framed = rows.joined().flatMap { row in row.record.fields + row.record.controls.map(\.following.field) }.framed(over: bounds)
        let origin = run + (context.overlap == nil ? 0 : context.loop ?? 0)
        func late(at step: SimulationStep) -> Double { origin + step.time - context.looped(step).time }
        let design = try design(of: rows, over: bounds, after: run, from: origin, reading: late(at: .first), in: context)
        func placed(at step: SimulationStep, showing moment: Double, into graph: inout PassGraph) throws(RenderingError) -> ParticleDesign {
            let laid = try framed.map { field throws(RenderingError) in
                (field, Self.laid(try graph.picture(of: field, over: textures, format: .rgba16Float, in: frame.at(moment)), over: bounds))
            }
            return try laid.isEmpty && context.overlap == nil
                ? design : self.design(of: rows, laying: Dictionary(uniqueKeysWithValues: laid), over: bounds, after: run, from: origin, reading: late(at: step), in: context)
        }
        let (states, last, share) = try textures.session.evolve(
            Self.self, for: (design.capacity, seed), clock: clock, to: context.time, into: &graph,
            make: { allocator throws(RenderingError) in
                try (0..<2).map { _ throws(RenderingError) in
                    try ParticleState(of: design.capacity) { bytes, label throws(RenderingError) in try allocator.buffer(of: UInt8.self, count: bytes, label: label) }
                }
            },
            step: { states, moment, graph throws(RenderingError) in
                let (before, after) = moment.states(in: states)
                let step = try placed(at: moment, showing: moment.time, into: &graph).plan(from: moment.index == 0 ? nil : before, into: after, at: moment)
                _ = try graph.encode(step)
            })
        let state = last.states(in: states).after
        let sight = sight(over: target, in: design.domain, behind: (1 - share) * last.seconds, since: last.seconds)
        let sheet = try sheet(in: context, as: space, session: textures.session, into: graph)
        let shown = try placed(at: last, showing: context.time, into: &graph)
        let picture = try draw(shown, in: state, at: last, seen: sight, over: light, showing: sheet, like: target, into: &graph)
        try textures.present(picture, as: metal_pixel_encoding(encoding: space.displayEncoding, alpha: .premultiplied), in: frame, into: &graph)
    }

    private func draw(
        _ design: ParticleDesign, in state: ParticleState, at moment: SimulationStep, seen sight: simulation_particle_sight, over light: (any MTLTexture)?, showing sheet: (any MTLTexture)?,
        like target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let sprites = try graph.encode(design.sprites(of: state, seen: sight, at: moment))[simulation_particle_sprites_role.sprites]
        let picture = try graph.effectTexture(like: target, format: .rgba16Float, label: "Effects.Particles")
        var painting = effect_sprites.standard
        (painting.capacity, painting.view) = (UInt32(design.capacity), sight.view)
        painting.order = looks.contains(where: \.covers) ? .middle : .none
        let reading: [effect_sprites_role: Pass.Plan.Resource?] = [
            .count: .buffer(state.store), .sprites: sprites, .scene: light.map { light in .texture(light) }, .pictures: sheet.map { sheet in .texture(sheet) }
        ]
        _ = try graph.encode(Pass.Plan(effect_sprites_plan, painting, reading: reading, writing: [.picture: .texture(picture)], library: .bundle(EffectLibrary.bundle)))
        return picture
    }

    internal func drawn(after seconds: Double, across side: Float, over light: any MTLTexture, in context: EffectContext, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let bounds = side * SIMD2(Float(light.width), Float(light.height)) / Float(min(light.width, light.height))
        let start = SimulationStep(index: 0, time: 0, seconds: 0)
        let design = try design(of: rows(over: bounds, after: 0, in: context, as: .extendedLinearSRGB), over: bounds, after: seconds, from: seconds, in: context)
        let state = try ParticleState(of: design.capacity) { bytes, label throws(RenderingError) in try graph.buffer(of: UInt8.self, count: bytes, label: label) }
        _ = try graph.encode(design.plan(from: nil, into: state, at: start))
        var sight = sight(over: light, in: design.domain, behind: 0, since: seconds)
        (sight.view.camera.lens.size, sight.opened.camera.lens.size) = (bounds, bounds)
        return try draw(design, in: state, at: start, seen: sight, over: light, showing: nil, like: light, into: &graph)
    }

    private func rows(over bounds: SIMD2<Float>, after lead: Double, in context: EffectContext, as space: PixelColorSpace) -> [[(type: UInt32, record: AuthoredRecord)]] {
        let pull = pointer.map { row in followed(row, by: context, over: bounds) }
        let moved = ([pull].compactMap(\.self) + forces).map { row in (type: row.type, record: row.record) }
        return [sources.map { source in source.placed(over: bounds, after: lead, in: context) }, moved, looks.map { look in (type: UInt32(0), record: look.drawn(in: context, as: space)) }]
    }

    internal static func laid(_ picture: any MTLTexture, over bounds: SIMD2<Float>, scale: Float = 1, lanes: Range<Int> = 0..<4) -> Field {
        let corner = field_placement(basis: .site, origin: .init(x: -bounds.x / 2, y: -bounds.y / 2, z: 0), turn: .init())
        return .picture(.texture(picture), at: corner, extent: SIMD3(bounds, 0), scale: scale, lanes: lanes)
    }

    private func design(
        of rows: [[(type: UInt32, record: AuthoredRecord)]], laying prepared: [Field: Field] = [:], over bounds: SIMD2<Float>, after lead: Double, from origin: Double, reading delay: Double = 0,
        in context: EffectContext
    ) throws(RenderingError) -> ParticleDesign {
        let conditions = FieldConditions(extent: bounds, prepared: prepared, delay: delay)
        let stated = try Result { () throws(FieldRefusal) in try FieldLists(rows, under: conditions, types: .particles) }.mapError { refusal in RenderingError(refusal) }.get()
        let (left, top) = (sides.left == .open ? Self.margin : 0, sides.top == .open ? Self.margin : 0)
        let (right, bottom) = (sides.right == .open ? Self.margin : 0, sides.bottom == .open ? Self.margin : 0)
        let domain = simulation_domain(
            origin: packed_float3(SIMD3(-bounds.x / 2 - left, -bounds.y / 2 - top, -0.5)), size: packed_float3(SIMD3(bounds.x + left + right, bounds.y + top + bottom, 1)), lower: (sides.left, sides.top, .open),
            upper: (sides.right, sides.bottom, .open))
        return ParticleDesign(lists: stated, system: self, domain: domain, capacity: min(max(1, capacity ?? most(over: bounds, in: context)), Self.mostParticles), lead: lead, origin: origin)
    }

    private func followed(_ row: ParticleRow<simulation_particle_force>, by context: EffectContext, over bounds: SIMD2<Float>) -> ParticleRow<simulation_particle_force> {
        row.stated(as: simulation_particle_attraction.self).map { stated in
            let place = (SIMD2(Float(context.interaction.normalizedLocation.x), Float(context.interaction.normalizedLocation.y)) - 0.5) * bounds
            let presence = Float(context.interaction.presence)
            var pulled = row
            pulled.record =
                row.record.setting(\simulation_particle_attraction.center, to: packed_float3(SIMD3(place, 0))).setting(\simulation_particle_attraction.pull, to: stated.pull * presence).setting(
                    \simulation_particle_attraction.swirl, to: stated.swirl * presence)
            return pulled
        } ?? row
    }

    private func sight(over picture: any MTLTexture, in domain: simulation_domain, behind ahead: Double, since interval: Double) -> simulation_particle_sight {
        let view = shading_camera_view.flat(over: picture)
        var sight = simulation_particle_sight()
        (sight.domain, sight.view, sight.opened, sight.up) = (domain, view, view, packed_float3(SIMD3(0, -1, 0)))
        (sight.shutter, sight.ahead, sight.interval) = (Float(shutter), Float(ahead), Float(interval))
        return sight
    }

    // --- [PICTURES]

    private func sheet(in context: EffectContext, as space: PixelColorSpace, session: ComputeEffectSession, into graph: borrowing PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        try RenderingError.require(pictures.count <= Self.mostPictures, .capacity(pictures.count, limit: Self.mostPictures))
        return try pictures.isEmpty
            ? nil
            : session.resources(of: ParticleLook.self, for: (pictures, space), in: graph) { allocator throws(RenderingError) in
                let sheet = try Self.sheet(of: pictures, in: space, on: session.device)
                allocator.track(sheet)
                return sheet
            }
    }

    private static func sheet(of pictures: [CGImage], in space: PixelColorSpace, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let side = min(max(1, pictures.lazy.map { picture in max(picture.width, picture.height) }.max() ?? 1), 256)
        let levels = Int.bitWidth - side.leadingZeroBitCount
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: side, height: side, mipmapped: false)
        descriptor.textureType = .type2DArray
        descriptor.arrayLength = pictures.count
        descriptor.mipmapLevelCount = levels
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let sheet = try device.texture(descriptor, label: "Effects.ParticlePictures")
        let format = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little)
        _ = try product(pictures.indices, 0..<levels).map { slice, level throws(RenderingError) in
            let size = max(1, side >> level)
            let picture = pictures[slice]
            let scale = Double(size) / Double(max(picture.width, picture.height))
            let fitted = CGSize(width: Double(picture.width) * scale, height: Double(picture.height) * scale)
            let canvas = space.cgColorSpace.flatMap { color in
                unsafe CGContext(data: nil, width: size, height: size, bitsPerComponent: 16, bytesPerRow: size * MemoryLayout<SIMD4<Float16>>.stride, space: color, bitmapInfo: format)
            }
            canvas?.interpolationQuality = .high
            canvas?.draw(picture, in: CGRect(x: (Double(size) - fitted.width) / 2, y: (Double(size) - fitted.height) / 2, width: fitted.width, height: fitted.height))
            switch (canvas, unsafe canvas?.data) {
            case (let canvas?, let pixels?):
                unsafe sheet.replace(
                    region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: level, slice: slice, withBytes: pixels, bytesPerRow: canvas.bytesPerRow, bytesPerImage: canvas.bytesPerRow * size)
            default: throw RenderingError.unreadable(nil)
            }
        }
        return sheet
    }
}

extension shading_camera_view {
    internal static func flat(over picture: any MTLTexture, spanning box: SIMD3<Float>? = nil) -> Self {
        let extent = SIMD2(Float(picture.width), Float(picture.height))
        let middle = (box ?? .zero) / 2
        var view = Self()
        view.camera.view_to_world.rows = (SIMD4(1, 0, 0, 0), SIMD4(0, -1, 0, 0), SIMD4(0, 0, -1, 0), SIMD4(middle.x, middle.y, -1, 1))
        (view.camera.lens.kind, view.camera.lens.width, view.camera.lens.height) = (.orthographic, UInt32(picture.width), UInt32(picture.height))
        (view.camera.lens.size, view.depth) = (box.map { box in SIMD2(box.x, box.y) } ?? extent / extent.min(), shading_camera_depth(scale: 1, offset: 0, empty: 0, reciprocal: 0))
        return view
    }
}

// --- [PRESETS] -------------------------------------------------------------------------

extension [[EffectColor]] {
    fileprivate static let ember: Self = [[.stated(Color(red: 1, green: 0.91, blue: 0.67)), .stated(Color(red: 1, green: 0.43, blue: 0.12)), .stated(Color(red: 0.85, green: 0.15, blue: 0.04))]]
    fileprivate static let water: Self = [[.stated(Color(red: 0.76, green: 0.86, blue: 1)), .white]]
}

extension CGRect {
    fileprivate static let hearth = Self(x: 0.42, y: 0.74, width: 0.16, height: 0.08)
    fileprivate static let sky = Self(x: 0, y: -0.08, width: 1, height: 0.08)
}

extension ParticleSource {
    public static func stream(_ outline: Outline = .box, in region: CGRect = .init(x: 0, y: 0, width: 1, height: 1), rate: Float, of birth: simulation_particle_birth) -> Self {
        burst(outline, in: region, .init(rate: rate), of: birth)
    }

    public static func burst(_ outline: Outline = .box, in region: CGRect = .init(x: 0, y: 0, width: 1, height: 1), _ emission: simulation_particle_emission, of birth: simulation_particle_birth) -> Self {
        var source = simulation_particle_shape_source()
        (source.emission, source.birth) = (emission, birth)
        return Self(from: outline, in: region, source)
    }

    public static func grains(
        _ width: Float, of picture: Field = .picture(.content), by lane: field_lane = .w, in region: CGRect = .init(x: 0, y: 0, width: 1, height: 1), leaving moment: Following,
        of birth: simulation_particle_birth? = nil, lasting life: Following? = nil, seed: UInt32 = 0
    ) -> Self {
        var source = simulation_particle_grid_source.coarseSand
        (source.width, source.birth.radius, source.shape.lane, source.seed) = (width, width / 2, lane, seed)
        source.birth = birth ?? source.birth
        let limits: [FieldMember<simulation_particle_grid_source>] = life.map { life in [.varying(\.birth.life, following: life)] } ?? []
        return Self(
            from: .box, in: region, source, [.field(picture, at: \.shape.field), .varying(\.moment, following: moment), .varying(\.birth.color, following: Following(picture, lane: .each))] + limits)
    }

    public static func children(_ count: UInt32, of parent: Int, each occasion: simulation_particle_occasion = .death, every period: Float = 0, birth: simulation_particle_birth) -> Self {
        Self(simulation_particle_child_source(parents: 1 << UInt32(parent), occasion: occasion, count: count, every: period, inherited: 1, seed: 0, birth: birth))
    }
}

extension [ParticleRow<simulation_particle_force>] {
    public static func flight(gravity: SIMD2<Float> = .zero, drag: Float = 0, swirls: Float = 0, across size: Float = 0.5, swirling turn: Float = 0) -> Self {
        let swirl = simulation_particle_attraction(
            center: packed_float3(.zero), pull: 0, axis: packed_float3(SIMD3(0, 0, 1)), swirl: turn, core: 1, falloff: 0, reach: .infinity, line: 0)
        let turbulence = simulation_particle_turbulence(strength: swirls, size: size, turnover: 0, roughness: 0.5, octaves: 1, seed: 0, form: .push)
        return [.init(simulation_particle_gravity(acceleration: packed_float3(SIMD3(gravity, 0))))]
            + (swirls == 0 ? [] : [.init(turbulence)]) + (turn == 0 ? [] : [.init(swirl)])
            + (drag == 0 ? [] : [.init(simulation_particle_air(wind: packed_float3(.zero), rate: drag, strength: 0))]) + [.init(simulation_particle_move.plain)]
    }
}

extension [ParticleRow<simulation_particle_force>] {
    public static func settling(in air: simulation_particle_air, spread: Float, through eddies: simulation_particle_turbulence) -> Self {
        let rates = (0...8).map { step in
            let draw = Float(step) / 8
            return FieldResponse.Knot(draw, air.rate / Swift.max(1.0 / 16, 1 + spread * (2 * draw - 1)))
        }
        var blown = air
        blown.wind = packed_float3(SIMD3(air.wind.x, -air.wind.y, air.wind.z))
        return [
            .init(simulation_particle_gravity(acceleration: packed_float3(SIMD3(0, 9.80665, 0)))), .init(eddies),
            .init(blown, .varying(\.rate, following: Following(.particle(.draw), at: rates))), .init(simulation_particle_move.plain)
        ]
    }
}

extension ParticleLook {
    public static var inBirthColor: Self {
        var look = simulation_particle_look.dust
        (look.shape, look.softness) = (.sheet, 0)
        let color = Field.particle(.color)
        return Self(look, covers: true, .varying(\.light, following: Following(color, lane: .each)), .varying(\.opacity, following: Following(color, lane: .w)))
    }

    public static func glowing(
        _ colors: [[EffectColor]]? = [[]], opacity: Float = 0.75, softness: Float = 0.8, growth: Float = 1, stretch: Float = 0, tumble: Float = 0, aspect: Float? = nil, covers: Bool = false,
        fadeStart: Double = 0
    ) -> Self {
        var look = simulation_particle_look.dust
        (look.opacity, look.softness, look.stretch) = (opacity, softness, stretch)
        (look.shape, look.aspect) = (aspect == nil ? .disc : .sheet, aspect ?? 1)
        let size = FieldMember.varying(\simulation_particle_look.size, following: Following(.lived, at: [.init(0, 1), .init(1, growth)], blend: .linear))
        let turn = FieldMember.varying(\simulation_particle_look.turn, following: Following(.lived, at: [.init(0, 0), .init(1, tumble)], blend: .linear))
        return Self(look, colors: colors, covers: covers, fadeStart: fadeStart, size, turn)
    }

    public static func showing(pictures count: Int, tinted colors: [[EffectColor]] = [[.white]], opacity: Float = 1, covers: Bool = true, fadeStart: Double = 1) -> Self {
        var look = simulation_particle_look.dust
        (look.opacity, look.shape) = (opacity, .picture)
        return Self(
            look, colors: colors, covers: covers, fadeStart: fadeStart, .varying(\.picture, following: Following(.particle(.draw), at: [.init(0, 0), .init(1, Float(count))], blend: .linear)))
    }
}

extension SurfaceEffect where Self == ParticleSystem {
    public static var ambient: Self {
        Self(
            sources: [.stream(.ellipse, rate: 49.5, of: .init(life: 1...3, radius: 0.0012...0.0034, speed: 0...0.02))], forces: .flight(gravity: SIMD2(0, -0.006), drag: 0.3, swirls: 0.002),
            looks: [.glowing(opacity: 0.32)])
    }

    public static func celebration(
        at start: Double, from origin: UnitPoint = UnitPoint(x: 0.5, y: 0.7), colors: [EffectColor] = [], count: UInt32 = 96, lasting duration: Float = 1.2, size: Float = 0.007, speed: Float = 0.49
    ) -> Self {
        let place = CGRect(x: origin.x, y: origin.y, width: 0, height: 0)
        let birth = simulation_particle_birth(life: duration...duration, radius: 0.65 * size...1.35 * size, speed: 0.4 * speed...speed, within: .degrees(180))
        return Self(
            sources: [.burst(in: place, .init(burst: count, start: Float(start), length: 1e-3), of: birth)], forces: .flight(gravity: SIMD2(0, 0.625), drag: 1.4, swirls: 0.01),
            looks: [.glowing(colors.isEmpty ? [[]] : colors.map { color in [color] }, opacity: 1, softness: 0.12, tumble: 20, aspect: 0.65, fadeStart: 0.64)])
    }

    public static var confetti: Self {
        Self(
            sources: [.stream(.ellipse, rate: 256, of: .init(life: 1...3, radius: 0.0028...0.007, speed: 0.14...0.62, within: .degrees(145)))],
            forces: .flight(gravity: SIMD2(0, 0.14), drag: 1.4, swirls: 0.018), looks: [.glowing(softness: 0.25, tumble: 9, aspect: 0.65, covers: true, fadeStart: 0.64)])
    }

    public static var fire: Self {
        Self(
            sources: [.stream(.ellipse, in: .hearth, rate: 92, of: .init(life: 0.5...1.4, radius: 0.003...0.009, speed: 0.08...0.35, within: .degrees(60)))],
            forces: .flight(gravity: SIMD2(0, -0.12), drag: 0.5, swirls: 0.028), looks: [.glowing(.ember, stretch: 0.003)])
    }

    public static var fireflies: Self {
        let shy = simulation_particle_attraction(
            center: packed_float3(.zero), pull: -0.2, axis: packed_float3(.zero), swirl: 0, core: 0.05, falloff: 1, reach: .infinity, line: 0)
        return Self(
            sources: [.stream(.ellipse, rate: 24, of: .init(life: 2...4, radius: 0.00004...0.00006, speed: 0...0.03))], forces: .flight(drag: 0.8, swirls: 0.02),
            looks: [.glowing([[.stated(Color(red: 1, green: 0.96, blue: 0.62)), .stated(Color(red: 0.72, green: 0.95, blue: 0.32))]], opacity: 0.9, growth: 100)], pointer: .init(shy))
    }

    public static var fireworks: Self {
        let families: [[EffectColor]] = [
            [.stated(Color(red: 1, green: 0.91, blue: 0.67)), .stated(Color(red: 1, green: 0.43, blue: 0.12))],
            [.stated(Color(red: 0.8, green: 0.95, blue: 1)), .stated(Color(red: 0.16, green: 0.45, blue: 1))],
            [.stated(Color(red: 0.9, green: 1, blue: 0.75)), .stated(Color(red: 0.2, green: 0.85, blue: 0.35))],
            [.stated(Color(red: 1, green: 0.82, blue: 0.95)), .stated(Color(red: 0.85, green: 0.2, blue: 0.75))]
        ]
        let source = Field.particle(.source)
        let falling = Following(source, at: [.init(0.5, SIMD4(0, 0.18, 0, 0)), .init(0.5, SIMD4(0, 0.12, 0, 0))], blend: .step)
        let rising = Following(source, at: [.init(0.5, 0), .init(0.5, 4)], blend: .step)
        let drag = simulation_particle_air(wind: packed_float3(.zero), rate: 0, strength: 0)
        return Self(
            sources: [
                .stream(.ellipse, in: .hearth, rate: 2, of: .init(life: 1...1, radius: 0.0015...0.0025, speed: 0.55...0.8, within: .degrees(24))),
                .children(1, of: 0, each: .flight, every: 1.0 / 30, birth: .init(life: 0.2...0.5, radius: 0.0006...0.0012, speed: 0...0.04)),
                .children(500, of: 0, birth: .init(life: 0.8...1.6, radius: 0.001...0.0024, speed: 0.1...1.2))
            ],
            forces: [
                .init(simulation_particle_gravity(acceleration: packed_float3(.zero)), .varying(\.acceleration, following: falling)), .init(drag, .varying(\.rate, following: rising)),
                .init(simulation_particle_move.plain)
            ], looks: [.glowing(families, stretch: 0.008), .glowing(.ember, growth: 0), .glowing(families, growth: 0, stretch: 0.02)])
    }

    public static var magic: Self {
        let birth = simulation_particle_birth(life: 1...3, radius: 0.0016...0.0048, speed: 0...0.02)
        return Self(
            sources: [.stream(.ring, rate: 96, of: birth), .children(1, of: 0, birth: birth)], forces: .flight(gravity: SIMD2(0, -0.024), drag: 0.6, swirls: 0.030, swirling: 0.9), looks: [.glowing()])
    }

    public static var rain: Self {
        Self(
            sources: [.stream(in: .sky, rate: 57, of: .init(life: 1.7...3.4, radius: 0.0004...0.00145, speed: 0.42...0.92, toward: .degrees(82), within: .degrees(12)))],
            forces: .flight(gravity: SIMD2(-0.04, 0.08), drag: 0.05, swirls: 0.026, across: 0.22), looks: [.glowing(.water, opacity: 0.24, softness: 0.6, stretch: 0.026)])
    }

    public static var smoke: Self {
        Self(
            sources: [.stream(.ellipse, in: .hearth, rate: 48, of: .init(life: 1...3, radius: 0.003...0.018, speed: 0...0.02))],
            forces: .flight(gravity: SIMD2(0.012, -0.048), drag: 0.9, swirls: 0.014, across: 0.048), looks: [.glowing(opacity: 0.22, growth: 2, covers: true)])
    }

    public static var snow: Self {
        Self(
            sources: [.stream(in: .sky, rate: 27, of: .init(life: 5...11, radius: 0.00065...0.0052, speed: 0.07...0.22, toward: .degrees(90), within: .degrees(35)))],
            forces: .flight(gravity: SIMD2(0.008, 0.12), drag: 0.8, swirls: 0.028, across: 0.072), looks: [.glowing([[.white]], opacity: 0.57, covers: true)])
    }

    public static var spark: Self {
        let birth = simulation_particle_birth(life: 1...3, radius: 0.0006...0.0036, speed: 0.12...0.52, within: .degrees(125))
        return Self(
            sources: [.stream(.ellipse, in: CGRect(x: 0.47, y: 0.46, width: 0.06, height: 0.08), rate: 68, of: birth), .children(1, of: 0, birth: birth)],
            forces: .flight(gravity: SIMD2(0, 0.24), drag: 1.1), looks: [.glowing(.ember, stretch: 0.036)])
    }

    public static var splash: Self {
        Self(
            sources: [
                .stream(in: CGRect(x: 0, y: 0.98, width: 1, height: 0), rate: 40, of: .init(life: 0.01...0.02, radius: 0.0012...0.0034)),
                .children(10, of: 0, birth: .init(life: 0.2...0.5, radius: 0.0006...0.0014, speed: 0.08...0.25, within: .degrees(100)))
            ], forces: .flight(gravity: SIMD2(0, 0.6), drag: 0.5), looks: [.glowing(opacity: 0), .glowing(.water, opacity: 0.35, stretch: 0.012)])
    }

    public static var vortex: Self {
        Self(
            sources: [.stream(.ring, rate: 320, of: .init(life: 1...3, radius: 0.0012...0.004, speed: 0...0.02))], forces: .flight(drag: 0.25, swirls: 0.012, swirling: 3.2),
            looks: [.glowing(stretch: 0.002)])
    }
}
