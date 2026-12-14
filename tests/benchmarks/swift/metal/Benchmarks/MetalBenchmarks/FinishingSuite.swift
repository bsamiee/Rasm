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

private let hatchLayers2: [FinishingHatchLayer] = [
    FinishingHatchLayer(angle: .degrees(30), spacing: 6, length: 24, pressure: 0.8, onset: 0.75, softness: 0.15, jitter: 0.12),
    FinishingHatchLayer(angle: .degrees(-30), spacing: 5, length: 20, pressure: 0.85, onset: 0.45, softness: 0.15, jitter: 0.12)
]

private let hatchLayers6: [FinishingHatchLayer] =
    hatchLayers2 + [
        FinishingHatchLayer(angle: .degrees(60), spacing: 4.5, length: 18, pressure: 0.9, onset: 0.35, softness: 0.12, jitter: 0.15),
        FinishingHatchLayer(angle: .degrees(-60), spacing: 4, length: 16, pressure: 0.9, onset: 0.25, softness: 0.12, jitter: 0.15),
        FinishingHatchLayer(angle: .degrees(10), spacing: 3.5, length: 14, pressure: 0.95, onset: 0.15, softness: 0.1, jitter: 0.18),
        FinishingHatchLayer(angle: .degrees(80), spacing: 3, length: 12, pressure: 0.95, onset: 0.08, softness: 0.1, jitter: 0.2)
    ]

