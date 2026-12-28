public import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorMatch: ComputeEffect {
    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try graph.encode(passes(from: source, into: destination)) }
}
