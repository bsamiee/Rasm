public import CoreGraphics
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct OrganicLiquidGlassShapes: LayerSurfaceEffect {
    public let morphSmoothness: CGFloat
    public let dropletScale: CGFloat
    public let shadowFeather: CGFloat
    public let refractionPixels: CGFloat
    public let tint: Color
    public let tintOpacity: CGFloat

    public init(
        morphSmoothness: CGFloat = 24,
        dropletScale: CGFloat = 0.28,
        shadowFeather: CGFloat = 12,
        refractionPixels: CGFloat = 10,
        tint: Color = .white,
        tintOpacity: CGFloat = 0.1,
    ) {
        self.morphSmoothness = max(4, morphSmoothness)
        self.dropletScale = min(max(dropletScale, 0.12), 0.48)
        self.shadowFeather = max(2, shadowFeather)
        self.refractionPixels = min(max(refractionPixels, 0), 24)
        self.tint = tint
        self.tintOpacity = min(max(tintOpacity, 0), 1)
    }

    public var requiresClock: Bool { true }
    public var degradesOnReduceTransparency: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        var tintRGBA = context.resolveRGBA(tint)
        tintRGBA.w *= Float(tintOpacity)
        let shadowRGBA = context.theme.shadow
        let pointer = context.interaction.isActive ? context.interaction.normalizedLocation : .zero
        let refract = Float(refractionPixels) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            primary: tintRGBA,
            secondary: shadowRGBA,
            params0: SIMD4(Float(morphSmoothness), Float(dropletScale), Float(shadowFeather), refract),
            params1: SIMD4(Float(pointer.x), Float(pointer.y), 0, 0),
            time: Float(context.time),
        )
        return (ShaderCatalog.organicLiquidGlass.shader(uniforms), CGSize(width: CGFloat(refract), height: CGFloat(refract)))
    }
}

public struct OrbitingRefractiveDrops: LayerSurfaceEffect {
    public let dropCount: Int
    public let dropRadius: CGFloat
    public let orbitRadius: CGFloat
    public let morphSmoothness: CGFloat
    public let rimColor: Color

    public init(
        dropCount: Int = 3,
        dropRadius: CGFloat = 18,
        orbitRadius: CGFloat = 34,
        morphSmoothness: CGFloat = 14,
        rimColor: Color = .white,
    ) {
        self.dropCount = min(max(dropCount, 1), 6)
        self.dropRadius = max(4, dropRadius)
        self.orbitRadius = max(0, orbitRadius)
        self.morphSmoothness = max(4, morphSmoothness)
        self.rimColor = rimColor
    }

    public var requiresClock: Bool { true }
    public var degradesOnReduceTransparency: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let rimRGBA = context.resolveRGBA(rimColor)
        let pad = CGFloat(dropRadius * 0.55) * CGFloat(budget.sampleScale)
        let uniforms = EffectUniforms(
            primary: rimRGBA,
            params0: SIMD4(Float(dropCount), Float(dropRadius), Float(orbitRadius), Float(morphSmoothness)),
            time: Float(context.time),
        )
        return (ShaderCatalog.orbitingRefractiveDrops.shader(uniforms), CGSize(width: pad, height: pad))
    }
}

public struct VolumetricJellySDF: LayerSurfaceEffect {
    public let thickness: CGFloat
    public let squash: CGFloat
    public let absorptionDensity: CGFloat
    public let tint: Color
    public let tintOpacity: CGFloat
    public let specularColor: Color

    public init(
        thickness: CGFloat = 16,
        squash: CGFloat = 0.08,
        absorptionDensity: CGFloat = 0.08,
        tint: Color = .cyan,
        tintOpacity: CGFloat = 0.25,
        specularColor: Color = .white,
    ) {
        self.thickness = min(max(thickness, 4), 48)
        self.squash = min(max(squash, -0.35), 0.35)
        self.absorptionDensity = min(max(absorptionDensity, 0.01), 0.25)
        self.tint = tint
        self.tintOpacity = min(max(tintOpacity, 0), 1)
        self.specularColor = specularColor
    }

    public var requiresClock: Bool { true }
    public var degradesOnReduceTransparency: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        var tintRGBA = context.resolveRGBA(tint)
        tintRGBA.w *= Float(tintOpacity)
        let specRGBA = context.resolveRGBA(specularColor)
        let effThickness = Float(thickness) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            primary: tintRGBA,
            secondary: specRGBA,
            params0: SIMD4(effThickness, Float(squash), Float(absorptionDensity), 0),
            time: Float(context.time),
        )
        let pad = CGFloat(effThickness * 0.7)
        return (ShaderCatalog.volumetricJellySDF.shader(uniforms), CGSize(width: pad, height: pad))
    }
}

public struct WaterCausticRefraction: LayerSurfaceEffect {
    public let scale: CGFloat
    public let amplitude: CGFloat
    public let causticGain: CGFloat
    public let speed: CGFloat
    public let tint: Color

    public init(
        scale: CGFloat = 6,
        amplitude: CGFloat = 6,
        causticGain: CGFloat = 0.35,
        speed: CGFloat = 0.8,
        tint: Color = .white,
    ) {
        self.scale = max(1, scale)
        self.amplitude = min(max(amplitude, 0), 24)
        self.causticGain = min(max(causticGain, 0), 2)
        self.speed = speed
        self.tint = tint
    }

    public var requiresClock: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let tintRGBA = context.resolveRGBA(tint)
        let effectiveAmp = Float(amplitude) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            primary: tintRGBA,
            params0: SIMD4(Float(scale), effectiveAmp, Float(causticGain), Float(speed)),
            time: Float(context.time),
        )
        let pad = abs(scale - 1.0) * 0.5 + CGFloat(effectiveAmp)
        return (ShaderCatalog.waterCausticRefraction.shader(uniforms), CGSize(width: pad, height: pad))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == OrganicLiquidGlassShapes {
    public static func organicLiquidGlass(morphSmoothness: CGFloat = 24, dropletScale: CGFloat = 0.28) -> OrganicLiquidGlassShapes {
        OrganicLiquidGlassShapes(morphSmoothness: morphSmoothness, dropletScale: dropletScale)
    }
}

extension SurfaceEffect where Self == OrbitingRefractiveDrops {
    public static func orbitingDrops(dropCount: Int = 3, dropRadius: CGFloat = 18, orbitRadius: CGFloat = 34) -> OrbitingRefractiveDrops {
        OrbitingRefractiveDrops(dropCount: dropCount, dropRadius: dropRadius, orbitRadius: orbitRadius)
    }
}

extension SurfaceEffect where Self == VolumetricJellySDF {
    public static func volumetricJelly(thickness: CGFloat = 16, squash: CGFloat = 0.08, tint: Color = .cyan) -> VolumetricJellySDF {
        VolumetricJellySDF(thickness: thickness, squash: squash, tint: tint)
    }
}

extension SurfaceEffect where Self == WaterCausticRefraction {
    public static func waterCaustics(scale: CGFloat = 6, amplitude: CGFloat = 6, causticGain: CGFloat = 0.35) -> WaterCausticRefraction {
        WaterCausticRefraction(scale: scale, amplitude: amplitude, causticGain: causticGain)
    }
}
