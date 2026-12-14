public import CoreGraphics
internal import EffectsLayout
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum BlurFunction: String, EffectFunction {
    case gaussian = "gaussian_blur"
    case kawase = "kawase_blur"
    case mask = "mask_blur"
    case field = "field_blur"
    case maskedField = "masked_field_blur"
    case backdrop = "backdrop_blur"
    case directional = "directional_blur"
    case spectral = "spectral_blur"

    var usage: Shader.UsageType { .layerEffect }
    var readsImage: Bool { self == .maskedField }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum BlurEffect: InlineSurfaceEffect, ComputeEffect {
    public enum GaussianAxis: CaseIterable, Sendable {
        case both
        case horizontal
        case vertical
        case diagonal

        internal var direction: SIMD2<Double> {
            switch self {
            case .both: .zero
            case .horizontal: SIMD2(1, 0)
            case .vertical: SIMD2(0, 1)
            case .diagonal: SIMD2(repeating: 0.5.squareRoot())
            }
        }

        internal var spatialOrder: [Self] { self == .both ? [.horizontal, .vertical] : [self] }
    }

    public enum DirectionalMode: CaseIterable, Sendable {
        case directional
        case zoom
        case spin

        fileprivate var smear: Smear {
            switch self {
            case .directional: .straight
            case .zoom: .zoom
            case .spin: .spin
            }
        }
    }

    public enum SourceEdge: CaseIterable, Sendable {
        case transparent
        case clamp
        case normalize

        internal var code: BlurEdge {
            switch self {
            case .transparent: .transparent
            case .clamp: .clamp
            case .normalize: .normalize
            }
        }
    }

    case dualKawase(radius: CGFloat = 12, applyKarisFilter: Bool = true, passes: Int = 2, edge: SourceEdge = .transparent)
    case gaussian(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: GaussianAxis = .both, edge: SourceEdge = .transparent)
    case variableMask(
        maxRadius: CGFloat = 16, center: UnitPoint = .center, maskExtent: CGSize = CGSize(width: 0.38, height: 0.38), cornerRadius: CGFloat = 24, feather: CGFloat = 0.25, invertMask: Bool = false)
    case variableRadius(maxRadius: CGFloat, field: CoverageField = CoverageField(), edge: SourceEdge = .normalize)
    case backdrop(radius: CGFloat = 20, saturation: CGFloat = 1.4, tint: Color? = nil, tintOpacity: CGFloat = 0)
    case directional(mode: DirectionalMode = .zoom, strength: CGFloat = 18, angle: Angle = .zero, center: UnitPoint = .center)
    case spectralRainbow(spread: CGFloat = 10, angle: Angle = .zero)

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .backdrop: true
        case .dualKawase, .gaussian, .variableMask, .variableRadius, .directional, .spectralRainbow: false
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .backdrop(_, _, let tint, _): Set([tint].compactMap(\.self))
        case .dualKawase, .gaussian, .variableMask, .variableRadius, .directional, .spectralRainbow: []
        }
    }

    public struct Spatial: SurfaceEffect {
        fileprivate let filter: BlurEffect

        public var degradesOnReduceTransparency: Bool { filter.degradesOnReduceTransparency }

        public var authoredColors: Set<Color> { filter.authoredColors }

        public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { filter.spatialPasses(context: context, budget: budget) }
    }

    public var spatial: Spatial { Spatial(filter: self) }

    private func spatialPasses(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        switch self {
        case .gaussian(let radius, let sigma, let axis, let edge):
            return axis.spatialOrder.map { axis in .inline { _ in Self.gaussian(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget).inline } }
        case .dualKawase(let radius, let karis, let passes, let edge):
            let count = Self.kawasePassCount(passes, budget: budget)
            let variance = (0..<count).reduce(0.0) { sum, index in sum + exp2(2 * Double(index - count + 1)) }
            return (0..<count).map { index in
                let reach = max(0, radius) * exp2(Double(index - count + 1)) / variance.squareRoot()
                return .inline { _ in Self.kawase(radius: reach, passes: 1, karis: karis && index == 0, edge: edge, budget: budget).inline }
            }
        case .variableMask, .variableRadius, .backdrop, .directional, .spectralRainbow: return [.inline { size in inlinePass(in: size, context: context, budget: budget) }]
        }
    }

    // --- [VIEWS]

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass { draw(context: context, budget: budget).inline }

    private func draw(context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let taps = Float(max(1, budget.maxBlurTaps))
        switch self {
        case .dualKawase(let radius, let karis, let passes, let edge):
            return Self.kawase(radius: radius, passes: Self.kawasePassCount(passes, budget: budget), karis: karis, edge: edge, budget: budget)
        case .gaussian(let radius, let sigma, let axis, let edge): return Self.gaussian(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget)
        case .variableMask(let radius, let center, let extent, let corner, let feather, let inverted):
            let record = Self.mask(radius: radius, center: center, extent: extent, corner: corner, feather: feather, inverted: inverted, budget: budget)
            return EffectDraw(BlurFunction.mask, record, reach: Self.square(record.radius))
        case .variableRadius(let radius, let field, let edge):
            let reach = Self.reach(radius, budget)
            let record = FieldBlurRecord(coverage: field.record, radius: reach.isFinite ? reach : 0, taps: taps, edge: edge.code)
            return EffectDraw(field.image == nil ? BlurFunction.field : .maskedField, record, image: field.image, reach: Self.square(record.radius))
        case .backdrop(let radius, let saturation, let tint, let opacity):
            let record = Self.backdrop(radius: context.reduceTransparency ? 0 : radius, saturation: saturation, budget: budget)
            return EffectDraw(BlurFunction.backdrop, record, colors: [context.resolveColor(tint, fallback: \.surface, opacity: min(max(opacity, 0), 1))], reach: Self.square(record.radius))
        case .directional(let mode, let strength, let angle, let center):
            let record = Self.directional(mode: mode, strength: strength, angle: angle, center: center, budget: budget)
            return EffectDraw(BlurFunction.directional, record, reach: Self.square(record.radius))
        case .spectralRainbow(let spread, let angle):
            let record = Self.spectral(spread: spread, angle: angle, budget: budget)
            return EffectDraw(BlurFunction.spectral, record, reach: CGSize(width: CGFloat(abs(record.axis.x)), height: CGFloat(abs(record.axis.y))))
        }
    }

    private static func gaussian(radius: CGFloat, sigma: CGFloat?, axis: GaussianAxis, edge: SourceEdge, budget: EffectBudget) -> EffectDraw {
        let record = gaussianRecord(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget)
        let direction = axis == .both ? SIMD2(repeating: 1) : record.direction
        return EffectDraw(BlurFunction.gaussian, record, reach: CGSize(width: CGFloat(record.radius * direction.x), height: CGFloat(record.radius * direction.y)))
    }

    private static func kawase(radius: CGFloat, passes: Int, karis: Bool, edge: SourceEdge, budget: EffectBudget) -> EffectDraw {
        let record = KawaseBlurRecord(radius: reach(radius, budget), stages: Float(passes), karis: karis ? 1 : 0, edge: edge.code)
        return EffectDraw(BlurFunction.kawase, record, reach: square(record.radius))
    }

    // --- [RECORDS]

    internal static func reach(_ radius: CGFloat, _ budget: EffectBudget) -> Float { Float(max(0, radius) * budget.sampleScale) }

    internal static func gaussianRecord(radius: CGFloat, sigma: CGFloat?, axis: GaussianAxis, edge: SourceEdge, budget: EffectBudget) -> GaussianBlurRecord {
        GaussianBlurRecord(
            direction: SIMD2(axis.direction), radius: reach(radius, budget), sigma: Float(max(0.1, sigma ?? max(radius * 0.42, 0.5)) * budget.sampleScale), taps: Float(max(1, budget.maxBlurTaps)),
            edge: edge.code)
    }

    internal static func mask(radius: CGFloat, center: UnitPoint, extent: CGSize, corner: CGFloat, feather: CGFloat, inverted: Bool, budget: EffectBudget) -> MaskBlurRecord {
        MaskBlurRecord(
            center: SIMD2(Float(center.x), Float(center.y)), halfExtent: SIMD2(Float(extent.width), Float(extent.height)), radius: reach(radius, budget), taps: Float(max(1, budget.maxBlurTaps)),
            corner: Float(max(0, corner)), feather: Float(max(0.02, feather)), inverted: inverted ? 1 : 0)
    }

    internal static func backdrop(radius: CGFloat, saturation: CGFloat, budget: EffectBudget) -> BackdropBlurRecord {
        BackdropBlurRecord(radius: reach(radius, budget), saturation: Float(min(max(0, saturation), 2)), taps: Float(max(1, budget.maxBlurTaps) + 2))
    }

    internal static func directional(mode: DirectionalMode, strength: CGFloat, angle: Angle, center: UnitPoint, budget: EffectBudget) -> DirectionalBlurRecord {
        DirectionalBlurRecord(
            center: SIMD2(Float(center.x), Float(center.y)), radius: reach(strength, budget), angle: Float(angle.radians), taps: Float(max(1, budget.maxBlurTaps) + 1), smear: mode.smear)
    }

    internal static func spectral(spread: CGFloat, angle: Angle, budget: EffectBudget) -> SpectralBlurRecord {
        SpectralBlurRecord(axis: reach(spread, budget) * SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))))
    }

    internal static func kawasePassCount(_ passes: Int, budget: EffectBudget) -> Int { min(max(1, passes), max(1, budget.maxBlurTaps / 2)) }

    private static func square(_ side: Float) -> CGSize { CGSize(width: CGFloat(side), height: CGFloat(side)) }
}
