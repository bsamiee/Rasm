public import CoreGraphics
internal import Darwin
internal import EffectsLayout
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ProceduralFunction: String, EffectFunction {
    case starfield = "warp_starfield_nebula"
    case noiseField = "multi_basis_noise_field"
    case plasmaBands = "plasma_bands"
    case plasma = "plasma_energy_field"
    case lightning = "procedural_lightning_bolt"
    case patternGrid = "aa_pattern_grid"
    case shapeComposer = "sdf_shape_composer"
    case bokehField = "bokeh_particle_field"
    case alphaOutline = "alpha_outline"

    var usage: Shader.UsageType {
        switch self {
        case .shapeComposer, .starfield, .bokehField, .alphaOutline: .layerEffect
        case .noiseField, .plasmaBands, .plasma, .lightning, .patternGrid: .colorEffect
        }
    }

    var dithersColor: Bool {
        switch self {
        case .starfield, .noiseField, .plasmaBands, .plasma: true
        case .lightning, .patternGrid, .shapeComposer, .bokehField, .alphaOutline: false
        }
    }
}

// --- [NOISE]

@MemberwiseInit(.public) public struct ThemeBackdrop: DrawnEffect {
    public var speed: CGFloat = 0.35
    public var accentStrength: CGFloat = 0.45
    public var center: UnitPoint = UnitPoint(x: 0.5, y: 0.35)
    public var falloff: CGFloat = 3.2
    public var cloudSize: CGFloat = 0.43
    public var opacity: CGFloat = 0.65
    public var seed: UInt32 = 1

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let canvas = context.theme.canvas
        let glow = canvas + Float(accentStrength.unit) * (context.theme.accent - canvas)
        let record = NoiseFieldRecord(
            coverage: Coverage.whole.record(at: context.time), source: .field(octaves: 3, scale: cloudSize, evolution: context.time * speed), seed: .init(seed, stream: .noiseTexture),
            axis: SIMD2(1, 0), center: SIMD2(Float(center.x), Float(center.y)), contrast: 1, opacity: Float(opacity.unit), depth: 0, falloff: Float(max(falloff, 0)), colors: 2)
        return EffectDraw(ProceduralFunction.noiseField, record, colors: [canvas, glow])
    }
}

@MemberwiseInit(.public) public struct Mist: DrawnEffect {
    public var density: CGFloat = 0.68
    public var cloudSize: CGFloat = 0.6 * 16 / 9
    public var speed: CGFloat = 0.12
    public var tint: Color = Color(.sRGBLinear, red: 0.88, green: 0.92, blue: 0.97)
    public var bank: Coverage = .whole
    public var octaves: Double = 5
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { bank.drivers.union(speed != 0 ? .clock : []) }
    public var authoredColors: Set<Color> { [tint] }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let width = max(cloudSize, .leastNormalMagnitude)
        let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: 0.52, lacunarity: 2.05), distortion: 0.15, drift: CGSize(width: width / 24, height: 0), evolution: speed)
        let record = NoiseFieldRecord(
            coverage: bank.record(at: context.time), source: noise.layout(cell: CGSize(width: width, height: width * 19 / 60), rise: 0, evolution: 0, time: context.time),
            seed: .init(seed, stream: .noiseTexture), axis: SIMD2(1, 0), center: SIMD2(0.5, 1), contrast: 1.2, opacity: density > 0 ? 1 : 0, depth: Float(max(density, 0)), falloff: 0, colors: 1)
        return EffectDraw(ProceduralFunction.noiseField, record, colors: [context.resolveRGBA(tint)], images: [bank.picture(in: size)?.image])
    }
}

@MemberwiseInit(.public) public struct NoiseField: DrawnEffect {
    public var noise: WarpEffect.Noise = .init()
    public var cell: CGSize = CGSize(width: 0.2, height: 0.2)
    public var opacity: CGFloat = 0.5
    public var colors: [Color] = [.clear, Color(.sRGBLinear, white: 0.5, opacity: 0.25), .white]
    public var contrast: CGFloat = 1
    public var angle: Angle = .zero
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { noise.drift != .zero || noise.evolution != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set(colors) }

