public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct DitherAndQuantize: ColorSurfaceEffect {
    public enum Mode: UInt32, Hashable, CaseIterable, Sendable {
        case bayer4x4 = 0
        case interleavedGradientNoise = 1
        case pcgWhiteNoise = 2
    }

    public let levels: CGFloat
    public let spread: CGFloat
    public let mode: Mode
    public let seed: UInt32

    public init(levels: CGFloat = 6, spread: CGFloat = 0.85, mode: Mode = .interleavedGradientNoise, seed: UInt32 = 1) {
        self.levels = max(2, levels)
        self.spread = min(max(spread, 0), 2)
        self.mode = mode
        self.seed = seed
    }

    public func colorShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(params0: SIMD4(Float(levels), Float(spread), 0, 0), mode: mode.rawValue, seed: seed)
        return ShaderCatalog.ditherQuantize.shader(uniforms)
    }
}

public struct HalftoneScreen: LayerSurfaceEffect {
    public let pitch: CGFloat
    public let angle: Angle
    public let paperColor: Color

    public init(pitch: CGFloat = 8, angle: Angle = .degrees(22.5), paperColor: Color = .black) {
        self.pitch = max(3, pitch)
        self.angle = angle
        self.paperColor = paperColor
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(
            secondary: context.resolveRGBA(paperColor),
            params0: SIMD4(Float(pitch), Float(angle.radians), 0, 0),
        )
        return (ShaderCatalog.halftoneScreen.shader(uniforms), CGSize(width: pitch, height: pitch))
    }
}

public struct MosaicAndPixelate: LayerSurfaceEffect {
    public let blockSize: CGFloat
    public let bevel: CGFloat

    public init(blockSize: CGFloat = 10, bevel: CGFloat = 0.25) {
        self.blockSize = max(1, blockSize)
        self.bevel = min(max(bevel, 0), 1)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(params0: SIMD4(Float(blockSize), Float(bevel), 0, 0))
        return (ShaderCatalog.mosaicPixelate.shader(uniforms), CGSize(width: blockSize, height: blockSize))
    }
}

public struct ASCIIGlyphMosaic: LayerSurfaceEffect {
    public let cellSize: CGFloat
    public let foregroundTint: Color
    public let tintOpacity: CGFloat
    public let background: Color

    public init(
        cellSize: CGFloat = 10,
        foregroundTint: Color = .green,
        tintOpacity: CGFloat = 0.35,
        background: Color = .black,
    ) {
        self.cellSize = max(6, cellSize)
        self.foregroundTint = foregroundTint
        self.tintOpacity = min(max(tintOpacity, 0), 1)
        self.background = background
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        var fgRGBA = context.resolveRGBA(foregroundTint)
        fgRGBA.w = Float(tintOpacity)
        let uniforms = EffectUniforms(
            primary: fgRGBA,
            secondary: context.resolveRGBA(background),
            params0: SIMD4(Float(cellSize), 0, 0, 0),
        )
        return (ShaderCatalog.asciiGlyphMosaic.shader(uniforms), CGSize(width: cellSize, height: cellSize))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == DitherAndQuantize {
    public static func ditherQuantize(levels: CGFloat = 6, spread: CGFloat = 0.85, mode: DitherAndQuantize.Mode = .interleavedGradientNoise) -> DitherAndQuantize {
        DitherAndQuantize(levels: levels, spread: spread, mode: mode)
    }
}

extension SurfaceEffect where Self == HalftoneScreen {
    public static func halftone(pitch: CGFloat = 8, angle: Angle = .degrees(22.5), paperColor: Color = .black) -> HalftoneScreen {
        HalftoneScreen(pitch: pitch, angle: angle, paperColor: paperColor)
    }
}

extension SurfaceEffect where Self == MosaicAndPixelate {
    public static func pixelate(blockSize: CGFloat = 10, bevel: CGFloat = 0.25) -> MosaicAndPixelate {
        MosaicAndPixelate(blockSize: blockSize, bevel: bevel)
    }
}

extension SurfaceEffect where Self == ASCIIGlyphMosaic {
    public static func asciiMosaic(cellSize: CGFloat = 10, foregroundTint: Color = .green, tintOpacity: CGFloat = 0.35) -> ASCIIGlyphMosaic {
        ASCIIGlyphMosaic(cellSize: cellSize, foregroundTint: foregroundTint, tintOpacity: tintOpacity)
    }
}
