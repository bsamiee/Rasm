public import CoreGraphics
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShaderTransition: Transition, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case liquidWipe(edge: Edge = .leading, amplitude: CGFloat = 0.06)
        case genie(targetX: CGFloat = 0.5)
        case crosswarp
        case swirl(radius: CGFloat = 0.75)
        case pixellate(maxBlockSize: CGFloat = 42)
        case radialSweep(feather: CGFloat = 0.06)
        case windDissolve
        case geometricGrid(cellSize: CGFloat = 24)
        case fluidDust(drift: CGFloat = 32)
    }

    public nonisolated let kind: Kind

    public nonisolated init(_ kind: Kind) {
        self.kind = kind
    }

    public nonisolated static func liquidWipe(edge: Edge = .leading, amplitude: CGFloat = 0.06) -> Self { Self(.liquidWipe(edge: edge, amplitude: amplitude)) }
    public nonisolated static func genie(targetX: CGFloat = 0.5) -> Self { Self(.genie(targetX: targetX)) }
    public nonisolated static var crosswarp: Self { Self(.crosswarp) }
    public nonisolated static func swirl(radius: CGFloat = 0.75) -> Self { Self(.swirl(radius: radius)) }
    public nonisolated static func pixellate(maxBlockSize: CGFloat = 42) -> Self { Self(.pixellate(maxBlockSize: maxBlockSize)) }
    public nonisolated static func radialSweep(feather: CGFloat = 0.06) -> Self { Self(.radialSweep(feather: feather)) }
    public nonisolated static var windDissolve: Self { Self(.windDissolve) }
    public nonisolated static func geometricGrid(cellSize: CGFloat = 24) -> Self { Self(.geometricGrid(cellSize: cellSize)) }
    public nonisolated static func fluidDust(drift: CGFloat = 32) -> Self { Self(.fluidDust(drift: drift)) }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(AnimatedShaderTransitionModifier(kind: kind, progress: phase.isIdentity ? 0 : 1))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct AnimatedShaderTransitionModifier: ViewModifier, @preconcurrency Animatable {
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection

    let kind: ShaderTransition.Kind
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        let clampedProgress = Float(min(max(progress, 0), 1))
        let rtl: UInt32 = layoutDirection == .rightToLeft ? 1 : 0
        if !motionPolicy.permitsSpatialMotion {
            content.opacity(1.0 - Double(clampedProgress))
        } else {
            switch Self.shaderID(for: kind).traits.usage {
                case .colorEffect:
                    content.visualEffect { [kind] view, proxy in
                        let (shader, _) = Self.resolveTransitionShader(kind: kind, progress: clampedProgress, rtl: rtl, size: proxy.size)
                        return view.colorEffect(shader, isEnabled: clampedProgress > 0)
                    }
                case .distortionEffect:
                    content.visualEffect { [kind] view, proxy in
                        let (shader, maxOffset) = Self.resolveTransitionShader(kind: kind, progress: clampedProgress, rtl: rtl, size: proxy.size)
                        return view.distortionEffect(shader, maxSampleOffset: maxOffset, isEnabled: clampedProgress > 0)
                    }
                case .layerEffect, _:
                    content.visualEffect { [kind] view, proxy in
                        let (shader, maxOffset) = Self.resolveTransitionShader(kind: kind, progress: clampedProgress, rtl: rtl, size: proxy.size)
                        return view.layerEffect(shader, maxSampleOffset: maxOffset, isEnabled: clampedProgress > 0)
                    }
            }
        }
    }

    private nonisolated static func shaderID(for kind: ShaderTransition.Kind) -> EffectShaderID {
        switch kind {
            case .liquidWipe: .transitionLiquidWipe
            case .genie: .transitionGenieWarp
            case .crosswarp: .transitionCrosswarp
            case .swirl: .transitionSwirl
            case .pixellate: .transitionPixellate
            case .radialSweep: .transitionRadialSweep
            case .windDissolve: .transitionWindDissolve
            case .geometricGrid: .transitionGeometricGrid
            case .fluidDust: .transitionFluidDust
        }
    }

    private nonisolated static func resolveTransitionShader(
        kind: ShaderTransition.Kind,
        progress: Float,
        rtl: UInt32,
        size: CGSize,
    ) -> (Shader, CGSize) {
        let p = CGFloat(progress)
        let (params, mode, edgeIndex, maxOffset): (SIMD4<Float>, UInt32, UInt32, CGSize) =
            switch kind {
                case .liquidWipe(let edge, let amplitude):
                    {
                        let (edgeIndex, offset): (UInt32, CGSize) =
                            switch edge {
                                case .bottom: (0, CGSize(width: 0, height: 8))
                                case .top: (1, CGSize(width: 0, height: 8))
                                case .leading: (2, CGSize(width: 8, height: 0))
                                case .trailing: (3, CGSize(width: 8, height: 0))
                            }
                        return (SIMD4(Float(max(0.01, amplitude)), 0, 0, 0), 0, edgeIndex, offset)
                    }()
                case .genie(let targetX):
                    {
                        let target = min(max(targetX, 0.05), 0.95)
                        let horizontal = p * (0.46 + abs(target - 0.5))
                        return (SIMD4(Float(target), 0, 0, 0), 1, 0, CGSize(width: size.width * horizontal, height: size.height * p * 0.85))
                    }()
                case .crosswarp:
                    {
                        let horizontal = p * (0.5 + 0.175 * p) + 0.075 * abs(sin(.pi * p)) * (1 - 0.35 * p)
                        return (.zero, 2, 0, CGSize(width: size.width * horizontal, height: 0))
                    }()
                case .swirl(let radius):
                    {
                        let reach = max(0.1, radius)
                        let span = min(1, 2 * min(reach, sqrt(0.5)) * min(1, 4 * p))
                        return (SIMD4(Float(reach), 0, 0, 0), 3, 0, CGSize(width: size.width * span, height: size.height * span))
                    }()
                case .pixellate(let maxBlockSize):
                    {
                        let maximum = max(1, maxBlockSize)
                        let reach = (1 + maximum * abs(sin(.pi * p))) * 0.5
                        return (SIMD4(Float(maximum), 0, 0, 0), 4, 0, CGSize(width: reach, height: reach))
                    }()
                case .radialSweep(let feather):
                    (SIMD4(Float(max(0.01, feather)), 0, 0, 0), 5, 0, .zero)
                case .windDissolve:
                    (.zero, 6, 0, CGSize(width: 18 * p, height: 0))
                case .geometricGrid(let cellSize):
                    (SIMD4(Float(max(4, cellSize)), 0, 0, 0), 7, 0, .zero)
                case .fluidDust(let drift):
                    (SIMD4(Float(max(4, drift)), 0, 0, 0), 8, 0, CGSize(width: max(4, drift), height: max(4, drift)))
            }
        let uniforms = rasm_transition_uniforms(color: .zero, params: params, progress: progress, mode: mode, edge: edgeIndex, rtl: rtl)
        return (shaderID(for: kind).shader(uniforms), maxOffset)
    }
}
