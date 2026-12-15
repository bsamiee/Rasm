public import CoreGraphics
internal import EffectsLayout
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public nonisolated enum ShaderTransition: Transition, Equatable, Sendable {
    public enum WipeWidth: Equatable, Sendable {
        case fraction(CGFloat)
        case points(CGFloat)

        fileprivate func fraction(of extent: CGFloat) -> Float {
            let value =
                switch self {
                case .fraction(let fraction): Float(fraction)
                case .points(let points): extent > 0 ? Float(points / extent) : 0
                }
            return value.isFinite ? max(0, value) : 0
        }
    }

    case liquidWipe(
        edge: Edge = .leading, amplitude: CGFloat = 0.06, refraction: CGFloat = 8, feather: WipeWidth = .fraction(0.04), meniscus: WipeWidth = .fraction(1.0 / 24.0), frequency: CGFloat = 6,
        seed: UInt32 = 71)
    case genie(targetX: CGFloat = 0.5, pinch: CGFloat = 0.92, lift: CGFloat = 0.85)
    case crosswarp(compression: CGFloat = 0.35, curvature: CGFloat = 0.15)
    case swirl(radius: CGFloat = 0.75, angle: Angle = .radians(8))
    case pixelate(maxBlockSize: CGFloat = 42)
    case radialSweep(feather: CGFloat = 0.06)
    case windDissolve(distance: CGFloat = 18, grain: CGFloat = 2, feather: CGFloat = 0.08, seed: UInt32 = 37)
    case geometricGrid(cellSize: CGFloat = 24, stagger: CGFloat = 0.4, feather: CGFloat = 0.04)
    case fluidDust(drift: CGFloat = 32, frequency: CGFloat = 5, seed: UInt32 = 91)
    case image(ImageTransition)

    internal enum Single: String, EffectFunction {
        case liquidWipe = "transition_liquid_wipe"
        case genieWarp = "transition_genie_warp"
        case crosswarp = "transition_crosswarp"
        case swirl = "transition_swirl"
        case pixelate = "transition_pixelate"
        case radialSweep = "transition_radial_sweep"
        case windDissolve = "transition_wind_dissolve"
        case geometricGrid = "transition_geometric_grid"
        case fluidDust = "transition_fluid_dust"

        var usage: Shader.UsageType {
            switch self {
            case .radialSweep, .geometricGrid: .colorEffect
            case .liquidWipe, .genieWarp, .crosswarp, .swirl, .pixelate, .windDissolve, .fluidDust: .layerEffect
            }
        }
    }

    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View {
        let colors: Set<Color> =
            switch self {
            case .image(let transition): transition.authoredColors
            case .liquidWipe, .genie, .crosswarp, .swirl, .pixelate, .radialSweep, .windDissolve, .geometricGrid, .fluidDust: []
            }
        content.modifier(AnimatedShaderTransition(transition: self, animatableData: phase.isIdentity ? 0 : 1)).environment(\.surfaceEffectColors, colors)
    }

    fileprivate func pass(progress: Float, context: EffectContext, budget: EffectBudget, size: CGSize) -> InlinePass {
        let p = CGFloat(progress)
        let direction: Float = context.isRTL ? -1 : 1
        func draw(_ function: Single, _ record: some BitwiseCopyable, _ reach: CGSize = .zero) -> InlinePass { EffectDraw(function, record, reach: reach).inline }
        func positive(_ value: CGFloat) -> Float { Float(value).isFinite ? max(0, Float(value)) : 0 }
        switch self {
        case .liquidWipe(let edge, let amplitude, let refraction, let feather, let meniscus, let frequency, let seed):
            let flow: SIMD2<Float> =
                switch edge {
                case .bottom: SIMD2(0, -1)
                case .top: SIMD2(0, 1)
                case .leading: SIMD2(direction, 0)
                case .trailing: SIMD2(-direction, 0)
                }
            let extent = flow.y == 0 ? size.width : size.height
            let band = meniscus.fraction(of: extent)
            let reach = band > 0 ? positive(refraction) : 0
            let record = LiquidWipe(
                flow: flow, progress: progress, amplitude: positive(amplitude), reach: reach, feather: feather.fraction(of: extent), band: band, frequency: positive(frequency), seed: seed)
            return draw(.liquidWipe, record, CGSize(width: CGFloat(abs(flow.x) * reach), height: CGFloat(abs(flow.y) * reach)))
        case .genie(let target, let pinch, let lift):
            let record = GenieWarp(
                progress: progress, target: transitionProgress(target), pinch: min(transitionProgress(pinch), Float(1).nextDown), lift: min(transitionProgress(lift), Float(1).nextDown))
            let span = p * CGFloat(0.5 * record.pinch + abs(record.target - 0.5))
            return draw(.genieWarp, record, CGSize(width: size.width * span, height: size.height * p * CGFloat(record.lift)))
        case .crosswarp(let compression, let curvature):
            let amount = min(transitionProgress(compression), Float(1).nextDown)
            let curve = positive(curvature)
            let offset = p * (0.5 + 0.5 * CGFloat(amount) * p) + CGFloat(curve) * 0.5 * abs(sin(.pi * p)) * (1 - CGFloat(amount) * p)
            return draw(.crosswarp, Crosswarp(progress: progress, direction: direction, compression: amount, curvature: curve), CGSize(width: size.width * offset, height: 0))
        case .swirl(let radius, let angle):
            let reach = max(Float.ulpOfOne, positive(radius))
            let radians = Float(angle.radians).isFinite ? Float(angle.radians) : 0
            let span = min(1, 2 * min(CGFloat(reach), sqrt(0.5)) * min(1, abs(CGFloat(radians)) * p * 0.5))
            return draw(.swirl, Swirl(progress: progress, radius: reach, angle: radians), CGSize(width: size.width * span, height: size.height * span))
        case .pixelate(let maxBlockSize):
            let block = 1 + (max(1, positive(maxBlockSize)) - 1) * abs(sin(.pi * progress))
            let reach = CGFloat(block) * 0.5
            return draw(.pixelate, Pixelate(progress: progress, block: block), CGSize(width: reach, height: reach))
        case .radialSweep(let feather): return draw(.radialSweep, RadialSweep(progress: progress, feather: positive(feather)))
        case .windDissolve(let distance, let grain, let feather, let seed):
            let reach = progress * positive(distance)
            let record = WindDissolve(progress: progress, direction: direction, reach: reach, grain: max(Float(context.pixelLength), positive(grain)), feather: positive(feather), seed: seed)
            return draw(.windDissolve, record, CGSize(width: CGFloat(reach), height: 0))
        case .geometricGrid(let cell, let stagger, let feather):
            return draw(.geometricGrid, GeometricGrid(progress: progress, cell: max(Float(context.pixelLength), positive(cell)), stagger: positive(stagger), feather: positive(feather)))
        case .fluidDust(let drift, let frequency, let seed):
            let reach = progress * positive(drift)
            return draw(.fluidDust, FluidDust(progress: progress, drift: reach, frequency: positive(frequency), seed: seed), CGSize(width: CGFloat(reach), height: CGFloat(reach)))
        case .image(let transition): return transition.pass(in: size, progress: p, destination: nil, context: context, budget: budget)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private nonisolated struct AnimatedShaderTransition: ViewModifier, Animatable {
    @Environment(\.surfaceEffectContext) private var context
    var policy = EffectPolicy()
    let transition: ShaderTransition
    var animatableData: Double

    @MainActor func body(content: Content) -> some View {
        let progress = transitionProgress(animatableData)
        let budget = policy.budget
        let spatial = policy.motion.permitsSpatialMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade
        let enabled = spatial && progress > 0
        return content.opacity(spatial ? 1 : 1 - Double(progress)).visualEffect { [transition, context] view, proxy in
            let pass = enabled ? transition.pass(progress: progress, context: context, budget: budget, size: proxy.size) : .disabled
            return view.applying(pass, isEnabled: enabled)
        }
    }
}