    private var bandwidth: Double {
        switch noise.basis {
        case .gabor(let frequency, _, _): max(1, Double(frequency))
        case .voronoi(let feature, let exponent, _, _) where feature != .nSphereRadius && exponent >= 1: pow(max(1, Double(noise.octaves.lacunarity)), max(0, ceil(Double(noise.octaves.detail))))
        case .voronoi, .perlin, .wave, .magic, .white: .infinity
        }
    }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let palette = colors.isEmpty ? [.zero, context.theme.primaryInk] : colors.map(context.resolveRGBA)
        let record = NoiseFieldRecord(
            coverage: Coverage.whole.record(at: context.time), source: noise.layout(cell: cell, rise: 0, evolution: 0, time: context.time), seed: .init(seed, stream: .noiseTexture),
            axis: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), center: SIMD2(repeating: 0.5), contrast: Float(max(0, contrast)), opacity: Float(opacity.unit), depth: 0, falloff: 0,
            colors: UInt32(clamping: palette.count))
        return EffectDraw(ProceduralFunction.noiseField, record, colors: palette)
    }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let (width, height) = (destination.width / 2, destination.height / 2)
        let cycles = bandwidth * Double(max(contrast, 1) / min(cell.width, cell.height))
        let exposure = draw(in: context.size(of: destination), context: context, budget: budget)
        let isEven = destination.width == width * 2 && destination.height == height * 2
        let isSmooth = noise.distortion == 0 && colors.count <= 3 && cycles > 0 && Double(min(width, height)) >= 16 * cycles
        let light =
            try isEven && isSmooth
            ? session.resources(of: NoiseFieldRecord.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Effects.Noise")
            } : nil
        try light.map { samples throws(RenderingError) in
            let field = EffectLibrary.pass("noise_exposure", textures: [samples], buffers: [.bytes(Array(exposure.record), accesses: [])])
            try EffectLibrary.encode([field], into: &graph, label: "Effects.Noise")
        }
        try exposure.encode(source: source, destination: destination, context: context, into: &graph, image: light ?? image, constants: [0: .bool(light != nil)])
    }
}

// --- [PLASMA]

@MemberwiseInit(.public) public struct Plasma: DrawnEffect {
    public var frequency: CGFloat = 6
    public var speed: CGFloat = 1.4
    public var intensity: CGFloat = 0.65
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var rates: SIMD4<Float> = SIMD4(1, -0.7, 1.3, -1.6)
    public var interference: CGFloat = 0

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    private func record(at time: Double, interference: CGFloat) -> PlasmaFieldRecord {
        let angle = SIMD4<Double>(rates) * (time * Double(speed))
        let turn = 2 * Double.pi
        let turns = (angle / turn).rounded(.down)
        return PlasmaFieldRecord(phase: SIMD4<Float>(angle - turns * turn), frequency: Float(max(1, frequency)), intensity: Float(intensity.unit), interference: Float(interference.unit))
    }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        EffectDraw(
            ProceduralFunction.plasma, record(at: context.time, interference: interference),
            colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)])
    }

    public func encodeField(width: Int, height: Int, context: EffectContext, into graph: inout PassGraph, pixelFormat: MTLPixelFormat = .rg32Float) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let output = try graph.texture(descriptor, label: "Effects.PlasmaEnergyField")
        try EffectLibrary.encode([EffectLibrary.pass("field_interference", textures: [output], buffers: [.value(record(at: context.time, interference: 1))])], into: &graph)
        return output
    }
}

@MemberwiseInit(.public) public struct PlasmaBands: DrawnEffect {
    public var scale: CGFloat = 6
    public var frequency: CGFloat = 5.5 * 2.0.squareRoot()
    public var warp: CGFloat = 4.14
    public var phase: SIMD2<Float> = SIMD2(2.2, -1.55)
    public var drift: CGFloat = 0.4
    public var threshold: CGFloat = 0.521
    public var opacity: CGFloat = 0.75
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var seed: UInt32 = 15

