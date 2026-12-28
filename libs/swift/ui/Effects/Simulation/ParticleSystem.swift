internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ParticleSystem: DrawnEffect, FiniteSurfaceEffect {
    private final class Population: Sendable {
        let particles: any MTLBuffer
        let submitted = Mutex<Double?>(nil)

        init(_ particles: any MTLBuffer) { self.particles = particles }
    }

    internal static let mostParticles = 1 << 18
    private static let mostPictures = 64
    private static let functions = (step: "particle_step", points: "particle_points", neighbors: "particle_neighbors", vertex: "particle_vertex")

    public var emitter: Emitter = .box
    public var region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    public var emission: Emission = .flow(rate: 100)
    public var flight: Flight = Flight()
    public var stages: [Stage] = []
    public var boundary: Boundary = .open
    public var curl: Curl? = nil
    public var attractor: Attractor? = nil
    public var flocking: Flocking? = nil
    public var shape: Shape = .disc
    public var facesMotion: Bool = false
    public var colors: ColorMode = .single()
    public var capacity: Int? = nil
    public var seed: UInt32 = 1

    // --- [BIRTH]

    public enum Emitter: Equatable, CaseIterable, Sendable {
        case box
        case ellipse
        case ring
        case point

        fileprivate var record: shader_particle_emitter {
            switch self {
            case .box: .box
            case .ellipse: .ellipse
            case .ring: .ring
            case .point: .point
            }
        }
    }

    @MemberwiseInit(.public) public struct Pulse: Equatable, Sendable {
        public var on: Double
        public var off: Double
    }

    public enum Emission: Equatable, Sendable {
        case flow(rate: Double, pulse: Pulse? = nil, total: Int? = nil, lead: Double? = nil)
        case bursts(count: Int, times: [Double] = [], overlap: Int = 4)
    }

    internal struct Births: Equatable, Sendable {
        var count: Int
        var newestAge: Double = 0
        var interval: Double = 0
        var pulse = Pulse(on: .infinity, off: 0)
        var rest: Double = 0
        var perBurst: Int = 0
        var burstAges: [Double] = []
    }

    // --- [FLIGHT]

    @MemberwiseInit(.public) public struct Flight: Equatable, Sendable {
        public var lifetime: ClosedRange<Float> = 1...3
        public var launchSpeed: ClosedRange<Float> = 0...0.02
        public var launchAngle: Angle = .degrees(-90)
        public var spread: Angle = .degrees(360)
        public var gravity: SIMD2<Float> = .zero
        public var damping: Float = 0
        public var radius: ClosedRange<Float> = 0.0012...0.0034
        public var growth: Float = 1
        public var fadeStart: Float = 0
        public var opacity: Float = 0.75
        public var softness: Float = 0.8
        public var stretch: Float = 0
        public var tumble: Float = 0

        fileprivate var isDrawable: Bool {
            let motion: [Float] = [lifetime.upperBound, launchSpeed.upperBound, Float(launchAngle.radians), Float(spread.radians), gravity.x, gravity.y, damping]
            let look: [Float] = [radius.upperBound, growth, fadeStart, opacity, softness, stretch, tumble]
            let isFinite = motion.allSatisfy(\.isFinite) && look.allSatisfy(\.isFinite)
            return isFinite && lifetime.lowerBound > 0 && launchSpeed.lowerBound >= 0 && radius.lowerBound > 0 && spread.radians >= 0 && damping >= 0 && growth >= 0
        }
    }

    @MemberwiseInit(.public) public struct Stage: Equatable, Sendable {
        public enum Occasion: Equatable, CaseIterable, Sendable {
            case death
            case flight

            fileprivate var record: shader_particle_occasion {
                switch self {
                case .death: .death
                case .flight: .flight
                }
            }
        }

        public var occasion: Occasion = .death
        public var count: Int
        public var flight: Flight
        public var colors: ColorMode? = nil
    }

    // --- [FORCES]

    public enum Boundary: Equatable, Sendable {
        case open
        case floor(restitution: Float)
        case box(restitution: Float)

        fileprivate var reflection: SIMD4<Float> {
            switch self {
            case .open: SIMD4(repeating: -1)
            case .floor(let restitution): SIMD4(-1, -1, -1, min(max(restitution, 0), 1))
            case .box(let restitution): SIMD4(repeating: min(max(restitution, 0), 1))
            }
        }
    }

    @MemberwiseInit(.public) public struct Curl: Equatable, Sendable {
        public var strength: Float
        public var scale: Float = 0.5
    }

    @MemberwiseInit(.public) public struct Attractor: Equatable, Sendable {
        public enum Center: Equatable, Sendable {
            case point(UnitPoint)
            case pointer
        }

        public var center: Center = .point(.center)
        public var pull: Float = 0
        public var swirl: Float = 0
        public var core: Float = 0.05
    }

    @MemberwiseInit(.public) public struct Flocking: Equatable, Sendable {
        public var radius: Float
        public var separation: Float
        public var alignment: Float
        public var cohesion: Float

        fileprivate var isActive: Bool { radius > 0 && (separation != 0 || alignment != 0 || cohesion != 0) }
    }

    // --- [APPEARANCE]

    public enum Shape: Equatable, Sendable {
        case disc
        case paper(aspect: Float = 0.65)
        case pictures([CGImage], tinted: Bool = true)

        fileprivate var fragment: (name: String, blend: PipelineBlendMode) {
            switch self {
            case .disc: ("particle_disc", .additive)
            case .paper: ("particle_paper", .additive)
            case .pictures: ("particle_picture", .premultipliedAlpha)
            }
        }

        fileprivate var aspect: Float {
            switch self {
            case .paper(let aspect): max(aspect, 0)
            case .disc, .pictures: 1
            }
        }
    }

    public enum ColorMode: Equatable, Hashable, Sendable {
        case single(Color? = nil)
        case random([Color])
        case ramp([Color])
        case rampRandom([[Color]])

        fileprivate var ramps: [[Color]] {
            switch self {
            case .single(let color): [color.map { [$0] } ?? []]
            case .random(let colors): colors.map { [$0] }
            case .ramp(let colors): [colors]
            case .rampRandom(let palettes): palettes
            }
        }

        fileprivate func colors(in context: EffectContext) -> [[SIMD4<Float>]] {
            let ramps = self.ramps
            return (ramps.isEmpty ? [[]] : ramps).map { colors in colors.isEmpty ? [context.theme.primaryInk] : colors.map(context.resolveRGBA) }
        }
    }
}

