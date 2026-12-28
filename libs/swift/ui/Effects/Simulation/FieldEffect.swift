public import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import Imaging
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ProceduralFunction: String, EffectFunction {
    case starfield
    case lightning
    case patternGrid = "pattern_grid"
    case shape
    case population = "population_field"
    case alphaOutline = "alpha_outline"

    var usage: Shader.UsageType {
        switch self {
        case .starfield, .population, .alphaOutline: .layerEffect
        case .lightning, .patternGrid, .shape: .colorEffect
        }
    }

    var dithersColor: Bool { self == .starfield }
}

// --- [REACTION]

@MemberwiseInit(.public) public struct ReactionDiffusion: DrawnEffect {
    private static let label = "Effects.ReactionDiffusion"
    private static let mostRounds = 63

    public var spots: Scatter = Scatter(spacing: 1.0 / 6, size: 0.03, density: 1, seed: 15)
    public var feedRate: Varying = 0.055
    public var killRate: Varying = 0.062
    public var diffusionA: CGFloat = 1
    public var diffusionB: CGFloat = 0.5
    public var opacity: CGFloat = 0.75
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var cells: Int = 256
    public var rate: Double = 51
    public var clock: SimulationClock = .init()

    public var drivers: EffectDriver { .clock }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(
                .overlay, configuration: .init(drawableAccess: .shaderReadWrite),
                pipelines: [.compute("field_reaction_diffusion_seed"), .compute("field_reaction_diffusion"), .compute("field_reaction_diffusion_display")]
            ) { textures, frame, graph throws(RenderingError) in
                let output = textures.destination
                let field = try field(over: output, session: textures.session, in: frame, into: &graph)
                let inks = inks(in: frame.context).map { ink in EffectDraw.stored(ink, in: frame.context, for: output.pixelFormat) * Float(opacity.unit) }
                try EffectLibrary.encode([Self.display(field, in: inks, into: output)], into: &graph)
            }
        ]
    }

    public func draw(in _: EffectFrame) -> EffectDraw { .unchanged }

    public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let field = try field(over: source, session: textures.session, in: frame, into: &graph)
        let space = frame.context.destination.stored(in: source.pixelFormat).linear
        let inks = inks(in: frame.context).map { ink in
            let light = EffectContext.convertLinearDisplayP3(ink, to: space)
            return light * SIMD4(light.w, light.w, light.w, 1) * Float(opacity.unit)
        }
        try GeneratedLayer.encode(Self.self, over: source, into: textures.destination, context: frame.context, session: textures.session, graph: &graph) { layer throws(RenderingError) in
            [Self.display(field, in: inks, into: layer)]
        }
    }

    public func field(
        width: Int, height: Int, session: ComputeEffectSession, in frame: EffectFrame, into graph: inout PassGraph, pixelFormat: MTLPixelFormat = .rg32Float
    ) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require([.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(pixelFormat), .pixelFormat(pixelFormat))
        try RenderingError.require(!spots.readsPicture && !spots.needsLight, .requiredInput)
        try RenderingError.require(feedRate.follows?.readsPicture != true && killRate.follows?.readsPicture != true, .requiredInput)
        let (levels, last, _) = try session.evolve(
            Self.self, for: (width, height, pixelFormat, spots), clock: clock, in: frame, into: &graph,
            make: { allocator throws(RenderingError) in
                try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: Self.label) }
            },
            step: { levels, step, graph throws(RenderingError) in try EffectLibrary.encode(passes(of: step, between: levels), into: &graph, label: Self.label) })
        return levels[last.index % levels.count]
    }

    private func field(over output: any MTLTexture, session: ComputeEffectSession, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let scale = min(1, Double(max(1, cells)) / Double(min(output.width, output.height)))
        return try field(width: max(1, Int(Double(output.width) * scale)), height: max(1, Int(Double(output.height) * scale)), session: session, in: frame, into: &graph)
    }

    private func inks(in context: EffectContext) -> [SIMD4<Float>] { [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.canvas)] }

    private static func display(_ field: any MTLTexture, in inks: [SIMD4<Float>], into output: any MTLTexture) -> Pass {
        EffectLibrary.pass("field_reaction_diffusion_display", textures: [output, field], buffers: inks.map { .value($0) })
    }

    private func passes(of step: SimulationStep, between levels: [any MTLTexture]) throws(RenderingError) -> [Pass] {
        switch step.index {
        case 0: return [EffectLibrary.pass("field_reaction_diffusion_seed", textures: [levels[0]], buffers: [.value(spots.record(at: step.time))])]
        default:
            let feed = Varying(min(max(feedRate.value, 0), 1), follows: feedRate.follows, least: feedRate.least).record(at: step.time)
            let kill = Varying(min(max(killRate.value, 0), 1), follows: killRate.follows, least: killRate.least).record(at: step.time)
            let diffusion = SIMD2(Float(max(0, diffusionA)), Float(max(0, diffusionB)))
            let growth = max(0, rate) * step.seconds
            let needed = growth * Double(max(1, max(diffusion.x, diffusion.y) + feed.value + kill.value))
            try RenderingError.require(needed.isFinite, .parameters)
            try RenderingError.require(needed <= Double(Self.mostRounds), .capacity(Int(min(needed, 1e18)), limit: Self.mostRounds))
            let rounds = max(1, Int(needed.rounded(.up))) | 1
            let settings = shader_reaction_diffusion_uniforms(
                feed_rate: feed, kill_rate: kill, diffusion_a: diffusion.x, diffusion_b: diffusion.y, delta_time: Float(growth / Double(rounds)))
            return (0..<rounds).map { round in
                EffectLibrary.pass("field_reaction_diffusion", textures: [levels[(step.index + round) % 2], levels[(step.index + round + 1) % 2]], buffers: [.value(settings)])
            }
        }
    }
}

