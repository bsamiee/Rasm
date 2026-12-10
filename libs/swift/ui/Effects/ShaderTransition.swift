public import CoreGraphics
internal import Motion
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

    public nonisolated static func liquidWipe(edge: Edge = .leading, amplitude: CGFloat = 0.06) -> Self {
        Self(.liquidWipe(edge: edge, amplitude: amplitude))
    }

    public nonisolated static func genie(targetX: CGFloat = 0.5) -> Self {
        Self(.genie(targetX: targetX))
    }

    public nonisolated static var crosswarp: Self {
        Self(.crosswarp)
    }

    public nonisolated static func swirl(radius: CGFloat = 0.75) -> Self {
        Self(.swirl(radius: radius))
    }

    public nonisolated static func pixellate(maxBlockSize: CGFloat = 42) -> Self {
        Self(.pixellate(maxBlockSize: maxBlockSize))
    }

    public nonisolated static func radialSweep(feather: CGFloat = 0.06) -> Self {
        Self(.radialSweep(feather: feather))
    }

    public nonisolated static var windDissolve: Self {
        Self(.windDissolve)
    }

    public nonisolated static func geometricGrid(cellSize: CGFloat = 24) -> Self {
        Self(.geometricGrid(cellSize: cellSize))
    }

    public nonisolated static func fluidDust(drift: CGFloat = 32) -> Self {
        Self(.fluidDust(drift: drift))
    }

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

    func body(content: Content) -> some View {
        let clampedProgress = Float(min(max(progress, 0), 1))
        let rtl: UInt32 = layoutDirection == .rightToLeft ? 1 : 0
        if !motionPolicy.permitsSpatialMotion {
            content.opacity(1.0 - Double(clampedProgress))
        } else {
            content.visualEffect { [kind] view, proxy in
                let (shader, maxOffset) = Self.resolveTransitionShader(kind: kind, progress: clampedProgress, rtl: rtl, size: proxy.size)
                return view.layerEffect(shader, maxSampleOffset: maxOffset, isEnabled: clampedProgress > 0)
            }
        }
    }

    private nonisolated static func resolveTransitionShader(
        kind: ShaderTransition.Kind,
        progress: Float,
        rtl: UInt32,
        size: CGSize,
    ) -> (Shader, CGSize) {
        let edgeIndex: UInt32 =
            switch kind {
                case .liquidWipe(.bottom, _): 0
                case .liquidWipe(.top, _): 1
                case .liquidWipe(.leading, _): 2
                case .liquidWipe(.trailing, _): 3
                case .genie, .crosswarp, .swirl, .pixellate, .radialSweep, .windDissolve, .geometricGrid, .fluidDust: 0
            }
        let (descriptor, params, mode, maxOffset): (EffectShader<TransitionUniforms>, SIMD4<Float>, UInt32, CGSize) =
            switch kind {
                case .liquidWipe(_, let amplitude):
                    (
                        ShaderCatalog.transitionLiquidWipe,
                        SIMD4(Float(max(0.01, amplitude)), 0, 0, 0),
                        0,
                        CGSize(width: 8, height: 8),
                    )
                case .genie(let targetX):
                    (
                        ShaderCatalog.transitionGenieWarp,
                        SIMD4(Float(min(max(targetX, 0.05), 0.95)), 0, 0, 0),
                        1,
                        CGSize(width: max(1, size.width * 0.5), height: max(1, size.height * 0.85)),
                    )
                case .crosswarp:
                    (
                        ShaderCatalog.transitionCrosswarp,
                        .zero,
                        2,
                        CGSize(width: max(1, size.width * 0.35), height: max(1, size.height * 0.15)),
                    )
                case .swirl(let radius):
                    (
                        ShaderCatalog.transitionSwirl,
                        SIMD4(Float(max(0.1, radius)), 0, 0, 0),
                        3,
                        CGSize(width: max(1, size.width * 0.5), height: max(1, size.height * 0.5)),
                    )
                case .pixellate(let maxBlockSize):
                    (
                        ShaderCatalog.transitionPixellate,
                        SIMD4(Float(max(1, maxBlockSize)), 0, 0, 0),
                        4,
                        CGSize(width: max(1, maxBlockSize), height: max(1, maxBlockSize)),
                    )
                case .radialSweep(let feather):
                    (ShaderCatalog.transitionRadialSweep, SIMD4(Float(max(0.01, feather)), 0, 0, 0), 5, .zero)
                case .windDissolve:
                    (ShaderCatalog.transitionWindDissolve, .zero, 6, CGSize(width: 18, height: 0))
                case .geometricGrid(let cellSize):
                    (ShaderCatalog.transitionGeometricGrid, SIMD4(Float(max(4, cellSize)), 0, 0, 0), 7, .zero)
                case .fluidDust(let drift):
                    (
                        ShaderCatalog.transitionFluidDust,
                        SIMD4(Float(max(4, drift)), 0, 0, 0),
                        8,
                        CGSize(width: max(4, drift), height: max(4, drift)),
                    )
            }
        let uniforms = TransitionUniforms(color: .zero, params: params, progress: progress, mode: mode, edge: edgeIndex, rtl: rtl)
        return (descriptor.shader(uniforms), maxOffset)
    }
}
