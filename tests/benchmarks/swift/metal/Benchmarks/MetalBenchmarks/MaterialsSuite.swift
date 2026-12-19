internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let stone = (name: "stone", pattern: MaterialEffect.Pattern.stone(veinScale: 0.35, sharpness: 4, slabSize: SIMD2(0.6, 0.6), bookmatched: true, ground: .white, cloud: .gray, vein: .black))

private let bonds: KeyValuePairs<String, MaterialEffect.MasonryBond> = [
    "running": .running, "flemish": .flemish, "herringbone": .herringbone, "patterned": .patterned(courses: [.init(offset: 0, brickWidth: 0.22), .init(offset: 0.5, brickWidth: 0.11)])
]

private let machinings: KeyValuePairs<String, MaterialEffect.Machining> = ["linear": .linear, "circular": .circular, "crossed": .crossed]

private let catalogPatterns: KeyValuePairs<String, MaterialEffect.Pattern> = [
    "paper": .paper(scale: 0.0002, tooth: 0.4, fiber: 0.5, laidSpacing: 0.008, folds: [.init(center: SIMD2(0.5, 0.5), angle: .degrees(20), relief: 0.35)], tint: .white),
    "timber": .timber(
        boardSize: SIMD2(0.4, 1.2), joint: 0.004, species: .init(ringSpacing: 0.012, latewoodFraction: 0.35, fiberDistortion: 0.25, poreDepth: 0.2, rayVisibility: 0.3), cutAngle: 0.2, contrast: 0.7,
        age: 0.3, earlywood: .yellow, latewood: .brown, patina: .gray), stone.name: stone.pattern,
    "concrete": .concrete(
        panelSize: SIMD2(1.2, 0.6), tieGrid: SIMD2(2, 1), tieRadius: 0.015, boardWidth: 0.12, boardRelief: 0.0003, jointWidth: 0.008, porePitch: 0.04, poreDensity: 0.4, stainAngle: 0.1,
        stainStrength: 0.25, base: .gray, stain: .brown, recess: .black),
    "fabric": .fabric(weave: .twill, threadsPerMeter: SIMD2(400, 400), twist: 0.5, threadHeight: 0.00035, warp: .blue, weft: .white),
    "liquidMetal": .liquidMetal(speed: 0.6, flowScale: 3, displacement: 0.0035, radius: 0.4, shape: .roundedBox(center: SIMD2(0.5, 0.5), halfExtent: SIMD2(0.35, 0.35)), tint: .gray),
    "metalFlake": .metalFlake(pitch: 0.008, density: 0.65, flakeRadius: 0.4, flakeRoughness: 0.25, binder: .blue, light: .cyan, dark: .indigo),
    "ceramic": .ceramic(
        tileSize: SIMD2(0.15, 0.15), joint: 0.005, depth: 0.003, crackleScale: 0.006, crackleWidth: 0.00005, pooling: 0.4, crackle: 0.35, glaze: .teal, absorption: .blue, mortar: .gray),
    "terrazzo": .terrazzo(chipSize: 0.006...0.025, density: 0.6, chipRelief: 0.0002, binder: .white, chips: [.black, .orange, .blue, .green, .yellow, .red]),
    "lit": .lit(base: .gray, colorReliefMeters: 0.0003),
    "thinFilm": .thinFilm(MaterialLighting.Film(thicknessMicrometers: 0.420, refractiveIndex: 1.33, substrateIndex: 1.5), base: .gray, thicknessVariationMicrometers: 0.4)
]

private let patterns: [(tags: [String: String], pattern: MaterialEffect.Pattern)] =
    catalogPatterns.map { name, pattern in (tags: ["pattern": name], pattern: pattern) }
    + bonds.map { name, bond in
        (
            tags: ["pattern": "masonry", "bond": name],
            pattern: MaterialEffect.Pattern.masonry(bond: bond, module: SIMD2(0.22, 0.07), origin: .zero, stagger: 0.5, mortarWidth: 0.01, depth: 0.004, light: .orange, dark: .red, mortar: .gray)
        )
    }
    + machinings.map { name, direction in
        (
            tags: ["pattern": "machined", "direction": name],
            pattern: MaterialEffect.Pattern.machined(direction: direction, center: SIMD2(0.5, 0.5), angle: 0, grooveSpacing: 0.003, grooveDepth: 0.00003, tint: .gray)
        )
    }

private let worldMaps: KeyValuePairs<String, WorldTexture.Map> = ["color": .color, "tangentNormal": .tangentNormal]