// --- [FIELDS]

@MemberwiseInit(.public) public struct FluidDust: DrawnEffect {
    public var motes: Scatter = Scatter(spacing: 0.034, size: 0.002, brightness: -2.6, levels: 3, growth: 0.45, rise: 0.8, parallax: 0.4, seed: 17)
    public var speed: Double = 0.02
    public var direction: Angle = .degrees(40)
    public var eddy: Double = 0.2
    public var turbulence: Double = 0.01
    public var tint: Color = Color(red: 1, green: 0.87, blue: 0.7)

    public var drivers: EffectDriver { motes.drivers.union(speed == 0 ? [] : .clock) }
    public var authoredColors: Set<Color> { [tint] }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(context.time * speed)
        let color = context.resolveRGBA(tint)
        let record = field(at: context.time, travel: travel)
        return EffectDraw(ProceduralFunction.population, record, colors: [color, color, .zero], images: motes.pictures(in: size), reach: motes.needsLight ? size : .zero)
    }

    private func field(at time: Double, travel: SIMD2<Float>) -> shader_population_field {
        shader_population_field(
            elements: motes.record(at: time, travel: travel, stream: shader_population_field.self), clusters: .init(), cluster: .init(),
            sprite: population_sprite(
                wind: population_wind(strength: Float(min(max(turbulence, 0), motes.spacing)), eddy: Float(max(0.001, eddy)), evolution: Float(time * speed / max(0.001, eddy))), softness: 1,
                additivity: 1, colors: 2))
    }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(context.time * speed)
        let color = context.resolveRGBA(tint)
        try GeneratedLayer.encode(
            Self.self, population: field(at: context.time, travel: travel), outline: Data(), colors: [color, color, .zero], pictures: image, over: source, into: destination, context: context,
            session: session, graph: &graph)
    }
}