    public var drivers: EffectDriver { drift != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = PlasmaBandsRecord(
            scale: Float(max(2, scale)), frequency: Float(max(0, frequency)), warp: Float(max(0, warp)), phase: phase, drift: Float(context.time * drift), threshold: Float(threshold.unit),
            opacity: Float(opacity.unit), seed: seed)
        return EffectDraw(ProceduralFunction.plasmaBands, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.canvas)])
    }
}

// --- [SHAPES]

@MemberwiseInit(.public) public struct PatternGrid: DrawnEffect {
    public enum Pattern: Hashable, CaseIterable, Sendable {
        case grid
        case dots
        case checker
        case brick
        case hexagon
        case triangle

        fileprivate var record: ImagingLayout.GridPattern {
            switch self {
            case .grid: .lines
            case .dots: .dots
            case .checker: .checker
            case .brick: .brick
            case .hexagon: .hexagon
            case .triangle: .triangle
            }
        }
    }

    public var pattern: Pattern = .grid
    public var spacing: CGFloat = 1.0 / 8
    public var strokeWidth: CGFloat = 1.5 / 1080
    public var dotRadius: CGFloat = 0.0025
    public var color: Color? = .white.opacity(0.48)
    public var opacity: CGFloat = 1
    public var cellColor: Color? = Color(red: 0.10, green: 0.14, blue: 0.18, opacity: 0.17)
    public var alternateColor: Color? = Color(red: 0.88, green: 0.83, blue: 0.72, opacity: 0.23)
    public var widthRatio: CGFloat = 1
    public var offset: CGFloat = 0
    public var offsetPeriod: Int32 = 2
    public var squash: CGFloat = 1
    public var squashPeriod: Int32 = 0
    public var colorSpread: CGFloat = 1
    public var seed: UInt32 = 0

    public var authoredColors: Set<Color> { Set([color, cellColor, alternateColor].compactMap(\.self)) }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        func resolved(_ color: Color?) -> SIMD4<Float> { context.resolveColor(color, fallback: \.border, opacity: opacity.unit) }
        let ink = resolved(color)
        let first = cellColor.map(resolved) ?? (pattern == .checker ? ink : .zero)
        let second = alternateColor.map(resolved) ?? first * SIMD4(1, 1, 1, 0.25)
        let record = PatternGridRecord(
            spacing: Float(max(.ulpOfOne, spacing)), stroke: Float(max(0, strokeWidth)), radius: Float(max(0, dotRadius)), aspect: Float(max(.ulpOfOne, widthRatio)), offset: Float(offset),
            squash: Float(max(.ulpOfOne, squash)), offsetFrequency: max(0, offsetPeriod), squashFrequency: max(0, squashPeriod), colorSpread: Float(colorSpread.unit), seed: .init(seed, stream: .grid),
            pattern: pattern.record)
        return EffectDraw(ProceduralFunction.patternGrid, record, colors: [ink, first, second])
    }
}

@MemberwiseInit(.public) public struct ShapeComposer: DrawnEffect {
    public var cornerRadius: CGFloat = 0.045
    public var morphSmoothness: CGFloat = 0.027
    public var rimWidth: CGFloat = 0.003
    public var secondaryCenter: UnitPoint = UnitPoint(x: 0.72, y: 0.5)
    public var secondaryRadius: CGFloat = 0.09
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var panel: CGSize = CGSize(width: 0.7, height: 0.7)
    public var fillOpacity: CGFloat = 0
    public var copies: Scatter? = nil
    public var turn: Angle = .zero
    public var sizeSpread: CGFloat = 0
    public var edgeRoughness: CGFloat = 0
    public var edgeFrequency: Float = 2.5
    public var edgeOctaves: Double = 15
    public var edgeSeed: UInt32 = 0

