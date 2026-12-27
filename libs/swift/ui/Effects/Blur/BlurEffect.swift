public import CoreGraphics
public import EffectsLayout
internal import Interface
internal import MemberwiseInit
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum BlurFunction: String, EffectFunction {
    case kawase = "kawase_blur"
    case field = "field_blur"
    case backdrop = "backdrop_blur"
    case directional = "directional_blur"

    var usage: Shader.UsageType { .layerEffect }
}

public protocol SurfaceBlurEffect: DrawnEffect { func recipe(in size: CGSize, context: EffectContext, budget: EffectBudget) throws(RenderingError) -> BlurEffect.Recipe }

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
        public var edge: shader_blur_edge = .normalize

        private func count(in budget: EffectBudget) -> Int { min(max(1, passes), max(1, budget.maxBlurTaps / 2)) }

        public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let reach = BlurEffect.reach(radius)
            let octaves = 1 + log2(max(1, reach / Float(context.pixelLength))).rounded(.up)
            let record = shader_kawase_blur(radius: reach, stages: min(Float(count(in: budget)), octaves), karis: applyKarisFilter ? 1 : 0, edge: edge)
            return EffectDraw(BlurFunction.kawase, record, reach: .square(record.radius))
        }

        public func recipe(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> Recipe {
            let reach = BlurEffect.reach(radius)
            return Recipe(passes: reach < 0.25 ? .copy : .kawase(radius: reach, passes: count(in: budget), karis: applyKarisFilter), scalars: [reach], edge: edge)
        }
    }

    @MemberwiseInit(.public) public struct Gaussian: SurfaceBlurEffect {
        public var radius: CGFloat = 8
        public var sigma: CGFloat? = nil
        public var axis: GaussianAxis = .both
        public var edge: shader_blur_edge = .transparent

        public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
            let axes = systemSigma == nil ? axis.spatialOrder : [axis]
            return axes.map { axis in .inline { size in with { blur in blur.axis = axis }.inlinePass(in: size, context: context, budget: budget) } }
        }

        public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
            systemSigma.map { sigma in .gaussianBlur(radius: sigma) } ?? draw(in: size, context: context, budget: budget).inline
        }

        private var deviation: Float { Float(max(0.1, sigma ?? max(radius * 0.42, 0.5))) }

        private var systemSigma: CGFloat? { axis == .both && edge == .transparent && BlurEffect.reach(radius) >= 2 * deviation ? CGFloat(deviation) : nil }

        private func record(along axis: GaussianAxis, budget: EffectBudget) -> shader_field_blur {
            let reach = BlurEffect.reach(radius)
            return shader_field_blur(
                radius: Varying(Double(reach)).record(at: 0), direction: SIMD2(axis.direction), deviation: deviation / max(reach, .leastNormalMagnitude), taps: Float(max(1, budget.maxBlurTaps)),
                edge: edge)
        }

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(along: axis, budget: budget)
            return EffectDraw(BlurFunction.field, record, reach: axis.reach(record.radius.value))
        }

        public func recipe(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> Recipe {
            let records = axis.spatialOrder.map { axis in record(along: axis, budget: budget) }
            let reach = BlurEffect.reach(radius)
            let passes: Recipe.Passes =
                switch records.first {
                case _ where reach < 0.25: .copy
                case _ where axis == .both: .single(.init(.field, record(along: .both, budget: budget)), support: deviation)
                default: .axes(records)
                }
            return Recipe(passes: passes, scalars: [reach, deviation])
        }
    }

    @MemberwiseInit(.public) public struct Progressive: SurfaceBlurEffect {
        public var radius: Varying
        public var edge: shader_blur_edge = .normalize
        public var deviation: CGFloat = 0.5

        public var drivers: EffectDriver { radius.follows?.drivers ?? [] }

        public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
            let axes = radius.follows?.needsLight == true ? [.both] : GaussianAxis.both.spatialOrder
            return axes.map { axis in .inline { size in draw(along: axis, in: size, context: context, budget: budget).inline } }
        }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw { draw(along: .both, in: size, context: context, budget: budget) }

        private func record(along axis: GaussianAxis, context: EffectContext, budget: EffectBudget) -> shader_field_blur {
            shader_field_blur(
                radius: radius.record(at: context.time), direction: SIMD2(axis.direction), deviation: Float(min(max(deviation, 0.01), 1)), taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
        }

        private func draw(along axis: GaussianAxis, in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(along: axis, context: context, budget: budget)
            return EffectDraw(BlurFunction.field, record, images: [radius.follows?.picture(in: size)?.image], reach: axis.reach(abs(record.radius.value)))
        }

        public func recipe(in _: CGSize, context: EffectContext, budget: EffectBudget) -> Recipe {
            let record = record(along: .both, context: context, budget: budget)
            let (reach, coverage) = (abs(record.radius.value), record.radius.coverage)
            return Recipe(
                passes: reach < 0.25 ? .copy : .single(.init(.field, record), support: reach * record.deviation),
                scalars: [reach, record.radius.least, record.deviation, coverage.shape.x, coverage.shape.y, coverage.shape.z, coverage.shape.w, coverage.radius, coverage.feather],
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

        private func record(radius: CGFloat, budget: EffectBudget) -> shader_backdrop_blur {
            shader_backdrop_blur(
                radius: BlurEffect.reach(radius), saturation: saturation.isFinite ? Float(max(0, saturation)) : 1, brightness: brightness.isFinite ? Float(max(0, brightness)) : 1,
                falloff: Float(min(max(falloff, 0.1), 1)), taps: Float(max(1, budget.maxBlurTaps)))
        }

        private func wash(in context: EffectContext) -> SIMD4<Float> { context.resolveColor(tint, fallback: \.surface, opacity: min(max(tintOpacity, 0), 1)) }

        public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(radius: context.reduceTransparency ? 0 : radius, budget: budget)
            return EffectDraw(BlurFunction.backdrop, record, colors: [wash(in: context)], reach: .square(record.radius))
        }

        public func recipe(in _: CGSize, context: EffectContext, budget: EffectBudget) -> Recipe {
            let record = record(radius: radius, budget: budget)
            let color = EffectContext.convertLinearDisplayP3(wash(in: context), to: .extendedLinearSRGB)
            let neutral = record.radius < 0.25 && record.saturation == 1 && record.brightness == 1 && color.w == 0
            return Recipe(
                passes: neutral ? .copy : .single(.init(.backdrop, record), support: record.radius * record.falloff), scalars: [record.radius, record.saturation, record.falloff, record.brightness],
                tint: color)
        }
    }

    @MemberwiseInit(.public) public struct Directional: SurfaceBlurEffect {
        public var travel: CGFloat = 0
        public var angle: Angle = .zero
        public var zoom: CGFloat = 18
        public var spin: CGFloat = 0
        public var center: UnitPoint = .center
        public var order: CGFloat = 1
        public var roundness: CGFloat = 1
        public var taper: CGFloat = 0
        public var dispersion: CGFloat = 0
        public var edge: shader_blur_edge = .clamp

        private func record(in budget: EffectBudget) -> shader_directional_blur {
            shader_directional_blur(
                travel: BlurEffect.signed(travel) * angle.direction, center: SIMD2(Float(center.x), Float(center.y)), zoom: BlurEffect.signed(zoom), spin: BlurEffect.signed(spin),
                order: Float(min(max(order, 0), 8)), roundness: Float(min(max(roundness, 0), 1)), taper: Float(min(max(taper, 0), 1)), dispersion: Float(min(max(dispersion, 0), 1)),
                taps: Float(max(1, budget.maxBlurTaps)), edge: edge)
        }

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(in: budget)
            let turned = hypot(record.zoom, record.spin)
            return EffectDraw(BlurFunction.directional, record, reach: CGSize(width: CGFloat(abs(record.travel.x) + turned), height: CGFloat(abs(record.travel.y) + turned)))
        }

        public func recipe(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> Recipe {
            let record = record(in: budget)
            let longest = max(abs(record.travel.x), abs(record.travel.y)) + hypot(record.zoom, record.spin)
            return Recipe(passes: longest < 0.1 ? .copy : .single(.init(.directional, record)), scalars: [record.travel.x, record.travel.y, record.zoom, record.spin, record.center.x, record.center.y])
        }
    }

    fileprivate static func signed(_ length: CGFloat) -> Float { Float(length).isFinite ? Float(length) : 0 }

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
extension SurfaceEffect where Self == BlurEffect.Directional {
    public static var directional: Self { Self() }
    public static var spectralRainbow: Self { Self(travel: 10, zoom: 0, dispersion: 1) }
}
