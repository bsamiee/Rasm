public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MultiWaveRipple: LayerSurfaceEffect {
    public struct Wave: Equatable, Hashable, Sendable {
        public let origin: CGPoint
        public let startTime: TimeInterval
        public let amplitude: CGFloat
        public let frequency: CGFloat
        public let speed: CGFloat
        public let decay: CGFloat

        public init(
            origin: CGPoint = .zero,
            startTime: TimeInterval = 0,
            amplitude: CGFloat = 8,
            frequency: CGFloat = 0.08,
            speed: CGFloat = 240,
            decay: CGFloat = 0.015,
        ) {
            self.origin = origin
            self.startTime = startTime
            self.amplitude = amplitude
            self.frequency = max(0.001, frequency)
            self.speed = max(1, speed)
            self.decay = max(0, decay)
        }
    }

    public let waves: [Wave]

    public init(waves: [Wave] = [Wave()]) {
        self.waves = Array(waves.prefix(8))
    }

    public var requiresClock: Bool { !waves.isEmpty }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let scale = Float(budget.sampleScale)
        let packed = waves.map { wave in
            RippleWaveUniform(
                originTime: SIMD4(Float(wave.origin.x), Float(wave.origin.y), Float(wave.startTime), 0),
                ampFreqSpeedDecay: SIMD4(Float(wave.amplitude) * scale, Float(wave.frequency), Float(wave.speed), Float(wave.decay)),
            )
        }
        let maxAmplitude: Float = waves.reduce(0) { current, wave in max(current, Float(wave.amplitude)) }
        let peakOffset = maxAmplitude * scale
        let uniforms = RippleUniforms(waves: packed, time: Float(context.time), peakOffset: peakOffset)
        return (ShaderCatalog.multiWaveRipple.shader(uniforms), CGSize(width: CGFloat(peakOffset), height: CGFloat(peakOffset)))
    }
}

public struct HeatAndVibrationWarp: DistortionSurfaceEffect {
    public let amplitude: CGFloat
    public let frequency: CGFloat
    public let speed: CGFloat
    public let seed: UInt32

    public init(amplitude: CGFloat = 4, frequency: CGFloat = 12, speed: CGFloat = 1.6, seed: UInt32 = 1) {
        self.amplitude = max(0, amplitude)
        self.frequency = max(1, frequency)
        self.speed = speed
        self.seed = seed
    }

    public var requiresClock: Bool { speed != 0 }

    public func distortionShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        ShaderCatalog.heatVibrationWarp.scaledOffsetPass(
            scale: amplitude,
            budget: budget,
            p1: frequency,
            p2: speed,
            seed: seed,
            time: context.time,
        )
    }
}

public struct ParametricDisplacement: LayerSurfaceEffect {
    public let strength: CGFloat

    public init(strength: CGFloat = 14) {
        self.strength = strength
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let eff = Float(strength) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(params0: SIMD4(eff, 0, 0, 0))
        let pad = abs(CGFloat(eff))
        return (ShaderCatalog.parametricDisplacement.shader(uniforms), CGSize(width: pad, height: pad))
    }
}

public struct BrownConradyLensWarp: DistortionSurfaceEffect {
    public let k1: CGFloat
    public let k2: CGFloat
    public let p1: CGFloat
    public let p2: CGFloat
    public let k3: CGFloat
    public let zoom: CGFloat

    public init(
        k1: CGFloat = -0.18,
        k2: CGFloat = 0.04,
        p1: CGFloat = 0,
        p2: CGFloat = 0,
        k3: CGFloat = 0,
        zoom: CGFloat = 1.0,
    ) {
        self.k1 = k1
        self.k2 = k2
        self.p1 = p1
        self.p2 = p2
        self.k3 = k3
        self.zoom = max(0.25, zoom)
    }

    public func distortionShader(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(k1), Float(k2), Float(p1), Float(p2)),
            params1: SIMD4(Float(k3), Float(zoom), 0, 0),
        )
        let extent = max(size.width, size.height) * min(1.0, abs(k1) + abs(k2) + abs(p1) + abs(p2) + 0.1)
        return (ShaderCatalog.brownConradyLensWarp.shader(uniforms), CGSize(width: extent, height: extent))
    }
}

public struct ProjectionReproject: DistortionSurfaceEffect {
    public let tiltX: CGFloat
    public let tiltY: CGFloat
    public let zoom: CGFloat

    public init(tiltX: CGFloat = 0, tiltY: CGFloat = 0.15, zoom: CGFloat = 1.0) {
        self.tiltX = tiltX
        self.tiltY = tiltY
        self.zoom = max(0.25, zoom)
    }

    public func distortionShader(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(params0: SIMD4(Float(tiltX), Float(tiltY), Float(zoom), 0))
        return (ShaderCatalog.projectionReproject.shader(uniforms), CGSize(width: size.width * 0.35, height: size.height * 0.35))
    }
}

