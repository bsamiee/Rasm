public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Imaging
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SimulationLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ParticleSystem: SurfaceEffect, FiniteSurfaceEffect, ComputeEffect, Simulated {
    private static let mostPictures = 64

    public var sources: [SimulationRow<simulation_particle_origin>]
    public var forces: [SimulationRow<simulation_particle_force>] = [.init(simulation_particle_move.plain)]
    public var looks: [ParticleLook] = [.init(.dust, colors: [[]])]
    public var pictures: [FieldPicture] = []
    public var pictureResolution: Int = 256
    public var margin: Float = 0.25
    public var fluid: simulation_medium = .air
    public var across: SimulationSpace.Sides = .open
    public var down: SimulationSpace.Sides = .open
    public var pointer: SimulationRow<simulation_particle_force>? = nil
    public var overflow: simulation_particle_overflow = .oldest
    public var capacity: Int? = nil
    public var automaticCapacityLimit: Int = 1 << 21
    public var lead: Double? = nil
    public var shutter: Double = 0
    public var focus: imaging_lens_focus? = nil
    public var bokeh: effect_bokeh = .init()
    public var seed: UInt32 = 1
    public var clock: SimulationClock = .init(mostSteps: 8, mostLag: 0)
}

extension ParticleSystem {
    private struct Brood {
        let count: Double
        let reach: Double
    }

    public var drivers: EffectDriver {
        let asked: EffectDriver = [sources.drivers, forces.drivers, looks.drivers, pictures.drivers, pointer?.drivers ?? []]
        let touched: EffectDriver = pointer == nil ? [] : [.hover, .drag]
        return animation?.isEmpty == true ? [] : asked.union(touched).union(.clock)
    }

    public var authoredColors: [EffectColor] { sources.authoredColors + forces.authoredColors + looks.authoredColors + pictures.authoredColors + (pointer?.authoredColors ?? []) }

    private var hasGrid: Bool { sources.contains { source in source.type == simulation_particle_grid_source.number } }

    private var longest: Double {
        let reach = descent(of: births()).lazy.map(\.reach).max() ?? 0
        return reach.isFinite ? reach : 0
    }