    public var drivers: EffectDriver { copies?.drivers ?? .hover }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let center = context.interaction.location(resting: secondaryCenter)
        let record = ShapeComposerRecord(
            copies: copies?.record(at: context.time, stream: .shapes) ?? .init(), grain: .field(octaves: edgeOctaves), center: SIMD2(Float(center.x), Float(center.y)),
            panel: SIMD2(Float(panel.width.unit), Float(panel.height.unit)), corner: Float(max(0, cornerRadius)), smoothing: Float(max(.ulpOfOne, morphSmoothness)), rim: Float(max(0, rimWidth)),
            radius: Float(max(0, secondaryRadius)), fill: Float(fillOpacity.unit), roughness: Float(max(0, edgeRoughness)), frequency: max(0, edgeFrequency), turn: Float(turn.radians),
            spread: Float(sizeSpread.unit), edgeSeed: edgeSeed)
        return EffectDraw(
            ProceduralFunction.shapeComposer, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)],
            images: copies?.pictures(in: size) ?? [], reach: copies == nil ? .zero : size)
    }
}

// --- [REACTION]

@MemberwiseInit(.public) public struct ReactionDiffusion: DrawnEffect {
    private static let label = "Effects.ReactionDiffusion"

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

    public var drivers: EffectDriver { .clock }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(
                .overlay, configuration: .init(drawableAccess: .shaderReadWrite),
                pipelines: [.compute("field_reaction_diffusion_seed"), .compute("field_reaction_diffusion"), .compute("field_reaction_diffusion_display")]
            ) { graph, drawable, _, _, live, budget, session throws(RenderingError) in
                let output = drawable.texture
                let scale = min(1, Double(max(1, cells)) / Double(min(output.width, output.height)))
                let field = try encodeStep(
                    session: session, width: max(1, Int(Double(output.width) * scale)), height: max(1, Int(Double(output.height) * scale)), context: live, budget: budget, into: &graph)
                let colors = [live.resolveColor(primaryColor, fallback: \.accent), live.resolveColor(secondaryColor, fallback: \.canvas)].map { color in
                    EffectDraw.stored(color, in: live, for: output.pixelFormat) * Float(opacity.unit)
                }
                try EffectLibrary.encode([EffectLibrary.pass("field_reaction_diffusion_display", textures: [output, field], buffers: colors.map { .value($0) })], into: &graph)
            }
        ]
    }

    public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw { .unchanged }

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateField(inputs: [source], device: graph.commandQueue.device)
        let pass = EffectLibrary.pass("field_reaction_diffusion", textures: [destination, source], buffers: [.value(try uniforms(context: context, budget: budget))])
        try EffectLibrary.encode([pass], into: &graph, label: Self.label)
    }

    public func encodeStep(
        session: ComputeEffectSession, width: Int, height: Int, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph, pixelFormat: MTLPixelFormat = .rg32Float
    ) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require([.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(pixelFormat), .pixelFormat(pixelFormat))
        try RenderingError.require(spots.pictures(in: CGSize(width: width, height: height)).isEmpty, .requiredInput)
        let shape = (width, height, pixelFormat, Data(elements: [spots.record(at: 0)]))
        let field = try session.resources(of: Self.self, for: shape, in: graph) { allocator throws(RenderingError) in
            let first = try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: Self.label)
            let second = try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: Self.label)
            return (exchange: TextureExchange(first, second), seeds: try allocator.seedArguments(MTLSize(width: width, height: height, depth: 1), label: Self.label))
        }
        let settings = try uniforms(context: context, budget: budget)
        let (current, next) = graph.exchange(field.exchange)
        let initialize = EffectLibrary.seed("field_reaction_diffusion_seed", arguments: field.seeds, textures: [current], buffers: [.value(spots.record(at: context.time))])
        let simulate = EffectLibrary.pass("field_reaction_diffusion", textures: [next, current], buffers: [.value(settings)])
        try EffectLibrary.encode([initialize, simulate], into: &graph, label: Self.label, retiring: field.seeds)
        return next
    }

    private func uniforms(context: EffectContext, budget: EffectBudget) throws(RenderingError) -> ReactionDiffusionUniforms {
        try RenderingError.require(feedRate.follows?.readsPicture != true && killRate.follows?.readsPicture != true, .requiredInput)
        let feed = Varying(min(max(feedRate.value, 0), 1), follows: feedRate.follows, least: feedRate.least).record(at: context.time)
        let kill = Varying(min(max(killRate.value, 0), 1), follows: killRate.follows, least: killRate.least).record(at: context.time)
        let diffusion = SIMD2(Float(max(0, diffusionA)), Float(max(0, diffusionB)))
        let stable = 1 / max(1, max(diffusion.x, diffusion.y) + feed.value + kill.value)
        let elapsed = Float(max(0, rate) * (context.frameTiming?.elapsed ?? 1.0 / 60))
        return ReactionDiffusionUniforms(feedRate: feed, killRate: kill, diffusionA: diffusion.x, diffusionB: diffusion.y, deltaTime: budget.isPaused ? 0 : min(elapsed, stable))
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

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        EffectDraw(ProceduralFunction.lightning, record(in: size, at: context.time), colors: colors(in: context))
    }

    private func record(in size: CGSize, at time: Double) -> LightningRecord {
        let levels = Int(BoltLimit.levels.rawValue)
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
        let frame = PackedFloat3x2(rows: (row, column, -row * center.x - column * center.y))
        let clock = max(0, flashesPerSecond) * time
        let turn = clock.isFinite ? clock : 0
        let event = floor(turn)
        let stroke = (turn - event) * Double(max(1, strokes))
        let pulse = Float(1 - (stroke - floor(stroke)))
        let path = BoltPath(
            length: length * unit * 0.5, thickness: max(0, thickness), displacement: max(0, jitter), reach: max(0, branchReach), spread: Float(spread.radians), taper: min(max(taper, 0), 1), clock: 0,
            depth: Int32(min(max(depth ?? levels, 0), levels)), seed: .init(seed: Int32(bitPattern: seed), period: Float(event).bitPattern, stream: SeedStream.lightning.rawValue),
            roughness: min(max(roughness, 0), 1), chance: min(max(branchChance, 0), 1))
        let halo = glowStops == nil ? 0 : max(0, glowReach)
        let gain = glowStops.map { exp2(min(max($0, -24), 24)) } ?? 0
        let falloff = max(0.01, glowFalloff)
        let peak = exp2(min(max(radiance, -24), 24)) * pulse
        let support = path.thickness * 0.5 + halo * max(1, log(max(1, peak * gain * Float(UInt16.max))) / falloff)
        return LightningRecord(
            path: path, frame: frame, glowReach: halo, glowGain: gain, falloff: falloff, support: support, radiance: peak, flash: exp2(min(max(sceneFlash, -24), 24) * pulse), unitsPerPoint: unit,
            branches: path.reach > 0 && path.taper > 0 && path.chance > 0 ? UInt32(min(max(branches, 0), (1 << levels) - 1)) : 0)
    }

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let settings = record(in: context.size(of: destination), at: context.time)
        let frame = EffectFrameRecord(context, in: destination.pixelFormat, size: MemoryLayout<LightningRecord>.size)
        let (width, height) = (destination.width, destination.height)
        let active = settings.path.length > 0 && settings.path.thickness > 0 && settings.radiance > 0
        let field: (any MTLTexture)? =
            active
            ? try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rg32Float, label: "Effects.Bolt")
            } : nil
        let bolt: [Pass] =
            try field.map { texture throws(RenderingError) in
                let (x, y, offset) = settings.frame.rows
                let pitch = frame.pixel
                let mapping = PackedFloat3x2(rows: (x * pitch, y * pitch, offset + (x + y) * (0.5 * pitch)))
                return try ImageShapeLayer.bolt(settings.path, field: BoltField(frame: mapping, reach: 0, gain: 0), branches: Int(settings.branches), into: texture)
            } ?? []
        let space = context.destination.stored(in: destination.pixelFormat).linear
        let palette = colors(in: context).map { ink in
            let light = EffectContext.convertLinearDisplayP3(ink, to: space)
            return SIMD4(light.x * light.w, light.y * light.w, light.z * light.w, light.w)
        }
        let input = context.destination.stored(in: source.pixelFormat).displayEncoding
        let join = EffectLibrary.pass("lightning_field", textures: [destination, source, field], buffers: [.value(frame), .value(settings), .array(palette), .value(input)])
        try EffectLibrary.encode(bolt + [join], into: &graph, label: "Lightning")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat { fileprivate var unit: Self { Swift.min(Swift.max(self, 0), 1) } }

