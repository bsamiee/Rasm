public import CoreGraphics
internal import Interface
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public enum MediaEffect: InlineSurfaceEffect {
    public enum DitherMode: UInt32, CaseIterable, Sendable {
        case bayer4x4
        case interleavedGradientNoise
        case pcgWhiteNoise
    }

    case grain(amount: CGFloat = 0.18, grainSize: CGFloat = 1.5, chromatic: CGFloat = 0.25, seed: UInt32 = 1, animated: Bool = true)
    case damage(gateWeave: CGFloat = 1.5, flicker: CGFloat = 0.1, scratches: CGFloat = 0.3, seed: UInt32 = 7)
    case crtRaster(curvature: CGFloat = 0.14, scanlineStrength: CGFloat = 0.35, maskStrength: CGFloat = 0.45, scanlineCount: CGFloat = 240)
    case vhsStatic(tracking: CGFloat = 1, chromaBleed: CGFloat = 5, snowAmount: CGFloat = 0.35, seed: UInt32 = 3)
    case blockGlitch(blockSize: CGFloat = 20, displacement: CGFloat = 18, density: CGFloat = 0.16, seed: UInt32 = 13)
    case jpegDegrade(quality: CGFloat = 0.25)
    case dither(levels: CGFloat = 6, spread: CGFloat = 0.85, mode: DitherMode = .interleavedGradientNoise, seed: UInt32 = 1)
    case halftone(pitch: CGFloat = 8, angle: Angle = .degrees(22.5), paperColor: Color? = nil)
    case mosaic(blockSize: CGFloat = 10, bevel: CGFloat = 0.25)
    case asciiMosaic(cellSize: CGFloat = 10, foregroundTint: Color? = nil, tintOpacity: CGFloat = 0.35, background: Color? = nil)

    public var drivers: EffectDriver {
        switch self {
        case .grain(_, _, _, _, let animated): animated ? .clock : []
        case .damage, .vhsStatic, .blockGlitch: .clock
        case .crtRaster, .jpegDegrade, .dither, .halftone, .mosaic, .asciiMosaic: []
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let scale = budget.sampleScale
        return switch self {
        case .grain(let amount, let grainSize, let chromatic, let seed, let animated):
            EffectShaderID.photographicFilmGrain.pass(SIMD4(simd_clamp(amount, 0, 0.5), max(1, grainSize), simd_clamp(chromatic, 0, 1), 0), seed: seed, time: animated ? context.time : 0)
        case .damage(let gateWeave, let flicker, let scratches, let seed):
            EffectShaderID.filmDamageFlicker.pass(
                SIMD4(max(0, gateWeave) * scale, simd_clamp(flicker, 0, 0.5), simd_clamp(scratches, 0, 1), 0), seed: seed, time: context.time,
                reach: { parameters in SIMD2(parameters.x, parameters.x / 2) })
        case .crtRaster(let curvature, let scanlineStrength, let maskStrength, let scanlineCount):
            EffectShaderID.crtRasterPhosphor.pass(
                SIMD4(simd_clamp(curvature, 0, 0.5), simd_clamp(scanlineStrength, 0, 1), simd_clamp(maskStrength, 0, 1), max(60, scanlineCount)),
                reach: { parameters in SIMD2(size.width, size.height) * parameters.x })
        case .vhsStatic(let tracking, let chromaBleed, let snowAmount, let seed):
            EffectShaderID.analogVHSStatic.pass(
                SIMD4(max(0, tracking), simd_clamp(chromaBleed, 0, 16) * scale, simd_clamp(snowAmount, 0, 1), 0), seed: seed, time: context.time,
                reach: { parameters in SIMD2(parameters.x * 21 + 0.4 + parameters.y, 0) })
        case .blockGlitch(let blockSize, let displacement, let density, let seed):
            EffectShaderID.digitalBlockGlitch.pass(
                SIMD4(max(4, blockSize), abs(displacement) * scale, simd_clamp(density, 0, 1), 0), seed: seed, time: context.time, reach: { parameters in SIMD2(parameters.y * 1.3, 0) })
        case .jpegDegrade(let quality): EffectShaderID.jpegCodecDegrade.pass(SIMD4(simd_clamp(quality, 0.05, 1), 0, 0, 0), reach: { _ in SIMD2(repeating: 16) })
        case .dither(let levels, let spread, let mode, let seed): EffectShaderID.ditherQuantize.pass(SIMD4(max(2, levels), simd_clamp(spread, 0, 2), 0, 0), mode: mode.rawValue, seed: seed)
        case .halftone(let pitch, let angle, let paperColor):
            EffectShaderID.halftoneScreen.pass(
                SIMD4(max(3, pitch), angle.radians, 0, 0), secondary: context.resolveColor(paperColor, fallback: \.canvas), reach: { parameters in SIMD2(repeating: parameters.x) })
        case .mosaic(let blockSize, let bevel): EffectShaderID.mosaicPixelate.pass(SIMD4(max(1, blockSize), simd_clamp(bevel, 0, 1), 0, 0), reach: { parameters in SIMD2(repeating: parameters.x) })
        case .asciiMosaic(let cellSize, let foregroundTint, let tintOpacity, let background):
            EffectShaderID.asciiGlyphMosaic.pass(
                SIMD4(max(6, cellSize), 0, 0, 0), primary: context.resolveColor(foregroundTint, fallback: \.accent, opacity: simd_clamp(tintOpacity, 0, 1)),
                secondary: context.resolveColor(background, fallback: \.canvas), reach: { parameters in SIMD2(repeating: parameters.x) })
        }
    }
}
