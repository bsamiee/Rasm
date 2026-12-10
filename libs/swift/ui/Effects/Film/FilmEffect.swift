public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct PhotographicFilmGrain: ColorSurfaceEffect {
    public let amount: CGFloat
    public let grainSize: CGFloat
    public let chromatic: CGFloat
    public let seed: UInt32
    public let animated: Bool

    public init(
        amount: CGFloat = 0.18,
        grainSize: CGFloat = 1.5,
        chromatic: CGFloat = 0.25,
        seed: UInt32 = 1,
        animated: Bool = true,
    ) {
        self.amount = min(max(amount, 0), 0.5)
        self.grainSize = max(1, grainSize)
        self.chromatic = min(max(chromatic, 0), 1)
        self.seed = seed
        self.animated = animated
    }

    public var requiresClock: Bool { animated }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(amount), Float(grainSize), Float(chromatic), 0),
            seed: seed,
            time: animated ? Float(context.time) : 0,
        )
        return ShaderCatalog.photographicFilmGrain.shader(uniforms)
    }
}

public struct FilmDamageAndFlicker: LayerSurfaceEffect {
    public let gateWeave: CGFloat
    public let flicker: CGFloat
    public let scratches: CGFloat
    public let seed: UInt32

    public init(gateWeave: CGFloat = 1.5, flicker: CGFloat = 0.1, scratches: CGFloat = 0.3, seed: UInt32 = 7) {
        self.gateWeave = max(0, gateWeave)
        self.flicker = min(max(flicker, 0), 0.5)
        self.scratches = min(max(scratches, 0), 1)
        self.seed = seed
    }

    public var requiresClock: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let weave = Float(gateWeave) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(weave, Float(flicker), Float(scratches), 0),
            seed: seed,
            time: Float(context.time),
        )
        let pad = CGFloat(weave)
        return (ShaderCatalog.filmDamageFlicker.shader(uniforms), CGSize(width: pad, height: pad * 0.5))
    }
}

public struct CRTRasterAndPhosphor: LayerSurfaceEffect {
    public let curvature: CGFloat
    public let scanlineStrength: CGFloat
    public let maskStrength: CGFloat
    public let scanlineCount: CGFloat

    public init(
        curvature: CGFloat = 0.14,
        scanlineStrength: CGFloat = 0.35,
        maskStrength: CGFloat = 0.45,
        scanlineCount: CGFloat = 240,
    ) {
        self.curvature = min(max(curvature, 0), 0.5)
        self.scanlineStrength = min(max(scanlineStrength, 0), 1)
        self.maskStrength = min(max(maskStrength, 0), 1)
        self.scanlineCount = max(60, scanlineCount)
    }

    public func layerShader(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(curvature), Float(scanlineStrength), Float(maskStrength), Float(scanlineCount))
        )
        let pad = CGSize(width: size.width * curvature, height: size.height * curvature)
        return (ShaderCatalog.crtRasterPhosphor.shader(uniforms), pad)
    }
}

public struct AnalogVHSSyncAndStatic: LayerSurfaceEffect {
    public let tracking: CGFloat
    public let chromaBleed: CGFloat
    public let snowAmount: CGFloat
    public let seed: UInt32

    public init(tracking: CGFloat = 1.0, chromaBleed: CGFloat = 5, snowAmount: CGFloat = 0.35, seed: UInt32 = 3) {
        self.tracking = max(0, tracking)
        self.chromaBleed = min(max(chromaBleed, 0), 16)
        self.snowAmount = min(max(snowAmount, 0), 1)
        self.seed = seed
    }

    public var requiresClock: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let bleed = Float(chromaBleed) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(tracking), bleed, Float(snowAmount), 0),
            seed: seed,
            time: Float(context.time),
        )
        let padX = CGFloat(Float(tracking) * 21.0 + 0.4 + bleed)
        return (ShaderCatalog.analogVHSStatic.shader(uniforms), CGSize(width: padX, height: 0))
    }
}

public struct DigitalBlockGlitch: LayerSurfaceEffect {
    public let blockSize: CGFloat
    public let displacement: CGFloat
    public let density: CGFloat
    public let seed: UInt32

    public init(blockSize: CGFloat = 20, displacement: CGFloat = 18, density: CGFloat = 0.16, seed: UInt32 = 13) {
        self.blockSize = max(4, blockSize)
        self.displacement = abs(displacement)
        self.density = min(max(density, 0), 1)
        self.seed = seed
    }

    public var requiresClock: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let shift = Float(displacement) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(blockSize), shift, Float(density), 0),
            seed: seed,
            time: Float(context.time),
        )
        return (ShaderCatalog.digitalBlockGlitch.shader(uniforms), CGSize(width: CGFloat(shift * 1.3), height: 0))
    }
}

public struct JPEGCodecDegradation: LayerSurfaceEffect {
    public let quality: CGFloat

    public init(quality: CGFloat = 0.25) {
        self.quality = min(max(quality, 0.05), 1.0)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(params0: SIMD4(Float(quality), 0, 0, 0))
        return (ShaderCatalog.jpegCodecDegrade.shader(uniforms), CGSize(width: 16, height: 16))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PhotographicFilmGrain {
    public static func filmGrain(amount: CGFloat = 0.18, grainSize: CGFloat = 1.5, animated: Bool = true) -> PhotographicFilmGrain {
        PhotographicFilmGrain(amount: amount, grainSize: grainSize, animated: animated)
    }
}

extension SurfaceEffect where Self == FilmDamageAndFlicker {
    public static func filmDamage(gateWeave: CGFloat = 1.5, flicker: CGFloat = 0.1, scratches: CGFloat = 0.3) -> FilmDamageAndFlicker {
        FilmDamageAndFlicker(gateWeave: gateWeave, flicker: flicker, scratches: scratches)
    }
}

extension SurfaceEffect where Self == CRTRasterAndPhosphor {
    public static func crtRaster(curvature: CGFloat = 0.14, scanlineStrength: CGFloat = 0.35, maskStrength: CGFloat = 0.45) -> CRTRasterAndPhosphor {
        CRTRasterAndPhosphor(curvature: curvature, scanlineStrength: scanlineStrength, maskStrength: maskStrength)
    }
}

extension SurfaceEffect where Self == AnalogVHSSyncAndStatic {
    public static func vhsStatic(tracking: CGFloat = 1.0, chromaBleed: CGFloat = 5, snowAmount: CGFloat = 0.35) -> AnalogVHSSyncAndStatic {
        AnalogVHSSyncAndStatic(tracking: tracking, chromaBleed: chromaBleed, snowAmount: snowAmount)
    }
}

extension SurfaceEffect where Self == DigitalBlockGlitch {
    public static func blockGlitch(blockSize: CGFloat = 20, displacement: CGFloat = 18, density: CGFloat = 0.16) -> DigitalBlockGlitch {
        DigitalBlockGlitch(blockSize: blockSize, displacement: displacement, density: density)
    }
}

extension SurfaceEffect where Self == JPEGCodecDegradation {
    public static func jpegDegrade(quality: CGFloat = 0.25) -> JPEGCodecDegradation {
        JPEGCodecDegradation(quality: quality)
    }
}
