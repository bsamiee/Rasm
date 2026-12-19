internal import CoreGraphics
internal import Effects
internal import Metal
internal import Rendering

// --- [CONSTANTS] -----------------------------------------------------------------------

private let sweptTaps = [8, 32]

private let tileColumns = [8, 24]

// --- [OPERATIONS] ----------------------------------------------------------------------

private func transitions(_ resolution: Resolution) -> [(name: String, work: [String: String], transition: ImageTransition)] {
    let extent = CGSize(width: resolution.width, height: resolution.height)
    let region = { (origin: CGFloat, share: CGFloat) in CGRect(x: origin * extent.width, y: origin * extent.height, width: share * extent.width, height: share * extent.height) }
    let catalog: KeyValuePairs<String, ImageTransition> = [
        "liquidWipe": .liquidWipe(), "genie": .genie(), "crosswarp": .crosswarp(), "swirl": .swirl(), "pixelate": .pixelate(), "radialSweep": .radialSweep(), "windDissolve": .windDissolve(),
        "geometricGrid": .geometricGrid(), "fluidDust": .fluidDust(), "linearCrossfade": .linearCrossfade(highlightWeight: 0.3), "mapWipe": .mapWipe(.noise(), softness: 0.08),
        "containerMorph": .containerMorph(from: region(0.1, 0.4), to: region(0.35, 0.55)), "displaceCrossfade": .displaceCrossfade(), "pageCurl": .pageCurl(), "panelFold": .panelFold()
    ]
    return catalog.map { name, transition in (name: name, work: [String: String](), transition: transition) }
        + sweptTaps.flatMap { taps in
            [
                (name: "crossZoom", work: ["taps": "\(taps)"], transition: ImageTransition.crossZoom(taps: taps)),
                (name: "whipPan", work: ["taps": "\(taps)"], transition: ImageTransition.whipPan(taps: taps))
            ]
        } + tileColumns.map { columns in (name: "tileFlip", work: ["columns": "\(columns)"], transition: ImageTransition.tileFlip(columns: columns)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum TransitionsSuite {
    internal static func register() {
        Resolution.sweep.forEach { resolution in
            transitions(resolution).forEach { name, work, transition in
                registerMetalWorkload("ImageTransition.encode", tags: work.merging(["transition": name, "resolution": resolution.label]) { _, newest in newest }) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    return WorkloadDescriptor(label: "Transition.\(name)", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }

            [CGFloat(16), 40].forEach { radius in
                registerMetalWorkload("RenderedImageTransition.bokehDissolve", tags: ["radius": "\(Int(radius))", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let transition = RenderedImageTransition.bokehDissolve(radius: radius)
                    return WorkloadDescriptor(label: "Transition.bokehDissolve", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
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

            [8, 32].forEach { steps in
                registerMetalWorkload("RenderedImageTransition.depthPush", tags: ["steps": "\(steps)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let depthA = try depthFloatTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let depthB = try depthFloatTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
                    let transition = RenderedImageTransition.depthPush(from: depthA, to: depthB, steps: steps)
                    return WorkloadDescriptor(label: "Transition.depthPush", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [depthA, depthB]) {
                        frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }

            [32, 192].forEach { count in
                registerMetalWorkload("RenderedImageTransition.shardBreak", tags: ["shards": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let prepared = try await ShardTransition(count: count, seed: 7).prepare(in: library, pixelFormat: surfaces.output.pixelFormat)
                    let transition = RenderedImageTransition.shardBreak(prepared)
                    return WorkloadDescriptor(label: "Transition.shardBreak", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }
        }
    }
}
