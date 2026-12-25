internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private func depth(_ surfaces: SharedSurfaces) throws(RenderingError) -> FinishingDepth {
    try FinishingDepth(texture: depthFloatTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0), direction: .forward, clearValue: 1, discontinuity: 0.02)
}

private func hatchLayers(_ count: Int) throws(RenderingError) -> [FinishingHatchLayer] {
    try (0..<count).map { index throws(RenderingError) in
        let order = Float(index)
        return try FinishingHatchLayer(angle: .degrees(30 * Double(index)), spacing: 6 - 0.5 * order, length: 24 - 2 * order, pressure: 0.85, onset: 0.75 - 0.12 * order, softness: 0.12, jitter: 0.15)
    }
}

private func inkPlates() throws(RenderingError) -> [FinishingInkPlate] {
    try [
        FinishingInkPlate(color: SIMD3(0.1, 0.75, 0.9), screen: .round, angle: .degrees(15), spacing: 6),
        FinishingInkPlate(color: SIMD3(0.92, 0.15, 0.55), screen: .ellipse, angle: .degrees(75), spacing: 6)
    ]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum FinishingSuite {
    internal static func register() {
        registerEffect("FinishingEffect.encode", tags: ["variant": "edgeAntialias"], budget: .reduced) { _ in FinishingEffect.edgeAntialias(FinishingAntialiasing(threshold: 0.05, searchLength: 24)) }

        registerEffect("MediaEffect.encode", tags: ["variant": "asciiMosaic"]) { _ in MediaEffect.asciiMosaic() }

        registerEffect("FinishingRelight.encode", tags: ["lights": "8"]) { surfaces throws(RenderingError) in
            let lights = try (0..<8).map { index throws(RenderingError) in
                let angle = Float(index) * 2 * .pi / 8
                return try FinishingLight(emitter: .directional(toward: SIMD3(cos(angle), sin(angle), 0.7)), radiance: SIMD3(0.9, 0.85, 0.8), angularRadius: 0.08, shadowDistance: 0.5, rim: 0.2)
            }
            return try FinishingRelight(
                depth: depth(surfaces), camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height), lights: lights, roughness: 0.4, priorIllumination: 0.35, shadowBias: 0.005)
        }

        registerEffect("FinishingMotionBlur.encode") { surfaces throws(RenderingError) in
            try FinishingMotionBlur(
                depth: depth(surfaces), current: defaultViewportCamera(width: surfaces.width, height: surfaces.height),
                previous: defaultViewportCamera(width: surfaces.width, height: surfaces.height, shift: 0.05), shutterAngle: .degrees(180), maximumRadius: 24, taps: 16)
        }

        registerEffect("FinishingGuidedFilter.encode", tags: ["radius": "16"]) { _ throws(RenderingError) in try FinishingGuidedFilter(radius: 16, edgeTolerance: 0.08) }

        registerEffect("FinishingLocalTone.encode") { _ throws(RenderingError) in FinishingLocalTone(ImageLocalTone(gains: [0.3, 0.15, 0.05])) }

        registerEffect("FinishingLocalTone.encode", tags: ["haze": "measured"]) { _ throws(RenderingError) in FinishingLocalTone(ImageLocalTone(haze: .init(strength: 0.85))) }
        registerEffect("FinishingContours.encode") { _ throws(RenderingError) in try FinishingContours(sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, ink: .black, paper: .white) }

        registerEffect("FinishingHatching.encode", tags: ["layers": "6"]) { _ throws(RenderingError) in
            try FinishingHatching(layers: hatchLayers(6), fallbackAngle: .degrees(30), ink: .black, paper: .white)
        }

        registerEffect("FinishingSpotInk.encode") { _ throws(RenderingError) in try FinishingSpotInk(plates: inkPlates(), paper: SIMD3(0.96, 0.94, 0.9), grain: 0.15) }

        registerEffect("FinishingWatercolor.encode") { surfaces throws(RenderingError) in
            try FinishingWatercolor(
                paperHeight: scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0), flattenRadius: 6, edgeDarkening: 0.45, bleed: 3, granulation: 0.35, bloom: 0.25)
        }

        registerEffect("FinishingStipple.encode", tags: ["dots": "8192"], evolves: true) { _ throws(RenderingError) in
            try FinishingStipple(dotCount: 8_192, radius: 1...4, rounds: 4, ink: .black, paper: .white, seed: 9)
        }

        Resolution.hdOnly.forEach { resolution in
            registerMetalWorkload("FinishingGainMap.encode", tags: ["channels": "luminance", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let map = try FinishingGainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: FinishingGainMap.Channels.luminance)
                return WorkloadDescriptor(label: "Finishing.gainMap", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try map.encode(
                        standard: frame == 0 ? surfaces.naturalA : surfaces.naturalB, gain: frame == 0 ? surfaces.naturalB : surfaces.naturalA, displayHeadroom: 2, to: surfaces.output, context: .idle,
                        into: &graph)
                }
            }

            registerMetalWorkload("FinishingGainMap.encodeGain", tags: ["channels": "luminance", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let map = try FinishingGainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: FinishingGainMap.Channels.luminance)
                return WorkloadDescriptor(label: "Finishing.gainEncode", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try map.encodeGain(standard: frame == 0 ? surfaces.naturalA : surfaces.naturalB, hdr: frame == 0 ? surfaces.naturalB : surfaces.naturalA, to: surfaces.output, into: &graph)
                }
            }

            registerMetalWorkload("FinishingAntialiasing.encode", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let protection = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                let antialiasing = FinishingAntialiasing(threshold: 0.05, searchLength: 24)
                return WorkloadDescriptor(label: "Finishing.antialiasing", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [protection]) {
                    frame, graph throws(RenderingError) in
                    try antialiasing.encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, protection: protection, to: surfaces.output, context: .idle, budget: .full, into: &graph)
                }
            }

            registerMetalWorkload("FinishingEngraving.encode", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let map = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
                return WorkloadDescriptor(label: "Finishing.engraving", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [map]) { frame, graph throws(RenderingError) in
                    try FinishingEngraving(spacing: 6, primaryAngle: .degrees(30), crossAngle: .degrees(-45), bend: 0.4, ink: .black, paper: .white).encode(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, relief: .height(map), to: surfaces.output, context: .idle, into: &graph)
                }
            }
        }

        Resolution.hdOnly.forEach { resolution in
            registerMetalWorkload("FinishingColorMatch.fit", tags: ["rounds": "8", "lattice": "32", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Finishing.colorMatch", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    let source = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                    let reference = frame == 0 ? surfaces.naturalB : surfaces.naturalA
                    try FinishingColorMatch.fit(source: source, references: [reference], rounds: 8, side: 32, into: &graph).encode(
                        source: source, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                }
            }
        }
    }
}
