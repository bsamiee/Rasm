internal import Color
internal import Containers
public import CoreGraphics
internal import Encoding
internal import Imaging
internal import ImagingLayout
public import Interface
internal import MemberwiseInit
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct BackdropBlur: SurfaceEffect, ComputeEffect {
    public var blur: Blur = Blur(radius: 20, opening: .even(softness: 0.55))
    public var saturation: Float = 1.4
    public var brightness: Float = 1
    public var tint: EffectColor = .theme(\.surface)
    public var tintOpacity: CGFloat = 0
    @Init(.ignore) private var isSolid = false

    public var authoredColors: [EffectColor] { [tint] }
    public var withoutTransparency: Self { with { backdrop in backdrop.isSolid = true } }

    private func steps(in context: EffectContext) -> EffectChain {
        let light = context.perceived(tint)
        let surface = ColorStep.fill(light.withAlpha(light.alpha * Double(isSolid ? 1 : tintOpacity)), in: .sceneLinear())
        return isSolid
            ? EffectChain { Grade([surface]) }
            : EffectChain {
                blur
                Grade([.cdl(slope: SIMD3(repeating: brightness), saturation: saturation, in: .light), surface])
            }
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { steps(in: context).passes(context: context, budget: budget) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { steps(in: frame.context).refusals(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try steps(in: frame.context).encode(textures, in: frame, into: &graph) }
}
