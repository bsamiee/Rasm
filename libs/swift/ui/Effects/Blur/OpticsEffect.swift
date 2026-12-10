public import CoreGraphics
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct OpticalBokehDoF: LayerSurfaceEffect {
    public let circleOfConfusion: CGFloat
    public let blades: Int
    public let rotation: Angle
    public let roundness: CGFloat
    public let obstruction: CGFloat
    public let squeeze: CGFloat
    public let fringe: CGFloat
    public let highlightBoost: CGFloat

    public init(
        circleOfConfusion: CGFloat = 10,
        blades: Int = 6,
        rotation: Angle = .zero,
        roundness: CGFloat = 0.15,
        obstruction: CGFloat = 0,
        squeeze: CGFloat = 1.0,
        fringe: CGFloat = 0.1,
        highlightBoost: CGFloat = 0.8,
    ) {
        self.circleOfConfusion = max(0, circleOfConfusion)
        self.blades = min(max(blades, 3), 12)
        self.rotation = rotation
        self.roundness = min(max(roundness, 0), 1)
        self.obstruction = min(max(obstruction, 0), 0.85)
        self.squeeze = min(max(squeeze, 0.5), 2.0)
        self.fringe = min(max(fringe, -0.5), 0.5)
        self.highlightBoost = max(0, highlightBoost)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let coc = Float(circleOfConfusion) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(coc, Float(fringe), Float(highlightBoost), 0),
            params1: SIMD4(Float(blades), Float(rotation.radians), Float(roundness), Float(obstruction)),
            params2: SIMD4(Float(squeeze), 0, 0, 0),
        )
        return (ShaderCatalog.opticalBokehDoF.shader(uniforms), CGSize(width: CGFloat(coc), height: CGFloat(coc)))
    }
}

public struct VelocityMotionBlur: LayerSurfaceEffect {
    public let velocity: CGVector
    public let shutter: CGFloat

    public init(velocity: CGVector = CGVector(dx: 16, dy: 0), shutter: CGFloat = 0.5) {
        self.velocity = velocity
        self.shutter = min(max(shutter, 0.1), 2.0)
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let interactionVelocity = context.interaction.velocity
        let resolvedVelocity = hypot(interactionVelocity.dx, interactionVelocity.dy) > 1 ? interactionVelocity : velocity
        let scale = Float(budget.sampleScale)
        let vx = Float(resolvedVelocity.dx) * scale
        let vy = Float(resolvedVelocity.dy) * scale
        let uniforms = EffectUniforms(params0: SIMD4(vx, vy, Float(shutter), 0))
        let maxX = CGFloat(abs(vx) * Float(shutter) * 0.5)
        let maxY = CGFloat(abs(vy) * Float(shutter) * 0.5)
        return (ShaderCatalog.velocityMotionBlur.shader(uniforms), CGSize(width: maxX, height: maxY))
    }
}

public struct AnisotropicKuwahara: LayerSurfaceEffect {
    public let radius: CGFloat
    public let sharpness: CGFloat

    public init(radius: CGFloat = 5, sharpness: CGFloat = 8) {
        self.radius = min(max(radius, 0), 12)
        self.sharpness = min(max(sharpness, 1), 16)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effective = Float(radius) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(params0: SIMD4(effective, Float(sharpness), 0, 0))
        return (ShaderCatalog.anisotropicKuwahara.shader(uniforms), CGSize(width: CGFloat(effective), height: CGFloat(effective)))
    }
}

public struct AdaptiveSharpen: LayerSurfaceEffect {
    public let strength: CGFloat
    public let radius: CGFloat

    public init(strength: CGFloat = 0.75, radius: CGFloat = 1.0) {
        self.strength = min(max(strength, 0), 2.0)
        self.radius = min(max(radius, 0.5), 3.0)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let r = Float(radius)
        let uniforms = EffectUniforms(params0: SIMD4(Float(strength) * Float(budget.sampleScale), r, 0, 0))
        return (ShaderCatalog.adaptiveSharpen.shader(uniforms), CGSize(width: CGFloat(r), height: CGFloat(r)))
    }
}

public struct NonLocalMeansDenoise: LayerSurfaceEffect {
    public let sigma: CGFloat
    public let stepPixels: CGFloat

