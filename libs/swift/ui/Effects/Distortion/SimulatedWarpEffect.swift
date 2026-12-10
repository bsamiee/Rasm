public import CoreGraphics
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct InteractiveLiquifySmudge: DistortionSurfaceEffect {
    public enum BrushMode: UInt32, Hashable, CaseIterable, Sendable {
        case push = 0
        case pinch = 1
        case twirl = 2
    }

    public let center: UnitPoint
    public let radius: CGFloat
    public let strength: CGFloat
    public let mode: BrushMode

    public init(
        center: UnitPoint = .center,
        radius: CGFloat = 64,
        strength: CGFloat = 0.85,
        mode: BrushMode = .push,
    ) {
        self.center = center
        self.radius = max(1, radius)
        self.strength = strength
        self.mode = mode
    }

    public func distortionShader(in size: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let activeCenter = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: center.x, y: center.y)
        let vel = context.interaction.velocity
        let scaledVel = SIMD2(Float(vel.dx) * 0.03, Float(vel.dy) * 0.03)
        let effStrength = Float(strength) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(activeCenter.x), Float(activeCenter.y), scaledVel.x, scaledVel.y),
            params1: SIMD4(Float(radius), effStrength, 0, 0),
            mode: mode.rawValue,
        )
        let pad = min(max(abs(CGFloat(effStrength)) * 24, radius), max(size.width, size.height) * 0.5)
        return (ShaderCatalog.interactiveLiquify.shader(uniforms), CGSize(width: pad, height: pad))
    }
}

public struct WaveEquationSim: DistortionSurfaceEffect {
    public let frequency: CGFloat
    public let speed: CGFloat
    public let amplitude: CGFloat
    public let damping: CGFloat

    public init(
        frequency: CGFloat = 4,
        speed: CGFloat = 5,
        amplitude: CGFloat = 8,
        damping: CGFloat = 1.8,
    ) {
        self.frequency = max(1, frequency)
        self.speed = speed
        self.amplitude = amplitude
        self.damping = max(0, damping)
    }

    public var requiresClock: Bool { speed != 0 }

    public func distortionShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effAmp = Float(amplitude) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(frequency), Float(speed), effAmp, Float(damping)),
            time: Float(context.time),
        )
        let pad = abs(CGFloat(effAmp))
        return (ShaderCatalog.waveEquationWarp.shader(uniforms), CGSize(width: pad, height: pad))
    }
}

public struct MeshDeformAndSkinning: DistortionSurfaceEffect {
    public let offset: CGSize
    public let bulge: CGFloat
    public let twist: Angle

    public init(offset: CGSize = .zero, bulge: CGFloat = 0.15, twist: Angle = .degrees(12)) {
        self.offset = offset
        self.bulge = bulge
        self.twist = twist
    }

    public func distortionShader(in size: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let scale = Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(offset.width), Float(offset.height), Float(bulge) * scale, Float(twist.radians) * scale)
        )
        let padX = abs(offset.width) * size.width + size.width * 0.25
        let padY = abs(offset.height) * size.height + size.height * 0.25
        return (ShaderCatalog.meshDeformWarp.shader(uniforms), CGSize(width: padX, height: padY))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == InteractiveLiquifySmudge {
    public static func liquify(
        mode: InteractiveLiquifySmudge.BrushMode = .push,
        radius: CGFloat = 64,
        strength: CGFloat = 0.85,
    ) -> InteractiveLiquifySmudge {
        InteractiveLiquifySmudge(radius: radius, strength: strength, mode: mode)
    }
}

extension SurfaceEffect where Self == WaveEquationSim {
    public static func waveSim(frequency: CGFloat = 4, speed: CGFloat = 5, amplitude: CGFloat = 8) -> WaveEquationSim {
        WaveEquationSim(frequency: frequency, speed: speed, amplitude: amplitude)
    }
}

extension SurfaceEffect where Self == MeshDeformAndSkinning {
    public static func meshDeform(bulge: CGFloat = 0.15, twist: Angle = .degrees(12)) -> MeshDeformAndSkinning {
        MeshDeformAndSkinning(bulge: bulge, twist: twist)
    }
}