extension SeedParameters { fileprivate init(_ seed: UInt32, stream: SeedStream) { self.init(seed: Int32(bitPattern: seed), period: 0, stream: stream.rawValue) } }

extension SurfaceEffect where Self == ThemeBackdrop { public static var themeBackdrop: Self { Self() } }

extension SurfaceEffect where Self == Mist { public static var mist: Self { Self() } }

extension SurfaceEffect where Self == NoiseField { public static var noiseField: Self { Self() } }

extension SurfaceEffect where Self == Plasma { public static var plasma: Self { Self() } }

extension SurfaceEffect where Self == PlasmaBands { public static var plasmaBands: Self { Self() } }

extension SurfaceEffect where Self == PatternGrid { public static var patternGrid: Self { Self() } }

extension SurfaceEffect where Self == ShapeComposer { public static var shapeComposer: Self { Self() } }

extension SurfaceEffect where Self == ReactionDiffusion { public static var reactionDiffusion: Self { Self() } }

extension SurfaceEffect where Self == Lightning {
    public static var lightning: Self { Self() }
    public static var branchyLightning: Self { Self(jitter: 0.22, roughness: 0.65, branches: 15, branchChance: 0.65, spread: .radians(0.74)) }
}

extension NoiseSourceParameters {
    static func field(octaves: Double, scale: CGFloat = 1, evolution: Double = 0, roughness: Float = 0.5) -> Self {
        let size = max(scale, 0.001)
        let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: roughness))
        return noise.layout(cell: CGSize(width: size, height: size), rise: 0, evolution: evolution, time: 1)
    }
}

