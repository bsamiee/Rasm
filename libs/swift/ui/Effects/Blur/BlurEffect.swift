public import CoreGraphics
public import EffectsLayout
internal import Interface
internal import MemberwiseInit
public import Rendering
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

public protocol SurfaceBlurEffect: DrawnEffect { func recipe(context: EffectContext, budget: EffectBudget) throws(RenderingError) -> BlurEffect.Recipe }

public enum BlurEffect: Sendable {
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

    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct DualKawase: SurfaceBlurEffect {
        public var radius: CGFloat = 12
        public var applyKarisFilter: Bool = true
        public var passes: Int = 2
        public var edge: BlurEdge = .normalize

        private func count(in budget: EffectBudget) -> Int { min(max(1, passes), max(1, budget.maxBlurTaps / 2)) }

        public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let reach = BlurEffect.reach(radius)
            let octaves = 1 + log2(max(1, reach / Float(context.pixelLength))).rounded(.up)
            let record = KawaseBlurRecord(radius: reach, stages: min(Float(count(in: budget)), octaves), karis: applyKarisFilter ? 1 : 0, edge: edge)
            return EffectDraw(BlurFunction.kawase, record, reach: .square(record.radius))
        }

        public func recipe(context _: EffectContext, budget: EffectBudget) -> Recipe {
            let reach = BlurEffect.reach(radius)
            return Recipe(passes: reach < 0.25 ? .copy : .kawase(radius: reach, passes: count(in: budget), karis: applyKarisFilter), scalars: [reach], edge: edge)
        }
    }

    @MemberwiseInit(.public) public struct Gaussian: SurfaceBlurEffect {
        public var radius: CGFloat = 8
        public var sigma: CGFloat? = nil
        public var axis: GaussianAxis = .both
        public var edge: BlurEdge = .transparent

        public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
            let axes = systemSigma(in: budget) == nil ? axis.spatialOrder : [axis]
            return axes.map { axis in .inline { size in with { blur in blur.axis = axis }.inlinePass(in: size, context: context, budget: budget) } }
        }

        public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
            systemSigma(in: budget).map { sigma in .gaussianBlur(radius: sigma) } ?? draw(in: size, context: context, budget: budget).inline
        }

        private func systemSigma(in budget: EffectBudget) -> CGFloat? {
            let record = record(along: axis, budget: budget)
            return axis == .both && edge == .transparent && record.radius >= 2 * record.sigma ? CGFloat(record.sigma) : nil
        }

        private func record(along axis: GaussianAxis, budget: EffectBudget) -> GaussianBlurRecord {
            GaussianBlurRecord(
                direction: SIMD2(axis.direction), radius: BlurEffect.reach(radius), sigma: Float(max(0.1, sigma ?? max(radius * 0.42, 0.5))), taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
        }

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(along: axis, budget: budget)
            return EffectDraw(BlurFunction.gaussian, record, reach: axis.reach(record.radius))
        }

        public func recipe(context: EffectContext, budget: EffectBudget) -> Recipe {
            let records = axis.spatialOrder.map { axis in record(along: axis, budget: budget) }
            let reach = BlurEffect.reach(radius)
            let passes: Recipe.Passes =
                switch records.first {
                case _ where reach < 0.25: .copy
                case let gaussian? where axis == .both && reach > 2 * gaussian.taps * Float(context.pixelLength):
                    .single(
                        .init(.field, FieldBlurRecord(radius: Varying(Double(2 * gaussian.sigma)).record(at: context.time), direction: .zero, taps: gaussian.taps, edge: gaussian.edge)),
                        support: gaussian.sigma)
                default: .gaussian(records)
                }
            return Recipe(passes: passes, scalars: [reach] + records.map(\.sigma))
        }
    }

    @MemberwiseInit(.public) public struct Progressive: SurfaceBlurEffect {
        public var radius: Varying
        public var edge: BlurEdge = .normalize

        public var drivers: EffectDriver { radius.follows?.drivers ?? [] }

        public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
            let axes = radius.follows?.needsLight == true ? [.both] : GaussianAxis.both.spatialOrder
            return axes.map { axis in .inline { size in draw(along: axis, in: size, context: context, budget: budget).inline } }
        }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw { draw(along: .both, in: size, context: context, budget: budget) }

        private func record(along axis: GaussianAxis, context: EffectContext, budget: EffectBudget) -> FieldBlurRecord {
            FieldBlurRecord(radius: radius.record(at: context.time), direction: SIMD2(axis.direction), taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
        }

        private func draw(along axis: GaussianAxis, in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(along: axis, context: context, budget: budget)
            return EffectDraw(BlurFunction.field, record, images: [radius.follows?.picture(in: size)?.image], reach: axis.reach(abs(record.radius.value)))
        }

        public func recipe(context: EffectContext, budget: EffectBudget) -> Recipe {
            let record = record(along: .both, context: context, budget: budget)
            let (reach, coverage) = (abs(record.radius.value), record.radius.coverage)
            return Recipe(
                passes: reach < 0.25 ? .copy : .single(.init(.field, record), support: reach * 0.5),
                scalars: [reach, record.radius.least, coverage.shape.x, coverage.shape.y, coverage.shape.z, coverage.shape.w, coverage.radius, coverage.feather],
                field: reach >= 0.25 && radius.follows?.readsPicture == true ? .required : .optional, fit: radius.follows?.picture(in: CGSize(width: 1, height: 1))?.fit)
        }
    }

    @MemberwiseInit(.public) public struct Backdrop: SurfaceBlurEffect {
        public var radius: CGFloat = 20
        public var saturation: CGFloat = 1.4
        public var tint: Color? = nil
        public var tintOpacity: CGFloat = 0
        public var falloff: CGFloat = 0.55
        public var brightness: CGFloat = 1

        public var degradesOnReduceTransparency: Bool { true }
        public var authoredColors: Set<Color> { .stated(tint) }

        private func record(radius: CGFloat, budget: EffectBudget) -> BackdropBlurRecord {
            BackdropBlurRecord(
                radius: BlurEffect.reach(radius), saturation: saturation.isFinite ? Float(max(0, saturation)) : 1, brightness: brightness.isFinite ? Float(max(0, brightness)) : 1,
                falloff: Float(min(max(falloff, 0.1), 1)), taps: Float(max(1, budget.maxBlurTaps)))
        }

        private func wash(in context: EffectContext) -> SIMD4<Float> { context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)) }

        public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(radius: context.reduceTransparency ? 0 : radius, budget: budget)
            return EffectDraw(BlurFunction.backdrop, record, colors: [wash(in: context)], reach: .square(record.radius))
        }

        public func recipe(context: EffectContext, budget: EffectBudget) -> Recipe {
            let record = record(radius: radius, budget: budget)
            let color = EffectContext.convertLinearDisplayP3(wash(in: context), to: .extendedLinearSRGB)
            let neutral = record.radius < 0.25 && record.saturation == 1 && record.brightness == 1 && color.w == 0
            return Recipe(
                passes: neutral ? .copy : .single(.init(.backdrop, record), support: record.radius * record.falloff), scalars: [record.radius, record.saturation, record.falloff, record.brightness],
                tint: color)
        }
    }

    @MemberwiseInit(.public) public struct Directional: SurfaceBlurEffect {
        public var mode: Smear = .zoom
        public var strength: CGFloat = 18
        public var angle: Angle = .zero
        public var center: UnitPoint = .center
        public var taper: CGFloat = 0
        public var edge: BlurEdge = .clamp

        private func record(in budget: EffectBudget) -> DirectionalBlurRecord {
            DirectionalBlurRecord(
                center: SIMD2(Float(center.x), Float(center.y)), radius: BlurEffect.reach(strength), angle: Float(angle.radians), taper: Float(min(max(0, taper), 1)), smear: mode,
                taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
        }

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(in: budget)
            let reach = mode == .straight ? CGPoint(x: abs(cos(angle.radians)), y: abs(sin(angle.radians))) : CGPoint(x: 1, y: 1)
            return EffectDraw(BlurFunction.directional, record, reach: CGSize(width: CGFloat(record.radius) * reach.x, height: CGFloat(record.radius) * reach.y))
        }

        public func recipe(context _: EffectContext, budget: EffectBudget) -> Recipe {
            let record = record(in: budget)
            return Recipe(passes: record.radius < 0.25 ? .copy : .single(.init(.directional, record)), scalars: [record.radius, record.center.x, record.center.y, record.angle, record.taper])
        }
    }

    @MemberwiseInit(.public) public struct SpectralRainbow: SurfaceBlurEffect {
        public var spread: CGFloat = 10
        public var angle: Angle = .zero
        public var edge: BlurEdge = .clamp

        private func record(in budget: EffectBudget) -> SpectralBlurRecord {
            SpectralBlurRecord(axis: BlurEffect.reach(spread) * SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
        }

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(in: budget)
            return EffectDraw(BlurFunction.spectral, record, reach: CGSize(width: CGFloat(abs(record.axis.x)), height: CGFloat(abs(record.axis.y))))
        }

        public func recipe(context _: EffectContext, budget: EffectBudget) -> Recipe {
            let record = record(in: budget)
            return Recipe(passes: BlurEffect.reach(spread) < 0.1 ? .copy : .single(.init(.spectral, record)), scalars: [record.axis.x, record.axis.y])
        }
    }

    fileprivate static func reach(_ radius: CGFloat) -> Float { Float(radius).isFinite ? max(0, Float(radius)) : 0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == BlurEffect.DualKawase { public static var dualKawase: Self { Self() } }
extension SurfaceEffect where Self == BlurEffect.Gaussian {
    public static var gaussian: Self { Self() }
    public static func gaussian(radius: CGFloat) -> Self { Self(radius: radius) }
}
extension SurfaceEffect where Self == BlurEffect.Progressive { public static func progressive(radius: Varying) -> Self { Self(radius: radius) } }
extension SurfaceEffect where Self == BlurEffect.Backdrop {
    public static var backdrop: Self { Self() }
    public static func backdrop(radius: CGFloat) -> Self { Self(radius: radius) }
}
extension SurfaceEffect where Self == BlurEffect.Directional { public static var directional: Self { Self() } }
extension SurfaceEffect where Self == BlurEffect.SpectralRainbow { public static var spectralRainbow: Self { Self() } }
