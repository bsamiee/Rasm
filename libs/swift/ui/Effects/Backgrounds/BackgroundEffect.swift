@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol BackgroundEffect: DrawnEffect {}

extension BackgroundEffect {
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.source == nil ? draw(in: frame).encode(textures, in: frame, into: &graph) : encode(draws(in: frame), textures, in: frame, into: &graph)
    }

    public func encode(
        to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle, budget: EffectBudget = .full, session: ComputeEffectSession? = nil
    ) throws(RenderingError) {
        let frame = EffectFrame(covering: output, context: context, budget: budget)
        try graph.encode(self, EffectTextures(destination: output, session: session ?? ComputeEffectSession(device: output.device)), in: frame)
    }

    @MainActor public func view(configuration: MetalSurfaceConfiguration = .init(drawableAccess: .shaderReadWrite)) -> some View {
        Color.clear.surfaceEffect(BackgroundSurface(effect: self, configuration: configuration))
    }
}

private struct BackgroundSurface<Background: BackgroundEffect>: FiniteSurfaceEffect, UnkeptEffect {
    let effect: Background
    let configuration: MetalSurfaceConfiguration

    var drivers: EffectDriver { effect.drivers }
    var authoredColors: [EffectColor] { effect.authoredColors }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { effect.windows(in: frame) }

    func passes(in _: EffectFrame) -> [EffectPass] {
        [
            .surface(configuration: configuration, cadence: drivers.contains(.clock) ? .display : .demand) { textures, frame, graph throws(RenderingError) in
                try graph.encode(effect, textures, in: frame)
            }
        ]
    }
}
