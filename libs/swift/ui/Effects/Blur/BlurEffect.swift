internal import simd
internal import Algorithms
internal import Interface
public import CoreGraphics
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum BlurEffect: InlineSurfaceEffect, ComputeEffect {
    public enum GaussianAxis: CaseIterable, Sendable {
        case both, horizontal, vertical, diagonal

        fileprivate var direction: SIMD2<Double> {
            switch self {
            case .both: .zero
            case .horizontal: SIMD2(1, 0)
            case .vertical: SIMD2(0, 1)
            case .diagonal: SIMD2(repeating: 0.5.squareRoot())
            }
        }
    }

    public enum DirectionalMode: UInt32, CaseIterable, Sendable { case directional, zoom, spin }
    public enum SourceEdge: UInt8, Sendable { case transparent, clamp, normalize }

    case dualKawase(radius: CGFloat = 12, applyKarisFilter: Bool = true, passes: Int = 2)
    case gaussian(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: GaussianAxis = .both)
    case variableMask(
        maxRadius: CGFloat = 16, center: UnitPoint = .center, maskExtent: CGSize = CGSize(width: 0.38, height: 0.38), cornerRadius: CGFloat = 24, feather: CGFloat = 0.25, invertMask: Bool = false)
    case variableRadius(maxRadius: CGFloat, field: CoverageField, edge: SourceEdge = .normalize)
    case backdrop(radius: CGFloat = 20, saturation: CGFloat = 1.4, tint: Color? = nil, tintOpacity: CGFloat = 0)
    case directional(mode: DirectionalMode = .zoom, strength: CGFloat = 18, angle: Angle = .zero, center: UnitPoint = .center)
    case spectralRainbow(spread: CGFloat = 10, angle: Angle = .zero)

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .backdrop: true
        case .dualKawase, .gaussian, .variableMask, .variableRadius, .directional, .spectralRainbow: false
        }
    }

    public struct Spatial: SurfaceEffect {
        fileprivate let filter: BlurEffect

        public var degradesOnReduceTransparency: Bool { filter.degradesOnReduceTransparency }

        public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { filter.spatialPasses(context: context, budget: budget) }
    }

    public var spatial: Spatial { Spatial(filter: self) }

    private func spatialPasses(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        switch self {
        case .gaussian(let radius, let sigma, .both):
            return [GaussianAxis.horizontal, .vertical].map { axis in .inline { _ in Self.gaussianPass(radius: radius, sigma: sigma, axis: axis, budget: budget) } }
        case .dualKawase(let radius, let karis, let passes):
            let count = max(1, min(passes, max(1, budget.maxBlurTaps / 2)))
            let variance = (0..<count).reduce(0.0) { sum, index in sum + exp2(2 * Double(index - count + 1)) }
            return (0..<count).map { index in
                let reach = max(0, radius) * exp2(Double(index - count + 1)) / variance.squareRoot()
                return .inline { _ in Self.kawasePass(radius: reach, karis: karis && index == 0, budget: budget) }
            }
        default: return [.inline { size in inlinePass(in: size, context: context, budget: budget) }]
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        return switch self {
        case .dualKawase(let radius, let applyKarisFilter, let passes):
            EffectShaderID.dualKawaseBlur.pass(SIMD4(max(0, radius) * scale, Double(max(1, min(passes, budget.maxBlurTaps / 2))), 0, 0), flags: applyKarisFilter ? 0 : BlurFlags.noKaris.rawValue) {
                parameters in SIMD2(repeating: parameters.x)
            }
        case .gaussian(let radius, let sigma, let axis): Self.gaussianPass(radius: radius, sigma: sigma, axis: axis, budget: budget)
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

    public func encode(source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        try encode(source: source, destination: destination, session: nil, budget: budget, into: &graph)
    }

    public func encode(source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession?, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>)
    {
        switch self {
        case _ where source === destination || source.device !== destination.device || (session?.device ?? source.device) !== source.device:
            throw .init(subject: "Effects.BlurEffect", reason: .invalidPassUsage("Blur requires distinct textures and a session on one device"))
        case .dualKawase(let radius, let applyKarisFilter, let passes) where radius > 0 && budget.sampleScale > 0:
            let session = session ?? ComputeEffectSession(device: destination.device)
            let maximumLevels = max(1, Int.bitWidth - max(destination.width, destination.height).leadingZeroBitCount - 1)
            let levels = min(max(1, passes), max(1, budget.maxBlurTaps / 2), maximumLevels)
            let pyramid = try session.pyramid(
                of: Self.self, width: max(1, destination.width / 2), height: max(1, destination.height / 2), pixelFormat: destination.pixelFormat, levels: levels, in: &graph)
            let accumulatedReach = (1 << pyramid.levels.count) - 1
            let offsets = Float(radius * budget.sampleScale) / Float(accumulatedReach)
            let flags: BlurFlags = applyKarisFilter ? [] : .noKaris
            let uniforms = BlurUniforms(direction: .zero, radius: offsets, sigma: 0, tapCount: 0, flags: flags)
            let path = [source] + pyramid.levels + Array(pyramid.levels.dropLast().reversed()) + [destination]
            let kernels =
                ["blur_karis_downsample"] + Array(repeating: "blur_kawase_downsample", count: pyramid.levels.count - 1) + Array(repeating: "blur_kawase_upsample", count: pyramid.levels.count)
            try EffectLibrary.dispatchCompute(
                label: "Effects.DualKawaseBlur", uniforms: uniforms, steps: zip(kernels, path.adjacentPairs()).map { kernel, pair in (kernel, pair.0, pair.1) }, into: &graph)
        case .dualKawase:
            let uniforms = BlurUniforms(direction: .zero, radius: 0, sigma: 1, tapCount: 0, flags: [])
            try EffectLibrary.dispatchCompute(label: "Effects.DualKawaseBlur", uniforms: uniforms, steps: [("blur_separable", source, destination)], into: &graph)
        case .gaussian(let radius, let sigma, let axis):
            let session = session ?? ComputeEffectSession(device: destination.device)
            let effectiveRadius = Float(max(0, radius) * budget.sampleScale)
            let steps: [(GaussianAxis, any MTLTexture, any MTLTexture)]
            switch (axis, effectiveRadius > 0) {
            case (.both, true):
                let scratch = try session.makeTexture(width: destination.width, height: destination.height, pixelFormat: destination.pixelFormat, label: "Effects.GaussianBlur.Intermediate")
                steps = [(.horizontal, source, scratch), (.vertical, scratch, destination)]
            default: steps = [(axis, source, destination)]
            }
            _ = try steps.map { axis, input, output throws(DomainError<MetalPipelineReason>) in
                let uniforms = BlurUniforms(
                    direction: SIMD2<Float>(axis.direction), radius: effectiveRadius, sigma: Float(Self.deviation(sigma, radius: radius) * budget.sampleScale), tapCount: UInt32(budget.maxBlurTaps),
                    flags: [])
                try EffectLibrary.dispatchCompute(label: "Effects.GaussianBlur", uniforms: uniforms, steps: [("blur_separable", input, output)], into: &graph)
            }
        case .variableMask, .variableRadius, .backdrop, .directional, .spectralRainbow: throw .init(subject: "Effects.BlurEffect", reason: .invalidPassUsage("Effect case has no compute path"))
        }
    }

    private static func gaussianPass(radius: CGFloat, sigma: CGFloat?, axis: GaussianAxis, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        let direction = axis.direction
        return EffectShaderID.gaussianBlur.pass(SIMD4(max(0, radius) * scale, direction.x, direction.y, deviation(sigma, radius: radius) * scale), SIMD4(Double(budget.maxBlurTaps), 0, 0, 0)) {
            parameters in parameters.x * (axis == .both ? .one : direction)
        }
    }

    private static func kawasePass(radius: CGFloat, karis: Bool, budget: EffectBudget) -> InlinePass {
        EffectShaderID.dualKawaseBlur.pass(SIMD4(radius * budget.sampleScale, 1, 0, 0), flags: karis ? 0 : BlurFlags.noKaris.rawValue) { parameters in SIMD2(repeating: parameters.x) }
    }

    private static func fieldPass(radius: CGFloat, field: CoverageField, edge: SourceEdge, taps: Int) -> InlinePass {
        let quantized = Float(radius)
        let radius = quantized.isFinite ? max(quantized, 0) : 0
        let binding = field.binding
        let function = binding.image == nil ? "field_radius_blur" : "image_radius_blur"
        let shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: function),
            arguments: [.boundingRect, .float4(radius, Float(taps), Float(edge.rawValue), 0)] + binding.arguments + (binding.image.map { [$0] } ?? []))
        return .layer(shader, maxSampleOffset: CGSize(width: CGFloat(radius), height: CGFloat(radius)))
    }

    private static func deviation(_ sigma: CGFloat?, radius: CGFloat) -> CGFloat { max(0.1, sigma ?? max(radius * 0.42, 0.5)) }
}
