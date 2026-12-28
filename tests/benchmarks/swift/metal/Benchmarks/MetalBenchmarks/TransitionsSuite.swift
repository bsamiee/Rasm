internal import CoreGraphics
internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let progress: [CGFloat] = [0.35, 0.65]
private let arrival: [ClosedRange<Float>] = [0.02...0.65, 0.35...0.98]

private struct TransitionCase: Sendable {
    let transition: any PairedTransition
    let tags: [String: String]

    init(_ transition: any PairedTransition, _ tags: [String: String] = [:]) { (self.transition, self.tags) = (transition, tags) }
}

private func region(_ origin: CGFloat, _ share: CGFloat) -> CGRect {
    let (width, height) = (CGFloat(Resolution.fullHD.width), CGFloat(Resolution.fullHD.height))
    return CGRect(x: origin * width, y: origin * height, width: share * width, height: share * height)
}

private let transitions = [
    TransitionCase(ImageTransition.LiquidWipe()), TransitionCase(ImageTransition.Genie()), TransitionCase(ImageTransition.Crosswarp()), TransitionCase(ImageTransition.Swirl()),
    TransitionCase(ImageTransition.Pixelate()), TransitionCase(ImageTransition.RadialSweep()), TransitionCase(ImageTransition.WindDissolve()), TransitionCase(ImageTransition.GeometricGrid()),
    TransitionCase(ImageTransition.FluidDust()), TransitionCase(ImageTransition.LinearCrossfade(highlightWeight: 0.3)), TransitionCase(ImageTransition.MapWipe(map: .noise(), softness: 0.08)),
    TransitionCase(ImageTransition.ContainerMorph(from: region(0.1, 0.4), to: region(0.35, 0.55))), TransitionCase(ImageTransition.DisplaceCrossfade()), TransitionCase(ImageTransition.PageCurl()),
    TransitionCase(ImageTransition.PanelFold()), TransitionCase(ImageTransition.CrossZoom(taps: 8), ["taps": "8"]), TransitionCase(ImageTransition.CrossZoom(taps: 32), ["taps": "32"]),
    TransitionCase(ImageTransition.WhipPan(taps: 8), ["taps": "8"]), TransitionCase(ImageTransition.WhipPan(taps: 32), ["taps": "32"]),
    TransitionCase(ImageTransition.TileFlip(columns: 8), ["columns": "8"]), TransitionCase(ImageTransition.TileFlip(columns: 24), ["columns": "24"])
]

private func crossing(
    _ surfaces: SharedSurfaces, _ draw: @escaping @Sendable (_ from: any MTLTexture, _ progress: CGFloat, _ to: any MTLTexture, _ graph: inout PassGraph) throws(RenderingError) -> Void
) -> Workload<Void> {
    Workload(into: surfaces.output) { step, graph throws(RenderingError) in
        try draw(surfaces.natural[0], progress[cycling: step], surfaces.natural[1], &graph)
    } answer: { step, picture in
        let (from, to) = (try Picture(surfaces.natural[0]).warmth, try Picture(surfaces.natural[1]).warmth)
        return [
            Claim("share of the second picture's color at \(progress[cycling: step])", (picture.warmth - from) / (to - from), in: arrival[cycling: step]), Claim("light", picture.light, in: 0.02...1)
        ]
    }
}

private func rendered(_ transition: some RenderedTransition, on surfaces: SharedSurfaces) -> Workload<Void> {
    crossing(surfaces) { from, progress, to, graph throws(RenderingError) in try transition.encode(from: from, progress: progress, into: surfaces.output, graph: &graph, to: to) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerTransitions() {
    transitions.forEach { row in
        registerMetalWorkload(encodeName(type(of: row.transition)), tags: row.tags) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            return crossing(surfaces) { from, progress, to, graph throws(RenderingError) in try row.transition.encode(from: from, progress: progress, into: surfaces.output, graph: &graph, to: to) }
        }
    }

    [CGFloat(16), 40].forEach { radius in
        registerMetalWorkload("RenderedImageTransition.BokehDissolve.encode", tags: ["radius": "\(Int(radius))"]) { resolution async throws(RenderingError) in
            rendered(RenderedImageTransition.BokehDissolve(radius: radius), on: try sharedSurfaces(resolution))
        }
    }

    registerMetalWorkload("RenderedImageTransition.FlowMorph.encode") { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let motion = try resolution.textures(on: surfaces.device, motionTexture)
        let confidence = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
        return rendered(RenderedImageTransition.FlowMorph(forward: motion[0], backward: motion[1], confidence: confidence), on: surfaces)
    }

    registerMetalWorkload("RenderedImageTransition.DepthPush.encode", tags: ["steps": "8"]) { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let depths = try resolution.textures(on: surfaces.device, depthFloatTexture)
        return rendered(RenderedImageTransition.DepthPush(from: depths[0], to: depths[1], steps: 8), on: surfaces)
    }

    [32, 192].forEach { count in
        registerMetalWorkload("ShardTransition.encode", tags: ["shards": "\(count)"]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            return rendered(try await ShardTransition(count: count, seed: 7).prepare(on: surfaces.device), on: surfaces)
        }
    }
}