    private var animation: [Range<Double>]? {
        let lives = sources.map { source in source.followsLife ? .infinity : source.birth?.expiry ?? 0 }
        let isCrowded = overflow == .wait && (capacity ?? automaticCapacityLimit) < most()
        let spans = births().keys.sorted().map { index -> Range<Double>? in
            let reach = descent(of: [index: 1], living: lives).lazy.map(\.reach).max() ?? 0
            return sources[index].emission.flatMap { emission -> Range<Double>? in
                let start = Double(emission.start)
                return emission.end.flatMap { end in reach.isFinite ? start..<(reach > 0 ? max(start, end) + reach : start) : nil }
            }
        }
        return isCrowded || spans.contains(nil) ? nil : spans.compactMap(\.self).filter { span in !span.isEmpty }
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { excess() }

    private func excess() -> [RenderingError.Refusal] {
        let counts: [(count: Int, limits: ClosedRange<Int>, name: String)] = [
            (sources.count, 0...Int(simulation_particle_source_limit), "sources"), (looks.count, 1...Int(simulation_particle_source_limit), "looks"),
            (forces.count + (pointer == nil ? 0 : 1), 0...Int(simulation_particle_row_limit), "forces"), (pictures.count, 0...Self.mostPictures, "pictures"),
            (capacity ?? automaticCapacityLimit, 0...Int(simulation_particle_capacity_limit), capacity == nil ? "automaticCapacityLimit" : "capacity")
        ]
        let crowded = counts.compactMap { stated in RenderingError.Refusal.count(stated.count, within: stated.limits, at: stated.name) }
        let numbers: [(value: Double, name: String)] = [(lead ?? 0, "lead"), (shutter, "shutter")]
        let astray = numbers.filter { number in !(number.value >= 0 && number.value.isFinite) }.map { number in
            RenderingError.Refusal(number.value, outside: 0...Double.greatestFiniteMagnitude, at: number.name, titled: "The \(number.name) of a system")
        }
        let unfit = sources.enumerated().compactMap { index, source in source.fault(among: sources.count)?.within("sources[\(index)]") }
        return crowded + astray + unfit
    }

    // --- [POPULATION]

    public func passes(in frame: EffectFrame) -> [EffectPass] {
        let time = frame.context.looped(frame.context.time)
        let windows = animationWindows(in: frame)
        let next = time + (frame.context.loop ?? 0)
        let isShown = windows.map { windows in windows.contains { window in window.contains(time) || window.contains(next) } } ?? true
        return isShown ? [.drawn(by: self)] : []
    }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { animation.map { windows in frame.budget.prefersTransitionCrossfade ? [] : windows } }

    func most(over bounds: SIMD2<Float> = .one, in context: EffectContext = .idle) -> Int {
        let broods = descent(of: births(over: bounds, in: context))
        let born = broods.reduce(Double(sources.count)) { sum, brood in sum + brood.count }
        return Int(min(max(1, born.rounded(.up)), Double(simulation_particle_capacity_limit)))
    }

    private func births(over bounds: SIMD2<Float> = .one, in context: EffectContext = .idle) -> [Int: Double] {
        let roots = sources.enumerated().lazy.compactMap { index, source -> (Int, Double)? in
            source.births(over: bounds, stepping: 1 / clock.stepsPerSecond, in: context).flatMap { count in count > 0 ? (index, count) : nil }
        }
        return Dictionary(uniqueKeysWithValues: roots)
    }

    private func descent(of roots: [Int: Double], living life: [Double]? = nil) -> some Sequence<Brood> {
        let most = Double(simulation_particle_capacity_limit)
        let lives = life ?? sources.map { source in source.birth?.longest ?? 0 }
        let children = sources.enumerated().compactMap { index, source in source.child.map { child in (index: index, child: child) } }
        let first = roots.mapKeyedValues { index, count in Brood(count: min(count, most), reach: lives[index]) }
        let generations = sequence(first: first) { parents in
            let born = children.lazy.compactMap { index, child -> (Int, Brood)? in
                let family = parents.lazy.filter { parent, _ in child.parents >> UInt32(parent) & 1 == 1 }
                let brood = family.reduce(Brood(count: 0, reach: -.infinity)) { held, parent in
                    let count = parent.value.count * child.births(over: lives[parent.key], most: most)
                    return Brood(count: held.count + count, reach: max(held.reach, parent.value.reach))
                }
                return brood.count > 0 ? (index, Brood(count: min(brood.count, most), reach: brood.reach + lives[index])) : nil
            }
            let next = Dictionary(uniqueKeysWithValues: born)
            return next.isEmpty ? nil : next
        }
        return generations.prefix(children.count + 1).lazy.flatMap(\.values)
    }

    // --- [ENCODING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (context, target, device) = (frame.context, textures.destination, graph.commandQueue.device)
        try RenderingError.require(target.device === device && textures.session.device === device, .sameDevice)
        try RenderingError.require(target.textureType == .type2D, .textureType(target.textureType))
        try RenderingError.require(none: excess())
        let space = context.working(for: target)
        let bounds = SIMD2(Float(target.width), Float(target.height)) / Float(min(target.width, target.height))
        let run = lead ?? (hasGrid ? 0 : longest)
        let rows = rows(over: bounds, after: run, in: context, as: space)
        let framed = rows.joined().map(\.record).framed(over: bounds)
        let content = try textures.content(for: framed, in: frame, into: &graph)
        let origin = run + (context.overlap == nil ? 0 : context.loop ?? 0)
        func late(at step: SimulationStep) -> Double { origin + step.time - context.looped(step).time }
        let steady = try design(of: rows, over: bounds, after: run, from: origin, reading: late(at: .first), in: context)
        func placed(at step: SimulationStep, showing shown: SimulationStep, into graph: inout PassGraph) throws(RenderingError) -> ParticleDesign {
            let laid = try graph.lay(framed, cells: SIMD2(target.width, target.height), over: bounds, from: -bounds / 2, at: shown, showing: content, of: textures, in: frame)
            var design = steady
            design.lists =
                try laid.isEmpty && context.overlap == nil ? steady.lists : FieldLists(stating: rows, under: FieldConditions(extent: bounds, prepared: laid, delay: late(at: step)), types: .particles)
            return design
        }
        try textures.lit(in: space.displayEncoding, of: frame, label: "Effects.Particles", into: &graph) { light, picture, graph throws(RenderingError) in
            let born = rows[0].map(\.record)
            let moved = try textures.session.evolve(
                Self.self, for: .init(steady.capacity, seed, run, bounds, margin, across, down, sources.map(\.type), born.map(\.bytes), born.map(\.reads)), clock: clock, to: context.time,
                into: &graph,
                make: { allocator throws(RenderingError) in
                    try (0..<2).map { _ throws(RenderingError) in
                        try ParticleState(of: steady.capacity) { bytes, label throws(RenderingError) in try allocator.buffer(of: UInt8.self, count: bytes, label: label) }
                    }
                },
                step: { states, moment, graph throws(RenderingError) in
                    let (before, after) = moment.states(in: states)
                    return [.plan(try placed(at: moment, showing: moment, into: &graph).plan(from: moment.index == 0 ? nil : before, into: after, at: moment, on: device))]
                })
            let last = moved.last
            let sight = sight(over: target, in: steady.domain, behind: (1 - moved.share) * last.seconds, since: last.seconds)
            let sheet = try sheet(as: space, over: textures, in: frame, into: &graph)
            let shown = try placed(at: last, showing: SimulationStep(index: 0, time: context.time, seconds: 0), into: &graph)
            try draw(shown, in: last.states(in: moved.state).after, at: last, seen: sight, over: light, showing: sheet, into: picture, on: &graph)
        }
    }