    public init(sigma: CGFloat = 0.14, stepPixels: CGFloat = 1.5) {
        self.sigma = max(0.02, sigma)
        self.stepPixels = min(max(stepPixels, 0.5), 3.0)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let step = Float(stepPixels)
        let uniforms = EffectUniforms(params0: SIMD4(Float(sigma), step, 0, 0))
        return (ShaderCatalog.nonLocalMeansDenoise.shader(uniforms), CGSize(width: CGFloat(step), height: CGFloat(step)))
    }
}

public struct PhysicalDiffractionPSF: LayerSurfaceEffect {
    public let radius: CGFloat
    public let blades: Int
    public let threshold: CGFloat
    public let intensity: CGFloat
    public let rotation: Angle

    public init(
        radius: CGFloat = 18,
        blades: Int = 6,
        threshold: CGFloat = 0.75,
        intensity: CGFloat = 0.9,
        rotation: Angle = .degrees(15),
    ) {
        self.radius = max(0, radius)
        self.blades = min(max(blades, 4), 8)
        self.threshold = min(max(threshold, 0.1), 1.5)
        self.intensity = max(0, intensity)
        self.rotation = rotation
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effective = Float(radius) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(effective, Float(blades), Float(threshold), Float(intensity)),
            params1: SIMD4(Float(rotation.radians), 0, 0, 0),
        )
        return (ShaderCatalog.diffractionPSF.shader(uniforms), CGSize(width: CGFloat(effective), height: CGFloat(effective)))
    }
}

public struct ChromaticFringe: LayerSurfaceEffect {
    public enum Mode: UInt32, Hashable, CaseIterable, Sendable {
        case radial = 0
        case directional = 1
    }

    public let separation: CGFloat
    public let angle: Angle
    public let mode: Mode

    public init(separation: CGFloat = 4, angle: Angle = .zero, mode: Mode = .radial) {
        self.separation = separation
        self.angle = angle
        self.mode = mode
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effective = Float(separation) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(params0: SIMD4(effective, Float(angle.radians), 0, 0), mode: mode.rawValue)
        let cornerPad = abs(CGFloat(effective)) * 1.682
        return (ShaderCatalog.chromaticFringe.shader(uniforms), CGSize(width: cornerPad, height: cornerPad))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == OpticalBokehDoF {
    public static func bokehDoF(circleOfConfusion: CGFloat = 10, blades: Int = 6, fringe: CGFloat = 0.1) -> OpticalBokehDoF {
        OpticalBokehDoF(circleOfConfusion: circleOfConfusion, blades: blades, fringe: fringe)
    }
}

extension SurfaceEffect where Self == VelocityMotionBlur {
    public static func velocityMotionBlur(velocity: CGVector = CGVector(dx: 16, dy: 0), shutter: CGFloat = 0.5) -> VelocityMotionBlur {
        VelocityMotionBlur(velocity: velocity, shutter: shutter)
    }
}

extension SurfaceEffect where Self == AnisotropicKuwahara {
    public static func anisotropicKuwahara(radius: CGFloat = 5, sharpness: CGFloat = 8) -> AnisotropicKuwahara {
        AnisotropicKuwahara(radius: radius, sharpness: sharpness)
    }
}

extension SurfaceEffect where Self == AdaptiveSharpen {
    public static func adaptiveSharpen(strength: CGFloat = 0.75, radius: CGFloat = 1.0) -> AdaptiveSharpen {
        AdaptiveSharpen(strength: strength, radius: radius)
    }
}

extension SurfaceEffect where Self == NonLocalMeansDenoise {
    public static func nonLocalMeansDenoise(sigma: CGFloat = 0.14, stepPixels: CGFloat = 1.5) -> NonLocalMeansDenoise {
        NonLocalMeansDenoise(sigma: sigma, stepPixels: stepPixels)
    }
}

extension SurfaceEffect where Self == PhysicalDiffractionPSF {
    public static func diffractionPSF(radius: CGFloat = 18, blades: Int = 6, intensity: CGFloat = 0.9) -> PhysicalDiffractionPSF {
        PhysicalDiffractionPSF(radius: radius, blades: blades, intensity: intensity)
    }
}

extension SurfaceEffect where Self == ChromaticFringe {
    public static func chromaticFringe(separation: CGFloat = 4, angle: Angle = .zero, mode: ChromaticFringe.Mode = .radial) -> ChromaticFringe {
        ChromaticFringe(separation: separation, angle: angle, mode: mode)
    }
}
