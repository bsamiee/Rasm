public import Imaging
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorMatch: ComputeEffect {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { regions.flatMap { region in region.change.refusals + region.anchors.refusals } }

    public func encode(_ textures: EffectTextures, in _: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let match = with { match in match.regions.indices.forEach { index in match.regions[index].change = match.regions[index].change.held } }
        try graph.encode(match.plan(of: textures.content(), into: textures.destination))
    }
}
