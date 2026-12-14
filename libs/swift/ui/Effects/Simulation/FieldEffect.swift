public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ProceduralFunction: String, EffectFunction {
    case themeBackdrop = "theme_backdrop"
    case starfield = "warp_starfield_nebula"
    case depthFog = "volumetric_depth_fog"
    case noiseField = "multi_basis_noise_field"
    case reactionPattern = "reaction_diffusion_pattern"
    case plasma = "plasma_energy_field"
    case lightning = "procedural_lightning_bolt"
    case patternGrid = "aa_pattern_grid"
    case shapeComposer = "sdf_shape_composer"
    case alphaOutline = "jump_flood_outline"
    case dustVeil = "fluid_dust_veil"
    case bokehField = "bokeh_particle_field"

    var usage: Shader.UsageType {
        switch self {
        case .alphaOutline: .layerEffect
        case .themeBackdrop, .starfield, .depthFog, .noiseField, .reactionPattern, .plasma, .lightning, .patternGrid, .shapeComposer, .dustVeil, .bokehField: .colorEffect
        }
    }

    var dithersColor: Bool {
        switch self {
        case .themeBackdrop, .starfield, .depthFog, .noiseField, .reactionPattern, .plasma: true
        case .lightning, .patternGrid, .shapeComposer, .alphaOutline, .dustVeil, .bokehField: false
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum FieldEffect: InlineSurfaceEffect, ComputeEffect {
    public enum NoiseBasis: Hashable, CaseIterable, Sendable {
        case gradient
        case voronoi
        case wave

        fileprivate var record: FieldBasis {
            switch self {
            case .gradient: .gradient
            case .voronoi: .voronoi
            case .wave: .wave
            }
        }
    }

    public enum GridPattern: Hashable, CaseIterable, Sendable {
        case grid
        case dots
        case checker

        fileprivate var record: PatternKind {
            switch self {
            case .grid: .grid
            case .dots: .dots
            case .checker: .checker
            }
        }
    }

    case themeBackdrop(speed: CGFloat = 0.35, accentStrength: CGFloat = 0.45, seed: UInt32 = 1)
    case starfield(speed: CGFloat = 0.6, density: CGFloat = 36, nebulaMix: CGFloat = 0.35, starColor: Color? = nil, nebulaColor: Color? = nil, seed: UInt32 = 42)
    case depthFog(density: CGFloat = 0.9, scale: CGFloat = 3.5, speed: CGFloat = 0.25, fogColor: Color? = nil, seed: UInt32 = 5)
    case noiseField(basis: NoiseBasis = .gradient, scale: CGFloat = 6, speed: CGFloat = 0.2, opacity: CGFloat = 0.5, primaryColor: Color? = nil, secondaryColor: Color? = nil, seed: UInt32 = 9)
    case plasma(frequency: CGFloat = 6, speed: CGFloat = 1.4, intensity: CGFloat = 0.65, primaryColor: Color? = nil, secondaryColor: Color? = nil)
    case lightning(
        start: UnitPoint = .topLeading, end: UnitPoint = .bottomTrailing, jitter: CGFloat = 0.12, thickness: CGFloat = 0.012, coreColor: Color? = nil, glowColor: Color? = nil, seed: UInt32 = 31)
    case patternGrid(pattern: GridPattern = .dots, spacing: CGFloat = 20, strokeWidth: CGFloat = 1, dotRadius: CGFloat = 1.0, color: Color? = nil, opacity: CGFloat = 0.25)
    case sdfComposer(
        cornerRadius: CGFloat = 20, morphSmoothness: CGFloat = 18, rimWidth: CGFloat = 1.5, secondaryCenter: UnitPoint = UnitPoint(x: 0.72, y: 0.5), secondaryRadius: CGFloat = 36,
        primaryColor: Color? = nil, secondaryColor: Color? = nil)
    case jumpFloodOutline(maxDistance: CGFloat = 8, strokeWidth: CGFloat = 2, color: Color? = nil)
    case reactionDiffusion(
        scale: CGFloat = 6, feedRate: CGFloat = 0.055, killRate: CGFloat = 0.062, diffusionA: CGFloat = 1.0, diffusionB: CGFloat = 0.5, opacity: CGFloat = 0.75, primaryColor: Color? = nil,
        secondaryColor: Color? = nil, seed: UInt32 = 15)

    public var drivers: EffectDriver {
        switch self {
        case .themeBackdrop(let speed, _, _): speed > 0 ? .clock : []
        case .starfield(let speed, _, _, _, _, _), .depthFog(_, _, let speed, _, _), .noiseField(_, _, let speed, _, _, _, _), .plasma(_, let speed, _, _, _): speed != 0 ? .clock : []
        case .lightning, .reactionDiffusion: .clock
        case .sdfComposer: .hover
        case .patternGrid, .jumpFloodOutline: []
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass { draw(context: context).inline }

    private func draw(context: EffectContext) -> EffectDraw {
        switch self {
        case .themeBackdrop(let speed, let accentStrength, let seed):
            let record = ThemeBackdropRecord(travel: Float(context.time * max(0, speed)), accent: Float(min(max(accentStrength, 0), 1)), seed: seed)
            return EffectDraw(ProceduralFunction.themeBackdrop, record, colors: [context.theme.accent, context.theme.canvas])
        case .starfield(let speed, let density, let nebulaMix, let starColor, let nebulaColor, let seed):
            let record = StarfieldRecord(travel: Float(context.time * speed), density: Float(min(max(density, 8), 128)), nebula: Float(min(max(nebulaMix, 0), 1)), seed: seed)
            return EffectDraw(ProceduralFunction.starfield, record, colors: [context.resolveColor(starColor, fallback: \.primaryInk), context.resolveColor(nebulaColor, fallback: \.accent)])
        case .depthFog(let density, let scale, let speed, let fogColor, let seed):
            let record = DepthFogRecord(density: Float(min(max(density, 0), 3)), scale: Float(max(0.5, scale)), travel: Float(context.time * speed), seed: seed)
            return EffectDraw(ProceduralFunction.depthFog, record, colors: [context.resolveColor(fogColor, fallback: \.mutedInk)])
        case .noiseField(let basis, let scale, let speed, let opacity, let primaryColor, let secondaryColor, let seed):
            let record = NoiseFieldRecord(scale: Float(max(1, scale)), phase: Float(context.time * speed), opacity: Float(min(max(opacity, 0), 1)), basis: basis.record, seed: seed)
            return EffectDraw(ProceduralFunction.noiseField, record, colors: [context.resolveColor(primaryColor, fallback: \.primaryInk), context.resolveColor(secondaryColor, fallback: \.canvas)])
        case .plasma(let frequency, let speed, let intensity, let primaryColor, let secondaryColor):
            let record = PlasmaFieldRecord(frequency: Float(max(1, frequency)), phase: Float(context.time * speed), intensity: Float(min(max(intensity, 0), 1)))
            return EffectDraw(ProceduralFunction.plasma, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)])
        case .lightning(let start, let end, let jitter, let thickness, let coreColor, let glowColor, let seed):
            let record = LightningRecord(
                start: SIMD2(Float(start.x), Float(start.y)), end: SIMD2(Float(end.x), Float(end.y)), jitter: Float(max(0, jitter)), thickness: Float(max(0.004, thickness)),
                phase: Float(context.time * 6), seed: seed)
            return EffectDraw(ProceduralFunction.lightning, record, colors: [context.resolveColor(coreColor, fallback: \.primaryInk), context.resolveColor(glowColor, fallback: \.accent)])
        case .patternGrid(let pattern, let spacing, let strokeWidth, let dotRadius, let color, let opacity):
            let record = PatternGridRecord(spacing: Float(max(4, spacing)), stroke: Float(max(0.5, strokeWidth)), radius: Float(max(0.5, dotRadius)), pattern: pattern.record)
            return EffectDraw(ProceduralFunction.patternGrid, record, colors: [context.resolveColor(color, fallback: \.border, opacity: min(max(opacity, 0), 1))])
        case .sdfComposer(let cornerRadius, let morphSmoothness, let rimWidth, let secondaryCenter, let secondaryRadius, let primaryColor, let secondaryColor):
            let center = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: secondaryCenter.x, y: secondaryCenter.y)
            let record = ShapeComposerRecord(
                center: SIMD2(Float(center.x), Float(center.y)), corner: Float(max(0, cornerRadius)), smoothing: Float(max(1, morphSmoothness)), rim: Float(max(0.5, rimWidth)),
                radius: Float(max(8, secondaryRadius)))
            return EffectDraw(ProceduralFunction.shapeComposer, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)])
        case .jumpFloodOutline(let maxDistance, let strokeWidth, let color):
            let reach = min(min(max(maxDistance, 1), 24), min(max(strokeWidth, 0.5), 8))
            return EffectDraw(
                ProceduralFunction.alphaOutline, AlphaOutlineRecord(reach: Float(reach)), colors: [context.resolveColor(color, fallback: \.accent)], reach: CGSize(width: reach, height: reach))
        case .reactionDiffusion(let scale, let feedRate, let killRate, let diffusionA, let diffusionB, let opacity, let primaryColor, let secondaryColor, let seed):
            let record = ReactionPatternRecord(
                scale: Float(max(2, scale)), feed: Float(min(max(feedRate, 0.01), 0.12)), kill: Float(min(max(killRate, 0.03), 0.08)), diffusionA: Float(max(0, diffusionA)),
                diffusionB: Float(max(0, diffusionB)), drift: Float(context.time * 0.4), opacity: Float(min(max(opacity, 0), 1)), seed: seed)
            return EffectDraw(ProceduralFunction.reactionPattern, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.canvas)])
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .plasma(let frequency, let speed, let intensity, _, _):
            let uniforms = PlasmaUniforms(
                bounds: SIMD4(0, 0, Float(destination.width), Float(destination.height)), time: Float(context.time), frequency: Float(max(1, frequency)), speed: Float(speed),
                intensity: Float(min(max(intensity, 0), 1)))
            let pass = EffectLibrary.pass("field_procedural_plasma", textures: [destination], buffers: [.value(uniforms)])
            try EffectLibrary.encode([pass], into: &graph, label: "Effects.PlasmaEnergyField")
        case .reactionDiffusion:
            try destination.validateField(inputs: [source], device: graph.commandQueue.device)
            let uniforms = try reactionUniforms(budget: budget)
            let pass = EffectLibrary.pass("field_reaction_diffusion", textures: [destination, source], buffers: [.value(uniforms)])
            try EffectLibrary.encode([pass], into: &graph, label: "Effects.ReactionDiffusionSim")
        case .themeBackdrop, .starfield, .depthFog, .noiseField, .lightning, .patternGrid, .sdfComposer, .jumpFloodOutline:
            try draw(context: context).encode(source: source, destination: destination, context: context, into: &graph)
        }
    }

    public func encodeStep(
        session: ComputeEffectSession, width: Int, height: Int, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph, pixelFormat: MTLPixelFormat = .rg32Float
    ) throws(RenderingError) -> any MTLTexture {
        let label = "Effects.ReactionDiffusionSim"
        switch self {
        case .plasma:
            let output = try session.makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: "Effects.PlasmaEnergyField")
            try encode(source: output, destination: output, context: context, budget: budget, session: session, into: &graph)
            return output
        case .reactionDiffusion(let scale, _, _, _, _, _, _, _, let seed) where [.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(pixelFormat):
            let fieldScale = Float(max(1, scale))
            let shape = (width, height, pixelFormat, fieldScale, seed)
            let field = try session.resources(of: Self.self, for: shape, in: graph) { () throws(RenderingError) in
                let current = try session.makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: label)
                let next = try session.makeTexture(width: width, height: height, pixelFormat: pixelFormat, label: label)
                return (current: current, next: next, seeds: try session.seedArguments(MTLSize(width: width, height: height, depth: 1), label: label))
            }
            let initialize = EffectLibrary.seed("field_reaction_diffusion_seed", arguments: field.seeds, textures: [field.current], buffers: [.value(seed), .value(fieldScale)])
            let simulate = EffectLibrary.pass("field_reaction_diffusion", textures: [field.next, field.current], buffers: [.value(try reactionUniforms(budget: budget))])
            try EffectLibrary.encode([initialize, simulate], into: &graph, label: label, retiring: field.seeds, preserving: [(field.next, field.current)])
            return field.next
        case .reactionDiffusion: throw .init(.unmet(.pixelFormat(pixelFormat)))
        case .themeBackdrop, .starfield, .depthFog, .noiseField, .lightning, .patternGrid, .sdfComposer, .jumpFloodOutline: throw .init(.unmet(.effectCase))
        }
    }

    private func reactionUniforms(budget: EffectBudget) throws(RenderingError) -> ReactionDiffusionUniforms {
        switch self {
        case .reactionDiffusion(_, let feedRate, let killRate, let diffusionA, let diffusionB, let opacity, _, _, _):
            ReactionDiffusionUniforms(
                feedRate: Float(min(max(feedRate, 0.01), 0.12)), killRate: Float(min(max(killRate, 0.03), 0.08)), diffusionA: Float(max(0, diffusionA)), diffusionB: Float(max(0, diffusionB)),
                deltaTime: budget.isPaused ? 0 : 0.85, tintShift: Float(min(max(opacity, 0), 1)))
        default: throw .init(.unmet(.effectCase))
        }
    }
}
