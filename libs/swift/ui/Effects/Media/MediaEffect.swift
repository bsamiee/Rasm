public import CoreGraphics
internal import Errors
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum MediaEffect: InlineSurfaceEffect {
    public enum DitherMode: UInt32, CaseIterable, Sendable { case bayer4x4, interleavedGradientNoise, pcgWhiteNoise }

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
            EffectShaderID.photographicFilmGrain.pass(SIMD4(amount.clamped(to: 0...0.5), max(1, grainSize), chromatic.clamped(to: 0...1), 0), seed: seed, time: animated ? context.time : 0)
        case .damage(let gateWeave, let flicker, let scratches, let seed):
            EffectShaderID.filmDamageFlicker.pass(
                SIMD4(max(0, gateWeave) * scale, flicker.clamped(to: 0...0.5), scratches.clamped(to: 0...1), 0), seed: seed, time: context.time, reach: { SIMD2($0.x, $0.x / 2) })
        case .crtRaster(let curvature, let scanlineStrength, let maskStrength, let scanlineCount):
            EffectShaderID.crtRasterPhosphor.pass(
                SIMD4(curvature.clamped(to: 0...0.5), scanlineStrength.clamped(to: 0...1), maskStrength.clamped(to: 0...1), max(60, scanlineCount)), reach: { SIMD2(size.width, size.height) * $0.x })
        case .vhsStatic(let tracking, let chromaBleed, let snowAmount, let seed):
            EffectShaderID.analogVHSStatic.pass(
                SIMD4(max(0, tracking), chromaBleed.clamped(to: 0...16) * scale, snowAmount.clamped(to: 0...1), 0), seed: seed, time: context.time, reach: { SIMD2($0.x * 21 + 0.4 + $0.y, 0) })
        case .blockGlitch(let blockSize, let displacement, let density, let seed):
            EffectShaderID.digitalBlockGlitch.pass(SIMD4(max(4, blockSize), abs(displacement) * scale, density.clamped(to: 0...1), 0), seed: seed, time: context.time, reach: { SIMD2($0.y * 1.3, 0) })
        case .jpegDegrade(let quality): EffectShaderID.jpegCodecDegrade.pass(SIMD4(quality.clamped(to: 0.05...1), 0, 0, 0), reach: { _ in SIMD2(repeating: 16) })
        case .dither(let levels, let spread, let mode, let seed): EffectShaderID.ditherQuantize.pass(SIMD4(max(2, levels), spread.clamped(to: 0...2), 0, 0), mode: mode.rawValue, seed: seed)
        case .halftone(let pitch, let angle, let paperColor):
            EffectShaderID.halftoneScreen.pass(SIMD4(max(3, pitch), angle.radians, 0, 0), secondary: context.resolveColor(paperColor, fallback: \.canvas), reach: { SIMD2(repeating: $0.x) })
        case .mosaic(let blockSize, let bevel): EffectShaderID.mosaicPixelate.pass(SIMD4(max(1, blockSize), bevel.clamped(to: 0...1), 0, 0), reach: { SIMD2(repeating: $0.x) })
        case .asciiMosaic(let cellSize, let foregroundTint, let tintOpacity, let background):
            EffectShaderID.asciiGlyphMosaic.pass(
                SIMD4(max(6, cellSize), 0, 0, 0), primary: context.resolveColor(foregroundTint, fallback: \.accent, opacity: tintOpacity.clamped(to: 0...1)),
                secondary: context.resolveColor(background, fallback: \.canvas), reach: { SIMD2(repeating: $0.x) })
        }
    }
}
