internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let backdrops: [(label: String, effect: BackgroundEffect)] = [
    (
        label: "colorField",
        effect: .colorField(
            points: [
                .init(position: SIMD2(0.2, 0.25), color: .blue, drift: SIMD2(0.05, 0)), .init(position: SIMD2(0.8, 0.3), color: .purple, drift: SIMD2(-0.04, 0.03)),
                .init(position: SIMD2(0.5, 0.8), color: .orange, drift: SIMD2(0.02, -0.05))
            ], falloff: 1.8, speed: 0.4, grain: 0.5, seed: 1)
    ), (label: "girih", effect: .girih(.init(tiling: .hexagonal, size: 64, contactAngle: .degrees(30), width: 0.12, gap: 0.04, weave: 0.5, relief: 0.4), ground: .black, upper: .orange, lower: .blue)),
    (label: "studio", effect: .studio(horizon: 0.55, curve: 0.3, pool: SIMD2(0.5, 0.65), radius: 0.45, contact: 0.35, wall: .gray, floor: .black)),
    (label: "aurora", effect: .aurora(speed: 0.5, altitude: 0.35, height: 0.5, folds: 4, intensity: 0.9, sky: .black, lower: .green, upper: .purple, seed: 3)),
    (label: "silk", effect: .silk(scale: 4, angle: .degrees(25), folds: 3.5, speed: 0.3, sheen: 0.7, highlight: 0.5, shadow: .indigo, light: .cyan, seed: 5)),
    (label: "threads", effect: .threads(count: 24, spread: 0.6, amplitude: 0.15, speed: 0.4, width: 2, center: 0.5, intensity: 0.85, ground: .black, lower: .teal, upper: .mint, seed: 7)),
    (
        label: "hexPulse",
        effect: .hexPulse(
            size: 28, events: [.init(origin: SIMD2(0.5, 0.5), time: 0, strength: 1), .init(origin: SIMD2(0.3, 0.7), time: 0.2, strength: 0.8)], speed: 4, decay: 0.8, gap: 2, restingGlow: 0.1,
            ground: .black, active: .cyan)
    ), (label: "truchet", effect: .truchet(cell: 48, width: 8, phase: 0.3, speed: 0.25, bands: 3, ground: .black, path: .yellow, seed: 9)),
    (label: "layeredRidges", effect: .layeredRidges(layers: 8, roughness: 0.55, haze: 0.4, frequency: 2.5, sunHeight: 0.35, drift: 0.2, sky: .blue, terrain: .indigo, seed: 11))
]

private let materials: [(label: String, pattern: MaterialEffect.Pattern)] = [
    (label: "paper", pattern: .paper(scale: 2, tooth: 0.4, fiber: 0.5, laidSpacing: 8, folds: [.init(center: SIMD2(0.5, 0.5), angle: .degrees(20), relief: 0.35)], tint: .white)),
    (
        label: "timber",
        pattern: .timber(
            boardSize: SIMD2(0.4, 1.2), joint: 0.004, species: .init(ringSpacing: 0.012, latewoodFraction: 0.35, fiberDistortion: 0.25, poreDepth: 0.2, rayVisibility: 0.3), cutAngle: 0.2,
            contrast: 0.7, age: 0.3, earlywood: .yellow, latewood: .brown, patina: .gray)
    ), (label: "stone", pattern: .stone(veinScale: 3.5, sharpness: 4, slabSize: SIMD2(0.6, 0.6), bookmatched: true, ground: .white, cloud: .gray, vein: .black)),
    (
        label: "concrete",
        pattern: .concrete(
            panelSize: SIMD2(1.2, 0.6), tieGrid: SIMD2(2, 1), tieRadius: 0.015, boardWidth: 0.12, boardRelief: 0.3, jointWidth: 0.008, porePitch: 0.04, poreDensity: 0.4, stainAngle: 0.1,
            stainStrength: 0.25, base: .gray, stain: .brown, recess: .black)
    ), (label: "masonry", pattern: .masonry(bond: .herringbone, module: SIMD2(0.22, 0.07), origin: .zero, stagger: 0.5, mortarWidth: 0.01, depth: 0.4, light: .orange, dark: .red, mortar: .gray)),
    (label: "fabric", pattern: .fabric(weave: .twill, threadsPerMeter: SIMD2(400, 400), twist: 0.5, threadHeight: 0.35, warp: .blue, weft: .white)),
    (label: "liquidMetal", pattern: .liquidMetal(speed: 0.6, flowScale: 3, displacement: 0.35, radius: 0.4, shape: .roundedBox(center: SIMD2(0.5, 0.5), halfExtent: SIMD2(0.35, 0.35)), tint: .gray)),
    (label: "metalFlake", pattern: .metalFlake(pitch: 0.008, density: 0.65, flakeRadius: 0.4, flakeRoughness: 0.25, binder: .blue, light: .cyan, dark: .indigo)),
    (
        label: "ceramic",
        pattern: .ceramic(tileSize: SIMD2(0.15, 0.15), joint: 0.005, depth: 0.3, crackleScale: 6, crackleWidth: 0.05, pooling: 0.4, crackle: 0.35, glaze: .teal, absorption: .blue, mortar: .gray)
    ), (label: "terrazzo", pattern: .terrazzo(chipSize: 0.006...0.025, density: 0.6, chipRelief: 0.2, binder: .white, chips: [.black, .orange, .blue, .green, .yellow, .red])),
    (label: "machined", pattern: .machined(direction: .circular, center: SIMD2(0.5, 0.5), angle: 0, grooveSpacing: 0.003, grooveDepth: 0.3, tint: .gray))
]

