internal import Color
public import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct HalftonePrint: ComputeEffect {
    public var screens: ImagePrint.Screens
    public var corner: SIMD2<Float>? = nil

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let gamut = frame.context.working(for: source).gamut
        let steps: [ImageColorStep] = [.init(Affine_parameters(from: gamut, to: .sRGB)), .halftone(screens, corner: corner), .init(Affine_parameters(from: .sRGB, to: gamut))]
        let program = try ImageColorProgram(prepared: steps, using: Renderer.shared(for: textures.session.device))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in try program.passes(from: input, into: output)
        }
    }
}