    func drawn(after seconds: Double, across bounds: SIMD2<Float>, over light: any MTLTexture, in context: EffectContext, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(none: excess())
        let design = try design(of: rows(over: bounds, after: 0, in: context, as: .extendedLinearSRGB), over: bounds, after: seconds, from: seconds, in: context)
        let state = try ParticleState(of: design.capacity) { bytes, label throws(RenderingError) in try graph.buffer(of: UInt8.self, count: bytes, label: label) }
        try graph.encode(design.plan(from: nil, into: state, at: .first, on: light.device))
        var sight = sight(over: light, in: design.domain, behind: 0, since: seconds)
        (sight.view.camera.lens.size, sight.opened.camera.lens.size) = (bounds, bounds)
        let picture = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Particles")
        try draw(design, in: state, at: .first, seen: sight, over: light, showing: nil, into: picture, on: &graph)
        return picture
    }

    private func rows(over bounds: SIMD2<Float>, after lead: Double, in context: EffectContext, as space: PixelColorSpace) -> [[(type: UInt32, record: AuthoredRecord)]] {
        let place = (SIMD2(Float(context.interaction.normalizedLocation.x), Float(context.interaction.normalizedLocation.y)) - 0.5) * bounds
        let pull = pointer.map { row in row.pulling(toward: place, by: Float(context.interaction.presence)) }
        return [
            sources.map { source in source.begun(after: lead, in: context).laid(over: bounds).entry }, ([pull].compactMap(\.self) + forces).map(\.entry),
            looks.map { look in (type: UInt32.zero, record: look.drawn(in: context, as: space)) }
        ]
    }

    private func design(
        of rows: [[(type: UInt32, record: AuthoredRecord)]], over bounds: SIMD2<Float>, after lead: Double, from origin: Double, reading delay: Double = 0, in context: EffectContext
    ) throws(RenderingError) -> ParticleDesign {
        let lists = try FieldLists(stating: rows, under: FieldConditions(extent: bounds, delay: delay), types: .particles)
        func margin(_ side: simulation_side) -> Float { side == .open ? max(0, self.margin) : 0 }
        let (before, after) = (SIMD2(margin(across.lower), margin(down.lower)), SIMD2(margin(across.upper), margin(down.upper)))
        let domain = simulation_domain(
            origin: packed_float3(SIMD3(-bounds / 2 - before, -0.5)), size: packed_float3(SIMD3(bounds + before + after, 1)), lower: (across.lower, down.lower, .open),
            upper: (across.upper, down.upper, .open))
        let seats = capacity ?? min(automaticCapacityLimit, most(over: bounds, in: context))
        return ParticleDesign(lists: lists, system: self, domain: domain, capacity: max(1, seats), lead: lead, origin: origin)
    }

    private func sight(over picture: any MTLTexture, in domain: simulation_domain, behind ahead: Double, since interval: Double) -> simulation_particle_sight {
        let view = shading_camera_view.flat(over: picture)
        var sight = simulation_particle_sight()
        (sight.domain, sight.view, sight.opened, sight.up) = (domain, view, view, packed_float3(SIMD3(0, -1, 0)))
        (sight.shutter, sight.ahead, sight.interval) = (Float(shutter), Float(ahead), Float(interval))
        return sight
    }

