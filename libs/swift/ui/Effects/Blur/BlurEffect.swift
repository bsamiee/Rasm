internal import Algorithms
internal import Appearance
public import CoreGraphics
public import Errors
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum BlurEffect: InlineSurfaceEffect, ComputeEffect {
    public enum GaussianAxis: CaseIterable, Sendable {
        case horizontal, vertical, diagonal

        fileprivate var direction: SIMD2<Double> {
            switch self {
            case .horizontal: SIMD2(1, 0)
            case .vertical: SIMD2(0, 1)
            case .diagonal: SIMD2(repeating: 0.5.squareRoot())
            }
        }
    }

    public enum DirectionalMode: UInt32, CaseIterable, Sendable { case directional, zoom, spin }

    case dualKawase(radius: CGFloat = 12, applyKarisFilter: Bool = true, passes: Int = 2)
    case gaussian(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: GaussianAxis = .horizontal)
    case variableMask(
        maxRadius: CGFloat = 16, center: UnitPoint = .center, maskExtent: CGSize = CGSize(width: 0.38, height: 0.38), cornerRadius: CGFloat = 24, feather: CGFloat = 0.25, invertMask: Bool = false)
    case backdrop(radius: CGFloat = 20, saturation: CGFloat = 1.4, tint: Color? = nil, tintOpacity: CGFloat = 0)
    case directional(mode: DirectionalMode = .zoom, strength: CGFloat = 18, angle: Angle = .zero, center: UnitPoint = .center)
    case spectralRainbow(spread: CGFloat = 10, angle: Angle = .zero)

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .backdrop: true
        case .dualKawase, .gaussian, .variableMask, .directional, .spectralRainbow: false
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        return switch self {
        case .dualKawase(let radius, let applyKarisFilter, _):
            EffectShaderID.dualKawaseBlur.pass(SIMD4(max(0, radius) * scale, 0, 0, 0), flags: applyKarisFilter ? 0 : rasm_blur_flags.no_karis.rawValue) { SIMD2(repeating: $0.x * 0.9) }
        case .gaussian(let radius, let sigma, let axis):
            EffectShaderID.gaussianBlur.pass(SIMD4(max(0, radius) * scale, axis.direction.x, axis.direction.y, Self.deviation(sigma, radius: radius))) { $0.x * SIMD2($0.y, $0.z) }
        case .variableMask(let maxRadius, let center, let maskExtent, let cornerRadius, let feather, let invertMask):
            EffectShaderID.variableMaskBlur.pass(
                SIMD4(max(0, maxRadius) * scale, center.x, center.y, 0), SIMD4(maskExtent.width, maskExtent.height, max(0, cornerRadius), max(0.02, feather)), flags: invertMask ? 1 : 0
            ) { SIMD2(repeating: $0.x) }
        case .backdrop(let radius, let saturation, let tint, let tintOpacity):
            EffectShaderID.backdropBlur.pass(
                SIMD4(context.reduceTransparency ? 0 : max(0, radius) * scale, max(0, saturation), 0, 0),
                primary: context.resolveColor(tint, fallback: \.surface, opacity: tintOpacity.clamped(to: 0...1))
            ) { SIMD2(repeating: $0.x) }
        case .directional(let mode, let strength, let angle, let center):
            EffectShaderID.directionalRadialBlur.pass(SIMD4(max(0, strength) * scale, center.x, center.y, angle.radians), mode: mode.rawValue) { SIMD2(repeating: $0.x) }
        case .spectralRainbow(let spread, let angle): EffectShaderID.spectralRainbowBlur.pass(SIMD4(max(0, spread) * scale, angle.radians, 0, 0)) { SIMD2(repeating: $0.x) }
        }
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        try encode(source: source, destination: destination, session: nil, budget: budget, into: &graph)
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession?, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>)
    {
        switch self {
        case _ where source === destination || source.device !== destination.device || (session?.device ?? source.device) !== source.device:
            throw .init(subject: "Effects.BlurEffect", reason: .invalidPassUsage("Blur requires distinct textures and a session on one device"))
        case .dualKawase(let radius, let applyKarisFilter, let passes):
            let uniforms = rasm_blur_uniforms(
                direction: SIMD2(1, 0), radius: Float(max(0, radius)) * Float(budget.sampleScale), sigma: Float(max(1, radius * 0.45)), tap_count: UInt32(budget.maxBlurTaps),
                flags: applyKarisFilter ? [] : .no_karis)
            let levels: [any MTLTexture] =
                uniforms.radius > 0
                ? try (session ?? ComputeEffectSession(device: destination.device)).pyramidTextures(
                    width: destination.width, height: destination.height, pixelFormat: destination.pixelFormat, levels: passes) : []
            let path: [any MTLTexture] = [[source], levels, levels.dropLast().reversed(), [destination]].flatMap(\.self)
            let kernels = chain(["blur_karis_downsample"], chain(repeatElement("blur_kawase_downsample", count: max(0, levels.count - 1)), repeatElement("blur_kawase_upsample", count: levels.count)))
            try EffectLibrary.dispatchCompute(
                label: "Effects.DualKawaseBlur", uniforms: uniforms, steps: zip(kernels, path.adjacentPairs()).map { kernel, hop in (functionName: kernel, source: hop.0, destination: hop.1) }, into: &graph)
        case .gaussian(let radius, let sigma, let axis):
            let uniforms = rasm_blur_uniforms(
                direction: SIMD2<Float>(axis.direction), radius: Float(max(0, radius)) * Float(budget.sampleScale), sigma: Float(Self.deviation(sigma, radius: radius)),
                tap_count: UInt32(budget.maxBlurTaps), flags: [])
            try EffectLibrary.dispatchCompute(functionName: "blur_separable", label: "Effects.GaussianBlur", uniforms: uniforms, source: source, destination: destination, into: &graph)
        case .variableMask, .backdrop, .directional, .spectralRainbow: throw .init(subject: "Effects.BlurEffect", reason: .invalidPassUsage("Effect case has no compute path"))
        }
    }

    private static func deviation(_ sigma: CGFloat?, radius: CGFloat) -> CGFloat { max(0.1, sigma ?? max(radius * 0.42, 0.5)) }
}