private let lighting = MaterialLighting(lights: [
    .init(direction: simd_normalize(SIMD3(0.5, 0.6, 1)), intensity: 1.2, color: .white), .init(direction: simd_normalize(SIMD3(-0.6, -0.3, 0.8)), intensity: 0.6, color: .cyan)
])

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum MaterialsSuite {
    internal static func register() {
        backdrops.forEach { label, effect in registerEffect(label, evolves: true) { _ in effect } }
        materials.forEach { label, pattern in registerEffect(label, evolves: true) { _ in MaterialEffect(pattern: pattern, lighting: lighting, seed: 1) } }

        BenchScales.singleHD.forEach { width, height in
            let resolution = "\(width)x\(height)"

            registerMetalWorkload("ClearSky.encode", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let skies = [ClearSky(sun: SIMD3(0.4, 0.35, 0.85)), ClearSky(sun: SIMD3(-0.3, 0.55, 0.78))]
                return WorkloadDescriptor(label: "Materials.clearSky", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try skies[frame].encode(skies[frame].prepare(into: &graph), to: surfaces.output, into: &graph)
                }
            }

            [(48, false, "single"), (32, true, "temporal")].forEach { steps, resumes, mode in
                registerMetalWorkload("CloudLayer.encode", tags: ["mode": mode, "steps": "\(steps)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let clouds = CloudLayer(sun: simd_normalize(SIMD3(0.4, 0.5, 0.75)), steps: steps, seed: 13)
                    return WorkloadDescriptor(label: "Materials.clouds", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try clouds.encode(to: surfaces.output, at: Double(frame) * 0.5 + 1, into: &graph, history: resumes ? surfaces.naturalA : nil)
                    }
                }
            }

            registerMetalWorkload("WorldTexture.encode", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let positions = try [UInt32(0), 1].map { frame throws(RenderingError) in try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: frame) }
                let normals = try [UInt32(0), 1].map { frame throws(RenderingError) in try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: frame) }
                let ids = try objectIDTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let tile = try naturalTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                let texture = WorldTexture(tileSize: 0.5, rotation: .degrees(15), sharpness: 4, variation: 0.8)
                return WorkloadDescriptor(label: "Materials.worldTexture", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + positions + normals + [ids, tile]) {
                    frame, graph throws(RenderingError) in
                    try texture.encode(image: tile, as: .color, positions: positions[frame], normals: normals[frame], objectIDs: ids, to: surfaces.output, into: &graph)
                }
            }

            registerMetalWorkload("MaterialEffect.projected", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let positions = try [UInt32(0), 1].map { frame throws(RenderingError) in try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: frame) }
                let material = MaterialEffect(
                    pattern: .stone(veinScale: 3.5, sharpness: 4, slabSize: SIMD2(0.6, 0.6), bookmatched: true, ground: .white, cloud: .gray, vein: .black), lighting: lighting, seed: 1)
                return WorkloadDescriptor(label: "Material.projected", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + positions) { frame, graph throws(RenderingError) in
                    try material.encode(to: surfaces.output, into: &graph, positions: positions[frame])
                }
            }
        }
    }
}
