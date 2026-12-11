internal import Appearance
public import MetalPipeline
public import CoreGraphics
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum CompositeEffect: InlineSurfaceEffect {
    public enum ThresholdMode: UInt32, Hashable, CaseIterable, Sendable {
        case threshold = 0
        case edgeContour = 1
    }

    case blend(color: Color? = nil, opacity: CGFloat = 0.5, mode: ShaderBlendMode = .normal, seed: UInt32 = 1)
    case falseColorThermal(mixAmount: CGFloat = 1.0)
    case chromaKey(keyColor: Color? = nil, tolerance: CGFloat = 0.22, softness: CGFloat = 0.12)
    case vignette(strength: CGFloat = 0.45, roundness: CGFloat = 1.0)
    case threshold(mode: ThresholdMode = .threshold, threshold: CGFloat = 0.5, softness: CGFloat = 0.05, foreground: Color? = nil, background: Color? = nil)

    internal func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        switch self {
            case .blend(let color, let opacity, let mode, let seed):
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(color, fallback: \.accent, opacity: min(max(opacity, 0), 1)),
                    mode: UInt32(mode.rawValue),
                    seed: seed,
                )
                return .color(EffectShaderID.w3cCompositeBlend.shader(uniforms))
            case .falseColorThermal(let mixAmount):
                let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(min(max(mixAmount, 0), 1)), 0, 0, 0))
                return .color(EffectShaderID.falseColorThermal.shader(uniforms))
            case .chromaKey(let keyColor, let tolerance, let softness):
                let uniforms = rasm_effect_uniforms.make(
                    primary: keyColor.map(context.resolveRGBA) ?? SIMD4(0, 1, 0, 1),
                    params0: SIMD4(Float(max(0.02, tolerance)), Float(max(0.02, softness)), 0, 0),
                )
                return .color(EffectShaderID.chromaKeyMatte.shader(uniforms))
            case .vignette(let strength, let roundness):
                let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(min(max(strength, 0), 1)), Float(min(max(roundness, 0.25), 2)), 0, 0))
                return .color(EffectShaderID.lensVignette.shader(uniforms))
            case .threshold(let mode, let threshold, let softness, let foreground, let background):
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(foreground, fallback: \.primaryInk),
                    secondary: context.resolveColor(background, fallback: \.canvas),
                    params0: SIMD4(Float(min(max(threshold, 0.01), 0.99)), Float(max(0.01, softness)), 0, 0),
                    mode: mode.rawValue,
                )
                let pad: CGSize = mode == .edgeContour ? CGSize(width: 1, height: 1) : .zero
                return EffectShaderID.thresholdEdgeMatte.inlinePass(EffectShaderID.thresholdEdgeMatte.shader(uniforms), maxSampleOffset: pad)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == CompositeEffect {
    public static func composite(_ effect: CompositeEffect) -> CompositeEffect { effect }
}