// --- [LIGHTNING]

@MemberwiseInit(.public) public struct Lightning: DrawnEffect {
    public var start: UnitPoint = UnitPoint(x: 0.5, y: 0)
    public var end: UnitPoint = UnitPoint(x: 0.5, y: 1)
    public var thickness: Float = 0.00085
    public var jitter: Float = 0.36
    public var roughness: Float = 0.58
    public var depth: Int? = nil
    public var branches: Int = 16
    public var branchChance: Float = 0.68
    public var branchReach: Float = 0.46
    public var spread: Angle = .radians(0.5)
    public var taper: Float = 0.48
    public var flashesPerSecond: Double = 1
    public var strokes: Int = 3
    public var glowReach: Float = 0.045
    public var glowStops: Float? = -1.7
    public var glowFalloff: Float = 1
    public var radiance: Float = 2.4
    public var sceneFlash: Float = 0
    public var coreColor: Color? = .white
    public var glowColor: Color? = Color(.sRGBLinear, red: 0.1, green: 0.24, blue: 1)
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { flashesPerSecond > 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set([coreColor, glowColor].compactMap(\.self)) }
    public var withoutFlashes: Self { with { bolt in bolt.flashesPerSecond = 0 } }

    private func colors(in context: EffectContext) -> [SIMD4<Float>] { [context.resolveColor(coreColor, fallback: \.primaryInk), context.resolveColor(glowColor, fallback: \.accent)] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(ProceduralFunction.lightning, record(in: frame.bounds.size, pixel: Float(frame.context.pixelLength), at: frame.context.time), colors: colors(in: frame.context))
    }

    private func record(in size: CGSize, pixel: Float, at time: Double) -> shader_lightning {
        let levels = Int(Bolt_limit.bolt_limit_levels.rawValue)
        let extent = SIMD2(Float(size.width), Float(size.height))
        let unit = 1 / max(1, min(extent.x, extent.y))
        let first = SIMD2(Float(start.x), Float(start.y)) * extent
        let last = SIMD2(Float(end.x), Float(end.y)) * extent
        let center = (first + last) * 0.5
        let axis = last - first
        let length = hypot(axis.x, axis.y)
        let direction = length > 0 ? axis / length : SIMD2(0, 1)
        let horizontal = SIMD2(direction.y, -direction.x)
        let row = SIMD2(horizontal.x, -direction.x) * unit
        let column = SIMD2(horizontal.y, -direction.y) * unit
        let frame = metal_packed_float3x2(rows: (row * pixel, column * pixel, -row * center.x - column * center.y))
        let clock = max(0, flashesPerSecond) * time
        let turn = clock.isFinite ? clock : 0
        let event = floor(turn)
        let stroke = (turn - event) * Double(max(1, strokes))
        let pulse = Float(1 - (stroke - floor(stroke)))
        let path = Bolt_path(
            length: length * unit * 0.5, thickness: max(0, thickness), displacement: max(0, jitter), reach: max(0, branchReach), spread: Float(spread.radians), taper: min(max(taper, 0), 1), clock: 0,
            depth: Int32(min(max(depth ?? levels, 0), levels)), seed: .init(seed: Int32(bitPattern: seed), draw: Float(event).bitPattern, stream: Bolt_path.self), roughness: min(max(roughness, 0), 1),
            chance: min(max(branchChance, 0), 1))
        let halo = glowStops == nil ? 0 : max(0, glowReach)
        let gain = glowStops.map { exp2(min(max($0, -24), 24)) } ?? 0
        let falloff = max(0.01, glowFalloff)
        let peak = exp2(min(max(radiance, -24), 24)) * pulse
        let support = path.thickness * 0.5 + halo * max(1, log(max(1, peak * gain * Float(UInt16.max))) / falloff)
        return shader_lightning(
            path: path, field: Bolt_field(frame: frame, reach: halo / falloff, gain: gain), support: support, radiance: peak, flash: exp2(min(max(sceneFlash, -24), 24) * pulse),
            branches: path.reach > 0 && path.taper > 0 && path.chance > 0 ? UInt32(min(max(branches, 0), (1 << levels) - 1)) : 0)
    }

