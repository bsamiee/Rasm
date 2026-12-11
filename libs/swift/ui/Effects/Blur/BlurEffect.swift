internal import Appearance
public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum BlurEffect: InlineSurfaceEffect, ComputeEffect {
    public enum GaussianAxis: Hashable, CaseIterable, Sendable {
        case horizontal
        case vertical
        case diagonal

        var direction: SIMD2<Float> {
            switch self {
                case .horizontal: SIMD2(1, 0)
                case .vertical: SIMD2(0, 1)
                case .diagonal: SIMD2(0.70710677, 0.70710677)
            }
        }
    }

    public enum DirectionalMode: UInt32, Hashable, CaseIterable, Sendable {
        case directional = 0
        case zoom = 1
        case spin = 2
    }

    case dualKawase(radius: CGFloat = 12, applyKarisFilter: Bool = true, passes: Int = 2)
    case gaussian(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: GaussianAxis = .horizontal)
    case variableMask(
        maxRadius: CGFloat = 16,
        center: UnitPoint = .center,
        maskExtent: CGSize = CGSize(width: 0.38, height: 0.38),
        cornerRadius: CGFloat = 24,
        feather: CGFloat = 0.25,
        invertMask: Bool = false,
    )
    case backdrop(radius: CGFloat = 20, saturation: CGFloat = 1.4, tint: Color? = nil, tintOpacity: CGFloat = 0)
    case directional(mode: DirectionalMode = .zoom, strength: CGFloat = 18, angle: Angle = .zero, center: UnitPoint = .center)
    case spectralRainbow(spread: CGFloat = 10, angle: Angle = .zero)

    public var degradesOnReduceTransparency: Bool {
        switch self {
            case .backdrop: true
            case .dualKawase, .gaussian, .variableMask, .directional, .spectralRainbow: false
        }
    }

    internal func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = Float(budget.sampleScale)
        return switch self {
            case .dualKawase(let radius, let applyKarisFilter, _):
                {
                    let effective = Float(max(0, radius)) * scale
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(effective, 0, 0, 0), flags: applyKarisFilter ? 0 : rasm_blur_flags.no_karis.rawValue)
                    let pad = CGFloat(effective) * 0.9
                    return .layer(EffectShaderID.dualKawaseBlur.shader(uniforms), maxSampleOffset: CGSize(width: pad, height: pad))
                }()
            case .gaussian(let radius, let sigma, let axis):
                {
                    let clampedRadius = max(0, radius)
                    let dir = axis.direction
                    let scaledRadius = Float(clampedRadius) * scale
                    let resolvedSigma = Float(sigma.map { max(0.1, $0) } ?? max(clampedRadius * 0.42, 0.5))
                    let uniforms = rasm_effect_uniforms.make(params0: SIMD4(scaledRadius, dir.x, dir.y, resolvedSigma))
                    let pad = CGSize(width: CGFloat(abs(dir.x) * scaledRadius), height: CGFloat(abs(dir.y) * scaledRadius))
                    return .layer(EffectShaderID.gaussianBlur.shader(uniforms), maxSampleOffset: pad)
                }()
            case .variableMask(let maxRadius, let center, let maskExtent, let cornerRadius, let feather, let invertMask):
                {
                    let effective = Float(max(0, maxRadius)) * scale
                    let uniforms = rasm_effect_uniforms.make(
                        params0: SIMD4(effective, Float(center.x), Float(center.y), 0),
                        params1: SIMD4(Float(maskExtent.width), Float(maskExtent.height), Float(max(0, cornerRadius)), Float(max(0.02, feather))),
                        flags: invertMask ? 1 : 0,
                    )
                    return .layer(EffectShaderID.variableMaskBlur.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(effective), height: CGFloat(effective)))
                }()
            case .backdrop(let radius, let saturation, let tint, let tintOpacity):
                {
                    let effective = context.reduceTransparency ? 0 : Float(max(0, radius)) * scale
                    let rgba = context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1))
                    let uniforms = rasm_effect_uniforms.make(primary: rgba, params0: SIMD4(effective, Float(max(0, saturation)), 0, 0))
                    return .layer(EffectShaderID.backdropBlur.shader(uniforms), maxSampleOffset: CGSize(width: CGFloat(effective), height: CGFloat(effective)))
                }()
            case .directional(let mode, let strength, let angle, let center):
                EffectShaderID.directionalRadialBlur.scaledPass(
                    scale: max(0, strength),
                    budget: budget,
                    p1: center.x,
                    p2: center.y,
                    p3: angle.radians,
                    mode: mode.rawValue,
                )
            case .spectralRainbow(let spread, let angle):
                EffectShaderID.spectralRainbowBlur.scaledPass(scale: max(0, spread), budget: budget, p1: angle.radians)
        }
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context _: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        try encode(source: source, destination: destination, session: nil, budget: budget, into: &graph)
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        session: ComputeEffectSession?,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        guard source !== destination, source.device === destination.device else {
            throw MetalPipelineError(subject: "Effects.BlurEffect", reason: .invalidPassUsage("Blur requires distinct textures from the same device"))
        }
        switch self {
            case .dualKawase(let radius, let applyKarisFilter, let passes):
                let clampedRadius = max(0, radius)
                let uniforms = rasm_blur_uniforms(
                    direction: SIMD2(1, 0),
                    radius: Float(clampedRadius) * Float(budget.sampleScale),
                    sigma: Float(max(1, clampedRadius * 0.45)),
                    tap_count: UInt32(max(1, budget.maxBlurTaps)),
                    flags: applyKarisFilter ? [] : .no_karis,
                )
                let resolvedSession = session ?? ComputeEffectSession(device: destination.device)
                guard resolvedSession.device === destination.device else {
                    throw MetalPipelineError(subject: "Effects.DualKawaseBlur", reason: .invalidPassUsage("Session and destination must belong to the same device"))
                }
                let levels: [any MTLTexture] =
                    uniforms.radius > 0
                    ? try resolvedSession.pyramidTextures(
                        width: destination.width,
                        height: destination.height,
                        pixelFormat: destination.pixelFormat,
                        levels: passes,
                    ) : []
                let downsampleSources: [any MTLTexture] = [source] + levels
                let upsampleSources: [any MTLTexture] = levels.reversed()
                let upsampleTargets: [any MTLTexture] = ([destination] + levels.dropLast()).reversed()
                let downsample = zip(downsampleSources, levels).enumerated()
                let upsample = zip(upsampleSources, upsampleTargets).enumerated()
                if levels.isEmpty {
                    try EffectLibrary.dispatchCompute(
                        functionName: "blur_karis_downsample",
                        label: "Effects.DualKawaseBlur",
                        uniforms: uniforms,
                        source: source,
                        destination: destination,
                        into: &graph,
                    )
                }
                for (index, pair) in downsample {
                    try EffectLibrary.dispatchCompute(
                        functionName: index == 0 ? "blur_karis_downsample" : "blur_kawase_downsample",
                        label: "Effects.DualKawaseDown.\(index)",
                        uniforms: uniforms,
                        source: pair.0,
                        destination: pair.1,
                        into: &graph,
                    )
                }
                for (index, pair) in upsample {
                    try EffectLibrary.dispatchCompute(
                        functionName: "blur_kawase_upsample",
                        label: "Effects.DualKawaseUp.\(index)",
                        uniforms: uniforms,
                        source: pair.0,
                        destination: pair.1,
                        into: &graph,
                    )
                }
            case .gaussian(let radius, let sigma, let axis):
                let clampedRadius = max(0, radius)
                let uniforms = rasm_blur_uniforms(
                    direction: axis.direction,
                    radius: Float(clampedRadius) * Float(budget.sampleScale),
                    sigma: Float(sigma.map { max(0.1, $0) } ?? max(clampedRadius * 0.42, 0.5)),
                    tap_count: UInt32(max(1, budget.maxBlurTaps)),
                    flags: [],
                )
                try EffectLibrary.dispatchCompute(
                    functionName: "blur_separable",
                    label: "Effects.GaussianBlur",
                    uniforms: uniforms,
                    source: source,
                    destination: destination,
                    into: &graph,
                )
            case .variableMask, .backdrop, .directional, .spectralRainbow:
                throw MetalPipelineError(subject: "Effects.BlurEffect", reason: .invalidPassUsage("Effect case has no compute path"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == BlurEffect {
    public static func blur(_ effect: BlurEffect) -> BlurEffect { effect }
}