private let lighting = MaterialLighting(lights: [
    .init(direction: simd_normalize(SIMD3(0.5, 0.6, 1)), intensity: 1.2), .init(direction: simd_normalize(SIMD3(-0.6, -0.3, 0.8)), intensity: 0.6, color: .cyan)
])

// --- [OPERATIONS] ----------------------------------------------------------------------

private func backdrops(_ phase: Float) -> KeyValuePairs<String, BackgroundEffect> {
    let drift = SIMD2<Float>(0.05, -0.04) * (1 + phase)
    return [
        "colorField": .colorField(
            points: [
                .init(position: SIMD2(0.2, 0.25), color: .blue, drift: drift), .init(position: SIMD2(0.8, 0.3), color: .purple, drift: -drift),
                .init(position: SIMD2(0.5, 0.8), color: .orange, drift: SIMD2(drift.y, drift.x))
            ], speed: 0.4), "girih": .girih(.init(contactAngle: .degrees(30 + 12 * Double(phase)))), "studio": .studio(horizon: 0.5 + 0.1 * phase), "aurora": .aurora(altitude: 0.6 + 0.1 * phase),
        "silk": .silk(angle: .degrees(22 + 20 * Double(phase))), "threads": .threads(spread: 0.4 + 0.1 * phase),
        "hexPulse": .hexPulse(events: [.init(origin: SIMD2(0.5, 0.5), time: 0), .init(origin: SIMD2(0.3 + 0.2 * phase, 0.7), time: 0.2, strength: 0.8)]), "truchet": .truchet(phase: phase),
        "layeredRidges": .layeredRidges(sunHeight: 0.45 + 0.2 * phase)
    ]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum MaterialsSuite {
    internal static func register() {
        patterns.forEach { tags, pattern in registerEffect("MaterialEffect.encode", tags: tags) { _ in MaterialEffect(pattern: pattern, lighting: lighting, seed: 1) } }

        Resolution.sweep.forEach { resolution in
            zip(backdrops(0), backdrops(1)).forEach { first, second in
                registerMetalWorkload("BackgroundEffect.encode", tags: ["variant": first.key, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let output = try makeTexture(device: Renderer.shared.device, width: resolution.width, height: resolution.height)
                    return WorkloadDescriptor(label: "Materials.backdrop", outputTexture: output, trackedAllocations: [output]) { frame, graph throws(RenderingError) in
                        try (frame == 0 ? first.value : second.value).encode(to: output, into: &graph, context: EffectContext(time: Double(frame) * 0.75 + 0.5))
                    }
                }
            }

            registerMetalWorkload("ClearSky.encode", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let device = try Renderer.shared.device
                let output = try makeTexture(device: device, width: resolution.width, height: resolution.height)
                let skies = [ClearSky(sun: SIMD3(0.4, 0.35, 0.85)), ClearSky(sun: SIMD3(-0.3, 0.55, 0.78))]
                let lookups = try await prepareOnGPU(on: device, label: "ClearSkySetup") { graph throws(RenderingError) in try skies.map { sky throws(RenderingError) in try sky.prepare(into: &graph) }
                }
                return WorkloadDescriptor(label: "Materials.clearSky", outputTexture: output, trackedAllocations: [output]) { frame, graph throws(RenderingError) in
                    try skies[frame].encode(lookups[frame], to: output, into: &graph)
                }
            }

            worldMaps.forEach { name, map in
                registerMetalWorkload("WorldTexture.encode", tags: ["map": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let positions = try (0...1).map { frame throws(RenderingError) in
                        try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: frame)
                    }
                    let normals = try (0...1).map { frame throws(RenderingError) in try worldNormalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: frame) }
                    let ids = try objectIDTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                    let tile = try naturalTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                    let texture = WorldTexture(tileSize: 0.5, rotation: .degrees(15), variation: 0.8)
                    return WorkloadDescriptor(label: "Materials.worldTexture", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + positions + normals + [ids, tile]) {
                        frame, graph throws(RenderingError) in
                        try texture.encode(image: tile, as: map, positions: positions[frame], normals: normals[frame], objectIDs: ids, to: surfaces.output, into: &graph)
                    }
                }
            }

            registerMetalWorkload("MaterialEffect.projected", tags: ["pattern": stone.name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let positions = try (0...1).map { frame throws(RenderingError) in try worldPositionTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: frame) }
                let material = MaterialEffect(pattern: stone.pattern, lighting: lighting, seed: 1)
                return WorkloadDescriptor(label: "Materials.projected", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + positions) { frame, graph throws(RenderingError) in
                    try material.encode(to: surfaces.output, into: &graph, positions: positions[frame])
                }
            }
        }
    }
}
