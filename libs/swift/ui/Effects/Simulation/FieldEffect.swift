public import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import ImagingLayout
internal import Interface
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

    var usage: Shader.UsageType {
        switch self {
        case .shapeComposer, .starfield, .bokehField: .layerEffect
        case .noiseField, .plasmaBands, .plasma, .lightning, .patternGrid: .colorEffect
        }
    }

    var dithersColor: Bool {
        switch self {
        case .starfield, .noiseField, .plasmaBands, .plasma: true
        case .lightning, .patternGrid, .shapeComposer, .bokehField: false
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum FieldEffect: DrawnEffect {
    public enum GridPattern: Hashable, CaseIterable, Sendable {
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

    case themeBackdrop(
        speed: CGFloat = 0.35, accentStrength: CGFloat = 0.45, center: UnitPoint = UnitPoint(x: 0.5, y: 0.35), falloff: CGFloat = 3.2, cloudSize: CGFloat = 0.43, opacity: CGFloat = 0.65,
        seed: UInt32 = 1)
    case starfield(
        stars: Scatter = Scatter(spacing: 1.0 / 130, size: 0.0009, brightness: -5.8, levels: 8, growth: 0.12, rise: 4.0 / 3, seed: 0), drift: SIMD2<Float> = .zero, flight: Double = 0,
        shutter: Double = 0, twinkle: Double = 0, rate: Double = 3, halo: Double = 0.02, spikes: Double = 0, points: Int = 4, cool: Color = Color(red: 0.75, green: 0.86, blue: 1),
        warm: Color = Color(red: 1, green: 0.76, blue: 0.52), warmShare: Double = 0.25, nebula: Double? = nil, cloudSize: CGFloat = 0.3, cloudCover: Double = 0.7, dust: Double = 0,
        nebulaColor: Color? = nil)

    public static let starCluster = Self.starfield(
        stars: Scatter(spacing: 1.0 / 165, size: 0.001, density: Varying(1, follows: .clusters(), least: 0.05), brightness: -5.5, levels: 7, growth: 0.12, rise: 1.3))
    public static let flight = Self.starfield(flight: 0.7, shutter: 0.08)
    case mist(
        density: CGFloat = 0.68, cloudSize: CGFloat = 0.6 * 16 / 9, speed: CGFloat = 0.12, tint: Color = Color(.sRGBLinear, red: 0.88, green: 0.92, blue: 0.97), bank: Coverage = .whole,
        octaves: Double = 5, seed: UInt32 = 0)
    case noiseField(
        noise: WarpEffect.Noise = .init(), cell: CGSize = CGSize(width: 0.2, height: 0.2), opacity: CGFloat = 0.5, colors: [Color] = [.clear, Color(.sRGBLinear, white: 0.5, opacity: 0.25), .white],
        contrast: CGFloat = 1, angle: Angle = .zero, seed: UInt32 = 0)
    case plasma(
        frequency: CGFloat = 6, speed: CGFloat = 1.4, intensity: CGFloat = 0.65, primaryColor: Color? = nil, secondaryColor: Color? = nil, rates: SIMD4<Float> = SIMD4(1, -0.7, 1.3, -1.6),
        interference: CGFloat = 0)
    case plasmaBands(
        scale: CGFloat = 6, frequency: CGFloat = 5.5 * 2.0.squareRoot(), warp: CGFloat = 4.14, phase: SIMD2<Float> = SIMD2(2.2, -1.55), drift: CGFloat = 0.4, threshold: CGFloat = 0.521,
        opacity: CGFloat = 0.75, primaryColor: Color? = nil, secondaryColor: Color? = nil, seed: UInt32 = 15)
    case lightning(Lightning = .init())
    case patternGrid(
        pattern: GridPattern = .grid, spacing: CGFloat = 1.0 / 8, strokeWidth: CGFloat = 1.5 / 1080, dotRadius: CGFloat = 0.0025, color: Color? = .white.opacity(0.48), opacity: CGFloat = 1,
        cellColor: Color? = Color(red: 0.10, green: 0.14, blue: 0.18, opacity: 0.17), alternateColor: Color? = Color(red: 0.88, green: 0.83, blue: 0.72, opacity: 0.23), widthRatio: CGFloat = 1,
        offset: CGFloat = 0, offsetPeriod: Int32 = 2, squash: CGFloat = 1, squashPeriod: Int32 = 0, colorSpread: CGFloat = 1, seed: UInt32 = 0)
    case sdfComposer(
        cornerRadius: CGFloat = 0.045, morphSmoothness: CGFloat = 0.027, rimWidth: CGFloat = 0.003, secondaryCenter: UnitPoint = UnitPoint(x: 0.72, y: 0.5), secondaryRadius: CGFloat = 0.09,
        primaryColor: Color? = nil, secondaryColor: Color? = nil, panel: CGSize = CGSize(width: 0.7, height: 0.7), fillOpacity: CGFloat = 0, copies: Scatter? = nil, turn: Angle = .zero,
        sizeSpread: CGFloat = 0, edgeRoughness: CGFloat = 0, edgeFrequency: Float = 2.5, edgeOctaves: Double = 15, edgeSeed: UInt32 = 0)
    case reactionDiffusion(
        spots: Scatter = Scatter(spacing: 1.0 / 6, size: 0.03, density: 1, seed: 15), feedRate: Varying = 0.055, killRate: Varying = 0.062, diffusionA: CGFloat = 1, diffusionB: CGFloat = 0.5,
        opacity: CGFloat = 0.75, primaryColor: Color? = nil, secondaryColor: Color? = nil, cells: Int = 256, rate: Double = 51)

    public var drivers: EffectDriver {
        switch self {
        case .themeBackdrop(let speed, _, _, _, _, _, _): speed != 0 ? .clock : []
        case .noiseField(let noise, _, _, _, _, _, _): noise.drift != .zero || noise.evolution != 0 ? .clock : []
        case .mist(_, _, let speed, _, let bank, _, _): bank.drivers.union(speed != 0 ? .clock : [])
        case .starfield(let stars, let drift, let flight, _, let twinkle, let rate, _, _, _, _, _, _, _, _, _, _, _):
            stars.drivers.union(drift != .zero || flight != 0 || (twinkle != 0 && rate != 0) ? .clock : [])
        case .plasma(_, let speed, _, _, _, _, _), .plasmaBands(_, _, _, _, let speed, _, _, _, _, _): speed != 0 ? .clock : []
        case .lightning(let bolt): bolt.flashesPerSecond > 0 ? .clock : []
        case .reactionDiffusion: .clock
        case .sdfComposer(_, _, _, _, _, _, _, _, _, let copies, _, _, _, _, _, _): copies?.drivers ?? .hover
        case .patternGrid: []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .lightning(let bolt): Set([bolt.coreColor, bolt.glowColor].compactMap(\.self))
        case .mist(_, _, _, let tint, _, _, _): [tint]
        case .starfield(_, _, _, _, _, _, _, _, _, let cool, let warm, _, _, _, _, _, let nebula): Set([cool, warm, nebula].compactMap(\.self))
        case .noiseField(_, _, _, let palette, _, _, _): Set(palette)
        case .patternGrid(_, _, _, _, let ink, _, let cell, let alternate, _, _, _, _, _, _, _): Set([ink, cell, alternate].compactMap(\.self))
        case .sdfComposer(_, _, _, _, _, let first, let second, _, _, _, _, _, _, _, _, _): Set([first, second].compactMap(\.self))
        case .plasma(_, _, _, let first, let second, _, _), .plasmaBands(_, _, _, _, _, _, _, let first, let second, _): Set([first, second].compactMap(\.self))
        case .reactionDiffusion(_, _, _, _, _, _, let first, let second, _, _): Set([first, second].compactMap(\.self))
        default: []
        }
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        switch self {
        case .reactionDiffusion(_, _, _, _, _, let opacity, let pigment, let wash, let cells, _):
            [
                .surface(.overlay, pipelines: [.compute("field_reaction_diffusion_seed"), .compute("field_reaction_diffusion"), .compute("field_reaction_diffusion_display")]) {
                    graph, drawable, _, _, live, budget, session throws(RenderingError) in
                    let output = drawable.texture
                    let scale = min(1, Double(max(1, cells)) / Double(min(output.width, output.height)))
                    let field = try encodeStep(
                        session: session, width: max(1, Int(Double(output.width) * scale)), height: max(1, Int(Double(output.height) * scale)), context: live, budget: budget, into: &graph)
                    let colors = [live.resolveColor(pigment, fallback: \.accent), live.resolveColor(wash, fallback: \.canvas)].map { color in
                        EffectDraw.stored(color, in: live, for: output.pixelFormat) * Float(min(max(0, opacity), 1))
                    }
                    let display = EffectLibrary.pass("field_reaction_diffusion_display", textures: [output, field], buffers: colors.map { .value($0) })
                    try EffectLibrary.encode([display], into: &graph)
                }
            ]
        default: [.inline { size in inlinePass(in: size, context: context, budget: budget) }]
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        switch self {
        case .themeBackdrop(let speed, let accent, let center, let falloff, let cloudSize, let opacity, let seed):
            let canvas = context.theme.canvas
            let glow = canvas + Float(min(max(accent, 0), 1)) * (context.theme.accent - canvas)
            let record = NoiseFieldRecord(
                coverage: Coverage.whole.record(at: context.time), source: .field(octaves: 3, scale: cloudSize, evolution: context.time * speed),
                seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.noiseTexture.rawValue), axis: SIMD2(1, 0), center: SIMD2(Float(center.x), Float(center.y)), contrast: 1,
                opacity: Float(min(max(opacity, 0), 1)), depth: 0, falloff: Float(max(falloff, 0)), colors: 2)
            return EffectDraw(ProceduralFunction.noiseField, record, colors: [canvas, glow])
        case .starfield(
            let stars, let drift, let flight, let shutter, let twinkle, let rate, let halo, let spikes, let points, let cool, let warm, let warmShare, let nebula, let cloudSize, let cloudCover,
            let dust, let nebulaColor):
            let exposure = Float(max(0, shutter))
            let record = StarfieldRecord(
                stars: stars.record(at: context.time, travel: drift * Float(context.time), zoom: flight == 0 ? nil : flight * context.time, stream: .starfield),
                clouds: .field(octaves: 5, scale: cloudSize), streak: drift * exposure, flight: Float(flight) * exposure, halo: Float(max(0, halo)), spikes: Float(max(0, spikes)),
                points: Float(max(0, points)), twinkle: Float(twinkle), rate: Float(rate), nebula: nebula.map { Float(exp2($0)) } ?? 0, density: Float(min(max(cloudCover, 0), 1)),
                dust: Float(max(0, dust)), warm: Float(min(max(warmShare, 0), 1)))
            return EffectDraw(
                ProceduralFunction.starfield, record, colors: [context.resolveRGBA(cool), context.resolveRGBA(warm), context.resolveColor(nebulaColor, fallback: \.accent)], image: stars.picture,
                reach: stars.needsLight ? size : .zero)
        case .mist(let density, let cloudSize, let speed, let tint, let bank, let octaves, let seed):
            let width = max(cloudSize, .leastNormalMagnitude)
            let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: 0.52, lacunarity: 2.05), distortion: 0.15, drift: CGSize(width: width / 24, height: 0), evolution: speed)
            let record = NoiseFieldRecord(
                coverage: bank.record(at: context.time), source: noise.layout(cell: CGSize(width: width, height: width * 19 / 60), rise: 0, evolution: 0, time: context.time),
                seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.noiseTexture.rawValue), axis: SIMD2(1, 0), center: SIMD2(0.5, 1), contrast: 1.2, opacity: density > 0 ? 1 : 0,
                depth: Float(max(density, 0)), falloff: 0, colors: 1)
            return EffectDraw(ProceduralFunction.noiseField, record, colors: [context.resolveRGBA(tint)], image: bank.picture?.image)
        case .noiseField(let noise, let cell, let opacity, let colors, let contrast, let angle, let seed):
            let palette = colors.isEmpty ? [.zero, context.theme.primaryInk] : colors.map(context.resolveRGBA)
            let record = NoiseFieldRecord(
                coverage: Coverage.whole.record(at: context.time), source: noise.layout(cell: cell, rise: 0, evolution: 0, time: context.time),
                seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.noiseTexture.rawValue), axis: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))),
                center: SIMD2(repeating: 0.5), contrast: Float(max(0, contrast)), opacity: Float(min(max(opacity, 0), 1)), depth: 0, falloff: 0, colors: UInt32(clamping: palette.count))
            return EffectDraw(ProceduralFunction.noiseField, record, colors: palette)
        case .plasma(let frequency, let speed, let intensity, let primaryColor, let secondaryColor, let rates, let interference):
            let record = PlasmaFieldRecord(
                phase: rates * Float(context.time * speed), frequency: Float(max(1, frequency)), intensity: Float(min(max(intensity, 0), 1)), interference: Float(min(max(interference, 0), 1)))
            return EffectDraw(ProceduralFunction.plasma, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)])
        case .lightning(let bolt): return EffectDraw(ProceduralFunction.lightning, bolt.record(in: size, at: context.time), colors: bolt.colors(in: context))
        case .patternGrid(
            let pattern, let spacing, let stroke, let radius, let color, let opacity, let cell, let alternate, let width, let offset, let offsetPeriod, let squash, let squashPeriod, let spread,
            let seed):
            let alpha = min(max(opacity, 0), 1)
            let ink = context.resolveColor(color, fallback: \.border, opacity: alpha)
            let first = cell.map { context.resolveColor($0, fallback: \.border, opacity: alpha) } ?? (pattern == .checker ? ink : .zero)
            let second = alternate.map { context.resolveColor($0, fallback: \.border, opacity: alpha) } ?? first * SIMD4(1, 1, 1, 0.25)
            let record = PatternGridRecord(
                spacing: Float(max(.ulpOfOne, spacing)), stroke: Float(max(0, stroke)), radius: Float(max(0, radius)), aspect: Float(max(.ulpOfOne, width)), offset: Float(offset),
                squash: Float(max(.ulpOfOne, squash)), offsetFrequency: max(0, offsetPeriod), squashFrequency: max(0, squashPeriod), colorSpread: Float(min(max(spread, 0), 1)),
                seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.grid.rawValue), pattern: pattern.record)
            return EffectDraw(ProceduralFunction.patternGrid, record, colors: [ink, first, second])
        case .sdfComposer(
            let corner, let smoothing, let rim, let secondaryCenter, let radius, let first, let second, let panel, let fill, let copies, let turn, let spread, let roughness, let frequency,
            let octaves, let seed):
            let center = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: secondaryCenter.x, y: secondaryCenter.y)
            let record = ShapeComposerRecord(
                copies: copies?.record(at: context.time, stream: .shapes) ?? .init(), grain: .field(octaves: octaves), center: SIMD2(Float(center.x), Float(center.y)),
                panel: SIMD2(Float(min(max(panel.width, 0), 1)), Float(min(max(panel.height, 0), 1))), corner: Float(max(0, corner)), smoothing: Float(max(.ulpOfOne, smoothing)),
                rim: Float(max(0, rim)), radius: Float(max(0, radius)), fill: Float(min(max(fill, 0), 1)), roughness: Float(max(0, roughness)), frequency: max(0, frequency), turn: Float(turn.radians),
                spread: Float(min(max(spread, 0), 1)), edgeSeed: seed)
            let reach = copies == nil ? .zero : size
            return EffectDraw(
                ProceduralFunction.shapeComposer, record, colors: [context.resolveColor(first, fallback: \.accent), context.resolveColor(second, fallback: \.selection)], image: copies?.picture,
                reach: reach)
        case .plasmaBands(let scale, let frequency, let warp, let phase, let drift, let threshold, let opacity, let primaryColor, let secondaryColor, let seed):
            let record = PlasmaBandsRecord(
                scale: Float(max(2, scale)), frequency: Float(max(0, frequency)), warp: Float(max(0, warp)), phase: phase, drift: Float(context.time * drift),
                threshold: Float(min(max(threshold, 0), 1)), opacity: Float(min(max(opacity, 0), 1)), seed: seed)
            return EffectDraw(ProceduralFunction.plasmaBands, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.canvas)])
        case .reactionDiffusion: return .unchanged
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .reactionDiffusion:
            try destination.validateField(inputs: [source], device: graph.commandQueue.device)
            let uniforms = try reactionUniforms(context: context, budget: budget)
            let pass = EffectLibrary.pass("field_reaction_diffusion", textures: [destination, source], buffers: [.value(uniforms)])
            try EffectLibrary.encode([pass], into: &graph, label: "Effects.ReactionDiffusionSim")
        case .lightning(let bolt): try bolt.encode(source: source, destination: destination, context: context, session: session, into: &graph)
        case .noiseField(let noise, let cell, _, let colors, let contrast, _, _):
            let bandwidth: Double =
                switch noise.basis {
                case .gabor(let frequency, _, _): max(1, Double(frequency))
                case .voronoi(let feature, let exponent, _, _) where feature != .nSphereRadius && exponent >= 1:
                    pow(max(1, Double(noise.octaves.lacunarity)), max(0, ceil(Double(noise.octaves.detail))))
                case .voronoi, .perlin, .wave, .magic, .white: .infinity
                }
            let width = destination.width / 2
            let height = destination.height / 2
            let cycles = bandwidth * Double(max(contrast, 1) / min(cell.width, cell.height))
            let exposure = draw(in: context.size(of: destination), context: context, budget: budget)
            let light: (any MTLTexture)? =
                if noise.distortion == 0, cycles > 0, colors.count <= 3, width * 2 == destination.width, height * 2 == destination.height, Double(min(width, height)) >= 16 * cycles {
                    try session.resources(of: NoiseFieldRecord.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                        try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Effects.Noise")
                    }
                } else { nil }
            try light.map { samples throws(RenderingError) in
                let field = EffectLibrary.pass("noise_exposure", textures: [samples], buffers: [.bytes(Array(exposure.record), accesses: [])])
                try EffectLibrary.encode([field], into: &graph, label: "Effects.Noise")
            }
            try exposure.encode(source: source, destination: destination, context: context, into: &graph, image: light, constants: [0: .bool(light != nil)])
        case .starfield(let stars, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            let draw = draw(in: context.size(of: destination), context: context, budget: budget)
            let varies = [stars.density, stars.size, stars.brightness].contains { field in
                switch field.follows {
                case nil, .constant?: false
                case .some: true
                }
            }
            let width = max(1, destination.width / 4)
            let height = max(1, destination.height / 4)
            let map: (any MTLTexture)? =
                if varies, stars.picture == nil {
                    try session.resources(of: StarfieldRecord.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                        try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Effects.StarfieldCoverage")
                    }
                } else { nil }
            try map.map { baked throws(RenderingError) in
                let frame = EffectFrameRecord(context, in: source.pixelFormat, size: draw.record.count)
                let pass = EffectLibrary.pass("starfield_coverage", textures: [baked, source], buffers: [.value(frame), .bytes(Array(draw.record), accesses: [])])
                try EffectLibrary.encode([pass], into: &graph, label: "Effects.StarfieldCoverage")
            }
            try draw.encode(source: source, destination: destination, context: context, into: &graph, image: map, constants: [0: .bool(map != nil)])
        case .themeBackdrop, .mist, .patternGrid, .sdfComposer, .plasma, .plasmaBands: try encode(source: source, image: nil, destination: destination, context: context, budget: budget, into: &graph)
        }
    }

    public func encodeStep(
        session: ComputeEffectSession, width: Int, height: Int, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph, pixelFormat: MTLPixelFormat = .rg32Float
    ) throws(RenderingError) -> any MTLTexture {
        let label = "Effects.ReactionDiffusionSim"
        switch self {
        case .plasma(let frequency, let speed, let intensity, _, _, let rates, _):
            let output = try session.makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: "Effects.PlasmaEnergyField")
            let record = PlasmaFieldRecord(phase: rates * Float(context.time * speed), frequency: Float(max(1, frequency)), intensity: Float(min(max(intensity, 0), 1)), interference: 1)
            let pass = EffectLibrary.pass("field_interference", textures: [output], buffers: [.value(record)])
            try EffectLibrary.encode([pass], into: &graph)
            return output
        case .reactionDiffusion(let spots, _, _, _, _, _, _, _, _, _) where [.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(pixelFormat):
            try RenderingError.require(spots.picture == nil, .requiredInput)
            let shape = (width, height, pixelFormat, Data(elements: [spots.record(at: 0)]))
            let field = try session.resources(of: Self.self, for: shape, in: graph) { allocator throws(RenderingError) in
                let current = try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: label)
                let next = try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: label)
                return (current: current, next: next, seeds: try allocator.seedArguments(MTLSize(width: width, height: height, depth: 1), label: label))
            }
            let initialize = EffectLibrary.seed("field_reaction_diffusion_seed", arguments: field.seeds, textures: [field.current], buffers: [.value(spots.record(at: context.time))])
            let simulate = EffectLibrary.pass("field_reaction_diffusion", textures: [field.next, field.current], buffers: [.value(try reactionUniforms(context: context, budget: budget))])
            try EffectLibrary.encode([initialize, simulate], into: &graph, label: label, retiring: field.seeds, preserving: [(field.next, field.current)])
            return field.next
        case .reactionDiffusion: throw .init(.unmet(.pixelFormat(pixelFormat)))
        case .themeBackdrop, .starfield, .mist, .noiseField, .lightning, .patternGrid, .sdfComposer, .plasmaBands: throw .init(.unmet(.effectCase))
        }
    }

    private func reactionUniforms(context: EffectContext, budget: EffectBudget) throws(RenderingError) -> ReactionDiffusionUniforms {
        switch self {
        case .reactionDiffusion(_, let feedRate, let killRate, let diffusionA, let diffusionB, _, _, _, _, let rate):
            try RenderingError.require(feedRate.follows?.picture == nil && killRate.follows?.picture == nil, .requiredInput)
            let feed = Varying(min(max(feedRate.value, 0), 1), follows: feedRate.follows, least: feedRate.least).record(at: context.time)
            let kill = Varying(min(max(killRate.value, 0), 1), follows: killRate.follows, least: killRate.least).record(at: context.time)
            let diffusion = SIMD2(Float(max(0, diffusionA)), Float(max(0, diffusionB)))
            let stable = 1 / max(1, max(diffusion.x, diffusion.y) + feed.value + kill.value)
            let elapsed = Float(max(0, rate) * (context.frameTiming?.elapsed ?? 1.0 / 60))
            return ReactionDiffusionUniforms(feedRate: feed, killRate: kill, diffusionA: diffusion.x, diffusionB: diffusion.y, deltaTime: budget.isPaused ? 0 : min(elapsed, stable))
        default: throw .init(.unmet(.effectCase))
        }
    }
}