    private func draw(
        _ design: ParticleDesign, in state: ParticleState, at moment: SimulationStep, seen sight: simulation_particle_sight, over light: (any MTLTexture)?, showing sheet: (any MTLTexture)?,
        into picture: any MTLTexture, on graph: inout PassGraph
    ) throws(RenderingError) {
        let drawing = try design.sprites(of: state, seen: sight, at: moment, on: picture.device)
        let sprites = try graph.encode(drawing)[simulation_particle_sprites_role.sprites]
        try graph.draw(
            sprites: sprites, count: state.after[.store], capacity: UInt32(design.capacity), covers: looks.contains(where: \.covers), into: picture, view: sight.view, focus: focus, bokeh: bokeh,
            over: light, showing: sheet)
    }

    // --- [PICTURES]

    private func sheet(as space: PixelColorSpace, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        let pixels = shading_color_pixel(space: space)
        let stills = try pictures.map { picture throws(RenderingError) in try picture.opened() }.compactMap(\.self)
        func opened(on graph: inout PassGraph) throws(RenderingError) -> [any MTLTexture] {
            try pictures.map { picture throws(RenderingError) in try graph.opened(picture, as: pixels, over: textures, in: frame) }
        }
        switch (pictures.isEmpty, stills.count == pictures.count) {
        case (true, _): return nil
        case (false, true):
            return try textures.session.prepared(of: ParticleLook.self, for: .init(stills, space, pictureResolution), into: &graph) { allocator throws(RenderingError) in
                try self.sheet(for: stills.map { still in max(still.width, still.height) }, by: allocator)
            } filling: { sheet, graph throws(RenderingError) in
                try Self.fitted(opened(on: &graph), holding: pixels, into: sheet)
            }.held
        case (false, false):
            let held = try opened(on: &graph)
            let sides = held.map { picture in max(picture.width, picture.height) }
            let sheet = try textures.session.resources(of: ParticleLook.self, for: .init(sides, pictureResolution), in: graph) { allocator throws(RenderingError) in
                try self.sheet(for: sides, by: allocator)
            }
            try graph.encode(Self.fitted(held, holding: pixels, into: sheet))
            return sheet
        }
    }

    private func sheet(for sides: [Int], by allocator: ComputeEffectSession.Allocator) throws(RenderingError) -> any MTLTexture {
        let side = max(1, min(sides.max() ?? 1, pictureResolution, allocator.device.maximumTexture2DExtent))
        return try allocator.texture(
            width: side, height: side, pixelFormat: .rgba16Float, label: "Effects.ParticlePictures", slices: sides.count, levels: MipPyramid.levelCount(width: side, height: side))
    }

    private static func fitted(_ pictures: [any MTLTexture], holding pixels: shading_color_pixel, into sheet: any MTLTexture) throws(RenderingError) -> [Pass] {
        let passes = try pictures.enumerated().map { slice, picture throws(RenderingError) in try MipPyramid(sheet, slice: slice).passes { base in .plan(fitted(picture, holding: pixels, into: base)) }
        }
        return passes.flatMap(\.self)
    }

    private static func fitted(_ picture: any MTLTexture, holding pixels: shading_color_pixel, into square: any MTLTexture) -> Pass.Plan {
        let (width, height) = (Int32(picture.width), Int32(picture.height))
        let side = max(width, height)
        let (left, top) = ((width - side) / 2, (height - side) / 2)
        var resizing = imaging_resizing()
        (resizing.columns, resizing.rows, resizing.pixels) = (UInt32(width), UInt32(height), pixels)
        resizing.region = shading_sample_region(left: left, top: top, right: left + side, bottom: top + side)
        (resizing.shrinking, resizing.growing, resizing.across, resizing.down) = (.mitchell, .mitchell, .transparent_black, .transparent_black)
        return Pass.Plan(
            unsafe imaging_resizing_plan, resizing, size: SIMD2(square.width, square.height), reading: [imaging_resizing_role.picture: .texture(picture)], writing: [.resized: .texture(square)],
            library: .imaging)
    }
}

private struct ParticleState: Sendable {
    let before: [simulation_particles_role: Pass.Plan.Resource?]
    let after: [simulation_particles_role: Pass.Plan.Resource]
    let drawn: [simulation_particle_sprites_role: Pass.Plan.Resource?]

