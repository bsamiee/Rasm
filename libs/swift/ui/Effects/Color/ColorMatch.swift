public import Imaging
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorMatch: ComputeEffect {
    public func encode(_ textures: EffectTextures, in _: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try graph.encode(plan(of: textures.content(), into: textures.destination)) }
}
