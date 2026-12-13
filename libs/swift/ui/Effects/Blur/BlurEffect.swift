public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public enum BlurEffect: InlineSurfaceEffect, ComputeEffect {
    public enum GaussianAxis: CaseIterable, Sendable {
        case both
        case horizontal
        case vertical
        case diagonal

        internal var direction: SIMD2<Double> {
            switch self {
            case .both: .zero
            case .horizontal: SIMD2(1, 0)
            case .vertical: SIMD2(0, 1)
            case .diagonal: SIMD2(repeating: 0.5.squareRoot())
            }
        }

        internal var spatialOrder: [Self] { self == .both ? [.horizontal, .vertical] : [self] }
    }

    public enum DirectionalMode: UInt32, CaseIterable, Sendable {
        case directional
        case zoom
        case spin
    }

    public enum SourceEdge: UInt8, Sendable {
        case transparent
        case clamp
        case normalize
    }

    case dualKawase(radius: CGFloat = 12, applyKarisFilter: Bool = true, passes: Int = 2, edge: SourceEdge = .transparent)
    case gaussian(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: GaussianAxis = .both, edge: SourceEdge = .transparent)
    case variableMask(
        maxRadius: CGFloat = 16, center: UnitPoint = .center, maskExtent: CGSize = CGSize(width: 0.38, height: 0.38), cornerRadius: CGFloat = 24, feather: CGFloat = 0.25, invertMask: Bool = false)
    case variableRadius(maxRadius: CGFloat, field: CoverageField = CoverageField(), edge: SourceEdge = .normalize)
    case backdrop(radius: CGFloat = 20, saturation: CGFloat = 1.4, tint: Color? = nil, tintOpacity: CGFloat = 0)
    case directional(mode: DirectionalMode = .zoom, strength: CGFloat = 18, angle: Angle = .zero, center: UnitPoint = .center)
    case spectralRainbow(spread: CGFloat = 10, angle: Angle = .zero)

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .backdrop: true
        case .dualKawase, .gaussian, .variableMask, .variableRadius, .directional, .spectralRainbow: false
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .backdrop(_, _, let tint?, _): [tint]
        default: []
        }
    }

    public struct Spatial: SurfaceEffect {
        fileprivate let filter: BlurEffect

        public var degradesOnReduceTransparency: Bool { filter.degradesOnReduceTransparency }

        public var authoredColors: Set<Color> { filter.authoredColors }

        public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { filter.spatialPasses(context: context, budget: budget) }
    }

    public var spatial: Spatial { Spatial(filter: self) }

    private func spatialPasses(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        switch self {
        case .gaussian(let radius, let sigma, let axis, let edge):
            return axis.spatialOrder.map { axis in .inline { _ in Self.gaussianPass(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget) } }
        case .dualKawase(let radius, let karis, let passes, let edge):
            let count = Self.kawasePassCount(passes, budget: budget)
            let variance = (0..<count).reduce(0.0) { sum, index in sum + exp2(2 * Double(index - count + 1)) }
            return (0..<count).map { index in
                let reach = max(0, radius) * exp2(Double(index - count + 1)) / variance.squareRoot()
                return .inline { _ in Self.kawasePass(radius: reach, passes: 1, karis: karis && index == 0, edge: edge, budget: budget) }
            }
        default: return [.inline { size in inlinePass(in: size, context: context, budget: budget) }]
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        return switch self {
        case .dualKawase(let radius, let karis, let passes, let edge): Self.kawasePass(radius: radius, passes: Self.kawasePassCount(passes, budget: budget), karis: karis, edge: edge, budget: budget)
        case .gaussian(let radius, let sigma, let axis, let edge): Self.gaussianPass(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget)
        case .variableMask(let maxRadius, let center, let maskExtent, let cornerRadius, let feather, let invertMask):
            EffectShaderID.variableMaskBlur.pass(
                SIMD4(max(0, maxRadius) * scale, center.x, center.y, Double(budget.maxBlurTaps)), SIMD4(maskExtent.width, maskExtent.height, max(0, cornerRadius), max(0.02, feather)),
                flags: invertMask ? 1 : 0
            ) { parameters in SIMD2(repeating: parameters.x) }
        case .variableRadius(let maxRadius, let field, let edge): Self.fieldPass(radius: maxRadius * scale, field: field, edge: edge, taps: budget.maxBlurTaps)
        case .backdrop(let radius, let saturation, let tint, let tintOpacity):
            EffectShaderID.backdropBlur.pass(
                SIMD4(context.reduceTransparency ? 0 : max(0, radius) * scale, simd_clamp(saturation, 0, 2), Double(budget.maxBlurTaps + 2), 0),
                primary: context.resolveColor(tint, fallback: \.surface, opacity: simd_clamp(tintOpacity, 0, 1))
            ) { parameters in SIMD2(repeating: parameters.x) }
        case .directional(let mode, let strength, let angle, let center):
            EffectShaderID.directionalRadialBlur.pass(SIMD4(max(0, strength) * scale, center.x, center.y, angle.radians), SIMD4(Double(budget.maxBlurTaps + 1), 0, 0, 0), mode: mode.rawValue) {
                parameters in SIMD2(repeating: parameters.x)
            }
        case .spectralRainbow(let spread, let angle): EffectShaderID.spectralRainbowBlur.pass(SIMD4(max(0, spread) * scale, angle.radians, 0, 0)) { parameters in SIMD2(repeating: parameters.x) }
        }
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError) {
        try encode(source: source, destination: destination, session: nil, budget: budget, into: &graph, context: context)
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession?, budget: EffectBudget, into graph: inout PassGraph, context: EffectContext = .idle,
        sourceColorSpace: PixelColorSpace? = nil, radiusField: CoverageField.Raster? = nil, applicationMask: CoverageField.Raster? = nil, sourcePixelExtent: CGRect? = nil
    ) throws(RenderingError) {
        try encodeSurface(
            source: source, crop: sourcePixelExtent, availableLevel: 0, colorSpace: sourceColorSpace ?? context.destination, destination: destination, session: session, context: context,
            budget: budget, radiusField: radiusField, applicationMask: applicationMask, into: &graph)
    }

    private static func gaussianPass(radius: CGFloat, sigma: CGFloat?, axis: GaussianAxis, edge: SourceEdge, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        let direction = axis.direction
        return EffectShaderID.gaussianBlur.pass(
            SIMD4(max(0, radius) * scale, direction.x, direction.y, deviation(sigma, radius: radius) * scale), SIMD4(Double(budget.maxBlurTaps), Double(edge.rawValue), 0, 0)
        ) { parameters in parameters.x * (axis == .both ? .one : direction) }
    }

    private static func kawasePass(radius: CGFloat, passes: Int, karis: Bool, edge: SourceEdge, budget: EffectBudget) -> InlinePass {
        EffectShaderID.dualKawaseBlur.pass(SIMD4(max(0, radius) * budget.sampleScale, Double(passes), Double(edge.rawValue), 0), flags: karis ? 0 : BlurFlags.noKaris.rawValue) { parameters in
            SIMD2(repeating: parameters.x)
        }
    }

    private static func fieldPass(radius: CGFloat, field: CoverageField, edge: SourceEdge, taps: Int) -> InlinePass {
        let quantized = Float(radius)
        let radius = quantized.isFinite ? max(quantized, 0) : 0
        let binding = field.binding
        let function = binding.image == nil ? "field_radius_blur" : "image_radius_blur"
        let shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: function),
            arguments: [.boundingRect, .float4(radius, Float(taps), Float(edge.rawValue), 0)] + binding.arguments + VisualShaderParameters.destinationColorArguments
                + (binding.image.map { [$0] } ?? []))
        return .layer(shader, maxSampleOffset: CGSize(width: CGFloat(radius), height: CGFloat(radius)))
    }

    internal static func deviation(_ sigma: CGFloat?, radius: CGFloat) -> CGFloat { max(0.1, sigma ?? max(radius * 0.42, 0.5)) }

    internal static func kawasePassCount(_ passes: Int, budget: EffectBudget) -> Int { min(max(1, passes), max(1, budget.maxBlurTaps / 2)) }
}
