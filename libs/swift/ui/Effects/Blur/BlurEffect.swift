public import CoreGraphics
public import EffectsLayout
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum BlurFunction: String, EffectFunction {
    case gaussian = "gaussian_blur"
    case kawase = "kawase_blur"
    case field = "field_blur"
    case backdrop = "backdrop_blur"
    case directional = "directional_blur"
    case spectral = "spectral_blur"

    var usage: Shader.UsageType { .layerEffect }
}

public enum BlurEffect: DrawnEffect {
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

        fileprivate func reach(_ radius: Float) -> CGSize {
            let share = self == .both ? SIMD2(repeating: 1) : direction
            return CGSize(width: Double(radius) * share.x, height: Double(radius) * share.y)
        }

        internal var spatialOrder: [Self] { self == .both ? [.horizontal, .vertical] : [self] }
    }

    case dualKawase(radius: CGFloat = 12, applyKarisFilter: Bool = true, passes: Int = 2, edge: BlurEdge = .normalize)
    case gaussian(radius: CGFloat = 8, sigma: CGFloat? = nil, axis: GaussianAxis = .both, edge: BlurEdge = .transparent)
    case progressive(radius: Varying, edge: BlurEdge = .normalize)
    case backdrop(radius: CGFloat = 20, saturation: CGFloat = 1.4, tint: Color? = nil, tintOpacity: CGFloat = 0, falloff: CGFloat = 0.55, brightness: CGFloat = 1)
    case directional(mode: Smear = .zoom, strength: CGFloat = 18, angle: Angle = .zero, center: UnitPoint = .center, taper: CGFloat = 0, edge: BlurEdge = .clamp)
    case spectralRainbow(spread: CGFloat = 10, angle: Angle = .zero, edge: BlurEdge = .clamp)

    public var drivers: EffectDriver {
        switch self {
        case .progressive(let radius, _): radius.follows?.drivers ?? []
        case .dualKawase, .gaussian, .backdrop, .directional, .spectralRainbow: []
        }
    }

    public var degradesOnReduceTransparency: Bool {
        switch self {
        case .backdrop: true
        case .dualKawase, .gaussian, .progressive, .directional, .spectralRainbow: false
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .backdrop(_, _, let tint, _, _, _): Set([tint].compactMap(\.self))
        case .dualKawase, .gaussian, .progressive, .directional, .spectralRainbow: []
        }
    }

    // --- [DRAWING]

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        switch self {
        case .gaussian(let radius, let sigma, .both, let edge) where systemBlur(in: budget) == nil:
            GaussianAxis.both.spatialOrder.map { axis in
                .inline { size in Self.gaussian(radius: radius, sigma: sigma, axis: axis, edge: edge).inlinePass(in: size, context: context, budget: budget) }
            }
        case .progressive(let radius, let edge) where radius.follows?.needsLight != true:
            GaussianAxis.both.spatialOrder.map { axis in .inline { _ in Self.field(radius, along: axis, edge: edge, context: context, budget: budget).inline } }
        default: [.inline { size in inlinePass(in: size, context: context, budget: budget) }]
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        systemBlur(in: budget).map { sigma in .gaussianBlur(radius: sigma) } ?? draw(in: size, context: context, budget: budget).inline
    }

    private func systemBlur(in budget: EffectBudget) -> CGFloat? {
        switch self {
        case .gaussian(let radius, let sigma, .both, .transparent):
            let record = Self.gaussianRecord(radius: radius, sigma: sigma, axis: .both, edge: .transparent, budget: budget)
            return record.radius >= 2 * record.sigma ? CGFloat(record.sigma) : nil
        default: return nil
        }
    }

    public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        switch self {
        case .dualKawase(let radius, let karis, let passes, let edge):
            let reach = Self.reach(radius, budget)
            let octaves = 1 + log2(max(1, reach / Float(context.pixelLength))).rounded(.up)
            let record = KawaseBlurRecord(radius: reach, stages: min(Float(Self.kawasePassCount(passes, budget: budget)), octaves), karis: karis ? 1 : 0, edge: edge)
            return EffectDraw(BlurFunction.kawase, record, reach: Self.square(record.radius))
        case .gaussian(let radius, let sigma, let axis, let edge):
            let record = Self.gaussianRecord(radius: radius, sigma: sigma, axis: axis, edge: edge, budget: budget)
            return EffectDraw(BlurFunction.gaussian, record, reach: axis.reach(record.radius))
        case .progressive(let radius, let edge): return Self.field(radius, along: .both, edge: edge, context: context, budget: budget)
        case .backdrop(let radius, let saturation, let tint, let opacity, let falloff, let brightness):
            let record = Self.backdrop(radius: context.reduceTransparency ? 0 : radius, saturation: saturation, falloff: falloff, brightness: brightness, budget: budget)
            return EffectDraw(BlurFunction.backdrop, record, colors: [context.resolveColor(tint, fallback: \.surface, opacity: min(max(opacity, 0), 1))], reach: Self.square(record.radius))
        case .directional(let mode, let strength, let angle, let center, let taper, let edge):
            let record = Self.directional(mode: mode, strength: strength, angle: angle, center: center, taper: taper, edge: edge, budget: budget)
            let reach = mode == .straight ? CGPoint(x: abs(cos(angle.radians)), y: abs(sin(angle.radians))) : CGPoint(x: 1, y: 1)
            return EffectDraw(BlurFunction.directional, record, reach: CGSize(width: CGFloat(record.radius) * reach.x, height: CGFloat(record.radius) * reach.y))
        case .spectralRainbow(let spread, let angle, let edge):
            let record = Self.spectral(spread: spread, angle: angle, edge: edge, budget: budget)
            return EffectDraw(BlurFunction.spectral, record, reach: CGSize(width: CGFloat(abs(record.axis.x)), height: CGFloat(abs(record.axis.y))))
        }
    }

    private static func field(_ radius: Varying, along axis: GaussianAxis, edge: BlurEdge, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let record = FieldBlurRecord(
            radius: radius.record(at: context.time, scale: budget.sampleScale), direction: SIMD2(axis.direction), taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
        return EffectDraw(BlurFunction.field, record, images: [radius.follows?.picture?.image], reach: axis.reach(abs(record.radius.value)))
    }

    private static func square(_ side: Float) -> CGSize { CGSize(width: CGFloat(side), height: CGFloat(side)) }

    // --- [RECORDS]

    internal static func reach(_ radius: CGFloat, _ budget: EffectBudget) -> Float {
        let points = Float(radius * budget.sampleScale)
        return points.isFinite ? max(0, points) : 0
    }

    internal static func gaussianRecord(radius: CGFloat, sigma: CGFloat?, axis: GaussianAxis, edge: BlurEdge, budget: EffectBudget) -> GaussianBlurRecord {
        GaussianBlurRecord(
            direction: SIMD2(axis.direction), radius: reach(radius, budget), sigma: Float(max(0.1, sigma ?? max(radius * 0.42, 0.5)) * budget.sampleScale), taps: Float(max(1, budget.maxBlurTaps)),
            edge: edge)
    }

    internal static func backdrop(radius: CGFloat, saturation: CGFloat, falloff: CGFloat, brightness: CGFloat, budget: EffectBudget) -> BackdropBlurRecord {
        let gain = Float(brightness)
        return BackdropBlurRecord(
            radius: reach(radius, budget), saturation: saturation.isFinite ? Float(max(0, saturation)) : 1, brightness: gain.isFinite ? max(0, gain) : 1, falloff: Float(min(max(falloff, 0.1), 1)),
            taps: Float(max(1, budget.maxBlurTaps)))
    }

    internal static func directional(mode: Smear, strength: CGFloat, angle: Angle, center: UnitPoint, taper: CGFloat, edge: BlurEdge, budget: EffectBudget) -> DirectionalBlurRecord {
        DirectionalBlurRecord(
            center: SIMD2(Float(center.x), Float(center.y)), radius: reach(strength, budget), angle: Float(angle.radians), taper: Float(min(max(0, taper), 1)), smear: mode,
            taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
    }

    internal static func spectral(spread: CGFloat, angle: Angle, edge: BlurEdge, budget: EffectBudget) -> SpectralBlurRecord {
        SpectralBlurRecord(axis: reach(spread, budget) * SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
    }

    internal static func kawasePassCount(_ passes: Int, budget: EffectBudget) -> Int { min(max(1, passes), max(1, budget.maxBlurTaps / 2)) }
}