    init(of capacity: Int, by room: (Int, String) throws(RenderingError) -> any MTLBuffer) throws(RenderingError) {
        func allocate<Element>(_ role: simulation_particles_role, _: Element.Type, _ count: Int) throws(RenderingError) -> Pass.Plan.Resource {
            .buffer(try room(count * MemoryLayout<Element>.stride, "Effects.Particles.\(role.rawValue)"))
        }
        let particles = try allocate(.particles, simulation_particle.self, capacity)
        let homes = try allocate(.homes, simulation_particle_home.self, capacity)
        let order = try allocate(.order, SIMD4<UInt32>.self, capacity / SIMD4<UInt32>.scalarCount + 1)
        let store = try allocate(.store, simulation_particle_store.self, 1)
        before = [.before: particles, .homes_before: homes, .order_before: order, .store_before: store]
        after = [.particles: particles, .homes: homes, .order: order, .store: store]
        drawn = [.particles: particles, .homes: homes, .order: order, .store: store]
    }
}

private struct ParticleDesign: Sendable {
    struct Step: @unsafe RecordOverRows {
        let design: ParticleDesign
        let moment: SimulationStep

        @safe func stating<Value>(_ read: (UnsafePointer<simulation_particle_step>, FieldNodes) -> Value) -> Value {
            let system = design.system
            let interval = moment.index == 0 ? design.lead : moment.seconds
            return design.lists.withNodes { nodes in
                let (fields, sources, forces) = unsafe (nodes.fields, nodes.lists[0], nodes.lists[1])
                let stated = unsafe simulation_particle_design(
                    medium: system.fluid, overflow: system.overflow, flat: 1, seed: system.seed, passing: 0, fields: fields.first, field_count: fields.count, sources: sources.first,
                    source_count: sources.count, forces: forces.first, force_count: forces.count, fluid: nil)
                return withUnsafePointer(to: stated) { stated in
                    let step = unsafe simulation_particle_step(
                        design: stated, domain: design.domain, capacity: UInt32(design.capacity), reserved: 0, time: moment.time + design.origin - interval, interval: interval)
                    return withUnsafePointer(to: step) { step in unsafe read(step, nodes) }
                }
            }
        }
    }

    struct Drawing: @unsafe RecordOverRows {
        let design: ParticleDesign
        let sight: simulation_particle_sight
        let time: Double

        @safe func stating<Value>(_ read: (UnsafePointer<simulation_particle_drawing>, FieldNodes) -> Value) -> Value {
            design.lists.withNodes { nodes in
                let (fields, looks) = unsafe (nodes.fields, nodes.lists[2])
                switch unsafe looks.first {
                case let first?:
                    let drawing = unsafe simulation_particle_drawing(
                        fields: fields.first, field_count: fields.count, looks: first, look_count: looks.count, capacity: UInt32(design.capacity), sight: sight, time: time)
                    return withUnsafePointer(to: drawing) { drawing in unsafe read(drawing, nodes) }
                case nil: preconditionFailure("A system is admitted with a look")
                }
            }
        }
    }

    var lists: FieldLists
    let system: ParticleSystem
    let domain: simulation_domain
    let capacity: Int
    let lead: Double
    let origin: Double

    func plan(from before: ParticleState?, into after: ParticleState, at moment: SimulationStep, on device: any MTLDevice) throws(RenderingError) -> Pass.Plan {
        try Step(design: self, moment: moment).plan(
            unsafe simulation_particles_plan, showing: unsafe simulation_particles_pictures_read, from: simulation_particles_role.pictures, on: device, reading: before?.before ?? [:],
            writing: after.after)
    }

