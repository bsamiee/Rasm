internal import CoreGraphics
internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [FIXTURES] ------------------------------------------------------------------------

private let progress: [Double] = [0.4, 0.6]
private let arrival: [ClosedRange<Float>] = [0.02...0.7, 0.3...0.98]

private func region(_ origin: CGFloat, _ share: CGFloat) -> CGRect {
    let (width, height) = (CGFloat(Resolution.fullHD.width), CGFloat(Resolution.fullHD.height))
    return CGRect(x: origin * width, y: origin * height, width: share * width, height: share * height)
}

private let flats: KeyValuePairs<String, PictureTransition<FlatGeometry>> = [
    "crossfade": .crossfade, "clockWipe": .clockWipe, "meniscus": .meniscus, "wind": .wind, "squeeze": .squeeze, "closingGrid": .closingGrid, "risingDust": .risingDust, "displacement": .displacement,
    "swirl": .swirl, "pixelate": .pixelate
]

private func crossing(_ transition: some RenderedTransition, on surfaces: SharedSurfaces, reading maps: TransitionMaps) -> Workload<Void> {
    Workload(into: surfaces.output) { step, graph throws(RenderingError) in
        try transition.encode(from: surfaces.natural[0], progress: progress[cycling: step], into: surfaces.output, graph: &graph, to: surfaces.natural[1], reading: maps)
    } answer: { step, picture in
        let (from, to) = (try Picture(surfaces.natural[0]).warmth, try Picture(surfaces.natural[1]).warmth)
        return [
            Claim("share of the second picture's color at \(progress[cycling: step])", (picture.warmth - from) / (to - from), in: arrival[cycling: step]), Claim("light", picture.light, in: 0.02...1)
        ]
    }
}

private func register(
    _ transition: some RenderedTransition, as name: String = "PictureTransition.encode", _ tags: [String: String],
    reading maps: @escaping @Sendable (Resolution, any MTLDevice) throws(RenderingError) -> TransitionMaps = { _, _ in TransitionMaps() }
) {
    registerMetalWorkload(name, tags: tags) { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        return crossing(transition, on: surfaces, reading: try maps(resolution, surfaces.device))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerTransitions() {
    flats.forEach { preset, transition in register(transition, ["preset": preset]) }

    [UInt32(8), 32].forEach { taps in
        let presets: KeyValuePairs<String, PictureTransition<FlatGeometry>> = ["zoom": .zoom, "whip": .whip]
        presets.forEach { preset, transition in register(transition.with { moving in moving.scene.frame.taps = taps }, ["preset": preset, "taps": "\(taps)"]) }
    }

    [Float(16), 40].forEach { radius in
        let defocus = PictureTransition<FlatGeometry>.defocus.with { lens in lens.scene.camera.defocus = radius / Float(Resolution.fullHD.height) }
        register(defocus, ["preset": "defocus", "radius": "\(Int(radius))"])
    }

    [Float(8), 24].forEach { columns in
        let cards = PictureTransition<effect_transition_prisms>.cards.with { cards in cards.geometry.count = SIMD2(columns, 0) }
        register(cards, ["preset": "cards", "columns": "\(Int(columns))"])
    }

    register(PictureTransition<effect_transition_panels>.foldingScreen, ["preset": "foldingScreen"])
    register(PictureTransition<effect_transition_page>.pagePeel, ["preset": "pagePeel"])
    register(GenieTransition(target: region(0.46, 0.08)), as: "GenieTransition.encode", [:])
    register(GrainTransition.coarseSand, as: "GrainTransition.encode", ["preset": "coarseSand"])
    register(ContainerTransition(from: region(0.1, 0.4), to: region(0.35, 0.55)), as: "ContainerTransition.encode", [:])

    registerMetalWorkload("PictureTransition.encode", tags: ["preset": "motionMorph"]) { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let motion = try resolution.textures(on: surfaces.device, motionTexture)
        let shares = motion_field(across: SIMD2(Float(resolution.width), 0), down: SIMD2(0, Float(resolution.height)), span: 1, moment: 0, confident: 0, fit: .stretched)
        let morph = PictureTransition<effect_transition_morph>.motionMorph.with { morph in
            morph.scene.motion = shares
            morph.scene.returning = shares
            morph.scene.returning.span = -1
        }
        return crossing(morph, on: surfaces, reading: TransitionMaps(motion: motion[0], returning: motion[1]))
    }

    register(PictureTransition<FlatGeometry>.depth.with { push in push.scene.camera.steps = 8 }, ["preset": "depth", "steps": "8"]) { resolution, device throws(RenderingError) in
        let depths = try resolution.textures(on: device, depthFloatTexture)
        return TransitionMaps(sourceDepth: depths[0], destinationDepth: depths[1])
    }

    [UInt32(8), 16].forEach { radials in
        let pane = PictureTransition<effect_transition_shatter>.breakingPane.with { pane in pane.geometry.cracks.radials = radials }
        register(pane, ["preset": "breakingPane", "radials": "\(radials)"])
    }

    register(PictureTransition<effect_transition_shatter>.blast, ["preset": "blast"])
    register(PictureTransition<effect_transition_shatter>.crazedPane, ["preset": "crazedPane"])
}
