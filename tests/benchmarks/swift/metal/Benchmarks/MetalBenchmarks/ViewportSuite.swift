internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum ViewportSuite {
    internal static func register() {
        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"

            registerMetalWorkload("ViewportDaylight.sunShadow", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let renderer = try Renderer.shared
                let device = renderer.device
                let library = try EffectLibrary.pipelineLibrary(on: device)
                let daylight = try await ViewportDaylight.prepare(using: library)
                let scene = try await makeViewportAcceleration(renderer: renderer)
                let pos = try worldPositionTexture(device: device, width: width, height: height, frame: 0)
                let norm = try worldNormalTexture(device: device, width: width, height: height, frame: 0)
                let output = try makeTexture(device: device, width: width, height: height, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite])
                let surface = ViewportSurfaces(worldPosition: pos, worldNormal: norm)
                let opts = ViewportDaylight.RayOptions(normalBias: 0.01, maximumDistance: 50)
                return WorkloadDescriptor(
                    label: "Viewport.sunShadow", pixels: width * height, bytesPerFrame: width * height * 36, resourceBytes: pos.allocatedSize + norm.allocatedSize + output.allocatedSize,
                    inspectedFunction: "viewport_sun_shadow", outputTexture: output, trackedAllocations: [pos, norm, output] + scene.dependencies
                ) { frame, graph throws(RenderingError) in
                    let dir = frame == 0 ? SIMD3<Float>(0.4, 0.6, 0.7) : SIMD3<Float>(-0.4, 0.7, 0.6)
                    try daylight.sunShadow(surface, scene: scene, direction: dir, up: SIMD3(0, 1, 0), angularRadius: 0.02, options: opts, sequence: UInt32(frame), to: output, into: &graph)
                }
            }

            registerMetalWorkload("ViewportDaylight.sunlightAndMap", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let renderer = try Renderer.shared
                let device = renderer.device
                let library = try EffectLibrary.pipelineLibrary(on: device)
                let daylight = try await ViewportDaylight.prepare(using: library)
                let scene = try await makeViewportAcceleration(renderer: renderer)
                let pos = try worldPositionTexture(device: device, width: width, height: height, frame: 0)
                let norm = try worldNormalTexture(device: device, width: width, height: height, frame: 0)
                let accum = try makeTexture(device: device, width: width, height: height, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite])
                let palette = try makeRampTexture(device: device)
                let output = try makeTexture(device: device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
                let surface = ViewportSurfaces(worldPosition: pos, worldNormal: norm)
                let opts = ViewportDaylight.RayOptions(normalBias: 0.01, maximumDistance: 50)
                return WorkloadDescriptor(
                    label: "Viewport.sunlight", pixels: width * height, bytesPerFrame: width * height * 44,
                    resourceBytes: pos.allocatedSize + norm.allocatedSize + accum.allocatedSize + palette.allocatedSize + output.allocatedSize, inspectedFunction: "viewport_sunlight_hours",
                    outputTexture: output, trackedAllocations: [pos, norm, accum, palette, output] + scene.dependencies
                ) { frame, graph throws(RenderingError) in
                    let interval = ViewportDaylight.SunInterval(startDirection: frame == 0 ? SIMD3(0.5, 0.4, 0.7) : SIMD3(-0.5, 0.4, 0.7), endDirection: SIMD3(0.1, 0.8, 0.5), hours: 6)
                    try daylight.sunlight(surface, scene: scene, interval: interval, up: SIMD3(0, 1, 0), measure: .energy, options: opts, sequence: UInt32(frame), to: accum, into: &graph)
                    try daylight.mapDaylight(accum, positions: pos, statistic: .total, range: 0...6, palette: palette, to: output, into: &graph)
                }
            }

            [8, 32].forEach { rays in
                registerMetalWorkload("ViewportDaylight.skyExposure", tags: ["rays": "\(rays)", "resolution": resolution]) { () async throws(RenderingError) in
                    let renderer = try Renderer.shared
                    let device = renderer.device
                    let library = try EffectLibrary.pipelineLibrary(on: device)
                    let daylight = try await ViewportDaylight.prepare(using: library)
                    let scene = try await makeViewportAcceleration(renderer: renderer)
                    let pos = try worldPositionTexture(device: device, width: width, height: height, frame: 0)
                    let norm = try worldNormalTexture(device: device, width: width, height: height, frame: 0)
                    let output = try makeTexture(device: device, width: width, height: height, pixelFormat: .rg32Float, usage: [.shaderRead, .shaderWrite])
                    let surface = ViewportSurfaces(worldPosition: pos, worldNormal: norm)
                    let opts = ViewportDaylight.RayOptions(normalBias: 0.01, maximumDistance: 50)
                    return WorkloadDescriptor(
                        label: "Viewport.skyExposure", pixels: width * height, bytesPerFrame: width * height * 40, resourceBytes: pos.allocatedSize + norm.allocatedSize + output.allocatedSize,
                        inspectedFunction: "viewport_sky_exposure", outputTexture: output, trackedAllocations: [pos, norm, output] + scene.dependencies
                    ) { frame, graph throws(RenderingError) in
                        try daylight.skyExposure(
                            surface, scene: scene, up: SIMD3(0, 1, 0), measure: .luminanceGradient(contrast: 0.6), options: opts, firstSample: UInt32(frame * rays), rays: rays, to: output,
                            into: &graph)
                    }
                }
            }

            [512, 4_096].forEach { segmentCount in
                registerMetalWorkload("ViewportDrawing.draftingLines", tags: ["segments": "\(segmentCount)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let drawing = try await ViewportDrawing.prepare(using: library, format: surfaces.output.pixelFormat)
                    let segments = try makeLineSegments(count: segmentCount, device: surfaces.device)
                    let pos = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let camA = try defaultViewportCamera(width: width, height: height, shift: 0)
                    let camB = try defaultViewportCamera(width: width, height: height, shift: 0.08)
                    let stroke = ViewportDrawing.Stroke(width: 2, color: SIMD4(0.95, 0.95, 0.98, 1))
                    let hidden = ViewportDrawing.HiddenStroke(
                        occlusion: pos, stroke: ViewportDrawing.Stroke(width: 1, color: SIMD4(0.5, 0.5, 0.6, 0.5), dash: [6, 4]), depthBias: 0.02, fade: 0.5, fadeDepth: 4)
                    let pencil = ViewportDrawing.Pencil(passes: 2, overshoot: 4, wobble: 1.2, pressure: 0.75, paperGrain: 0.2)
                    return WorkloadDescriptor(
                        label: "Viewport.draftingLines", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24,
                        resourceBytes: surfaces.resourceBytes + pos.allocatedSize + segments.buffer.allocatedSize, inspectedFunction: nil, outputTexture: surfaces.output,
                        trackedAllocations: surfaces.allocations + [pos, segments.buffer]
                    ) { frame, graph throws(RenderingError) in
                        try drawing.draftingLines(segments, camera: frame == 0 ? camA : camB, stroke: stroke, to: surfaces.output, into: &graph, hiddenStyle: hidden, pencilStyle: pencil, load: .clear)
                    }
                }
            }

            [("sectionCap", 0), ("xray", 1), ("layeredTransparency", 2)].forEach { mode, kind in
                registerMetalWorkload("ViewportDrawing.\(mode)", tags: ["triangles": "2048", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let drawing = try await ViewportDrawing.prepare(using: library, format: surfaces.output.pixelFormat)
                    let mesh = try makeMeshVertices(triangles: 2_048, device: surfaces.device)
                    let pos = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let camA = try defaultViewportCamera(width: width, height: height, shift: 0)
                    let camB = try defaultViewportCamera(width: width, height: height, shift: 0.1)
                    let plane = try defaultViewportPlane()
                    let section = ViewportDrawing.SectionMaterial(color: SIMD4(0.85, 0.35, 0.25, 1), ink: SIMD4(0.1, 0.1, 0.12, 1), spacing: 8, angle: 0.785, hatchWidth: 1.5, cutWidth: 2)
                    return WorkloadDescriptor(
                        label: "Viewport.\(mode)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes + pos.allocatedSize + mesh.buffer.allocatedSize,
                        inspectedFunction: nil, outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [pos, mesh.buffer]
                    ) { frame, graph throws(RenderingError) in
                        let cam = frame == 0 ? camA : camB
                        switch kind {
                        case 0:
                            try drawing.sectionCap(closedMesh: mesh, camera: cam, plane: plane, positions: pos, material: section, surfaceBias: 0.02, to: surfaces.output, into: &graph, load: .clear)
                        case 1:
                            try drawing.xray(
                                mesh, camera: cam, opaquePositions: pos, density: 0.45, rimExponent: 2.2, minimumDensity: 0.1, depthBias: 0.02, to: surfaces.output, into: &graph, load: .clear)
                        default:
                            try drawing.layeredTransparency(mesh, camera: cam, opaquePositions: pos, tint: SIMD4(0.75, 0.88, 1, 0.5), depthBias: 0.02, to: surfaces.output, into: &graph, load: .clear)
                        }
                    }
                }
            }

            [(4_096, ViewportSplats.Harmonics.linear, "sh1"), (16_384, ViewportSplats.Harmonics.cubic, "sh3")].forEach { count, degree, shTag in
                registerMetalWorkload("ViewportSplats.draw", tags: ["splats": "\(count)", "harmonics": shTag, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let renderer = try await ViewportSplats.prepare(using: library, format: surfaces.output.pixelFormat)
                    let (splats, harmonics) = try makeGaussians(count: count, degree: degree, device: surfaces.device)
                    let pos = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let camA = try defaultViewportCamera(width: width, height: height, shift: 0)
                    let camB = try defaultViewportCamera(width: width, height: height, shift: 0.08)
                    return WorkloadDescriptor(
                        label: "Viewport.splats", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24,
                        resourceBytes: surfaces.resourceBytes + pos.allocatedSize + splats.buffer.allocatedSize + harmonics.buffer.allocatedSize, inspectedFunction: "viewport_splat_keys",
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [pos, splats.buffer, harmonics.buffer]
                    ) { frame, graph throws(RenderingError) in
                        try renderer.draw(
                            splats, harmonics: harmonics, degree: degree, camera: frame == 0 ? camA : camB, opaquePositions: pos, supportSigma: 3, minimumPixelVariance: 0.3, to: surfaces.output,
                            into: &graph, load: .clear)
                    }
                }
            }

            let styleModes: [(name: String, fn: String, id: Int)] = [
                ("printHatch", "viewport_surface_hatch", 0), ("printDots", "viewport_surface_dots", 1), ("referenceGrid", "viewport_reference_grid", 2), ("isolineBands", "viewport_isoline_band", 3),
                ("materialCapture", "viewport_matcap_shade", 4), ("surfaceAngleMap", "viewport_surface_angle_map", 5), ("coolWarmShade", "viewport_cool_warm_shade", 6),
                ("reflectionLines", "viewport_reflection_lines", 7)
            ]
            styleModes.forEach { name, fn, kind in
                registerMetalWorkload("ViewportSurfaceStyle.\(name)", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let styler = try await ViewportSurfaceStyle.prepare(using: library)
                    let posA = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let posB = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let normA = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let normB = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let scalarA = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0)
                    let scalarB = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 1)
                    let sphere = try naturalTexture(device: surfaces.device, width: 256, height: 256, frame: 0)
                    let ramp = try makeRampTexture(device: surfaces.device)
                    let cam = try defaultViewportCamera(width: width, height: height)
                    let plane = try defaultViewportPlane()
                    return WorkloadDescriptor(
                        label: "Viewport.\(name)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 40,
                        resourceBytes: surfaces.resourceBytes + posA.allocatedSize * 2 + normA.allocatedSize * 2 + scalarA.allocatedSize * 2 + sphere.allocatedSize + ramp.allocatedSize,
                        inspectedFunction: fn, outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [posA, posB, normA, normB, scalarA, scalarB, sphere, ramp]
                    ) { frame, graph throws(RenderingError) in
                        let surf = ViewportSurfaces(worldPosition: frame == 0 ? posA : posB, worldNormal: frame == 0 ? normA : normB)
                        let shade = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        switch kind {
                        case 0:
                            try styler.printSurface(
                                surf, shade: shade, style: .hatch(wobble: 0.2, crossThreshold: 0.45), spacing: 6, angle: 0.5, paper: SIMD4(0.96, 0.94, 0.9, 1), ink: SIMD4(0.1, 0.1, 0.12, 1),
                                to: surfaces.output, into: &graph)
                        case 1:
                            try styler.printSurface(
                                surf, shade: shade, style: .dots(contrast: 1.1, maximumRadius: 0.48), spacing: 6, angle: 0.25, paper: SIMD4(0.96, 0.94, 0.9, 1), ink: SIMD4(0.1, 0.1, 0.12, 1),
                                to: surfaces.output, into: &graph)
                        case 2:
                            try styler.referenceGrid(
                                camera: cam, plane: plane, occlusion: frame == 0 ? posA : posB, unit: 1, subdivisions: 10, lineWidth: 1.5, fadeDistance: 30, minor: SIMD4(0.4, 0.4, 0.45, 0.4),
                                major: SIMD4(0.6, 0.6, 0.7, 0.7), xAxis: SIMD4(0.9, 0.2, 0.2, 1), yAxis: SIMD4(0.2, 0.85, 0.3, 1), to: surfaces.output, into: &graph)
                        case 3:
                            try styler.isolineBands(
                                frame == 0 ? scalarA : scalarB, ramp: ramp, interval: 0.08, indexEvery: 5, range: 0...1, fillBands: 0.65, lineWidth: 1.2, ink: SIMD4(0.08, 0.08, 0.1, 1),
                                to: surfaces.output, into: &graph)
                        case 4: try styler.materialCapture(surf, camera: cam, sphere: sphere, objectTint: shade, rotation: Float(frame) * 0.4, to: surfaces.output, into: &graph)
                        case 5:
                            try styler.surfaceAngleMap(
                                surf, measurement: .aspect(north: SIMD3(0, 0, -1)), axis: SIMD3(0, 1, 0), rangeInRadians: 0...Float.pi, bands: 12, opacity: 0.9, faceNormalsFromPositions: false,
                                palette: ramp, to: surfaces.output, into: &graph)
                        case 6:
                            try styler.coolWarmShade(
                                surf, camera: cam, material: shade, lightDirection: SIMD3(0.4, 0.6, 0.7), cool: SIMD3(0.2, 0.35, 0.75), warm: SIMD3(0.95, 0.65, 0.3), materialInfluence: 0.4,
                                highlight: 0.5, shininess: 32, to: surfaces.output, into: &graph)
                        default:
                            try styler.reflectionLines(
                                surf, camera: cam, stripeAxis: SIMD3(0, 1, 0), cycles: 12, softness: 0.12, dark: SIMD3(0.08, 0.08, 0.1), light: SIMD3(0.95, 0.95, 0.98), opacity: 0.9,
                                to: surfaces.output, into: &graph)
                        }
                    }
                }
            }

            let visModes: [(name: String, fn: String, id: Int)] = [
                ("ambientOcclusion", "viewport_ambient_occlusion", 0), ("cavityShade", "viewport_cavity_shade", 1), ("eyeDomeShade", "viewport_eye_dome_shade", 2),
                ("contactShadow", "viewport_contact_shadow", 3), ("occludedGhost", "viewport_occluded_ghost", 4), ("resolveHistory", "viewport_history_resolve", 5),
                ("groundReflection", "viewport_ground_reflection", 6)
            ]
            visModes.forEach { name, fn, kind in
                registerMetalWorkload("ViewportVisibility.\(name)", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let vis = try await ViewportVisibility.prepare(using: library)
                    let posA = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let posB = try worldPositionTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let normA = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let normB = try worldNormalTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let intermediate = try makeTexture(device: surfaces.device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
                    let colorPyramid = try makeTexture(device: surfaces.device, width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite], mipmapped: true)
                    let cam = try defaultViewportCamera(width: width, height: height)
                    let prevCam = try defaultViewportCamera(width: width, height: height, shift: 0.03)
                    let plane = try defaultViewportPlane()
                    return WorkloadDescriptor(
                        label: "Viewport.\(name)", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 44,
                        resourceBytes: surfaces.resourceBytes + posA.allocatedSize * 2 + normA.allocatedSize * 2 + intermediate.allocatedSize + colorPyramid.allocatedSize, inspectedFunction: fn,
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [posA, posB, normA, normB, intermediate, colorPyramid]
                    ) { frame, graph throws(RenderingError) in
                        let pos = frame == 0 ? posA : posB
                        let norm = frame == 0 ? normA : normB
                        let surf = ViewportSurfaces(worldPosition: pos, worldNormal: norm)
                        let color = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        switch kind {
                        case 0:
                            try vis.ambientOcclusion(
                                surf, camera: cam, radius: 0.6, thickness: 0.15, strength: 1.2, sequence: UInt32(frame), filterDistance: 0.4, filterSharpness: 8, filterStride: 2,
                                intermediate: intermediate, to: surfaces.output, into: &graph, slices: 3, steps: 8)
                        case 1: try vis.cavityShade(surf, camera: cam, color: color, ridgeGain: 0.6, valleyGain: 0.8, stride: 3, maximumCavityDepth: 0.5, to: surfaces.output, into: &graph)
                        case 2:
                            try vis.eyeDomeShade(positions: pos, camera: cam, color: color, strength: 1.4, shortRadius: 2, longRadius: 8, longRangeInfluence: 0.45, to: surfaces.output, into: &graph)
                        case 3:
                            try vis.contactShadow(
                                surf, camera: cam, lightDirection: SIMD3(0.4, 0.7, 0.5), length: 0.8, thickness: 0.12, normalBias: 0.01, fadeFrom: 0.7, sequence: UInt32(frame), to: surfaces.output,
                                into: &graph, steps: 16)
                        case 4:
                            try vis.occludedGhost(
                                scene: posA, selected: posB, camera: cam, relativeDepthBias: 0.02, patternSpacing: 6, dotRadius: 0.35, outlineWidth: 3, tint: SIMD4(0.2, 0.75, 1, 0.85),
                                to: surfaces.output, into: &graph)
                        case 5:
                            try vis.resolveHistory(
                                color: color, positions: pos, camera: cam, history: .moving(color: surfaces.naturalB, positions: posB, camera: prevCam, currentWeight: 0.25),
                                disocclusionDistance: 0.25, to: surfaces.output, into: &graph)
                        default:
                            let depthPyr = try vis.buildDepthPyramid(positions: pos, camera: cam, into: &graph)
                            try vis.groundReflection(
                                surf, camera: cam, ground: plane, depthPyramid: depthPyr, colorPyramid: colorPyramid, maximumDistance: 12, thickness: 0.25, steps: 32, reflectance: 0.75,
                                planeTolerance: 0.35, normalBias: 0.02, roughness: 0.15, screenEdgeFade: 0.12, environment: SIMD4(0.15, 0.2, 0.28, 1), to: surfaces.output, into: &graph)
                        }
                    }
                }
            }
        }
    }
}
