internal import Containers
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol BackgroundEffect: DrawnEffect {}

extension BackgroundEffect {
    public func encode(to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        let frame = EffectFrame(covering: output, context: context)
        try draw(in: frame).encode(EffectTextures(destination: output, session: ComputeEffectSession(device: output.device)), in: frame, into: &graph)
    }

    @MainActor public func view(configuration: MetalSurfaceConfiguration = .init()) -> some View {
        Color.clear.surfaceEffect(BackgroundSurface(effect: self, configuration: configuration.with { $0.drawableAccess = .shaderReadWrite }))
    }
}

private struct BackgroundSurface<Background: BackgroundEffect>: FiniteSurfaceEffect, UnkeptEffect {
    let effect: Background
    let configuration: MetalSurfaceConfiguration

    var drivers: EffectDriver { effect.drivers }
    var authoredColors: [EffectColor] { effect.authoredColors }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { (effect as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }

    func passes(in _: EffectFrame) -> [EffectPass] {
        [
            .surface(configuration: configuration, cadence: drivers.contains(.clock) ? .display : .demand) { textures, frame, graph throws(RenderingError) in
                try effect.draw(in: frame).encode(textures, in: frame, into: &graph)
            }
        ]
    }
}
