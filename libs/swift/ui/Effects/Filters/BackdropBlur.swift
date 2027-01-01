public import Color
public import CoreGraphics
internal import Encoding
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct BackdropBlur: SurfaceEffect, ComputeEffect {
    public var blur: Blur = Blur(radius: 20, opening: .even(softness: 0.55))
    public var saturation: Float = 1.4
    public var brightness: Float = 1
    public var tint: EffectColor = .theme(.surface)
    public var tintOpacity: CGFloat = 0

    public var drivers: EffectDriver { blur.drivers }
    public var authoredColors: [EffectColor] { [tint] + blur.authoredColors }

    public func passes(in frame: EffectFrame) -> [EffectPass] {
        switch Result(catching: { () throws(RenderingError) in try steps(in: frame.context) }) {
        case .success(let chain): chain.passes(in: frame)
        case .failure(let error): [.inline { _ in .unsupported(error) }]
        }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        switch Result(catching: { () throws(RenderingError) in try steps(in: frame.context) }) {
        case .success(let chain): chain.refusals(in: frame)
        case .failure(let error): [error.refusal.map { refusal in refusal.within("tint") } ?? .init(.invalid, at: "tint", stating: "\(error)")]
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try steps(in: frame.context).encode(textures, in: frame, into: &graph) }

    private func steps(in context: EffectContext) throws(RenderingError) -> EffectChain {
        let (light, isSolid) = (context.perceived(tint), context.reduceTransparency)
        let surface = try ColorStep.fill(light.withAlpha(light.alpha * Double(isSolid ? 1 : tintOpacity)), in: .sceneLinear())
        return isSolid
            ? EffectChain { Grade([surface]) }
            : EffectChain {
                blur
                Grade([.cdl(slope: SIMD3(repeating: brightness), saturation: saturation, in: .light), surface])
            }
    }
}