private let spotInkPlates4: [FinishingInkPlate] = [
    FinishingInkPlate(color: SIMD3(0.1, 0.75, 0.9), screen: .round, angle: .degrees(15), spacing: 6),
    FinishingInkPlate(color: SIMD3(0.92, 0.15, 0.55), screen: .ellipse, angle: .degrees(75), spacing: 6),
    FinishingInkPlate(color: SIMD3(0.98, 0.85, 0.12), screen: .diamond, angle: .degrees(0), spacing: 6),
    FinishingInkPlate(color: SIMD3(0.12, 0.12, 0.14), screen: .cross, angle: .degrees(45), spacing: 6)
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum FinishingSuite {
    internal static func register() {
        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"

            registerMetalWorkload("FinishingPass.encodeGain", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let map = try FinishingGainMap(minimumLogGain: SIMD3(repeating: -1), maximumLogGain: SIMD3(repeating: 2), headroom: 1...4)
                return WorkloadDescriptor(
                    label: "Finishing.encodeGain", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_encode_gain",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    let std = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                    let hdr = frame == 0 ? surfaces.naturalB : surfaces.naturalA
                    try FinishingPass.encodeGain(standard: std, hdr: hdr, map: map, to: surfaces.output, into: &graph)
                }
            }

            registerMetalWorkload("FinishingPass.gainMap", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let map = try FinishingGainMap(minimumLogGain: SIMD3(repeating: -1), maximumLogGain: SIMD3(repeating: 2), headroom: 1...4)
                return WorkloadDescriptor(
                    label: "Finishing.gainMap", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_apply_gain",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    let std = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                    let gain = frame == 0 ? surfaces.naturalB : surfaces.naturalA
                    try FinishingPass.gainMap(standard: std, gain: gain, map: map, displayHeadroom: 2.5, to: surfaces.output, into: &graph)
                }
            }

            registerMetalWorkload("FinishingPass.lightLeak", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let leak = FinishingLightLeak(color: .orange, angle: .degrees(30), strength: 0.75, seed: 11)
                return WorkloadDescriptor(
                    label: "Finishing.lightLeak", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_leak_image",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try FinishingPass.lightLeak(leak, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, to: surfaces.output, context: EffectContext(time: Double(frame) * 0.4), into: &graph)
                }
            }

            [Float(8), Float(24)].forEach { radius in
                registerMetalWorkload("FinishingPass.deband", tags: ["radius": "\(Int(radius))", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let settings = FinishingDeband(radius: radius, threshold: 0.02, dither: 1)
                    return WorkloadDescriptor(
                        label: "Finishing.deband", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_deband_image",
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in try FinishingPass.deband(settings, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, to: surfaces.output, into: &graph) }
                }
            }

            [UInt8(8), UInt8(24)].forEach { search in
                registerMetalWorkload("FinishingPass.edgeAntialias", tags: ["search": "\(search)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let settings = FinishingAntialiasing(encoding: .linear, threshold: 0.05, searchLength: search)
                    return WorkloadDescriptor(
                        label: "Finishing.edgeAA", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes,
                        inspectedFunction: "finishing_edge_antialias_image", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in try FinishingPass.edgeAntialias(settings, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, to: surfaces.output, into: &graph)
                    }
                }
            }

            registerMetalWorkload("FinishingPass.lineEngraving", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let settings = FinishingEngraving(spacing: 6, primaryAngle: .degrees(25), crossAngle: .degrees(-35), bend: 0.4, ink: .black, paper: .white)
                return WorkloadDescriptor(
                    label: "Finishing.engraving", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_engrave_image",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in try FinishingPass.lineEngraving(settings, source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, to: surfaces.output, into: &graph) }
            }

            [(false, "float"), (true, "native")].forEach { useNative, depthKind in
                [2, 8].forEach { lightCount in
                    registerMetalWorkload("FinishingPass.depthRelight", tags: ["depth": depthKind, "lights": "\(lightCount)", "resolution": resolution]) { () async throws(RenderingError) in
                        let surfaces = try sharedSurfaces(width: width, height: height)
                        let dA =
                            useNative
                            ? try nativeDepthTexture(device: surfaces.device, width: width, height: height, frame: 0)
                            : try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 0)
                        let dB =
                            useNative
                            ? try nativeDepthTexture(device: surfaces.device, width: width, height: height, frame: 1)
                            : try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 1)
                        let camera = try defaultViewportCamera(width: width, height: height)
                        let lights = (0..<lightCount).map { index in
                            let angle = Float(index) * (2 * .pi / Float(lightCount))
                            return FinishingLight(
                                emitter: .directional(toward: simd_normalize(SIMD3(cos(angle), sin(angle), 0.7))), radiance: SIMD3(0.9, 0.85, 0.8), angularRadius: 0.08, shadowDistance: 0.5, rim: 0.2)
                        }
                        return WorkloadDescriptor(
                            label: "Finishing.relight", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 20, resourceBytes: surfaces.resourceBytes + dA.allocatedSize + dB.allocatedSize,
                            inspectedFunction: useNative ? "finishing_depth_relight_native" : "finishing_depth_relight", outputTexture: surfaces.output,
                            trackedAllocations: surfaces.allocations + [dA, dB]
                        ) { frame, graph throws(RenderingError) in
                            let depth = FinishingDepth(texture: frame == 0 ? dA : dB, direction: .forward, clearValue: 1, discontinuity: 0.02)
                            try FinishingPass.depthRelight(
                                source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, depth: depth, camera: camera, lights: lights, roughness: 0.4, priorIllumination: 0.35, shadowBias: 0.005,
                                to: surfaces.output, into: &graph)
                        }
                    }
                }

                [UInt8(8), UInt8(24)].forEach { taps in
                    registerMetalWorkload("FinishingPass.cameraMotionBlur", tags: ["depth": depthKind, "taps": "\(taps)", "resolution": resolution]) { () async throws(RenderingError) in
                        let surfaces = try sharedSurfaces(width: width, height: height)
                        let dA =
                            useNative
                            ? try nativeDepthTexture(device: surfaces.device, width: width, height: height, frame: 0)
                            : try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 0)
                        let dB =
                            useNative
                            ? try nativeDepthTexture(device: surfaces.device, width: width, height: height, frame: 1)
                            : try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 1)
                        let current = try defaultViewportCamera(width: width, height: height, shift: 0)
                        let previous = try defaultViewportCamera(width: width, height: height, shift: 0.05)
                        return WorkloadDescriptor(
                            label: "Finishing.motionBlur", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes + dA.allocatedSize + dB.allocatedSize,
                            inspectedFunction: "finishing_camera_motion_blur", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [dA, dB]
                        ) { frame, graph throws(RenderingError) in
                            let depth = FinishingDepth(texture: frame == 0 ? dA : dB, direction: .forward, clearValue: 1, discontinuity: 0.02)
                            try FinishingPass.cameraMotionBlur(
                                source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, depth: depth, current: current, previous: previous, shutterAngle: .degrees(180), maximumRadius: 24,
                                taps: taps, to: surfaces.output, into: &graph)
                        }
                    }
                }
            }

            [UInt16(4), UInt16(16)].forEach { radius in
                registerMetalWorkload("FinishingPass.guidedFilter", tags: ["radius": "\(radius)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    return WorkloadDescriptor(
                        label: "Finishing.guided", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_guided_filter",
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in
                        let src = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        try FinishingPass.guidedFilter(source: src, guide: src, radius: radius, edgeTolerance: 0.08, to: surfaces.output, into: &graph)
                    }
                }
            }

            registerMetalWorkload("FinishingPass.detailPyramid", tags: ["levels": "4", "resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                return WorkloadDescriptor(
                    label: "Finishing.detailPyramid", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes,
                    inspectedFunction: "finishing_detail_pyramid", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try FinishingPass.detailPyramid(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, gains: [1.3, 1.15, 0.95, 1.05], edgeThreshold: 0.12, shadows: 0.3, highlights: 0.3, to: surfaces.output,
                        into: &graph)
                }
            }

            [("darkChannel", false), ("depth", true)].forEach { mode, useDepth in
                registerMetalWorkload("FinishingPass.dehaze", tags: ["source": mode, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let depthA = try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let depthB = try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    return WorkloadDescriptor(
                        label: "Finishing.dehaze", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes + depthA.allocatedSize + depthB.allocatedSize,
                        inspectedFunction: useDepth ? "finishing_depth_haze" : "finishing_dark_channel", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [depthA, depthB]
                    ) { frame, graph throws(RenderingError) in
                        let haze: FinishingPass.HazeSource = useDepth ? .depth(frame == 0 ? depthA : depthB, density: 1.2) : .darkChannel(radius: 7)
                        try FinishingPass.dehaze(
                            source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, haze: haze, air: SIMD3(0.85, 0.88, 0.92), strength: 0.85, minimumTransmission: 0.15, refinementRadius: 8,
                            edgeTolerance: 0.06, to: surfaces.output, into: &graph)
                    }
                }
            }

            registerMetalWorkload("FinishingPass.inkContours", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                return WorkloadDescriptor(
                    label: "Finishing.inkContours", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_ink_contours",
                    outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in
                    try FinishingPass.inkContours(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, coherence: 0.75, ink: .black, paper: .white, to: surfaces.output,
                        into: &graph)
                }
            }

            [(2, hatchLayers2), (6, hatchLayers6)].forEach { count, layers in
                registerMetalWorkload("FinishingPass.imageHatch", tags: ["layers": "\(count)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    return WorkloadDescriptor(
                        label: "Finishing.imageHatch", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_image_hatch",
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in
                        try FinishingPass.imageHatch(
                            source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, layers: layers, fallbackAngle: .degrees(30), coherence: 0.7, ink: .black, paper: .white, to: surfaces.output,
                            into: &graph, seed: UInt32(frame + 1))
                    }
                }
            }

            [2, 4].forEach { plateCount in
                registerMetalWorkload("FinishingPass.spotInk", tags: ["plates": "\(plateCount)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let plates = Array(spotInkPlates4.prefix(plateCount))
                    return WorkloadDescriptor(
                        label: "Finishing.spotInk", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_spot_ink",
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in
                        try FinishingPass.spotInk(
                            source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, inks: plates, paper: SIMD3(0.96, 0.94, 0.9), to: surfaces.output, into: &graph, grain: 0.15,
                            seed: UInt32(frame + 1))
                    }
                }
            }

            [("plain", false), ("regions", true)].forEach { mode, useRegions in
                registerMetalWorkload("FinishingPass.watercolorWash", tags: ["mode": mode, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
                    let regions = useRegions ? try objectIDTexture(device: surfaces.device, width: width, height: height, frame: 0) : nil
                    return WorkloadDescriptor(
                        label: "Finishing.watercolor", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24,
                        resourceBytes: surfaces.resourceBytes + paper.allocatedSize + (regions?.allocatedSize ?? 0),
                        inspectedFunction: useRegions ? "finishing_watercolor_regions" : "finishing_watercolor", outputTexture: surfaces.output,
                        trackedAllocations: surfaces.allocations + [paper] + (regions.map { [$0] } ?? [])
                    ) { frame, graph throws(RenderingError) in
                        try FinishingPass.watercolorWash(
                            source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, paperHeight: paper, flattenRadius: 6, edgeDarkening: 0.45, bleed: 3, granulation: 0.35, bloom: 0.25,
                            to: surfaces.output, into: &graph, regions: regions, seed: UInt32(frame + 1))
                    }
                }
            }

            [UInt8(4), UInt8(8)].forEach { rounds in
                registerMetalWorkload("FinishingColorMatch.fitAndApply", tags: ["rounds": "\(rounds)", "lut": "16", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    return WorkloadDescriptor(
                        label: "Finishing.colorMatch", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 24, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_match_apply",
                        outputTexture: surfaces.output, trackedAllocations: surfaces.allocations
                    ) { frame, graph throws(RenderingError) in
                        let src = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        let ref = frame == 0 ? surfaces.naturalB : surfaces.naturalA
                        let matched = try FinishingColorMatch.fit(source: src, reference: ref, rounds: rounds, size: 16, into: &graph, seed: UInt32(frame + 1))
                        try matched.apply(source: src, to: surfaces.output, into: &graph)
                    }
                }
            }
        }

        [(1_024, UInt8(2)), (4_096, UInt8(4))].forEach { dots, rounds in
            registerMetalWorkload("FinishingStipple.encode", tags: ["dots": "\(dots)", "rounds": "\(rounds)", "resolution": "512x512"]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: 512, height: 512)
                let session = ComputeEffectSession(device: surfaces.device)
                let stipple = FinishingStipple(dotCount: dots, radius: 1...4, rounds: rounds, ink: .black, paper: .white, seed: 9)
                return WorkloadDescriptor(
                    label: "Finishing.stipple", pixels: surfaces.pixels, bytesPerFrame: surfaces.pixels * 16, resourceBytes: surfaces.resourceBytes, inspectedFunction: "finishing_stipple_dots",
                    outputTexture: surfaces.output, requireDistinctFrames: false, trackedAllocations: surfaces.allocations
                ) { frame, graph throws(RenderingError) in try stipple.encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, to: surfaces.output, session: session, into: &graph) }
            }
        }
    }
}