    public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        let settings = record(in: frame.bounds.size, pixel: Float(frame.context.pixelLength), at: frame.context.time)
        let placed = shader_effect_frame(frame.context, in: textures.destination.pixelFormat, size: MemoryLayout<shader_lightning>.size)
        let (width, height) = (textures.destination.width, textures.destination.height)
        let active = settings.path.length > 0 && settings.path.thickness > 0 && settings.radiance > 0
        let field: (any MTLTexture)? =
            active
            ? try textures.session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rg32Float, label: "Effects.Bolt")
            } : nil
        let bolt: [Pass] =
            try field.map { texture throws(RenderingError) in
                try ImageShapeLayer.bolt(settings.path, field: Bolt_field(frame: settings.field.frame, reach: 0, gain: 0), branches: Int(settings.branches), into: texture)
            } ?? []
        let space = frame.context.destination.stored(in: textures.destination.pixelFormat).linear
        let palette = colors(in: frame.context).map { ink in
            let light = EffectContext.convertLinearDisplayP3(ink, to: space)
            return SIMD4(light.x * light.w, light.y * light.w, light.z * light.w, light.w)
        }
        let input = frame.context.destination.stored(in: source.pixelFormat).displayEncoding
        let join = EffectLibrary.pass("lightning_field", textures: [textures.destination, source, field], buffers: [.value(placed), .value(settings), .array(palette), .value(input)])
        try EffectLibrary.encode(bolt + [join], into: &graph, label: "Lightning")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_packed_float3x2 { internal static let identity = Self(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero)) }

extension population_sprite {
    internal init(
        program: metal_field_program_parameters = .init(), style: Shape_layer = .init(), lens: population_lens = .init(), wind: population_wind = .init(), radius: Float = 1, softness: Float = 0,
        thinness: Float = 0.04, additivity: Float = 0, crowding: Float = 0, colors: UInt32
    ) {
        self.init(
            frame: .identity, within: .identity, extent: .zero, program: program, style: style, lens: lens, wind: wind, radius: radius, softness: softness, thinness: thinness, additivity: additivity,
            crowding: crowding, colors: colors, whole: 0)
    }
}

extension SurfaceEffect where Self == ReactionDiffusion { public static var reactionDiffusion: Self { Self() } }

extension SurfaceEffect where Self == Lightning {
    public static var lightning: Self { Self() }
    public static var branchyLightning: Self { Self(jitter: 0.22, roughness: 0.65, branches: 15, branchChance: 0.65, spread: .radians(0.74)) }
}

extension metal_noise_source_parameters {
    static func field(octaves: Double, scale: CGFloat = 1, evolution: Double = 0, roughness: Float = 0.5) -> Self {
        let size = max(scale, 0.001)
        let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: roughness))
        return noise.layout(cell: CGSize(width: size, height: size), rise: 0, evolution: evolution, time: 1)
    }
}

extension Fog_layer {
    public init(
        view: metal_depth_view, visibilityMeters: Float = 300, startsAtMeters: Float = 10, endsAtMeters: Float = .infinity, density: Float = 1, least: Float = 0, scaleHeightMeters: Float? = nil,
        up: SIMD3<Float> = SIMD3(0, 1, 0), sun: SIMD3<Float> = SIMD3(0, 1, 0), sunGlow: Float = 0, forward: Float = 0.76, variation: Float = 0, noise: metal_noise_source_parameters? = nil,
        seed: UInt32 = 0
    ) throws(RenderingError) {
        let height = scaleHeightMeters ?? .infinity
        let vertical = (up * up).sum().squareRoot()
        let solar = (sun * sun).sum().squareRoot()
        try RenderingError.require(
            visibilityMeters.isFinite && visibilityMeters > 0 && height > 0 && vertical.isFinite && vertical > 0 && sunGlow.isFinite && sunGlow >= 0 && (sunGlow == 0 || (solar.isFinite && solar > 0))
                && forward > -1 && forward < 1 && density >= 0 && (-1...1).contains(least), .parameters)
        let extent = SIMD2(Float(view.camera.lens.width), Float(view.camera.lens.height))
        let side = max(1, extent.min())
        let frame = metal_packed_float3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, -1 / side), SIMD2(-extent.x, extent.y) / (2 * side)))
        let light = sunGlow > 0 ? sun / solar : .zero
        self.init(
            density: .init(coverage: .init(), value: density, least: least), view: view, noise: noise ?? .field(octaves: 4, roughness: 0.2), frame: frame,
            seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Fog_layer.self), start: startsAtMeters, extinction: log(20) / visibilityMeters, cutoff: endsAtMeters,
            variation: variation, falloff: 1 / height, up: .init(up / vertical), sun: .init(light), glow: sunGlow, forward: forward)
    }
}
