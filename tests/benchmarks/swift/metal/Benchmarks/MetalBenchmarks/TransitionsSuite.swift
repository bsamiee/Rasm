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

private let progress: [CGFloat] = [0.35, 0.65]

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
    let swept = [8, 32].flatMap { taps -> [TransitionRow] in
        let work = ["taps": "\(taps)"]
        return [
            TransitionRow(name: "crossZoom", work: work, transition: ImageTransition.CrossZoom(taps: taps)), TransitionRow(name: "whipPan", work: work, transition: ImageTransition.WhipPan(taps: taps))
        ]
    }
    let tiled = [8, 24].map { columns in TransitionRow(name: "tileFlip", work: ["columns": "\(columns)"], transition: ImageTransition.TileFlip(columns: columns)) }
    return plain + swept + tiled
}

private func rendered(_ name: String, _ transition: some RenderedTransition, on surfaces: SharedSurfaces, reading inputs: [any MTLTexture] = []) -> WorkloadDescriptor {
    WorkloadDescriptor(label: "Transition.\(name)", outputTexture: surfaces.output, inputs: surfaces.natural + inputs) { frame, graph throws(RenderingError) in
        try transition.encode(from: surfaces.natural[0], progress: progress[frame], into: surfaces.output, graph: &graph, to: surfaces.natural[1])
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum TransitionsSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        transitions(resolution).forEach { row in
            registerMetalWorkload("PairedTransition.encode", tags: row.work.merging(["transition": row.name, "resolution": resolution.label]) { _, newest in newest }) {
                () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                return WorkloadDescriptor(label: "Transition.\(row.name)", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    try row.transition.encode(from: surfaces.natural[0], progress: progress[frame], into: surfaces.output, graph: &graph, to: surfaces.natural[1])
                }
            }
        }

        [CGFloat(16), 40].forEach { radius in
            registerMetalWorkload("RenderedImageTransition.bokehDissolve", tags: ["radius": "\(Int(radius))", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                return rendered("bokehDissolve", RenderedImageTransition.BokehDissolve(radius: radius), on: surfaces)
            }
        }

        registerMetalWorkload("RenderedImageTransition.flowMorph", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let motion = try resolution.textures(on: surfaces.device, motionTexture)
            let confidence = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let transition = RenderedImageTransition.FlowMorph(forward: motion[0], backward: motion[1], confidence: confidence)
            return rendered("flowMorph", transition, on: surfaces, reading: motion + [confidence])
        }

        let steps = 8
        registerMetalWorkload("RenderedImageTransition.depthPush", tags: ["steps": "\(steps)", "resolution": resolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let depths = try resolution.textures(on: surfaces.device, depthFloatTexture)
            let transition = RenderedImageTransition.DepthPush(from: depths[0], to: depths[1], steps: steps)
            return rendered("depthPush", transition, on: surfaces, reading: depths)
        }

        [32, 192].forEach { count in
            registerMetalWorkload("RenderedImageTransition.shardBreak", tags: ["shards": "\(count)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let transition = try await ShardTransition(count: count, seed: 7).prepare(on: surfaces.device)
                return rendered("shardBreak", transition, on: surfaces)
            }
        }
    }
}