    func sprites(of state: ParticleState, seen sight: simulation_particle_sight, at moment: SimulationStep, on device: any MTLDevice) throws(RenderingError) -> Pass.Plan {
        try Drawing(design: self, sight: sight, time: moment.time + origin).plan(
            unsafe simulation_particle_sprites_plan, showing: unsafe simulation_particle_sprites_pictures_read, from: simulation_particle_sprites_role.pictures, on: device, reading: state.drawn,
            making: [.sprites])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWING]

extension PassGraph {
    mutating func draw(
        sprites: Pass.Plan.Resource?, count: Pass.Plan.Resource?, capacity: UInt32, covers: Bool, into picture: any MTLTexture, view: shading_camera_view, focus: imaging_lens_focus? = nil,
        bokeh: effect_bokeh = .init(), over light: (any MTLTexture)? = nil, showing sheet: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        var painting = effect_sprites.standard
        (painting.capacity, painting.view, painting.order) = (capacity, view, covers ? .middle : .none)
        (painting.focus, painting.bokeh) = (focus ?? .init(), bokeh)
        let reading: [effect_sprites_role: Pass.Plan.Resource?] = [.count: count, .sprites: sprites, .scene: light.map { light in .texture(light) }, .pictures: sheet.map { sheet in .texture(sheet) }]
        try encode(Pass.Plan(unsafe effect_sprites_plan, painting, reading: reading, writing: [.picture: .texture(picture)], library: .bundle(EffectLibrary.bundle)))
    }
}

extension shading_camera_view {
    static func flat(over picture: any MTLTexture, spanning box: SIMD3<Float>? = nil) -> Self {
        let extent = SIMD2(Float(picture.width), Float(picture.height))
        let middle = (box ?? .zero) / 2
        var view = Self()
        view.camera.view_to_world.rows = (SIMD4(1, 0, 0, 0), SIMD4(0, -1, 0, 0), SIMD4(0, 0, -1, 0), SIMD4(middle.x, middle.y, -1, 1))
        (view.camera.lens.kind, view.camera.lens.width, view.camera.lens.height) = (.orthographic, UInt32(picture.width), UInt32(picture.height))
        (view.camera.lens.size, view.depth) = (box.map { box in SIMD2(box.x, box.y) } ?? extent / extent.min(), shading_camera_depth(scale: 1, offset: 0, empty: 0, reciprocal: 0))
        return view
    }
}

// --- [PRESETS]

extension [[EffectColor]] {
    fileprivate static let ember: Self = [[.stated(Color(red: 1, green: 0.91, blue: 0.67)), .stated(Color(red: 1, green: 0.43, blue: 0.12)), .stated(Color(red: 0.85, green: 0.15, blue: 0.04))]]
    fileprivate static let water: Self = [[.stated(Color(red: 0.76, green: 0.86, blue: 1)), .white]]
}

extension CGRect {
    fileprivate static let hearth = Self(x: 0.42, y: 0.74, width: 0.16, height: 0.08)
    fileprivate static let sky = Self(x: 0, y: -0.08, width: 1, height: 0.08)
}

extension SimulationRow where Row == simulation_particle_origin {
    public static func stream(_ outline: Outline = .box, in region: CGRect = .init(x: 0, y: 0, width: 1, height: 1), rate: Float, of birth: simulation_particle_birth) -> Self {
        burst(outline, in: region, .init(rate: rate), of: birth)
    }

    public static func burst(
        _ outline: Outline = .box, in region: CGRect = .init(x: 0, y: 0, width: 1, height: 1), _ emission: simulation_particle_emission, of birth: simulation_particle_birth
    ) -> Self {
        var source = simulation_particle_shape_source()
        (source.emission, source.birth) = (emission, birth)
        return Self(outline, in: region, source)
    }

    public static func grains(
        _ width: Float, of picture: Field = .picture(.content), by lane: field_lane = .w, in region: CGRect = .init(x: 0, y: 0, width: 1, height: 1), leaving moment: Following,
        of birth: simulation_particle_birth? = nil, lasting life: Following? = nil, seed: UInt32 = 0
    ) -> Self {
        var source = simulation_particle_grid_source.coarse_sand
        (source.width, source.birth.radius, source.shape.lane, source.seed) = (width, width / 2, lane, seed)
        source.birth = birth ?? source.birth
        let limits: [FieldMember<simulation_particle_grid_source>] = life.map { life in [.varying(\.birth.life, following: life)] } ?? []
        let members: [FieldMember<simulation_particle_grid_source>] = [
            .field(picture, at: \.shape.field), .varying(\.moment, following: moment), .varying(\.birth.color, following: Following(picture, lane: .each))
        ]
        return Self(source, members + limits, in: Place(outline: .box, region: region.standardized))
    }

