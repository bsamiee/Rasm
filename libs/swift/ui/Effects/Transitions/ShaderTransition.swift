public import CoreGraphics
internal import EffectsLayout
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShaderTransition: Transition, Equatable, Sendable {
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

    public enum Kind: Equatable, Sendable {
        case liquidWipe(edge: Edge = .leading, amplitude: CGFloat = 0.06, refraction: CGFloat = 8, feather: WipeWidth = .fraction(0.04), meniscus: WipeWidth = .fraction(1.0 / 24.0))
        case genie(targetX: CGFloat = 0.5)
        case crosswarp
        case swirl(radius: CGFloat = 0.75)
        case pixellate(maxBlockSize: CGFloat = 42)
        case radialSweep(feather: CGFloat = 0.06)
        case windDissolve
        case geometricGrid(cellSize: CGFloat = 24)
        case fluidDust(drift: CGFloat = 32)
        case image(ImageTransition)
    }

    internal nonisolated enum Single: String, EffectFunction {
        case liquidWipe = "transition_liquid_wipe"
        case genieWarp = "transition_genie_warp"
        case crosswarp = "transition_crosswarp"
        case swirl = "transition_swirl"
        case pixellate = "transition_pixellate"
        case radialSweep = "transition_radial_sweep"
        case windDissolve = "transition_wind_dissolve"
        case geometricGrid = "transition_geometric_grid"
        case fluidDust = "transition_fluid_dust"

        var usage: Shader.UsageType {
            switch self {
            case .radialSweep, .geometricGrid: .colorEffect
            case .liquidWipe, .genieWarp, .crosswarp, .swirl, .pixellate, .windDissolve, .fluidDust: .layerEffect
            }
        }
    }

    public nonisolated let kind: Kind

    public nonisolated init(_ kind: Kind) { self.kind = kind }

    public nonisolated static func liquidWipe(
        edge: Edge = .leading, amplitude: CGFloat = 0.06, refraction: CGFloat = 8, feather: WipeWidth = .fraction(0.04), meniscus: WipeWidth = .fraction(1.0 / 24.0)
    ) -> Self { Self(.liquidWipe(edge: edge, amplitude: amplitude, refraction: refraction, feather: feather, meniscus: meniscus)) }
    public nonisolated static func genie(targetX: CGFloat = 0.5) -> Self { Self(.genie(targetX: targetX)) }
    public nonisolated static var crosswarp: Self { Self(.crosswarp) }
    public nonisolated static func swirl(radius: CGFloat = 0.75) -> Self { Self(.swirl(radius: radius)) }
    public nonisolated static func pixellate(maxBlockSize: CGFloat = 42) -> Self { Self(.pixellate(maxBlockSize: maxBlockSize)) }
    public nonisolated static func radialSweep(feather: CGFloat = 0.06) -> Self { Self(.radialSweep(feather: feather)) }
    public nonisolated static var windDissolve: Self { Self(.windDissolve) }
    public nonisolated static func geometricGrid(cellSize: CGFloat = 24) -> Self { Self(.geometricGrid(cellSize: cellSize)) }
    public nonisolated static func fluidDust(drift: CGFloat = 32) -> Self { Self(.fluidDust(drift: drift)) }
    public nonisolated static func image(_ transition: ImageTransition) -> Self { Self(.image(transition)) }

    public func body(content: Content, phase: TransitionPhase) -> some View { content.modifier(AnimatedShaderTransitionModifier(kind: kind, progress: phase.isIdentity ? 0 : 1)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private nonisolated struct AnimatedShaderTransitionModifier: ViewModifier, Animatable {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pixelLength) private var pixelLength

    let kind: ShaderTransition.Kind
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    @MainActor @ViewBuilder func body(content: Content) -> some View {
        let progress = transitionProgress(progress)
        let context = EffectContext(colorScheme: colorScheme, pixelLength: pixelLength, isRTL: layoutDirection == .rightToLeft)
        switch motionPolicy {
        case .reduced, .disabled: content.opacity(1 - Double(progress))
        case .system:
            content.visualEffect { [kind] view, proxy in view.applying(Self.resolveTransitionShader(kind: kind, progress: progress, context: context, size: proxy.size), isEnabled: progress > 0) }
        }
    }

    private static func resolveTransitionShader(kind: ShaderTransition.Kind, progress: Float, context: EffectContext, size: CGSize) -> InlinePass {
        let p = CGFloat(progress)
        func pass(_ function: ShaderTransition.Single, _ record: some BitwiseCopyable, _ reach: CGSize) -> InlinePass { EffectDraw(function, record, reach: reach).inline }
        return switch kind {
        case .liquidWipe(let edge, let amplitude, let refraction, let feather, let meniscus):
            {
                let wave = Float(amplitude)
                let sampleReach = Float(refraction)
                let reading: Float = context.isRTL ? -1 : 1
                let flow: SIMD2<Float> =
                    switch edge {
                    case .bottom: SIMD2(0, -1)
                    case .top: SIMD2(0, 1)
                    case .leading: SIMD2(reading, 0)
                    case .trailing: SIMD2(-reading, 0)
                    }
                let extent = flow.y == 0 ? size.width : size.height
                let band = meniscus.fraction(of: extent)
                let reach = band > 0 && sampleReach.isFinite ? max(sampleReach, 0) : 0
                let record = LiquidWipe(flow: flow, progress: progress, amplitude: wave.isFinite ? max(wave, 0) : 0, reach: reach, feather: feather.fraction(of: extent), band: band)
                return pass(.liquidWipe, record, CGSize(width: CGFloat(abs(flow.x) * reach), height: CGFloat(abs(flow.y) * reach)))
            }()
        case .genie(let targetX):
            {
                let target = min(max(targetX, 0.05), 0.95)
                let horizontal = p * (0.46 + abs(target - 0.5))
                return pass(.genieWarp, GenieWarp(progress: progress, target: Float(target)), CGSize(width: size.width * horizontal, height: size.height * p * 0.85))
            }()
        case .crosswarp:
            {
                let horizontal = p * (0.5 + 0.175 * p) + 0.075 * abs(sin(.pi * p)) * (1 - 0.35 * p)
                return pass(.crosswarp, Crosswarp(progress: progress, direction: context.isRTL ? -1 : 1), CGSize(width: size.width * horizontal, height: 0))
            }()
        case .swirl(let radius):
            {
                let reach = max(0.1, radius)
                let span = min(1, 2 * min(reach, sqrt(0.5)) * min(1, 4 * p))
                return pass(.swirl, Swirl(progress: progress, radius: Float(reach)), CGSize(width: size.width * span, height: size.height * span))
            }()
        case .pixellate(let maxBlockSize):
            {
                let maximum = max(1, maxBlockSize)
                let reach = (1 + maximum * abs(sin(.pi * p))) * 0.5
                return pass(.pixellate, Pixellate(progress: progress, block: Float(maximum)), CGSize(width: reach, height: reach))
            }()
        case .radialSweep(let feather): pass(.radialSweep, RadialSweep(progress: progress, feather: Float(max(0.01, feather))), .zero)
        case .windDissolve: pass(.windDissolve, WindDissolve(progress: progress, direction: context.isRTL ? -1 : 1), CGSize(width: 18 * p, height: 0))
        case .geometricGrid(let cellSize): pass(.geometricGrid, GeometricGrid(progress: progress, cell: Float(max(4, cellSize))), .zero)
        case .fluidDust(let drift): pass(.fluidDust, FluidDust(progress: progress, drift: Float(max(4, drift))), CGSize(width: p * max(4, drift), height: p * max(4, drift)))
        case .image(let transition): transition.pass(in: size, progress: p, destination: nil, context: context, budget: .full)
        }
    }
}
