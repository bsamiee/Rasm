internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let worldMaps: KeyValuePairs<String, WorldTexture.Map> = ["color": .color, "tangentNormal": .tangentNormal]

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
        }
    }
}
