public import Imaging
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorMatch: ComputeEffect {
    public func encode(_ textures: EffectTextures, in _: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try graph.encode(passes(from: source, into: textures.destination))
    }
}
