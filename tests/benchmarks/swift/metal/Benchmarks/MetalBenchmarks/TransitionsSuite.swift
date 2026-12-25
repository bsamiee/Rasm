internal import CoreGraphics
internal import Effects
internal import Metal
internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct TransitionRow: Sendable {
    let name: String
    var work: [String: String] = [:]
    let transition: any PairedTransition
}

private let sweptTaps = [8, 32]

private let tileColumns = [8, 24]

private func transitions(_ resolution: Resolution) -> [TransitionRow] {
    let extent = CGSize(width: resolution.width, height: resolution.height)
    let region = { (origin: CGFloat, share: CGFloat) in CGRect(x: origin * extent.width, y: origin * extent.height, width: share * extent.width, height: share * extent.height) }
    let catalog: KeyValuePairs<String, any PairedTransition> = [
        "liquidWipe": ImageTransition.LiquidWipe(), "genie": ImageTransition.Genie(), "crosswarp": ImageTransition.Crosswarp(), "swirl": ImageTransition.Swirl(),
        "pixelate": ImageTransition.Pixelate(), "radialSweep": ImageTransition.RadialSweep(), "windDissolve": ImageTransition.WindDissolve(), "geometricGrid": ImageTransition.GeometricGrid(),
        "fluidDust": ImageTransition.FluidDust(), "linearCrossfade": ImageTransition.LinearCrossfade(highlightWeight: 0.3), "mapWipe": ImageTransition.MapWipe(map: .noise(), softness: 0.08),
        "containerMorph": ImageTransition.ContainerMorph(from: region(0.1, 0.4), to: region(0.35, 0.55)), "displaceCrossfade": ImageTransition.DisplaceCrossfade(),
        "pageCurl": ImageTransition.PageCurl(), "panelFold": ImageTransition.PanelFold()
    ]
    let plain = catalog.map { name, transition in TransitionRow(name: name, transition: transition) }
    let swept = sweptTaps.flatMap { (taps: Int) -> [TransitionRow] in
        let work = ["taps": "\(taps)"]
        return [
            TransitionRow(name: "crossZoom", work: work, transition: ImageTransition.CrossZoom(taps: taps)), TransitionRow(name: "whipPan", work: work, transition: ImageTransition.WhipPan(taps: taps))
        ]
    }
    let tiled = tileColumns.map { (columns: Int) -> TransitionRow in TransitionRow(name: "tileFlip", work: ["columns": "\(columns)"], transition: ImageTransition.TileFlip(columns: columns)) }
    return plain + swept + tiled
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum TransitionsSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        transitions(resolution).forEach { row in
            registerMetalWorkload("PairedTransition.encode", tags: row.work.merging(["transition": row.name, "resolution": resolution.label]) { _, newest in newest }) {
                () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                return WorkloadDescriptor(label: "Transition.\(row.name)", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try row.transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                }
            }
        }

        [CGFloat(16), 40].forEach { radius in
            registerMetalWorkload("RenderedImageTransition.bokehDissolve", tags: ["radius": "\(Int(radius))", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let transition = RenderedImageTransition.BokehDissolve(radius: radius)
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
            let transition = RenderedImageTransition.FlowMorph(forward: forward, backward: backward, confidence: confidence)
            return WorkloadDescriptor(label: "Transition.flowMorph", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [forward, backward, confidence]) {
                frame, graph throws(RenderingError) in try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
            }
        }

        registerMetalWorkload("RenderedImageTransition.depthPush", tags: ["steps": "8", "resolution": resolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let depthA = try depthFloatTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let depthB = try depthFloatTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 1)
            let transition = RenderedImageTransition.DepthPush(from: depthA, to: depthB, steps: 8)
            return WorkloadDescriptor(label: "Transition.depthPush", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [depthA, depthB]) {
                frame, graph throws(RenderingError) in try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
            }
        }

        [32, 192].forEach { count in
            registerMetalWorkload("RenderedImageTransition.shardBreak", tags: ["shards": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let transition = try await ShardTransition(count: count, seed: 7).prepare(on: surfaces.device)
                return WorkloadDescriptor(label: "Transition.shardBreak", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                }
            }
        }
    }
}