extension FieldEffect {
    public struct Lightning: Equatable, Sendable {
        public var start: UnitPoint
        public var end: UnitPoint
        public var thickness: Float
        public var jitter: Float
        public var roughness: Float
        public var depth: Int
        public var branches: Int
        public var branchChance: Float
        public var branchReach: Float
        public var spread: Angle
        public var taper: Float
        public var flashesPerSecond: Double
        public var strokes: Int
        public var glowReach: Float
        public var glowStops: Float?
        public var glowFalloff: Float
        public var radiance: Float
        public var sceneFlash: Float
        public var coreColor: Color?
        public var glowColor: Color?
        public var seed: UInt32

        public init(
            start: UnitPoint = UnitPoint(x: 0.5, y: 0), end: UnitPoint = UnitPoint(x: 0.5, y: 1), thickness: Float = 0.00085, jitter: Float = 0.36, roughness: Float = 0.58, depth: Int? = nil,
            branches: Int = 16, branchChance: Float = 0.68, branchReach: Float = 0.46, spread: Angle = .radians(0.5), taper: Float = 0.48, flashesPerSecond: Double = 5, strokes: Int = 3,
            glowReach: Float = 0.045, glowStops: Float? = -1.7, glowFalloff: Float = 1, radiance: Float = 2.4, sceneFlash: Float = 0, coreColor: Color? = .white,
            glowColor: Color? = Color(.sRGBLinear, red: 0.1, green: 0.24, blue: 1), seed: UInt32 = 0
        ) {
            self.start = start
            self.end = end
            self.thickness = thickness
            self.jitter = jitter
            self.roughness = roughness
            self.depth = depth ?? Int(BoltLimit.levels.rawValue)
            self.branches = branches
            self.branchChance = branchChance
            self.branchReach = branchReach
            self.spread = spread
            self.taper = taper
            self.flashesPerSecond = flashesPerSecond
            self.strokes = strokes
            self.glowReach = glowReach
            self.glowStops = glowStops
            self.glowFalloff = glowFalloff
            self.radiance = radiance
            self.sceneFlash = sceneFlash
            self.coreColor = coreColor
            self.glowColor = glowColor
            self.seed = seed
        }

