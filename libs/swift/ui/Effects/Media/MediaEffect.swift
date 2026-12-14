public import CoreGraphics
internal import EffectsLayout
internal import ImagingLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum MediaFunction: String, EffectFunction {
    case grain = "film_grain"
    case damage = "film_damage"
    case phosphor
    case tape = "tape_static"
    case glitch = "block_glitch"
    case jpeg = "jpeg_blocks"
    case bayer = "dither_bayer"
    case gradient = "dither_gradient"
    case white = "dither_white"
    case halftone = "halftone_screen"
    case mosaic
    case glyphs = "glyph_mosaic"

    var usage: Shader.UsageType {
        switch self {
        case .grain, .bayer, .gradient, .white: .colorEffect
        case .damage, .phosphor, .tape, .glitch, .jpeg, .halftone, .mosaic, .glyphs: .layerEffect
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum MediaEffect: DrawnEffect {
    public enum DitherMode: CaseIterable, Sendable {
        case bayer4x4
        case interleavedGradientNoise
        case pcgWhiteNoise

        fileprivate var function: MediaFunction {
            switch self {
            case .bayer4x4: .bayer
            case .interleavedGradientNoise: .gradient
            case .pcgWhiteNoise: .white
            }
        }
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

    public var authoredColors: Set<Color> {
        switch self {
        case .halftone(_, _, let paper): Set([paper].compactMap(\.self))
        case .asciiMosaic(_, let tint, _, let background): Set([tint, background].compactMap(\.self))
        case .grain, .damage, .crtRaster, .vhsStatic, .blockGlitch, .jpegDegrade, .dither, .mosaic: []
        }
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let frame: (UInt32, Double) -> UInt32 = { seed, rate in seed &+ UInt32(truncatingIfNeeded: Int(context.time * rate)) }
        let square: (Float) -> CGSize = { side in CGSize(width: CGFloat(side), height: CGFloat(side)) }
        switch self {
        case .grain(let amount, let grainSize, let chromatic, let seed, let animated):
            return EffectDraw(
                MediaFunction.grain,
                FilmGrainRecord(amount: Float(min(max(amount, 0), 0.5)), size: Float(max(1, grainSize)), chromatic: Float(min(max(chromatic, 0), 1)), frame: animated ? frame(seed, 24) : seed))
        case .damage(let gateWeave, let flicker, let scratches, let seed):
            let record = FilmDamageRecord(weave: Float(max(0, gateWeave)) * scale, flicker: Float(min(max(flicker, 0), 0.5)), scratches: Float(min(max(scratches, 0), 1)), frame: frame(seed, 18))
            return EffectDraw(MediaFunction.damage, record, reach: CGSize(width: CGFloat(record.weave), height: CGFloat(record.weave / 2)))
        case .crtRaster(let curvature, let scanlineStrength, let maskStrength, let scanlineCount):
            let record = PhosphorRecord(
                curvature: Float(min(max(curvature, 0), 0.5)), scanline: Float(min(max(scanlineStrength, 0), 1)), mask: Float(min(max(maskStrength, 0), 1)), lines: Float(max(60, scanlineCount)))
            return EffectDraw(MediaFunction.phosphor, record, reach: CGSize(width: size.width * CGFloat(record.curvature), height: size.height * CGFloat(record.curvature)))
        case .vhsStatic(let tracking, let chromaBleed, let snowAmount, let seed):
            let record = TapeStaticRecord(
                tracking: Float(max(0, tracking)), bleed: Float(min(max(chromaBleed, 0), 16)) * scale, snow: Float(min(max(snowAmount, 0), 1)), sway: Float(context.time * 7),
                tick: Float(context.time * 60), seed: seed)
            return EffectDraw(MediaFunction.tape, record, reach: CGSize(width: CGFloat(record.tracking * 21 + 0.4 + record.bleed), height: 0))
        case .blockGlitch(let blockSize, let displacement, let density, let seed):
            let record = BlockGlitchRecord(block: Float(max(4, blockSize)), displacement: Float(abs(displacement)) * scale, density: Float(min(max(density, 0), 1)), frame: frame(seed, 12))
            return EffectDraw(MediaFunction.glitch, record, reach: CGSize(width: CGFloat(record.displacement * 1.3), height: 0))
        case .jpegDegrade(let quality): return EffectDraw(MediaFunction.jpeg, JpegRecord(quality: Self.percent(quality)), reach: square(16))
        case .dither(let levels, let spread, let mode, let seed): return EffectDraw(mode.function, DitherRecord(levels: Float(max(2, levels)), spread: Float(min(max(spread, 0), 2)), seed: seed))
        case .halftone(let pitch, let angle, let paperColor):
            let record = HalftoneRecord(pitch: Float(max(3, pitch)), angle: Float(angle.radians))
            return EffectDraw(MediaFunction.halftone, record, colors: [context.resolveColor(paperColor, fallback: \.canvas)], reach: square(record.pitch))
        case .mosaic(let blockSize, let bevel):
            let record = MosaicRecord(block: Float(max(1, blockSize)), bevel: Float(min(max(bevel, 0), 1)))
            return EffectDraw(MediaFunction.mosaic, record, reach: square(record.block))
        case .asciiMosaic(let cellSize, let foregroundTint, let tintOpacity, let background):
            let record = GlyphMosaicRecord(pitch: Float(max(6, cellSize)))
            let colors = [context.resolveColor(foregroundTint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)), context.resolveColor(background, fallback: \.canvas)]
            return EffectDraw(MediaFunction.glyphs, record, colors: colors, reach: square(record.pitch))
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let encoded: Bool =
            switch context.destination.stored(in: destination.pixelFormat).displayEncoding {
            case .srgb, .displayP3: true
            case .linearSRGB, .linearDisplayP3: false
            }
        switch self {
        case .jpegDegrade(let quality) where encoded:
            let points: (Int) -> CGFloat = { pixels in CGFloat(pixels) * context.pixelLength }
            let blocks = SIMD2(UInt32(max(points(source.width), 1)), UInt32(max(points(source.height), 1)))
            let pass = try ImageFinish.jpeg(quality: Self.percent(quality), color: .yCbCr420, codedSize: blocks).pass(from: source, into: destination)
            try EffectLibrary.encode([pass], into: &graph, label: "Effects.Jpeg")
        case .grain, .damage, .crtRaster, .vhsStatic, .blockGlitch, .jpegDegrade, .dither, .halftone, .mosaic, .asciiMosaic:
            try encode(source: source, image: nil, destination: destination, context: context, budget: budget, into: &graph)
        }
    }

    private static func percent(_ quality: CGFloat) -> Int32 {
        let held = min(max(quality, 0.05), 1)
        return Int32((held * 100).rounded())
    }
}
