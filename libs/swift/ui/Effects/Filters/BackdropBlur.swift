public import CoreGraphics
internal import Imaging
internal import MemberwiseInit
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BackdropBlur: SurfaceEffect, ComputeEffect {
    public var blur: Blur = Blur(radius: 20, opening: .even(softness: 0.55))
    public var saturation: Float = 1.4
    public var brightness: Float = 1
    public var tint: Color? = nil
    public var tintOpacity: CGFloat = 0
    @Init(.ignore) private var isSolid = false

    public var authoredColors: Set<Color> { .stated(tint) }
    public var withoutTransparency: Self { with { backdrop in backdrop.isSolid = true } }

    private func steps(in context: EffectContext) -> EffectChain {
        let light = context.perceived(tint ?? context.themeColor(\.surface))
        let surface = ColorStep.fill(light.withAlpha(light.alpha * Double(isSolid ? 1 : tintOpacity)), in: .sceneLinear())
        return isSolid
            ? EffectChain { Grade([surface]) }
            : EffectChain {
                blur
                Grade([.cdl(slope: SIMD3(repeating: max(0, brightness)), saturation: max(0, saturation), in: .light), surface])
            }
    }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] { steps(in: context).passes(context: context, budget: budget) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try steps(in: frame.context).encode(textures, in: frame, into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == BackdropBlur {
    public static var backdropBlur: Self { Self() }
    public static func backdropBlur(radius: EffectLength) -> Self { Self().with { backdrop in backdrop.blur.radius = radius } }
}