extension FogLayer {
    public init(
        lens: ProjectionParameters, visibilityMeters: Float = 300, startsAtMeters: Float = 10, endsAtMeters: Float = .infinity, density: Float = 1, least: Float = 0, scaleHeightMeters: Float? = nil,
        up: SIMD3<Float> = SIMD3(0, 1, 0), sun: SIMD3<Float> = SIMD3(0, 1, 0), sunGlow: Float = 0, forward: Float = 0.76, variation: Float = 0, noise: NoiseSourceParameters? = nil, seed: UInt32 = 0
    ) throws(RenderingError) {
        let height = scaleHeightMeters ?? .infinity
        let vertical = (up * up).sum().squareRoot()
        let solar = (sun * sun).sum().squareRoot()
        try RenderingError.require(
            visibilityMeters.isFinite && visibilityMeters > 0 && height > 0 && vertical.isFinite && vertical > 0 && sunGlow.isFinite && sunGlow >= 0 && (sunGlow == 0 || (solar.isFinite && solar > 0))
                && forward > -1 && forward < 1 && density >= 0 && (-1...1).contains(least), .parameters)
        let extent = SIMD2(Float(lens.width), Float(lens.height))
        let side = max(1, extent.min())
        let frame = PackedFloat3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, -1 / side), SIMD2(-extent.x, extent.y) / (2 * side)))
        let normal = up / vertical
        let light = sunGlow > 0 ? sun / solar : .zero
        self.init(
            density: .init(coverage: .init(), value: density, least: least), lens: lens, noise: noise ?? .field(octaves: 4, roughness: 0.2), frame: frame,
            seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.fog.rawValue), start: startsAtMeters, extinction: log(20) / visibilityMeters, cutoff: endsAtMeters,
            variation: variation, falloff: 1 / height, up: .init(x: normal.x, y: normal.y, z: normal.z), sun: .init(x: light.x, y: light.y, z: light.z), glow: sunGlow, forward: forward)
    }
}
