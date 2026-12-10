public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct W3CCompositeAndBlend: ColorSurfaceEffect {
    public enum Mode: UInt32, Hashable, CaseIterable, Sendable {
        case normal = 0
        case multiply = 1
        case screen = 2
        case hardLight = 8
        case softLight = 9
        case colorDodge = 6
        case colorBurn = 7
        case darken = 4
        case lighten = 5
        case difference = 10
        case saturation = 13
        case luminosity = 15
    }

    public let color: Color
    public let opacity: CGFloat
    public let mode: Mode

    public init(color: Color, opacity: CGFloat = 0.5, mode: Mode = .normal) {
        self.color = color
        self.opacity = min(max(opacity, 0), 1)
        self.mode = mode
    }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        var rgba = context.resolveRGBA(color)
        rgba.w *= Float(opacity)
        let uniforms = EffectUniforms(primary: rgba, mode: mode.rawValue)
        return ShaderCatalog.w3cCompositeBlend.shader(uniforms)
    }
}

public struct FalseColorAndThermal: ColorSurfaceEffect {
    public let mixAmount: CGFloat

    public init(mixAmount: CGFloat = 1.0) {
        self.mixAmount = min(max(mixAmount, 0), 1)
    }

    public func colorShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(params0: SIMD4(Float(mixAmount), 0, 0, 0))
        return ShaderCatalog.falseColorThermal.shader(uniforms)
    }
}

public struct ChromaKeyAndMatte: ColorSurfaceEffect {
    public let keyColor: Color
    public let tolerance: CGFloat
    public let softness: CGFloat

    public init(keyColor: Color = .green, tolerance: CGFloat = 0.22, softness: CGFloat = 0.12) {
        self.keyColor = keyColor
        self.tolerance = max(0.02, tolerance)
        self.softness = max(0.02, softness)
    }

    public func colorShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(keyColor),
            params0: SIMD4(Float(tolerance), Float(softness), 0, 0),
        )
        return ShaderCatalog.chromaKeyMatte.shader(uniforms)
    }
}

public struct LensVignette: ColorSurfaceEffect {
    public let strength: CGFloat
    public let roundness: CGFloat

    public init(strength: CGFloat = 0.45, roundness: CGFloat = 1.0) {
        self.strength = min(max(strength, 0), 1)
        self.roundness = min(max(roundness, 0.25), 2)
    }

    public func colorShader(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> Shader {
        let uniforms = EffectUniforms(params0: SIMD4(Float(strength), Float(roundness), 0, 0))
        return ShaderCatalog.lensVignette.shader(uniforms)
    }
}

public struct ThresholdAndFloodFill: LayerSurfaceEffect {
    public enum Mode: UInt32, Hashable, CaseIterable, Sendable {
        case threshold = 0
        case edgeContour = 1
    }

    public let mode: Mode
    public let threshold: CGFloat
    public let softness: CGFloat
    public let foreground: Color
    public let background: Color

    public init(
        mode: Mode = .threshold,
        threshold: CGFloat = 0.5,
        softness: CGFloat = 0.05,
        foreground: Color = .white,
        background: Color = .black,
    ) {
        self.mode = mode
        self.threshold = min(max(threshold, 0.01), 0.99)
        self.softness = max(0.01, softness)
        self.foreground = foreground
        self.background = background
    }

    public func layerShader(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let uniforms = EffectUniforms(
            primary: context.resolveRGBA(foreground),
            secondary: context.resolveRGBA(background),
            params0: SIMD4(Float(threshold), Float(softness), 0, 0),
            mode: mode.rawValue,
        )
        let pad: CGSize = mode == .edgeContour ? CGSize(width: 1, height: 1) : .zero
        return (ShaderCatalog.thresholdEdgeMatte.shader(uniforms), pad)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == W3CCompositeAndBlend {
    public static func blend(_ color: Color, opacity: CGFloat = 0.5, mode: W3CCompositeAndBlend.Mode = .normal) -> W3CCompositeAndBlend {
        W3CCompositeAndBlend(color: color, opacity: opacity, mode: mode)
    }
}

extension SurfaceEffect where Self == FalseColorAndThermal {
    public static func falseColorThermal(mixAmount: CGFloat = 1.0) -> FalseColorAndThermal {
        FalseColorAndThermal(mixAmount: mixAmount)
    }
}

extension SurfaceEffect where Self == ChromaKeyAndMatte {
    public static func chromaKey(_ color: Color = .green, tolerance: CGFloat = 0.22, softness: CGFloat = 0.12) -> ChromaKeyAndMatte {
        ChromaKeyAndMatte(keyColor: color, tolerance: tolerance, softness: softness)
    }
}

extension SurfaceEffect where Self == LensVignette {
    public static func vignette(strength: CGFloat = 0.45, roundness: CGFloat = 1.0) -> LensVignette {
        LensVignette(strength: strength, roundness: roundness)
    }
}

extension SurfaceEffect where Self == ThresholdAndFloodFill {
    public static func threshold(mode: ThresholdAndFloodFill.Mode = .threshold, threshold: CGFloat = 0.5) -> ThresholdAndFloodFill {
        ThresholdAndFloodFill(mode: mode, threshold: threshold)
    }
}