@MemberwiseInit(.public) public struct BokehParticles: DrawnEffect {
    public var lights: Scatter = Scatter(spacing: 0.21, size: 0.033, density: 0.32, brightness: -1.05, evenness: 0.4, levels: 3, growth: 1.15, rise: 0.25)
    public var speed: Double = 0.007
    public var direction: Angle = .degrees(-40)
    public var aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 1)
    public var rim: Double = 0.55
    public var rimWidth: Double = 0.22
    public var softness: Double = 0.25
    public var catEye: Double = 0.45
    public var primaryColor: Color = Color(.sRGBLinear, red: 1, green: 0.46, blue: 0.09)
    public var secondaryColor: Color = Color(.sRGBLinear, red: 0.16, green: 0.52, blue: 1)
    public var depth: Double = 2.6
    public var variation: Double = 0.85
    public var focus: Double = 1
    public var defocus: Double = 0.018
    public var fringe: Double = 0.05

    public var drivers: EffectDriver { lights.drivers.union(speed == 0 ? [] : .clock) }
    public var authoredColors: Set<Color> { [primaryColor, secondaryColor] }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        EffectDraw(
            ProceduralFunction.population, field(at: context.time), colors: [context.resolveRGBA(primaryColor), context.resolveRGBA(secondaryColor), .zero], images: lights.pictures(in: size),
            reach: lights.needsLight ? size : .zero)
    }

    private func field(at time: Double) -> shader_population_field {
        let layers = speed == 0 || variation <= 0 || depth <= 1 ? 1 : 4
        var placed = lights
        (placed.layers, placed.recession) = (layers, pow(max(1, depth), 1 / Double(layers)))
        let lens = population_lens(
            iris: aperture.record, defocus: Float(max(0, defocus)), focus: Float(pow(max(1, depth), -focus)), spread: Float(pow(max(1, depth), max(0, variation) / Double(layers))),
            fringe: Float(fringe), clipping: Float(min(max(catEye, 0), 1)), rim: Float(max(0, rim)), rim_width: Float(min(max(rimWidth, 0), 1)))
        let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(time * speed)
        return shader_population_field(
            elements: placed.record(at: time, travel: travel, stream: shader_population_field.self), clusters: .init(), cluster: .init(),
            sprite: population_sprite(lens: lens, softness: Float(min(max(0, softness), 1)), additivity: layers == 1 ? 1 : 0, colors: 2))
    }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try GeneratedLayer.encode(
            Self.self, population: field(at: context.time), outline: Data(), colors: [context.resolveRGBA(primaryColor), context.resolveRGBA(secondaryColor), .zero], pictures: image, over: source,
            into: destination, context: context, session: session, graph: &graph)
    }
}

// --- [EMISSION] ------------------------------------------------------------------------

extension ParticleSystem.Emission {
    private static let mostBirths = 1e15

    private static func moment(of emitted: Double, _ pulse: ParticleSystem.Pulse) -> (time: Double, rest: Double) {
        let before = max(0, (emitted / pulse.on - 1e-6).rounded(.up) - 1)
        return (before * pulse.off + emitted, pulse.on - (before == 0 ? emitted : emitted - before * pulse.on))
    }

    fileprivate var isValid: Bool {
        switch self {
        case .flow(let rate, let pulse, let total, let lead):
            rate.isFinite && rate >= 0 && (pulse.map { $0.on > 0 && $0.off >= 0 && $0.off.isFinite } ?? true) && (total ?? 0) >= 0 && (lead ?? 0).isFinite
        case .bursts(let count, _, let overlap): 1...ParticleSystem.mostParticles ~= count && overlap > 0
        }
    }

    internal func births(at time: Double, longest: Double) -> ParticleSystem.Births {
        switch self {
        case .flow(let rate, _, _, _) where rate <= 0: return .init(count: 0)
        case .flow(let rate, let stated, let total, let lead):
            let pulse = stated ?? .init(on: .infinity, off: 0)
            let ran = max(0, time + (lead ?? (total == nil ? longest : 0)))
            let cycles = (ran / (pulse.on + pulse.off)).rounded(.down)
            let emitting = cycles == 0 ? min(ran, pulse.on) : cycles * pulse.on + min(ran - cycles * (pulse.on + pulse.off), pulse.on)
            let count = min(Int(min(rate * emitting + 1e-6, Self.mostBirths)), total ?? .max)
            let moment = Self.moment(of: Double(count) / rate, pulse)
            return .init(count: count, newestAge: ran - moment.time, interval: 1 / rate, pulse: pulse, rest: moment.rest)
        case .bursts(let count, let times, let overlap):
            let started = times.filter { start in start <= time }.sorted()
            return .init(count: count * started.count, perBurst: count, burstAges: started.suffix(overlap).reversed().map { start in time - start })
        }
    }

