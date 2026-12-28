public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Painting: ComputeEffect {
    public var painting: ImagePainting
    public var width: Double = 0.3

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try textures.destination.requireExtent(of: [source])
        var painting = painting
        painting.sheet.pixel = Float(width / Double(source.width))
        let plan = painting
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(try plan.plan(of: input, into: [.shown: output]))]
        }
    }
}
