public import CoreGraphics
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
        let surface = ColorGradeEffect.Blend(color: tint ?? context.themeColor(\.surface), opacity: isSolid ? 1 : tintOpacity, space: .sceneLinear())
        return isSolid
            ? EffectChain { surface }
            : EffectChain {
                blur
                ColorGradeEffect.Grade.cdl(slope: SIMD3(repeating: max(0, brightness)), saturation: max(0, saturation), space: .linear)
                surface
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