    internal func capacity(longest: Double) -> Int {
        let most = Double(ParticleSystem.mostParticles) + 1
        return switch self {
        case .flow(let rate, _, let total, _): max(1, min(Int(min(rate * longest, most).rounded(.up)) + 1, total ?? .max))
        case .bursts(let count, _, let overlap): Int(min(Double(count) * Double(overlap), most))
        }
    }

    internal func windows(longest: Double) -> [Range<Double>]? {
        switch self {
        case .flow(let rate, _, nil, _): rate > 0 ? nil : []
        case .flow(let rate, let pulse, let total?, let lead):
            isValid && rate > 0 ? [0..<max(0, Self.moment(of: Double(total) / rate, pulse ?? .init(on: .infinity, off: 0)).time - (lead ?? 0) + longest)] : []
        case .bursts(_, let times, _): times.filter(\.isFinite).map { start in start..<(start + longest) }
        }
    }
}

// --- [SYSTEM] --------------------------------------------------------------------------

extension ParticleSystem {
    private var longest: (primary: Double, chain: Double) {
        let primary = max(0, Double(flight.lifetime.upperBound))
        return (primary, primary + max(0, Double(stages.lazy.map(\.flight.lifetime.upperBound).max() ?? 0)))
    }

    private var flocks: ParticleSystem.Flocking? { flocking.flatMap { flock in flock.isActive ? flock : nil } }

    private var constants: FunctionConstants { [0: .bool((curl?.strength ?? 0) != 0), 1: .bool(flocks != nil), 2: .bool(false)] }

    private var childConstants: FunctionConstants {
        var constants = constants
        constants[2] = .bool(true)
        return constants
    }

    public var drivers: EffectDriver { EffectDriver(emission.windows(longest: longest.chain) == nil ? [] : [.clock]).union(attractor?.center == .pointer ? [.hover, .drag] : []) }

    public var authoredColors: Set<Color> { Set(([colors] + stages.compactMap(\.colors)).flatMap(\.ramps).joined()) }

    internal func animationWindows(in _: CGSize, budget: EffectBudget) -> [Range<Double>]? {
        let windows = emission.windows(longest: longest.chain)
        return windows == nil || !budget.prefersTransitionCrossfade ? windows : []
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let isShown = animationWindows(in: .zero, budget: budget).map { windows in windows.contains { window in window.contains(context.time) } } ?? true
        let look = shape.fragment
        let steps = [constants] + (stages.isEmpty ? [] : [childConstants])
        let pipelines: [EffectLibrary.Pipeline] =
            steps.map { .compute(Self.functions.step, constants: $0) } + [.render(vertex: Self.functions.vertex, fragment: look.name, blend: look.blend)]
            + (flocks == nil ? [] : [.compute(Self.functions.points), .compute(Self.functions.neighbors)] + SpatialCellIndex.pipelines)
        return isShown
            ? [
                .surface(.overlay, pipelines: Set(pipelines)) { graph, drawable, _, _, live, budget, session throws(RenderingError) in
                    try encode(destination: drawable.texture, context: live, budget: budget, session: session, into: &graph)
                }
            ] : []
    }

