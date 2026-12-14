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

private struct BackdropRow: Sendable {
    let label: String
    let effect: BackgroundEffect
}

private let backdropRows: [BackdropRow] = [
    BackdropRow(
        label: "colorField",
        effect: .colorField(
            points: [
                .init(position: SIMD2(0.2, 0.25), color: .blue, drift: SIMD2(0.05, 0)), .init(position: SIMD2(0.8, 0.3), color: .purple, drift: SIMD2(-0.04, 0.03)),
                .init(position: SIMD2(0.5, 0.8), color: .orange, drift: SIMD2(0.02, -0.05))
            ], falloff: 1.8, speed: 0.4, grain: 0.5, seed: 1)),
    BackdropRow(label: "girih", effect: .girih(tiling: .hexagonal, size: 64, contactAngle: .degrees(30), width: 6, gap: 2, weave: 0.5, relief: 0.4, ground: .black, upper: .orange, lower: .blue)),
    BackdropRow(label: "studio", effect: .studio(horizon: 0.55, curve: 0.3, pool: SIMD2(0.5, 0.65), radius: 0.45, contact: 0.35, wall: .gray, floor: .black)),
    BackdropRow(label: "aurora", effect: .aurora(speed: 0.5, altitude: 0.35, height: 0.5, folds: 4, intensity: 0.9, sky: .black, lower: .green, upper: .purple, seed: 3)),
    BackdropRow(label: "silk", effect: .silk(scale: 4, angle: .degrees(25), folds: 3.5, speed: 0.3, sheen: 0.7, highlight: 0.5, shadow: .indigo, light: .cyan, seed: 5)),
    BackdropRow(label: "threads", effect: .threads(count: 24, spread: 0.6, amplitude: 0.15, speed: 0.4, width: 2, center: 0.5, intensity: 0.85, ground: .black, lower: .teal, upper: .mint, seed: 7)),
    BackdropRow(
        label: "hexPulse",
        effect: .hexPulse(
            size: 28, events: [.init(origin: SIMD2(0.5, 0.5), time: 0, strength: 1), .init(origin: SIMD2(0.3, 0.7), time: 0.2, strength: 0.8)], speed: 4, decay: 0.8, gap: 2, restingGlow: 0.1,
            ground: .black, active: .cyan)), BackdropRow(label: "truchet", effect: .truchet(cell: 48, width: 8, phase: 0.3, speed: 0.25, bands: 3, ground: .black, path: .yellow, seed: 9)),
    BackdropRow(label: "layeredRidges", effect: .layeredRidges(layers: 8, roughness: 0.55, haze: 0.4, frequency: 2.5, sunHeight: 0.35, drift: 0.2, sky: .blue, terrain: .indigo, seed: 11))
]

private struct MaterialRow: Sendable {
    let label: String
    let pattern: MaterialEffect.Pattern
}

private let materialRows: [MaterialRow] = [
    MaterialRow(label: "paper", pattern: .paper(scale: 2, tooth: 0.4, fiber: 0.5, laidSpacing: 8, folds: [.init(center: SIMD2(0.5, 0.5), angle: .degrees(20), relief: 0.35)], tint: .white)),
    MaterialRow(
        label: "timber",
        pattern: .timber(
            boardSize: SIMD2(0.4, 1.2), joint: 0.004, species: .init(ringSpacing: 0.012, latewoodFraction: 0.35, fiberDistortion: 0.25, poreDepth: 0.2, rayVisibility: 0.3), cutAngle: 0.2,
            contrast: 0.7, age: 0.3, earlywood: .yellow, latewood: .brown, patina: .gray)),
    MaterialRow(label: "stone", pattern: .stone(veinScale: 3.5, sharpness: 4, slabSize: SIMD2(0.6, 0.6), bookmatched: true, ground: .white, cloud: .gray, vein: .black)),
    MaterialRow(
        label: "concrete",
        pattern: .concrete(
            panelSize: SIMD2(1.2, 0.6), tieGrid: SIMD2(2, 1), tieRadius: 0.015, boardWidth: 0.12, boardRelief: 0.3, jointWidth: 0.008, porePitch: 0.04, poreDensity: 0.4, stainAngle: 0.1,
            stainStrength: 0.25, base: .gray, stain: .brown, recess: .black)),
    MaterialRow(
        label: "masonry", pattern: .masonry(bond: .herringbone, module: SIMD2(0.22, 0.07), origin: .zero, stagger: 0.5, mortarWidth: 0.01, depth: 0.4, light: .orange, dark: .red, mortar: .gray)),
    MaterialRow(label: "fabric", pattern: .fabric(weave: .twill, threadsPerMeter: SIMD2(400, 400), twist: 0.5, threadHeight: 0.35, warp: .blue, weft: .white)),
    MaterialRow(
        label: "liquidMetal", pattern: .liquidMetal(speed: 0.6, flowScale: 3, displacement: 0.35, radius: 0.4, shape: .roundedBox(center: SIMD2(0.5, 0.5), halfExtent: SIMD2(0.35, 0.35)), tint: .gray)),
    MaterialRow(label: "metalFlake", pattern: .metalFlake(pitch: 0.008, density: 0.65, flakeRadius: 0.4, flakeRoughness: 0.25, binder: .blue, light: .cyan, dark: .indigo)),
    MaterialRow(
        label: "ceramic",
        pattern: .ceramic(tileSize: SIMD2(0.15, 0.15), joint: 0.005, depth: 0.3, crackleScale: 6, crackleWidth: 0.05, pooling: 0.4, crackle: 0.35, glaze: .teal, absorption: .blue, mortar: .gray)),
    MaterialRow(label: "terrazzo", pattern: .terrazzo(chipSize: 0.006...0.025, density: 0.6, chipRelief: 0.2, binder: .white, chips: [.black, .orange, .blue, .green, .yellow, .red])),
    MaterialRow(label: "machined", pattern: .machined(direction: .circular, center: SIMD2(0.5, 0.5), angle: 0, grooveSpacing: 0.003, grooveDepth: 0.3, tint: .gray))
]

