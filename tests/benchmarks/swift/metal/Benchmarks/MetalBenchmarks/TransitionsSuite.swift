internal import CoreGraphics
internal import Effects
internal import Metal
internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let transitions: KeyValuePairs<String, ImageTransition> = ["linearCrossfade": .linearCrossfade(highlightWeight: 0.3), "crossZoom": .crossZoom(taps: 32), "pageCurl": .pageCurl()]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum TransitionsSuite {
    internal static func register() {
        Resolution.hdOnly.forEach { resolution in
            transitions.forEach { name, transition in
                registerMetalWorkload("ImageTransition.encode", tags: ["transition": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    return WorkloadDescriptor(label: "Transition.\(name)", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }

            registerMetalWorkload("RenderedImageTransition.bokehDissolve", tags: ["radius": "\(Int(CGFloat(40)))", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let transition = RenderedImageTransition.bokehDissolve(radius: CGFloat(40))
                return WorkloadDescriptor(label: "Transition.bokehDissolve", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                }
            }

            registerMetalWorkload("RenderedImageTransition.flowMorph", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let forward = try motionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let backward = try motionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let confidence = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let transition = RenderedImageTransition.flowMorph(forward: forward, backward: backward, confidence: confidence)
                return WorkloadDescriptor(label: "Transition.flowMorph", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [forward, backward, confidence]) {
                    frame, graph throws(RenderingError) in
                    try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                }
            }

            registerMetalWorkload("RenderedImageTransition.depthPush", tags: ["steps": "32", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let depthA = try depthFloatTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let depthB = try depthFloatTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                let transition = RenderedImageTransition.depthPush(from: depthA, to: depthB, steps: 32)
                return WorkloadDescriptor(label: "Transition.depthPush", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [depthA, depthB]) {
                    frame, graph throws(RenderingError) in
                    try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                }
            }

            registerMetalWorkload("RenderedImageTransition.shardBreak", tags: ["shards": "192", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                let prepared = try await ShardTransition(count: 192, seed: 7).prepare(in: library)
                let transition = RenderedImageTransition.shardBreak(prepared)
                return WorkloadDescriptor(label: "Transition.shardBreak", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                }
            }
        }
    }
}