    public static func children(
        _ count: UInt32, of parents: Int..., each occasion: simulation_particle_occasion = .death, every period: Float = 0, inherited: Float = 1, seed: UInt32 = 0, birth: simulation_particle_birth
    ) -> Self {
        let allowed = 0..<Int(simulation_particle_source_limit)
        let mask = parents.allSatisfy(allowed.contains) ? parents.reduce(UInt32.zero) { bits, parent in bits | 1 << parent } : 0
        return Self(simulation_particle_child_source(parents: mask, occasion: occasion, count: count, every: period, inherited: inherited, seed: seed, birth: birth))
    }
}

extension [SimulationRow<simulation_particle_force>] {
    public static func flight(gravity: SIMD2<Float> = .zero, drag: Float = 0, swirls: Float = 0, across size: Float = 0.5, swirling turn: Float = 0) -> Self {
        let swirl = simulation_particle_attraction(center: packed_float3(.zero), pull: 0, axis: packed_float3(SIMD3(0, 0, 1)), swirl: turn, core: 1, falloff: 0, reach: .infinity, line: 0)
        let turbulence = simulation_particle_turbulence(strength: swirls, size: size, turnover: 0, roughness: 0.5, octaves: 1, seed: 0, form: .push)
        let air = simulation_particle_air(wind: packed_float3(.zero), rate: drag, strength: 0)
        let asked: [Element?] = [
            Element(simulation_particle_gravity(acceleration: packed_float3(SIMD3(gravity, 0)))), swirls == 0 ? nil : Element(turbulence), turn == 0 ? nil : Element(swirl),
            drag == 0 ? nil : Element(air), Element(simulation_particle_move.plain)
        ]
        return asked.compactMap(\.self)
    }

    public static func settling(
        in air: simulation_particle_air, spread: Float, through eddies: simulation_particle_turbulence, gravity: SIMD3<Float> = SIMD3(0, 9.80665, 0), maximumRateFactor: Float = 16,
        segments: Int? = nil
    ) -> Self {
        let least = 1 / Swift.max(1, maximumRateFactor)
        let rates = [FieldResponse.Knot].steps(segments: segments) { draw in air.rate / Swift.max(least, 1 + spread * (2 * draw - 1)) }
        var blown = air
        blown.wind = packed_float3(SIMD3(air.wind.x, -air.wind.y, air.wind.z))
        return [
            .init(simulation_particle_gravity(acceleration: packed_float3(gravity))), .init(eddies), .init(blown, .varying(\.rate, following: Following(.particle(.draw), at: rates))),
            .init(simulation_particle_move.plain)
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
        let size = FieldMember.varying(\simulation_particle_look.size, following: Following(.lived).scaled(from: 1, to: Double(growth)))
        let turn = FieldMember.varying(\simulation_particle_look.turn, following: Following(.lived).scaled(from: 0, to: Double(tumble)))
        return Self(look, colors: colors, covers: covers, fadeStart: fadeStart, size, turn)
    }

    public static func showing(pictures count: Int, tinted colors: [[EffectColor]] = [[.white]], opacity: Float = 1, covers: Bool = true, fadeStart: Double = 1) -> Self {
        var look = simulation_particle_look.dust
        (look.opacity, look.shape) = (opacity, .picture)
        return Self(look, colors: colors, covers: covers, fadeStart: fadeStart, .varying(\.picture, following: Following(.particle(.draw)).scaled(from: 0, to: Double(count))))
    }
}

extension SurfaceEffect where Self == ParticleSystem {
    public static var ambient: Self {
        Self(
            sources: [.stream(.ellipse, rate: 49.5, of: .init(life: 1...3, radius: 0.0012...0.0034, speed: 0...0.02))], forces: .flight(gravity: SIMD2(0, -0.006), drag: 0.3, swirls: 0.002),
            looks: [.glowing(opacity: 0.32)])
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
        let shy = simulation_particle_attraction(center: packed_float3(.zero), pull: -0.2, axis: packed_float3(.zero), swirl: 0, core: 0.05, falloff: 1, reach: .infinity, line: 0)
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
            sources: [.stream(.ring(), rate: 96, of: birth), .children(1, of: 0, birth: birth)], forces: .flight(gravity: SIMD2(0, -0.024), drag: 0.6, swirls: 0.030, swirling: 0.9),
            looks: [.glowing()])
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
            sources: [.stream(.ring(), rate: 320, of: .init(life: 1...3, radius: 0.0012...0.004, speed: 0...0.02))], forces: .flight(drag: 0.25, swirls: 0.012, swirling: 3.2),
            looks: [.glowing(stretch: 0.002)])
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
}
