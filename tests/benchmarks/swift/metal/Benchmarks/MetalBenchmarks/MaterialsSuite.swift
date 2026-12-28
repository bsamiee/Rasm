internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let worldMaps: KeyValuePairs<String, WorldTexture.Map> = ["color": .color, "tangentNormal": .tangentNormal]

private func backdrops(_ phase: Float) -> KeyValuePairs<String, any BackgroundEffect> {
    let drift = SIMD2<Float>(0.05, -0.04) * (1 + phase)
    return [
        "pointGradient": PointGradient(
            points: [
                .init(position: SIMD2(0.2, 0.25), color: .blue, drift: drift), .init(position: SIMD2(0.8, 0.3), color: .purple, drift: -drift),
                .init(position: SIMD2(0.5, 0.8), color: .orange, drift: SIMD2(drift.y, drift.x))
            ], speed: 0.4), "girih": Girih(contactAngle: .degrees(30 + 12 * Double(phase))), "studio": StudioSweep(horizon: 0.5 + 0.1 * phase), "aurora": Aurora(altitude: 0.6 + 0.1 * phase),
        "silk": Silk(angle: .degrees(22 + 20 * Double(phase))), "threads": LightThreads(spread: 0.4 + 0.1 * phase),
        "hexPulse": HexPulse(events: [.init(origin: SIMD2(0.5, 0.5), time: 0), .init(origin: SIMD2(0.3 + 0.2 * phase, 0.7), time: 0.2, strength: 0.8)]), "truchet": Truchet(phase: phase),
        "layeredRidges": LayeredRidges(sunHeight: 0.45 + 0.2 * phase)
    ]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum MaterialsSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        zip(backdrops(0), backdrops(1)).forEach { first, second in
            registerMetalWorkload("BackgroundEffect.encode", tags: ["variant": first.key, "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                return WorkloadDescriptor(label: "Materials.backdrop", outputTexture: output) { frame, graph throws(RenderingError) in
                    try (frame == 0 ? first.value : second.value).encode(to: output, into: &graph, context: EffectContext(time: Double(frame) * 0.75 + 0.5))
                }
            }
        }

        registerMetalWorkload("ClearSky.encode", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let output = try resolution.output()
            let skies = [ClearSky(sun: SIMD3(0.4, 0.35, 0.85)), ClearSky(sun: SIMD3(-0.3, 0.55, 0.78))]
            let sessions = skies.map { _ in ComputeEffectSession(device: output.device) }
            return WorkloadDescriptor(label: "Materials.clearSky", outputTexture: output) { frame, graph throws(RenderingError) in
                try skies[frame].encode(to: output, session: sessions[frame], into: &graph)
            }
        }

        worldMaps.forEach { name, map in
            registerMetalWorkload("WorldTexture.encode", tags: ["map": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let output = try resolution.output()
                let positions = try resolution.textures(on: output.device, worldPositionTexture)
                let normals = try resolution.textures(on: output.device, worldNormalTexture)
                let ids = try objectIDTexture(device: output.device, width: resolution.width, height: resolution.height, frame: 0)
                let tile = try naturalTexture(device: output.device, width: 256, height: 256, frame: 0)
                let texture = WorldTexture(tileSize: 0.5, rotation: .degrees(15), variation: 0.8)
                return WorkloadDescriptor(label: "Materials.worldTexture", outputTexture: output, inputs: positions + normals + [ids, tile]) { frame, graph throws(RenderingError) in
                    try texture.encode(image: tile, as: map, positions: positions[frame], normals: normals[frame], objectIDs: ids, to: output, into: &graph)
                }
            }
        }
    }
}