public struct CurvedEdgeScrollWarp: DistortionSurfaceEffect {
    public let edgeBand: CGFloat
    public let curlPixels: CGFloat

    public init(edgeBand: CGFloat = 0.18, curlPixels: CGFloat = 18) {
        self.edgeBand = min(max(edgeBand, 0.05), 0.5)
        self.curlPixels = curlPixels
    }

    public func distortionShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let curl = Float(curlPixels) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(params0: SIMD4(Float(edgeBand), curl, 0, 0))
        return (ShaderCatalog.curvedEdgeScrollWarp.shader(uniforms), CGSize(width: abs(CGFloat(curl)) * 0.5, height: abs(CGFloat(curl))))
    }
}

public struct EmbossRelief: LayerSurfaceEffect {
    public let strength: CGFloat
    public let angle: Angle
    public let grayMix: CGFloat

    public init(strength: CGFloat = 1.25, angle: Angle = .degrees(-45), grayMix: CGFloat = 0.4) {
        self.strength = strength
        self.angle = angle
        self.grayMix = min(max(grayMix, 0), 1)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(params0: SIMD4(Float(strength), Float(grayMix), Float(cos(angle.radians)), Float(sin(angle.radians))))
        return (ShaderCatalog.embossRelief.shader(uniforms), CGSize(width: 1, height: 1))
    }
}

public struct PixelSortSpans: LayerSurfaceEffect {
    public enum Axis: UInt32, Hashable, CaseIterable, Sendable {
        case horizontal = 0
        case vertical = 1
    }

    public let lowThreshold: CGFloat
    public let highThreshold: CGFloat
    public let spanLength: CGFloat
    public let axis: Axis

    public init(
        lowThreshold: CGFloat = 0.2,
        highThreshold: CGFloat = 0.85,
        spanLength: CGFloat = 16,
        axis: Axis = .horizontal,
    ) {
        self.lowThreshold = min(max(lowThreshold, 0), 1)
        self.highThreshold = min(max(highThreshold, self.lowThreshold), 1)
        self.spanLength = min(max(spanLength, 1), 32)
        self.axis = axis
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let span = Float(spanLength) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(params0: SIMD4(Float(lowThreshold), Float(highThreshold), span, 0), mode: axis.rawValue)
        return (ShaderCatalog.pixelSortSpans.shader(uniforms), CGSize(width: axis == .horizontal ? CGFloat(span) : 0, height: axis == .vertical ? CGFloat(span) : 0))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == MultiWaveRipple {
    public static func ripple(waves: [MultiWaveRipple.Wave] = [MultiWaveRipple.Wave()]) -> MultiWaveRipple {
        MultiWaveRipple(waves: waves)
    }
}

extension SurfaceEffect where Self == HeatAndVibrationWarp {
    public static func heatWarp(amplitude: CGFloat = 4, frequency: CGFloat = 12, speed: CGFloat = 1.6) -> HeatAndVibrationWarp {
        HeatAndVibrationWarp(amplitude: amplitude, frequency: frequency, speed: speed)
    }
}

extension SurfaceEffect where Self == ParametricDisplacement {
    public static func parametricDisplacement(strength: CGFloat = 14) -> ParametricDisplacement {
        ParametricDisplacement(strength: strength)
    }
}

extension SurfaceEffect where Self == BrownConradyLensWarp {
    public static func lensWarp(k1: CGFloat = -0.18, k2: CGFloat = 0.04, zoom: CGFloat = 1.0) -> BrownConradyLensWarp {
        BrownConradyLensWarp(k1: k1, k2: k2, zoom: zoom)
    }
}

extension SurfaceEffect where Self == ProjectionReproject {
    public static func projectionReproject(tiltX: CGFloat = 0, tiltY: CGFloat = 0.15, zoom: CGFloat = 1.0) -> ProjectionReproject {
        ProjectionReproject(tiltX: tiltX, tiltY: tiltY, zoom: zoom)
    }
}

extension SurfaceEffect where Self == CurvedEdgeScrollWarp {
    public static func curvedEdgeScrollWarp(edgeBand: CGFloat = 0.18, curlPixels: CGFloat = 18) -> CurvedEdgeScrollWarp {
        CurvedEdgeScrollWarp(edgeBand: edgeBand, curlPixels: curlPixels)
    }
}

extension SurfaceEffect where Self == EmbossRelief {
    public static func embossRelief(strength: CGFloat = 1.25, angle: Angle = .degrees(-45), grayMix: CGFloat = 0.4) -> EmbossRelief {
        EmbossRelief(strength: strength, angle: angle, grayMix: grayMix)
    }
}

extension SurfaceEffect where Self == PixelSortSpans {
    public static func pixelSort(lowThreshold: CGFloat = 0.2, highThreshold: CGFloat = 0.85, spanLength: CGFloat = 16) -> PixelSortSpans {
        PixelSortSpans(lowThreshold: lowThreshold, highThreshold: highThreshold, spanLength: spanLength)
    }
}
