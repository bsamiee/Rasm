internal import Appearance
public import CoreGraphics
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum QuantizeEffect: InlineSurfaceEffect {
    public enum DitherMode: UInt32, Hashable, CaseIterable, Sendable {
        case bayer4x4 = 0
        case interleavedGradientNoise = 1
        case pcgWhiteNoise = 2
    }

    case dither(levels: CGFloat = 6, spread: CGFloat = 0.85, mode: DitherMode = .interleavedGradientNoise, seed: UInt32 = 1)
    case halftone(pitch: CGFloat = 8, angle: Angle = .degrees(22.5), paperColor: Color? = nil)
    case mosaic(blockSize: CGFloat = 10, bevel: CGFloat = 0.25)
    case asciiMosaic(cellSize: CGFloat = 10, foregroundTint: Color? = nil, tintOpacity: CGFloat = 0.35, background: Color? = nil)

    internal func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        switch self {
            case .dither(let levels, let spread, let mode, let seed):
                let uniforms = rasm_effect_uniforms.make(
                    params0: SIMD4(Float(max(2, levels)), Float(min(max(spread, 0), 2)), 0, 0),
                    mode: mode.rawValue,
                    seed: seed,
                )
                return .color(EffectShaderID.ditherQuantize.shader(uniforms))
            case .halftone(let pitch, let angle, let paperColor):
                let clampedPitch = max(3, pitch)
                let uniforms = rasm_effect_uniforms.make(
                    secondary: context.resolveColor(paperColor, fallback: \.canvas),
                    params0: SIMD4(Float(clampedPitch), Float(angle.radians), 0, 0),
                )
                return .layer(EffectShaderID.halftoneScreen.shader(uniforms), maxSampleOffset: CGSize(width: clampedPitch, height: clampedPitch))
            case .mosaic(let blockSize, let bevel):
                let clampedBlock = max(1, blockSize)
                let uniforms = rasm_effect_uniforms.make(params0: SIMD4(Float(clampedBlock), Float(min(max(bevel, 0), 1)), 0, 0))
                return .layer(EffectShaderID.mosaicPixelate.shader(uniforms), maxSampleOffset: CGSize(width: clampedBlock, height: clampedBlock))
            case .asciiMosaic(let cellSize, let foregroundTint, let tintOpacity, let background):
                let clampedCell = max(6, cellSize)
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(foregroundTint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)),
                    secondary: context.resolveColor(background, fallback: \.canvas),
                    params0: SIMD4(Float(clampedCell), 0, 0, 0),
                )
                return .layer(EffectShaderID.asciiGlyphMosaic.shader(uniforms), maxSampleOffset: CGSize(width: clampedCell, height: clampedCell))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == QuantizeEffect {
    public static func quantize(_ effect: QuantizeEffect) -> QuantizeEffect { effect }
}
