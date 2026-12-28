@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

internal final class PreparedTextures: Sendable {
    let textures: [any MTLTexture]
    private let isReady = Atomic<Bool>(false)

    init(_ textures: [any MTLTexture]) { self.textures = textures }

    func isAvailable(in graph: borrowing PassGraph) -> Bool { isReady.load(ordering: .acquiring) || graph.isPrepared(textures[0]) }

    func fill(in graph: inout PassGraph, label: String, _ passes: [Pass]) throws(RenderingError) {
        switch isReady.load(ordering: .acquiring) {
        case true: ()
        case false:
            try graph.prepare(
                textures[0], onSubmission: { self.isReady.store(true, ordering: .releasing) }, { graph throws(RenderingError) in try EffectLibrary.encode(passes, into: &graph, label: label) })
        }
    }
}
