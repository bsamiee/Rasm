public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import ShaderABI
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct DualKawasePyramid: LayerSurfaceEffect, ComputeEffect {
    public let radius: CGFloat
    public let applyKarisFilter: Bool

    public init(radius: CGFloat = 12, applyKarisFilter: Bool = true) {
        self.radius = max(0, radius)
        self.applyKarisFilter = applyKarisFilter
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effectiveRadius = Float(radius) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(effectiveRadius, 0, 0, 0),
            flags: applyKarisFilter ? 0 : 1,
        )
        let pad = CGFloat(effectiveRadius) * 0.9
        return (ShaderCatalog.dualKawaseBlur.shader(uniforms), CGSize(width: pad, height: pad))
    }

    public func encode(
        source: any MTLTexture,
        destination: any MTLTexture,
        context _: EffectContext,
        budget: EffectBudget,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let uniforms = rasm_blur_uniforms(
            direction: SIMD2(1, 0),
            radius: Float(radius) * Float(budget.sampleScale),
            sigma: Float(max(1, radius * 0.45)),
            tap_count: UInt32(max(1, budget.maxBlurTaps)),
            flags: rasm_blur_flags(rawValue: applyKarisFilter ? 0 : 1),
        )
        try EffectLibrary.dispatchCompute(
            functionName: "blur_karis_downsample",
            label: "Effects.DualKawasePyramid",
            uniforms: uniforms,
            source: source,
            destination: destination,
            into: &graph,
        )
    }
}

public struct PairedGaussianBlur: LayerSurfaceEffect {
    public enum Axis: Hashable, CaseIterable, Sendable {
        case horizontal
        case vertical
        case diagonal
    }

    public let radius: CGFloat
    public let sigma: CGFloat?
    public let axis: Axis

    public init(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: Axis = .horizontal) {
        self.radius = max(0, radius)
        self.sigma = sigma.map { max(0.1, $0) }
        self.axis = axis
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let dir: SIMD2<Float> =
            switch axis {
                case .horizontal: SIMD2(1, 0)
                case .vertical: SIMD2(0, 1)
                case .diagonal: SIMD2(0.70710677, 0.70710677)
            }
        let scaledRadius = Float(radius) * Float(budget.sampleScale)
        let resolvedSigma = Float(sigma ?? max(radius * 0.42, 0.5))
        let uniforms = EffectUniforms(params0: SIMD4(scaledRadius, dir.x, dir.y, resolvedSigma))
        let pad = CGSize(width: CGFloat(abs(dir.x) * scaledRadius), height: CGFloat(abs(dir.y) * scaledRadius))
        return (ShaderCatalog.gaussianBlur.shader(uniforms), pad)
    }
}

public struct VariableMaskBlur: LayerSurfaceEffect {
    public let maxRadius: CGFloat
    public let center: UnitPoint
    public let maskExtent: CGSize
    public let cornerRadius: CGFloat
    public let feather: CGFloat
    public let invertMask: Bool

    public init(
        maxRadius: CGFloat = 16,
        center: UnitPoint = .center,
        maskExtent: CGSize = CGSize(width: 0.38, height: 0.38),
        cornerRadius: CGFloat = 24,
        feather: CGFloat = 0.25,
        invertMask: Bool = false,
    ) {
        self.maxRadius = max(0, maxRadius)
        self.center = center
        self.maskExtent = maskExtent
        self.cornerRadius = max(0, cornerRadius)
        self.feather = max(0.02, feather)
        self.invertMask = invertMask
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effective = Float(maxRadius) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(effective, Float(center.x), Float(center.y), 0),
            params1: SIMD4(Float(maskExtent.width), Float(maskExtent.height), Float(cornerRadius), Float(feather)),
            flags: invertMask ? 1 : 0,
        )
        return (ShaderCatalog.variableMaskBlur.shader(uniforms), CGSize(width: CGFloat(effective), height: CGFloat(effective)))
    }
}

public struct BackdropBlur: LayerSurfaceEffect {
    public let radius: CGFloat
    public let saturation: CGFloat
    public let tint: Color
    public let tintOpacity: CGFloat

    public init(
        radius: CGFloat = 20,
        saturation: CGFloat = 1.4,
        tint: Color = .clear,
        tintOpacity: CGFloat = 0,
    ) {
        self.radius = max(0, radius)
        self.saturation = max(0, saturation)
        self.tint = tint
        self.tintOpacity = min(max(tintOpacity, 0), 1)
    }

