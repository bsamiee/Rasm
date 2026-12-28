public import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol BackgroundEffect: DrawnEffect {}

private struct BackgroundSurface<Background: BackgroundEffect>: FiniteSurfaceEffect {
    let effect: Background
    let configuration: MetalSurfaceConfiguration

    var drivers: EffectDriver { effect.drivers }
    var authoredColors: Set<Color> { effect.authoredColors }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { (effect as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }

    func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        let pipelines: Set<EffectLibrary.Pipeline> = effect.draw(in: EffectFrame(size: .square(1))).function.kernel.map { [.compute($0)] } ?? []
        return [
            .surface(configuration: configuration, cadence: drivers.contains(.clock) ? .display : .demand, pipelines: pipelines) { textures, frame, graph throws(RenderingError) in
                try effect.encode(to: textures.destination, into: &graph, context: frame.context)
            }
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BackgroundEffect {
    public func encode(to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        let frame = EffectFrame(covering: output, context: context)
        try draw(in: frame).encode(EffectTextures(destination: output, session: ComputeEffectSession(device: output.device)), in: frame, into: &graph)
    }

    @MainActor public func view(configuration: MetalSurfaceConfiguration = .init()) -> some View {
        Color.clear.surfaceEffect(BackgroundSurface(effect: self, configuration: configuration.with { $0.drawableAccess = .shaderReadWrite }))
    }
}

extension effect_background_grain {
    public static let hidden = Self(strength: 0.002, size: 0, color: 1, seed: 0)
    public static let paper = Self(strength: 0.06, size: 1, color: 0.2, seed: 0)

    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension Float { internal var positive: Self { Swift.max(self, 0.0001) } }