    public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw { .unchanged }

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(over: source, destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(
        over source: (any MTLTexture)? = nil, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let device = destination.device
        let area: [CGFloat] = [region.minX, region.minY, region.width, region.height]
        try RenderingError.require(emission.isValid && flight.isDrawable && area.allSatisfy(\.isFinite), .parameters)
        try RenderingError.require(stages.count <= Int(shader_particle_most_stages), .capacity(stages.count, limit: Int(shader_particle_most_stages)))
        try RenderingError.require(stages.allSatisfy { stage in stage.count >= 1 && stage.flight.isDrawable }, .parameters)
        let primaries = min(max(1, capacity ?? .max), emission.capacity(longest: longest.chain))
        let children = stages.reduce(0) { total, stage in total + min(stage.count, Self.mostParticles) }
        let slots = min(primaries, Self.mostParticles + 1) * (1 + children)
        try RenderingError.require(device === graph.commandQueue.device && session.device === device, .sameDevice)
        try RenderingError.require(destination.textureType == .type2D, .textureType(destination.textureType))
        try RenderingError.require(slots <= Self.mostParticles, .capacity(slots, limit: Self.mostParticles))
        let looks = try appearance(primaries: primaries, in: context)
        let population = try session.resources(of: Self.self, for: (primaries, stages.map(\.count), seed), in: graph) { allocator throws(RenderingError) in
            try Population(allocator.buffer(of: shader_particle_state.self, count: slots, label: "Effects.Particles"))
        }
        let particles = population.particles
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let time = context.time
        try graph.prepare(
            particles, onSubmission: { population.submitted.withLock { $0 = time } },
            { graph throws(RenderingError) in
                let elapsed = population.submitted.withLock { $0.map { time - $0 } }
                let interval: Float
                switch elapsed {
                case let seconds? where seconds >= 0: interval = budget.isPaused ? 0 : Float(seconds)
                default:
                    try EffectLibrary.encode([Pass.fill(particles, range: 0..<particles.length, value: 0)], into: &graph)
                    interval = 0
                }
                let births = emission.births(at: time, longest: longest.primary)
                let company = try flocks.map { flock throws(RenderingError) in try neighbors(of: particles, count: slots, extent: extent, flock: flock, session: session, into: &graph) } ?? []
                let shared: [Pass.Argument] = [
                    .buffer(particles), .value(record(births, primaries: primaries, extent: extent, context: context, interval: interval)), .array(looks.flights),
                    .array(births.burstAges.isEmpty ? [Float.zero] : births.burstAges.map(Float.init))
                ]
                func step(_ count: Int, _ constants: FunctionConstants) -> Pass {
                    Pass(
                        Self.functions.step, bindings: Pass.bindings(buffers: shared + company), library: .bundle(EffectLibrary.bundle), constants: constants,
                        grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
                }
                let steps = [step(primaries, constants)] + (stages.isEmpty ? [] : [step(slots - primaries, childConstants)])
                try EffectLibrary.encode(steps, into: &graph, label: "Effects.ParticleStep")
            })
        let isAttachment = destination.usage.contains(.renderTarget)
        let target =
            try isAttachment
            ? destination
            : session.resources(of: shader_particle_state.self, for: (destination.width, destination.height, destination.pixelFormat), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(
                    width: destination.width, height: destination.height, pixelFormat: destination.pixelFormat, label: "Effects.ParticleRender", usage: [.renderTarget, .shaderRead, .shaderWrite])
            }
        let ground = try source.map { source throws(RenderingError) in
            try source.canCopy(to: target)
                ? [Pass.copy(from: source, to: target)]
                : ImagePresentation.copy(
                    source, into: target, color: ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: context.destination), to: metal_pixel_encoding(space: context.destination)))
        }
        let sprites = try sprites(in: context, session: session, into: graph)
        let look = shape.fragment
        let slices = UInt32(sprites?.arrayLength ?? 1)
        let paint = Pass.render(into: target, load: source == nil ? .clear : .load, label: "Effects.Particles") {
            .draw(
                .functions(vertex: Self.functions.vertex, fragment: look.name, library: .bundle(EffectLibrary.bundle), blendModes: [look.blend]),
                .primitives(.triangleStrip, vertexCount: 4, instances: slots),
                vertexBindings: Pass.bindings(buffers: [.buffer(particles), .array(looks.flights), .value(extent), .array(looks.stops), .array(looks.ramps), .value(slices)]),
                fragmentBindings: sprites.map { sprites in Pass.bindings([sprites], buffers: [.value(isTinted ? UInt32(1) : 0)]) } ?? [:])
        }
        try EffectLibrary.encode((ground ?? []) + [paint] + (isAttachment ? [] : [Pass.copy(from: target, to: destination)]), into: &graph, label: "Effects.Particles")
    }

    private func record(_ births: ParticleSystem.Births, primaries: Int, extent: SIMD2<Float>, context: EffectContext, interval: Float) -> shader_particle_system {
        let bounds = extent / extent.min()
        let source = region.standardized
        let middle = SIMD2(Float(source.midX), Float(source.midY)) * bounds
        let half = SIMD2(Float(source.width), Float(source.height)) * bounds / 2
        let (center, strength): (CGPoint, Float) =
            switch attractor?.center {
            case .point(let point)?: (CGPoint(x: point.x, y: point.y), 1)
            case .pointer?: (context.interaction.normalizedLocation, Float(context.interaction.presence))
            case nil: (.zero, 0)
            }
        return shader_particle_system(
            emitter: SIMD4(lowHalf: middle, highHalf: half), reflection: boundary.reflection, bounds: bounds, center: SIMD2(Float(center.x), Float(center.y)) * bounds,
            pull: (attractor?.pull ?? 0) * strength, swirl: (attractor?.swirl ?? 0) * strength, core: max(attractor?.core ?? 1, 1e-4), curl_strength: curl?.strength ?? 0,
            curl_scale: max(curl?.scale ?? 1, .leastNormalMagnitude), delta_time: interval, primaries: UInt32(primaries), seed: seed, shape: emitter.record,
            births: shader_particle_births(
                count: UInt64(births.count), head: UInt32(births.count % primaries), per_burst: UInt32(births.perBurst), newest_age: Float(births.newestAge), interval: Float(births.interval),
                on: Float(births.pulse.on), off: Float(births.pulse.off), rest: Float(births.rest)))
    }