    public var degradesOnReduceTransparency: Bool { true }

    public func layerShader(in _: CGSize, context: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effective = context.reduceTransparency ? 0 : Float(radius) * Float(budget.sampleScale)
        var rgba = context.resolveRGBA(tint)
        rgba.w *= Float(tintOpacity)
        let uniforms = EffectUniforms(
            primary: rgba,
            params0: SIMD4(effective, Float(saturation), 0, 0),
        )
        return (ShaderCatalog.backdropBlur.shader(uniforms), CGSize(width: CGFloat(effective), height: CGFloat(effective)))
    }
}

public struct DirectionalRadialBlur: LayerSurfaceEffect {
    public enum Mode: UInt32, Hashable, CaseIterable, Sendable {
        case directional = 0
        case zoom = 1
        case spin = 2
    }

    public let mode: Mode
    public let strength: CGFloat
    public let angle: Angle
    public let center: UnitPoint

    public init(
        mode: Mode = .zoom,
        strength: CGFloat = 18,
        angle: Angle = .zero,
        center: UnitPoint = .center,
    ) {
        self.mode = mode
        self.strength = max(0, strength)
        self.angle = angle
        self.center = center
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let scaled = Float(strength) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(scaled, Float(center.x), Float(center.y), Float(angle.radians)),
            mode: mode.rawValue,
        )
        return (ShaderCatalog.directionalRadialBlur.shader(uniforms), CGSize(width: CGFloat(scaled), height: CGFloat(scaled)))
    }
}

public struct SpectralRainbowBlur: LayerSurfaceEffect {
    public let spread: CGFloat
    public let angle: Angle

    public init(spread: CGFloat = 10, angle: Angle = .zero) {
        self.spread = max(0, spread)
        self.angle = angle
    }

    public func layerShader(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> (shader: Shader, maxSampleOffset: CGSize) {
        let scaled = Float(spread) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(params0: SIMD4(scaled, Float(angle.radians), 0, 0))
        return (ShaderCatalog.spectralRainbowBlur.shader(uniforms), CGSize(width: CGFloat(scaled), height: CGFloat(scaled)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == DualKawasePyramid {
    public static func dualKawaseBlur(radius: CGFloat = 12, applyKarisFilter: Bool = true) -> DualKawasePyramid {
        DualKawasePyramid(radius: radius, applyKarisFilter: applyKarisFilter)
    }
}

extension SurfaceEffect where Self == PairedGaussianBlur {
    public static func gaussianBlur(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: PairedGaussianBlur.Axis = .horizontal) -> PairedGaussianBlur {
        PairedGaussianBlur(radius: radius, sigma: sigma, axis: axis)
    }
}

extension SurfaceEffect where Self == VariableMaskBlur {
    public static func variableMaskBlur(
        maxRadius: CGFloat = 16,
        center: UnitPoint = .center,
        maskExtent: CGSize = CGSize(width: 0.38, height: 0.38),
        cornerRadius: CGFloat = 24,
        feather: CGFloat = 0.25,
        invertMask: Bool = false,
    ) -> VariableMaskBlur {
        VariableMaskBlur(maxRadius: maxRadius, center: center, maskExtent: maskExtent, cornerRadius: cornerRadius, feather: feather, invertMask: invertMask)
    }
}

extension SurfaceEffect where Self == BackdropBlur {
    public static func backdropBlur(radius: CGFloat = 20, saturation: CGFloat = 1.4, tint: Color = .clear, tintOpacity: CGFloat = 0) -> BackdropBlur {
        BackdropBlur(radius: radius, saturation: saturation, tint: tint, tintOpacity: tintOpacity)
    }
}

extension SurfaceEffect where Self == DirectionalRadialBlur {
    public static func directionalBlur(
        mode: DirectionalRadialBlur.Mode = .zoom,
        strength: CGFloat = 18,
        angle: Angle = .zero,
        center: UnitPoint = .center,
    ) -> DirectionalRadialBlur {
        DirectionalRadialBlur(mode: mode, strength: strength, angle: angle, center: center)
    }
}

extension SurfaceEffect where Self == SpectralRainbowBlur {
    public static func spectralRainbowBlur(spread: CGFloat = 10, angle: Angle = .zero) -> SpectralRainbowBlur {
        SpectralRainbowBlur(spread: spread, angle: angle)
    }
}