private let materialLighting2 = MaterialLighting(lights: [
    .init(direction: simd_normalize(SIMD3(0.5, 0.6, 1)), intensity: 1.2, color: .white), .init(direction: simd_normalize(SIMD3(-0.6, -0.3, 0.8)), intensity: 0.6, color: .cyan)
])

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum MaterialsSuite {
    internal static func register() {
        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"

            [("plain", false), ("masked", true)].forEach { mode, useVisibility in
                registerMetalWorkload("ClearSky.encode", tags: ["mode": mode, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let vis = useVisibility ? try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0) : nil
                    let sky0 = ClearSky(sun: simd_normalize(SIMD3(0.4, 0.35, 0.85)))
                    let sky1 = ClearSky(sun: simd_normalize(SIMD3(-0.3, 0.55, 0.78)))
                    return WorkloadDescriptor(
                        label: "Materials.clearSky", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 12, resourceBytes: surfaces.resourceBytes + (vis?.allocatedSize ?? 0),
                        inspectedFunction: useVisibility ? "render_clear_sky_masked" : "render_clear_sky", outputTexture: surfaces.output,
                        trackedAllocations: surfaces.allocations + (vis.map { [$0] } ?? [])
                    ) { frame, graph throws(RenderingError) in
                        let sky = frame == 0 ? sky0 : sky1
                        let table = try sky.prepare(into: &graph)
                        try sky.encode(table, to: surfaces.output, into: &graph, visibility: vis)
                    }
                }
            }

            [(16, false, "single"), (48, false, "single"), (32, true, "temporal")].forEach { steps, useHistory, mode in
                registerMetalWorkload("CloudLayer.encode", tags: ["mode": mode, "steps": "\(steps)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let clouds = CloudLayer(sun: simd_normalize(SIMD3(0.4, 0.5, 0.75)), steps: steps, seed: 13)
                    return WorkloadDescriptor(
                        label: "Materials.clouds", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes,
                        inspectedFunction: useHistory ? "render_cloud_layer_temporal" : "render_cloud_layer", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in try clouds.encode(to: surfaces.output, at: Double(frame) * 0.5 + 1, into: &graph, history: useHistory ? surfaces.naturalA : nil) }
                }
            }

            registerMetalWorkload("LightingEffect.layerStylesSDF", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let maskA = try signedDistanceMaskTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let maskB = try signedDistanceMaskTexture(device: surfaces.device, width: width, height: height, frame: 1)
                let effect = LightingEffect.layerStylesSDF(.glowing)
                return WorkloadDescriptor(
                    label: "Materials.layerStyles", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes + maskA.allocatedSize + maskB.allocatedSize,
                    inspectedFunction: "layer_effects_composite", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [maskA, maskB]
                ) { frame, graph throws(RenderingError) in try effect.encode(source: frame == 0 ? maskA : maskB, destination: surfaces.output, context: .idle, budget: .full, into: &graph) }
            }

            registerMetalWorkload("FlutedGlassEffect.encode", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let effect = FlutedGlassEffect(pitch: 14, depth: 8, blur: 2)
                return WorkloadDescriptor(
                    label: "Materials.flutedGlass", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finish_fluted_glass",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try effect.encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, context: .idle, budget: .full, into: &graph)
                }
            }

            [("color", WorldTexture.Map.color, "finish_world_texture_color"), ("tangentNormal", WorldTexture.Map.tangentNormal, "finish_world_texture_normal")].forEach { mapTag, mapKind, function in
                registerMetalWorkload("WorldTexture.encode", tags: ["map": mapTag, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let posA = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let posB = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let normA = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let normB = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let ids = try objectIDTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let tile = try naturalTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                    let worldTex = WorldTexture(tileSize: 0.5, rotation: .degrees(15), sharpness: 4, variation: 0.8)
                    return WorkloadDescriptor(
                        label: "Materials.worldTexture", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 40,
                        resourceBytes: surfaces.resourceBytes + posA.allocatedSize + posB.allocatedSize + normA.allocatedSize + normB.allocatedSize + ids.allocatedSize + tile.allocatedSize,
                        inspectedFunction: function, outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [posA, posB, normA, normB, ids, tile]
                    ) { frame, graph throws(RenderingError) in
                        try worldTex.encode(image: tile, as: mapKind, positions: frame == 0 ? posA : posB, normals: frame == 0 ? normA : normB, objectIDs: ids, to: surfaces.output, into: &graph)
                    }
                }
            }

            registerMetalWorkload("MaterialEffect.litField", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let heightA = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0)
                let heightB = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 1)
                let effect = MaterialEffect(pattern: .lit(colorRelief: 0.35), lighting: materialLighting2)
                return WorkloadDescriptor(
                    label: "Materials.litField", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 20, resourceBytes: surfaces.resourceBytes + heightA.allocatedSize + heightB.allocatedSize,
                    inspectedFunction: "finish_lit_field", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [heightA, heightB]
                ) { frame, graph throws(RenderingError) in
                    try effect.encode(base: frame == 0 ? surfaces.naturalA : surfaces.naturalB, geometry: frame == 0 ? heightA : heightB, geometryKind: .height, to: surfaces.output, into: &graph)
                }
            }

            registerMetalWorkload("MaterialEffect.filmMap", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let filmA = try motionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let filmB = try motionTexture(device: surfaces.device, width: width, height: height, frame: 1)
                let effect = MaterialEffect(pattern: .thinFilm(.init(thickness: 420, refractiveIndex: 1.5, substrateIndex: 2.2)), lighting: materialLighting2)
                return WorkloadDescriptor(
                    label: "Materials.filmMap", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 20, resourceBytes: surfaces.resourceBytes + filmA.allocatedSize + filmB.allocatedSize,
                    inspectedFunction: "finish_film_map", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [filmA, filmB]
                ) { frame, graph throws(RenderingError) in
                    try effect.encode(base: frame == 0 ? surfaces.naturalA : surfaces.naturalB, thicknessAndAngle: frame == 0 ? filmA : filmB, to: surfaces.output, into: &graph)
                }
            }
        }

        backdropRows.forEach { row in
            registerMetalWorkload("BackgroundEffect.encode", tags: ["pattern": row.label, "resolution": "1920x1080"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                return WorkloadDescriptor(
                    label: "Backdrop.\(row.label)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes, inspectedFunction: "generate_backdrop",
                    outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in try row.effect.encode(to: surfaces.output, into: &graph, context: EffectContext(time: Double(frame) * 0.75 + 0.5)) }
            }
        }

        registerMetalWorkload("BackgroundEffect.girihRelief", tags: ["resolution": "1920x1080"]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
            let girih = BackgroundEffect.girih(tiling: .hexagonal, size: 64, contactAngle: .degrees(30), width: 6, gap: 2, weave: 0.5, relief: 0.5, ground: .black, upper: .orange, lower: .blue)
            return WorkloadDescriptor(
                label: "Backdrop.girihRelief", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 8, resourceBytes: surfaces.resourceBytes, inspectedFunction: "generate_backdrop",
                outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations
            ) { _, graph throws(RenderingError) in try girih.encodeGirihRelief(to: surfaces.output, into: &graph) }
        }

        materialRows.forEach { row in
            [("planar", false, "finish_material_planar"), ("projected", true, "finish_material_projected")].forEach { mode, projected, function in
                registerMetalWorkload("MaterialEffect.encode", tags: ["pattern": row.label, "mode": mode, "resolution": "1920x1080"]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
                    let posA = projected ? try worldPositionTexture(device: surfaces.device, width: 1_920, height: 1_080, frame: 0) : nil
                    let posB = projected ? try worldPositionTexture(device: surfaces.device, width: 1_920, height: 1_080, frame: 1) : nil
                    let matA = MaterialEffect(pattern: row.pattern, lighting: materialLighting2, seed: 1)
                    let matB = MaterialEffect(pattern: row.pattern, lighting: materialLighting2, seed: 2)
                    return WorkloadDescriptor(
                        label: "Material.\(row.label)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * (projected ? 24 : 8),
                        resourceBytes: surfaces.resourceBytes + (posA?.allocatedSize ?? 0) + (posB?.allocatedSize ?? 0), inspectedFunction: function, outputTexture: surfaces.output,
                        requireDistinctFrames: false, trackedAllocations: surfaces.allocations + [posA, posB].compactMap(\.self)
                    ) { frame, graph throws(RenderingError) in
                        try (frame == 0 ? matA : matB).encode(to: surfaces.output, into: &graph, positions: frame == 0 ? posA : posB, context: EffectContext(time: Double(frame) * 0.5))
                    }
                }
            }
        }
    }
}