    private func appearance(primaries: Int, in context: EffectContext) throws(RenderingError) -> (flights: [shader_particle_flight], stops: [SIMD4<Float>], ramps: [SIMD2<UInt32>]) {
        let palettes = ([colors] + stages.compactMap(\.colors)).map { mode in mode.colors(in: context) }
        let ramps = palettes.flatMap(\.self)
        let offsets = ramps.reductions(0) { first, ramp in first + ramp.count }
        let count = offsets.last ?? 0
        try RenderingError.require(UInt32(exactly: count) != nil, .capacity(count, limit: Int(UInt32.max)))
        let starts = palettes.reductions(0) { first, palette in first + palette.count }
        let palettesPerStage: [Int] = stages.map { stage in stage.colors == nil ? 0 : 1 }
        let owned = palettesPerStage.reductions(0, +).dropFirst()
        let groups = [1] + stages.map(\.count)
        let firsts = groups.reductions(0) { first, count in first + count * primaries }
        let chosen: [Int] = [0] + zip(stages, owned).map { stage, index in stage.colors == nil ? 0 : index }
        let occasions: [shader_particle_occasion] = [.death] + stages.map(\.occasion.record)
        let stated = [flight] + stages.map(\.flight)
        let flights = stated.indices.map { index -> shader_particle_flight in
            let flight = stated[index]
            return shader_particle_flight(
                lifetime: SIMD2(flight.lifetime.lowerBound, flight.lifetime.upperBound), speed: SIMD2(flight.launchSpeed.lowerBound, flight.launchSpeed.upperBound),
                radius: SIMD2(flight.radius.lowerBound, flight.radius.upperBound), gravity: SIMD2(flight.gravity.x, -flight.gravity.y), heading: Float(flight.launchAngle.radians),
                spread: Float(flight.spread.radians), drag: flight.damping, growth: flight.growth, fade_start: min(max(flight.fadeStart, 0), 1), opacity: min(max(flight.opacity, 0), 1),
                softness: min(max(flight.softness, 0), 1), stretch: max(flight.stretch, 0), tumble: flight.tumble, aspect: shape.aspect, first: UInt32(firsts[index]), slots: UInt32(groups[index]),
                first_ramp: UInt32(starts[chosen[index]]), ramps: UInt32(palettes[chosen[index]].count), occasion: occasions[index], faces_motion: facesMotion ? 1 : 0)
        }
        var unused = flights[0]
        unused.first = .max
        return (
            flights + repeatElement(unused, count: Int(shader_particle_most_stages) - stages.count),
            ramps.joined().map { color in EffectContext.convertLinearDisplayP3(color, to: context.destination) }, zip(offsets, ramps).map { offset, ramp in SIMD2(UInt32(offset), UInt32(ramp.count)) }
        )
    }

    // --- [PICTURES]

    private var isTinted: Bool {
        switch shape {
        case .pictures(_, let tinted): tinted
        case .disc, .paper: true
        }
    }