        public static let branchy = Self(jitter: 0.22, roughness: 0.65, branches: 15, branchChance: 0.65, spread: .radians(0.74))

        fileprivate func colors(in context: EffectContext) -> [SIMD4<Float>] { [context.resolveColor(coreColor, fallback: \.primaryInk), context.resolveColor(glowColor, fallback: \.accent)] }

        fileprivate func record(in size: CGSize, at time: Double) -> LightningRecord {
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
                length: length * unit * 0.5, thickness: max(0, thickness), displacement: max(0, jitter), reach: max(0, branchReach), spread: Float(spread.radians), taper: min(max(taper, 0), 1),
                clock: 0, depth: Int32(min(max(depth, 0), levels)), seed: .init(seed: Int32(bitPattern: seed), period: Float(event).bitPattern, stream: SeedStream.lightning.rawValue),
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

        fileprivate func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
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
}

extension NoiseSourceParameters {
    fileprivate static func field(octaves: Double, scale: CGFloat = 1, evolution: Double = 0, roughness: Float = 0.5) -> Self {
        let size = max(scale, 0.001)
        let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: roughness))
        return noise.layout(cell: CGSize(width: size, height: size), rise: 0, evolution: evolution, time: 1)
    }
}

extension ImageAtmosphere {
    public static func fog(
        depth: any MTLTexture, colors: ImageColorTable, lens: ProjectionParameters, visibilityMeters: Float = 300, startsAtMeters: Float = 10, endsAtMeters: Float = .infinity, density: Float = 1,
        coverage: (any MTLTexture)? = nil, least: Float = 0, scaleHeightMeters: Float? = nil, up: SIMD3<Float> = SIMD3(0, 1, 0), sun: SIMD3<Float> = SIMD3(0, 1, 0), sunGlow: Float = 0,
        forward: Float = 0.76, variation: Float = 0, noise: NoiseSourceParameters? = nil, seed: UInt32 = 0
    ) throws(RenderingError) -> Self {
        let height = scaleHeightMeters ?? .infinity
        let vertical = (up * up).sum().squareRoot()
        let solar = (sun * sun).sum().squareRoot()
        try RenderingError.require(
            visibilityMeters.isFinite && visibilityMeters > 0 && height > 0 && vertical.isFinite && vertical > 0 && sunGlow.isFinite && sunGlow >= 0 && (sunGlow == 0 || (solar.isFinite && solar > 0))
                && forward > -1 && forward < 1 && density >= 0 && (-1...1).contains(least), .parameters)
        let side = Float(max(1, min(depth.width, depth.height)))
        let frame = PackedFloat3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, -1 / side), SIMD2(Float(-depth.width), Float(depth.height)) / (2 * side)))
        let normal = up / vertical
        let light = sunGlow > 0 ? sun / solar : .zero
        return .fog(
            depth: depth, colors: colors,
            settings: .init(
                density: .init(coverage: .init(), value: density, least: least), lens: lens, noise: noise ?? .field(octaves: 4, roughness: 0.2), frame: frame,
                seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.fog.rawValue), start: startsAtMeters, extinction: log(20) / visibilityMeters, cutoff: endsAtMeters,
                variation: variation, falloff: 1 / height, up: .init(x: normal.x, y: normal.y, z: normal.z), sun: .init(x: light.x, y: light.y, z: light.z), glow: sunGlow, forward: forward),
            densityCoverage: coverage)
    }
}
