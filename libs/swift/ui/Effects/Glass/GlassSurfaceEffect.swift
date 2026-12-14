internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum GlassFunction: String, EffectFunction {
    case clear = "clear_glass"
    case lens = "liquid_lens"
    case bevel = "glass_bevel"
    case relief = "glass_relief"
    case fluted = "fluted_glass"

    var usage: Shader.UsageType { .layerEffect }
    var kernelReadsImage: Bool { self == .clear }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum GlassEffect: DrawnEffect {
    public enum Material: UInt32, CaseIterable, Sendable {
        case bk7
        case crown
        case flint
        case diamond
        case water

        fileprivate var code: GlassMaterial {
            switch self {
            case .bk7: .bk7
            case .crown: .crown
            case .flint: .flint
            case .diamond: .diamond
            case .water: .water
            }
        }
    }

    case clearGlass(
        cornerRadii: SIMD4<Float>? = nil, continuousCorners: Bool = true, tint: Color? = nil, tintOpacity: CGFloat = 0.08, rimColor: Color? = nil, rimOpacity: CGFloat = 0.32, feather: CGFloat = 1.5,
        bend: CGFloat = 0.12, dispersion: CGFloat = 2.5, frost: CGFloat = 0.8, rimWidth: CGFloat = 1.25, refractiveIndex: CGFloat? = nil, specularStrength: CGFloat = 0.24, material: Material = .bk7)
    case liquidLens(
        cornerRadius: CGFloat? = nil, thickness: CGFloat = 14, refractiveIndex: CGFloat? = nil, dispersion: CGFloat = 1.2, fresnelStrength: CGFloat = 0.65, bandAngle: Angle = .degrees(35),
        bandWidth: CGFloat = 0.22, tint: Color? = nil, tintOpacity: CGFloat = 0.06, rimColor: Color? = nil, rimOpacity: CGFloat = 0.45, continuousCorners: Bool = true, material: Material = .bk7)
    case enclosureBevel(
        cornerRadius: CGFloat = 18, bevelWidth: CGFloat = 2.5, keyStrength: CGFloat = 0.8, fillStrength: CGFloat = 0.35, tint: Color? = nil, tintOpacity: CGFloat = 0.06, highlightColor: Color? = nil)
    case reliefSurface(depth: CGFloat = 4, smoothness: CGFloat = 1.5, lightAngle: Angle = .degrees(-45), highlightColor: Color? = nil, highlightOpacity: CGFloat = 0.4)

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .clearGlass(_, _, let tint, _, let rim, _, _, _, _, _, _, _, _, _), .liquidLens(_, _, _, _, _, _, _, let tint, _, let rim, _, _, _): [tint, rim]
            case .enclosureBevel(_, _, _, _, let tint, _, let highlight): [tint, highlight]
            case .reliefSurface(_, _, _, let highlight, _): [highlight]
            }
        return Set(colors.compactMap(\.self))
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .clearGlass, .liquidLens: true
        case .enclosureBevel, .reliefSurface: false
        }
    }

    public var drivers: EffectDriver {
        switch self {
        case .liquidLens: .hover
        case .clearGlass, .enclosureBevel, .reliefSurface: []
        }
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        switch self {
        case .clearGlass(
            let radii, let continuous, let tint, let tintOpacity, let rimColor, let rimOpacity, let feather, let bend, let dispersion, let frost, let rimWidth, let index, let specular, let material):
            let record = ClearGlassRecord(
                radii: radii ?? SIMD4(repeating: context.theme.cornerRadius), material: material.code, continuous: continuous ? 1 : 0, feather: Float(max(0.5, feather)), bend: Float(bend) * scale,
                dispersion: Float(dispersion) * scale, frost: context.reduceTransparency ? 0 : Float(max(0, frost)) * scale, rim: Float(max(0, rimWidth)), index: Self.indexOverride(index),
                specular: Float(max(0, specular)))
            let frostReach = record.frost > 0 ? 0.5 + 0.75 * record.frost : 0
            let pad = CGFloat(abs(record.bend) * Float(max(size.width, size.height)) * 0.5 + abs(record.dispersion) + frostReach)
            return EffectDraw(GlassFunction.clear, record, colors: Self.colors(tint: tint, tintOpacity, rim: rimColor, rimOpacity, in: context), reach: CGSize(width: pad, height: pad))
        case .liquidLens(
            let cornerRadius, let thickness, let index, let dispersion, let fresnel, let bandAngle, let bandWidth, let tint, let tintOpacity, let rimColor, let rimOpacity, let continuous, let material
        ):
            let interaction = context.interaction
            let center = interaction.isActive ? SIMD2(Float(interaction.normalizedLocation.x), Float(interaction.normalizedLocation.y)) : SIMD2(repeating: 0.5)
            let record = LiquidLensRecord(
                center: center, band: SIMD2(Float(bandAngle.radians), Float(max(0.02, bandWidth))), material: material.code, continuous: continuous ? 1 : 0,
                radius: max(0, cornerRadius.map(Float.init) ?? context.theme.cornerRadius), thickness: thickness.isFinite ? Float(max(0, thickness)) * scale : 0, index: Self.indexOverride(index),
                dispersion: Float(max(0, dispersion)) * scale, fresnel: Float(max(0, fresnel)))
            let reach = CGFloat(record.thickness)
            return EffectDraw(
                GlassFunction.lens, record, colors: Self.colors(tint: tint, tintOpacity, rim: rimColor, rimOpacity, in: context),
                reach: CGSize(width: min(reach, max(0, size.width)), height: min(reach, max(0, size.height))))
        case .enclosureBevel(let cornerRadius, let bevelWidth, let keyStrength, let fillStrength, let tint, let tintOpacity, let highlight):
            let record = GlassBevelRecord(
                strength: SIMD2(Float(min(max(0, keyStrength), 2)), Float(min(max(0, fillStrength), 2)) * 0.45), radius: Float(max(0, cornerRadius)), width: Float(max(1.5, bevelWidth)))
            let colors = [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(highlight, fallback: \.primaryInk)]
            return EffectDraw(GlassFunction.bevel, record, colors: colors, reach: CGSize(width: 2, height: 2))
        case .reliefSurface(let depth, let smoothness, let lightAngle, let highlight, let opacity):
            let record = GlassReliefRecord(depth: Float(min(max(depth, 0), 12)) * scale, smoothness: Float(min(max(smoothness, 0.5), 4)), bearing: Float(lightAngle.radians))
            let pad = CGFloat(record.depth + record.smoothness)
            return EffectDraw(GlassFunction.relief, record, colors: [context.resolveColor(highlight, fallback: \.primaryInk, opacity: min(max(opacity, 0), 1))], reach: CGSize(width: pad, height: pad))
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let backdrop: (any MTLTexture)? =
            switch self {
            case .clearGlass(_, _, _, _, _, _, _, _, _, let frost, _, _, _, _):
                try frosted(source, radius: context.reduceTransparency ? 0 : max(0, frost) * budget.sampleScale / context.pixelLength, session: session, into: &graph)
            case .liquidLens, .enclosureBevel, .reliefSurface: nil
            }
        try encode(source: source, image: backdrop, destination: destination, context: context, budget: budget, into: &graph)
    }

    private func frosted(_ source: any MTLTexture, radius: CGFloat, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let available = Int.bitWidth - max(source.width, source.height).leadingZeroBitCount
        let count = 1 + Int(min(CGFloat(available - 1), ceil(log2(max(radius, 1)))))
        switch count {
        case ...1: return source
        default:
            let (pyramid, views) = try session.pyramid(of: Self.self, width: source.width, height: source.height, pixelFormat: source.pixelFormat, levels: count, in: &graph)
            let stage = BlurStageRecord(radius: 1, karis: 0)
            let reductions = views.adjacentPairs().map { input, output in EffectLibrary.pass("blur_kawase_downsample", textures: [output, input], buffers: [.value(stage)]) }
            try EffectLibrary.encode([Pass.copy(from: source, to: views[0])] + reductions, into: &graph, label: "Effects.GlassFrost")
            return pyramid
        }
    }

    private static func colors(tint: Color?, _ tintOpacity: CGFloat, rim: Color?, _ rimOpacity: CGFloat, in context: EffectContext) -> [SIMD4<Float>] {
        [context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(rim, fallback: \.border, opacity: min(max(rimOpacity, 0), 1))]
    }

    private static func indexOverride(_ value: CGFloat?) -> Float { value.map(Float.init).flatMap { $0.isFinite ? max(1, $0) : nil } ?? 0 }
}
