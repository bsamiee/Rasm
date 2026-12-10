public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct WideGamutColorSpace: ColorSurfaceEffect {
    public let gain: SIMD3<Float>
    public let gamma: CGFloat
    public let gamutCompress: CGFloat

    public init(
        gain: SIMD3<Float> = SIMD3(1, 1, 1),
        gamma: CGFloat = 1.0,
        gamutCompress: CGFloat = 0.25,
    ) {
        self.gain = gain
        self.gamma = min(max(gamma, 0.25), 4.0)
        self.gamutCompress = min(max(gamutCompress, 0), 1)
    }

    public func colorShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: SIMD4(gain.x, gain.y, gain.z, 1),
            params0: SIMD4(Float(gamma), Float(gamutCompress), 0, 0),
        )
        return ShaderCatalog.wideGamutColorSpace.shader(uniforms)
    }
}

public struct PrimaryAndCDLGrade: ColorSurfaceEffect {
    public let slope: SIMD3<Float>
    public let offset: SIMD3<Float>
    public let power: SIMD3<Float>
    public let saturation: CGFloat

    public init(
        slope: SIMD3<Float> = SIMD3(1, 1, 1),
        offset: SIMD3<Float> = .zero,
        power: SIMD3<Float> = SIMD3(1, 1, 1),
        saturation: CGFloat = 1.0,
    ) {
        self.slope = slope
        self.offset = offset
        self.power = power
        self.saturation = min(max(saturation, 0), 3)
    }

    public func colorShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: SIMD4(slope.x, slope.y, slope.z, 1),
            secondary: SIMD4(offset.x, offset.y, offset.z, 0),
            params0: SIMD4(power.x, power.y, power.z, Float(saturation)),
        )
        return ShaderCatalog.primaryCDLGrade.shader(uniforms)
    }
}

public struct PerceptualColorMixer: ColorSurfaceEffect {
    public let targetHue: CGFloat
    public let saturationShift: CGFloat
    public let luminanceShift: CGFloat
    public let tintColor: Color
    public let tintAmount: CGFloat

    public init(
        targetHue: CGFloat = 0.6,
        saturationShift: CGFloat = 0.2,
        luminanceShift: CGFloat = 0,
        tintColor: Color = .clear,
        tintAmount: CGFloat = 0,
    ) {
        self.targetHue = targetHue
        self.saturationShift = saturationShift
        self.luminanceShift = luminanceShift
        self.tintColor = tintColor
        self.tintAmount = tintAmount
    }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(tintColor),
            params0: SIMD4(Float(targetHue), Float(saturationShift), Float(luminanceShift), Float(tintAmount)),
        )
        return ShaderCatalog.perceptualColorMixer.shader(uniforms)
    }
}

public struct ParametricCurvesAndLUTs: ColorSurfaceEffect {
    public let shadowLift: CGFloat
    public let midtoneGamma: CGFloat
    public let highlightGain: CGFloat
    public let preserveHue: CGFloat

    public init(
        shadowLift: CGFloat = 0,
        midtoneGamma: CGFloat = 1.0,
        highlightGain: CGFloat = 1.0,
        preserveHue: CGFloat = 0.35,
    ) {
        self.shadowLift = shadowLift
        self.midtoneGamma = min(max(midtoneGamma, 0.25), 4)
        self.highlightGain = min(max(highlightGain, 0.25), 3)
        self.preserveHue = min(max(preserveHue, 0), 1)
    }

    public func colorShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(shadowLift), Float(midtoneGamma), Float(highlightGain), Float(preserveHue))
        )
        return ShaderCatalog.parametricCurvesLUT.shader(uniforms)
    }
}

public struct HDRToneMappingSuite: ColorSurfaceEffect {
    public enum Curve: UInt32, Hashable, CaseIterable, Sendable {
        case aces = 0
        case pbrNeutral = 1
        case reinhard = 2
    }

    public let curve: Curve
    public let exposureEV: CGFloat
    public let mixAmount: CGFloat

    public init(curve: Curve = .aces, exposureEV: CGFloat = 0, mixAmount: CGFloat = 1.0) {
        self.curve = curve
        self.exposureEV = exposureEV
        self.mixAmount = min(max(mixAmount, 0), 1)
    }

    public func colorShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            params0: SIMD4(Float(exposureEV), Float(mixAmount), 0, 0),
            mode: curve.rawValue,
        )
        return ShaderCatalog.hdrToneMap.shader(uniforms)
    }
}

public struct LocalToneAndClarity: LayerSurfaceEffect {
    public let radius: CGFloat
    public let clarity: CGFloat

    public init(radius: CGFloat = 8, clarity: CGFloat = 0.4) {
        self.radius = min(max(radius, 2), 24)
        self.clarity = min(max(clarity, -1), 2)
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effR = Float(radius) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(params0: SIMD4(effR, Float(clarity), 0, 0))
        return (ShaderCatalog.localToneClarity.shader(uniforms), CGSize(width: CGFloat(effR), height: CGFloat(effR)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WideGamutColorSpace {
    public static func wideGamut(gain: SIMD3<Float> = SIMD3(1, 1, 1), gamma: CGFloat = 1.0, gamutCompress: CGFloat = 0.25) -> WideGamutColorSpace {
        WideGamutColorSpace(gain: gain, gamma: gamma, gamutCompress: gamutCompress)
    }
}

extension SurfaceEffect where Self == PrimaryAndCDLGrade {
    public static func cdlGrade(
        slope: SIMD3<Float> = SIMD3(1, 1, 1),
        offset: SIMD3<Float> = .zero,
        power: SIMD3<Float> = SIMD3(1, 1, 1),
        saturation: CGFloat = 1.0,
    ) -> PrimaryAndCDLGrade {
        PrimaryAndCDLGrade(slope: slope, offset: offset, power: power, saturation: saturation)
    }
}

extension SurfaceEffect where Self == PerceptualColorMixer {
    public static func colorMixer(
        targetHue: CGFloat = 0.6,
        saturationShift: CGFloat = 0.2,
        luminanceShift: CGFloat = 0,
        tintColor: Color = .clear,
        tintAmount: CGFloat = 0,
    ) -> PerceptualColorMixer {
        PerceptualColorMixer(
            targetHue: targetHue,
            saturationShift: saturationShift,
            luminanceShift: luminanceShift,
            tintColor: tintColor,
            tintAmount: tintAmount,
        )
    }
}

extension SurfaceEffect where Self == ParametricCurvesAndLUTs {
    public static func parametricCurves(
        shadowLift: CGFloat = 0,
        midtoneGamma: CGFloat = 1.0,
        highlightGain: CGFloat = 1.0,
        preserveHue: CGFloat = 0.35,
    ) -> ParametricCurvesAndLUTs {
        ParametricCurvesAndLUTs(
            shadowLift: shadowLift,
            midtoneGamma: midtoneGamma,
            highlightGain: highlightGain,
            preserveHue: preserveHue,
        )
    }
}

extension SurfaceEffect where Self == HDRToneMappingSuite {
    public static func toneMap(_ curve: HDRToneMappingSuite.Curve = .aces, exposureEV: CGFloat = 0, mix: CGFloat = 1.0) -> HDRToneMappingSuite {
        HDRToneMappingSuite(curve: curve, exposureEV: exposureEV, mixAmount: mix)
    }
}

extension SurfaceEffect where Self == LocalToneAndClarity {
    public static func clarity(_ clarity: CGFloat = 0.4, radius: CGFloat = 8) -> LocalToneAndClarity {
        LocalToneAndClarity(radius: radius, clarity: clarity)
    }
}