    private func sprites(in context: EffectContext, session: ComputeEffectSession, into graph: borrowing PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        switch shape {
        case .disc, .paper: return nil
        case .pictures(let pictures, _):
            try RenderingError.require(!pictures.isEmpty, .requiredInput)
            try RenderingError.require(pictures.count <= Self.mostPictures, .capacity(pictures.count, limit: Self.mostPictures))
            return try session.resources(of: ParticleSystem.Shape.self, for: (pictures, context.destination), in: graph) { allocator throws(RenderingError) in
                let sheet = try Self.sheet(of: pictures, in: context.destination, on: session.device)
                allocator.track(sheet)
                return sheet
            }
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
            default: throw RenderingError.unreadableImage(nil)
            }
        }
        return sheet
    }

    // --- [FLOCKS]

    private func neighbors(
        of particles: any MTLBuffer, count: Int, extent: SIMD2<Float>, flock: ParticleSystem.Flocking, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> [Pass.Argument] {
        try RenderingError.require([flock.radius, flock.separation, flock.alignment, flock.cohesion].allSatisfy(\.isFinite), .parameters)
        let side = extent.min()
        let bounds = extent / side
        let cellSize = max(flock.radius, (bounds.x * bounds.y / Float(4 * count)).squareRoot(), 1 / side)
        let size = SIMD2<UInt32>((bounds / cellSize).rounded(.up))
        let (points, neighbors) = try session.resources(of: ParticleSystem.Flocking.self, for: count, in: graph) { allocator throws(RenderingError) in
            (try allocator.buffer(of: SIMD2<Float>.self, count: count, label: "Effects.ParticlePoints"), try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Effects.ParticleNeighbors"))
        }
        let grid = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        try EffectLibrary.encode([EffectLibrary.pass(Self.functions.points, buffers: [.buffer(particles), .buffer(points)], grid: grid)], into: &graph)
        let cells = try SpatialCellIndex.encode(points: points, count: count, cellSize: cellSize, size: size, into: &graph, session: session)
        try EffectLibrary.encode([EffectLibrary.pass(Self.functions.neighbors, buffers: [.buffer(particles), .buffer(cells.indices), .buffer(neighbors)], grid: grid)], into: &graph)
        let record = shader_particle_flock(
            radius: flock.radius, separation: flock.separation, alignment: flock.alignment, cohesion: flock.cohesion, grid: size, cell_size: cellSize, softening: 1 / (side * side))
        return [.value(record), .buffer(neighbors), .buffer(cells.offsets)]
    }
}

// --- [PRESETS] -------------------------------------------------------------------------

extension ParticleSystem.ColorMode {
    fileprivate static let ember = Self.ramp([Color(red: 1, green: 0.91, blue: 0.67), Color(red: 1, green: 0.43, blue: 0.12), Color(red: 0.85, green: 0.15, blue: 0.04)])
    fileprivate static let water = Self.ramp([Color(red: 0.76, green: 0.86, blue: 1), .white])
}

extension CGRect {
    fileprivate static let hearth = Self(x: 0.42, y: 0.74, width: 0.16, height: 0.08)
    fileprivate static let sky = Self(x: 0, y: -0.08, width: 1, height: 0.08)
}

extension SurfaceEffect where Self == ParticleSystem {
    public static var ambient: Self { Self(emitter: .ellipse, emission: .flow(rate: 49.5), flight: .init(gravity: SIMD2(0, 0.006), damping: 0.3, opacity: 0.32), curl: .init(strength: 0.002)) }

    public static var confetti: Self {
        Self(
            emitter: .ellipse, emission: .flow(rate: 256),
            flight: .init(launchSpeed: 0.14...0.62, spread: .degrees(145), gravity: SIMD2(0, -0.14), damping: 1.4, radius: 0.0028...0.007, fadeStart: 0.64, softness: 0.25, tumble: 9),
            curl: .init(strength: 0.018), shape: .paper())
    }

    public static var fire: Self {
        Self(
            emitter: .ellipse, region: .hearth, emission: .flow(rate: 92),
            flight: .init(lifetime: 0.5...1.4, launchSpeed: 0.08...0.35, spread: .degrees(60), gravity: SIMD2(0, 0.12), damping: 0.5, radius: 0.003...0.009, stretch: 0.003),
            curl: .init(strength: 0.028), colors: .ember)
    }

    public static var fireflies: Self {
        Self(
            emitter: .ellipse, emission: .flow(rate: 24), flight: .init(lifetime: 2...4, launchSpeed: 0...0.03, damping: 0.8, radius: 0.00004...0.00006, growth: 100, opacity: 0.9),
            curl: .init(strength: 0.02), attractor: .init(center: .pointer, pull: -0.02), colors: .ramp([Color(red: 1, green: 0.96, blue: 0.62), Color(red: 0.72, green: 0.95, blue: 0.32)]))
    }

    public static var fireworks: Self {
        Self(
            emitter: .ellipse, region: .hearth, emission: .flow(rate: 2),
            flight: .init(lifetime: 1...1, launchSpeed: 0.55...0.8, spread: .degrees(24), gravity: SIMD2(0, -0.18), radius: 0.0015...0.0025, stretch: 0.008),
            stages: [
                .init(
                    occasion: .flight, count: 30, flight: .init(lifetime: 0.2...0.5, launchSpeed: 0...0.04, gravity: SIMD2(0, -0.12), damping: 4, radius: 0.0006...0.0012, growth: 0), colors: .ember),
                .init(occasion: .death, count: 500, flight: .init(lifetime: 0.8...1.6, launchSpeed: 0.1...1.2, gravity: SIMD2(0, -0.12), damping: 4, radius: 0.001...0.0024, growth: 0, stretch: 0.02))
            ],
            colors: .rampRandom([
                [Color(red: 1, green: 0.91, blue: 0.67), Color(red: 1, green: 0.43, blue: 0.12)], [Color(red: 0.8, green: 0.95, blue: 1), Color(red: 0.16, green: 0.45, blue: 1)],
                [Color(red: 0.9, green: 1, blue: 0.75), Color(red: 0.2, green: 0.85, blue: 0.35)], [Color(red: 1, green: 0.82, blue: 0.95), Color(red: 0.85, green: 0.2, blue: 0.75)]
            ]))
    }

    public static var magic: Self {
        let flight = ParticleSystem.Flight(gravity: SIMD2(0, 0.024), damping: 0.6, radius: 0.0016...0.0048)
        return Self(emitter: .ring, emission: .flow(rate: 96), flight: flight, stages: [.init(count: 1, flight: flight)], curl: .init(strength: 0.030), attractor: .init(swirl: 0.9))
    }

    public static var rain: Self {
        Self(
            region: .sky, emission: .flow(rate: 57),
            flight: .init(
                lifetime: 1.7...3.4, launchSpeed: 0.42...0.92, launchAngle: .degrees(82), spread: .degrees(12), gravity: SIMD2(-0.04, -0.08), damping: 0.05, radius: 0.0004...0.00145, opacity: 0.24,
                softness: 0.6, stretch: 0.026), curl: .init(strength: 0.026, scale: 0.22), colors: .water)
    }

    public static var smoke: Self {
        Self(
            emitter: .ellipse, region: .hearth, emission: .flow(rate: 48), flight: .init(gravity: SIMD2(0.012, 0.048), damping: 0.9, radius: 0.003...0.018, growth: 2, opacity: 0.22, tumble: 0.6),
            curl: .init(strength: 0.014, scale: 0.048))
    }

    public static var snow: Self {
        Self(
            region: .sky, emission: .flow(rate: 27),
            flight: .init(
                lifetime: 5...11, launchSpeed: 0.07...0.22, launchAngle: .degrees(90), spread: .degrees(35), gravity: SIMD2(0.008, -0.12), damping: 0.8, radius: 0.00065...0.0052, opacity: 0.57,
                tumble: 1.5), curl: .init(strength: 0.028, scale: 0.072), colors: .single(.white))
    }

    public static var spark: Self {
        let flight = ParticleSystem.Flight(launchSpeed: 0.12...0.52, spread: .degrees(125), gravity: SIMD2(0, -0.24), damping: 1.1, radius: 0.0006...0.0036, stretch: 0.036)
        return Self(
            emitter: .ellipse, region: CGRect(x: 0.47, y: 0.46, width: 0.06, height: 0.08), emission: .flow(rate: 68), flight: flight, stages: [.init(count: 1, flight: flight)], colors: .ember)
    }

    public static var splash: Self {
        Self(
            region: CGRect(x: 0, y: 0.98, width: 1, height: 0), emission: .flow(rate: 40), flight: .init(lifetime: 0.01...0.02, launchSpeed: 0...0, opacity: 0),
            stages: [
                .init(
                    count: 10,
                    flight: .init(lifetime: 0.2...0.5, launchSpeed: 0.08...0.25, spread: .degrees(100), gravity: SIMD2(0, -0.6), damping: 0.5, radius: 0.0006...0.0014, opacity: 0.35, stretch: 0.012))
            ], colors: .water)
    }

    public static var vortex: Self {
        Self(emitter: .ring, emission: .flow(rate: 320), flight: .init(damping: 0.25, radius: 0.0012...0.004, stretch: 0.002), curl: .init(strength: 0.012), attractor: .init(swirl: 3.2))
    }
}

extension SurfaceEffect where Self == FluidDust { public static var fluidDust: Self { Self() } }

extension SurfaceEffect where Self == BokehParticles { public static var bokehParticles: Self { Self() } }
