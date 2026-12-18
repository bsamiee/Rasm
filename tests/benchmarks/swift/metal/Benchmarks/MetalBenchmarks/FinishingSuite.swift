internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private let engraving = FinishingEngraving(spacing: 6, primaryAngle: .degrees(30), crossAngle: .degrees(-45), bend: 0.4, ink: .black, paper: .white)

private let finishingEffects: [FinishingEffect] = [
    .lightLeak(FinishingLightLeak(color: .orange)), .deband(FinishingDeband()), .edgeAntialias(FinishingAntialiasing(threshold: 0.05, searchLength: 24)), .lineEngraving(engraving)
]

private let mediaCatalog: [MediaEffect] = [.grain(), .damage(), .crtRaster(), .vhsStatic(), .blockGlitch(), .jpegDegrade(), .halftone(), .mosaic(), .asciiMosaic()]

private let dithers: [MediaEffect] = MediaEffect.DitherMode.allCases.map { mode in .dither(mode: mode) }

// --- [MODELS] --------------------------------------------------------------------------

private enum ReliefMap: CaseIterable, Sendable {
    case height
    case encodedNormal

    func map(device: any MTLDevice, resolution: Resolution) throws(RenderingError) -> any MTLTexture {
        switch self {
        case .height: try scalarR16Texture(device: device, width: resolution.width, height: resolution.height, frame: 0)
        case .encodedNormal: try worldNormalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
        }
    }

    func relief(_ map: any MTLTexture) -> FinishingRelief<any MTLTexture> {
        switch self {
        case .height: .height(map)
        case .encodedNormal: .encodedNormal(map)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func finishingWork(_ effect: FinishingEffect) -> [String: String] {
    switch effect {
    case .gainMap, .lightLeak, .deband, .edgeAntialias, .lineEngraving: [:]
    }
}

private func mediaWork(_ media: MediaEffect) -> [String: String] {
    switch media {
    case .dither(_, _, let mode, _, _, _): ["mode": caseName(of: mode)]
    case .grain, .damage, .crtRaster, .vhsStatic, .blockGlitch, .jpegDegrade, .halftone, .mosaic, .asciiMosaic: [:]
    }
}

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
        FinishingInkPlate(color: SIMD3(0.92, 0.15, 0.55), screen: .ellipse, angle: .degrees(75), spacing: 6),
        FinishingInkPlate(color: SIMD3(0.98, 0.85, 0.12), screen: .diamond, angle: .zero, spacing: 6),
        FinishingInkPlate(color: SIMD3(0.12, 0.12, 0.14), screen: .cross, angle: .degrees(45), spacing: 6)
    ]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum FinishingSuite {
    internal static func register() {
        finishingEffects.forEach { effect in registerEffect("FinishingEffect.encode", tags: variantTags(of: effect, adding: finishingWork(effect))) { _ in effect } }

        (mediaCatalog + dithers).forEach { media in registerEffect("MediaEffect.encode", tags: variantTags(of: media, adding: mediaWork(media))) { _ in media } }

        [2, 8].forEach { count in
            registerEffect("FinishingRelight.encode", tags: ["lights": "\(count)"]) { surfaces throws(RenderingError) in
                let lights = try (0..<count).map { index throws(RenderingError) in
                    let angle = Float(index) * 2 * .pi / Float(count)
                    return try FinishingLight(emitter: .directional(toward: SIMD3(cos(angle), sin(angle), 0.7)), radiance: SIMD3(0.9, 0.85, 0.8), angularRadius: 0.08, shadowDistance: 0.5, rim: 0.2)
                }
                return try FinishingRelight(
                    depth: depth(surfaces), camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height), lights: lights, roughness: 0.4, priorIllumination: 0.35, shadowBias: 0.005)
            }
        }

        registerEffect("FinishingMotionBlur.encode") { surfaces throws(RenderingError) in
            try FinishingMotionBlur(
                depth: depth(surfaces), current: defaultViewportCamera(width: surfaces.width, height: surfaces.height),
                previous: defaultViewportCamera(width: surfaces.width, height: surfaces.height, shift: 0.05), shutterAngle: .degrees(180), maximumRadius: 24, taps: 16)
        }

        [UInt16(4), 16].forEach { radius in
            registerEffect("FinishingGuidedFilter.encode", tags: ["radius": "\(radius)"]) { _ throws(RenderingError) in try FinishingGuidedFilter(radius: radius, edgeTolerance: 0.08) }
        }

        registerEffect("FinishingDetail.encode") { _ throws(RenderingError) in try FinishingDetail(gains: [1.3, 1.15, 0.95, 1.05], edgeThreshold: 0.12, shadows: 0.3, highlights: 0.3) }

        [("darkChannel", false), ("depth", true)].forEach { haze, measured in
            registerEffect("FinishingDehaze.encode", tags: ["haze": haze]) { surfaces throws(RenderingError) in
                try FinishingDehaze(
                    haze: measured ? .depth(depth(surfaces).texture, density: 0.8) : .darkChannel(radius: 7), air: SIMD3(0.85, 0.88, 0.92), strength: 0.85, minimumTransmission: 0.15,
                    refinement: FinishingGuidedFilter(radius: 8, edgeTolerance: 0.06))
            }
        }

        registerEffect("FinishingContours.encode") { _ throws(RenderingError) in try FinishingContours(sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, ink: .black, paper: .white) }

        [2, 6].forEach { count in
            registerEffect("FinishingHatching.encode", tags: ["layers": "\(count)"]) { _ throws(RenderingError) in
                try FinishingHatching(layers: hatchLayers(count), fallbackAngle: .degrees(30), ink: .black, paper: .white)
            }
        }

        registerEffect("FinishingSpotInk.encode") { _ throws(RenderingError) in try FinishingSpotInk(plates: inkPlates(), paper: SIMD3(0.96, 0.94, 0.9), grain: 0.15) }

        registerEffect("FinishingWatercolor.encode") { surfaces throws(RenderingError) in
            try FinishingWatercolor(
                paperHeight: scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0), flattenRadius: 6, edgeDarkening: 0.45, bleed: 3, granulation: 0.35, bloom: 0.25)
        }

        [1_024, 8_192].forEach { dots in
            registerEffect("FinishingStipple.encode", tags: ["dots": "\(dots)"], resolutions: Resolution.hdOnly, evolves: true) { _ throws(RenderingError) in
                try FinishingStipple(dotCount: dots, radius: 1...4, rounds: 4, ink: .black, paper: .white, seed: 9)
            }
        }

        Resolution.sweep.forEach { resolution in
            [FinishingGainMap.Channels.rgb, .luminance].forEach { channels in
                registerMetalWorkload("FinishingGainMap.encode", tags: ["channels": caseName(of: channels), "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let map = try FinishingGainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
                    return WorkloadDescriptor(label: "Finishing.gainMap", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try map.encode(
                            standard: frame == 0 ? surfaces.naturalA : surfaces.naturalB, gain: frame == 0 ? surfaces.naturalB : surfaces.naturalA, displayHeadroom: 2, to: surfaces.output,
                            context: .idle, into: &graph)
                    }
                }

                registerMetalWorkload("FinishingGainMap.encodeGain", tags: ["channels": caseName(of: channels), "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let map = try FinishingGainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
                    return WorkloadDescriptor(label: "Finishing.gainEncode", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try map.encodeGain(standard: frame == 0 ? surfaces.naturalA : surfaces.naturalB, hdr: frame == 0 ? surfaces.naturalB : surfaces.naturalA, to: surfaces.output, into: &graph)
                    }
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

            ReliefMap.allCases.forEach { kind in
                registerMetalWorkload("FinishingEngraving.encode", tags: ["relief": caseName(of: kind), "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let map = try kind.map(device: surfaces.device, resolution: resolution)
                    return WorkloadDescriptor(label: "Finishing.engraving", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [map]) { frame, graph throws(RenderingError) in
                        try engraving.encode(source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, relief: kind.relief(map), to: surfaces.output, context: .idle, into: &graph)
                    }
                }
            }
        }

        Resolution.hdOnly.forEach { resolution in
            [UInt8(16), 32].forEach { lattice in
                registerMetalWorkload("FinishingColorMatch.fit", tags: ["rounds": "8", "lattice": "\(lattice)", "resolution": resolution.label]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(resolution)
                    let session = ComputeEffectSession(device: surfaces.device)
                    return WorkloadDescriptor(label: "Finishing.colorMatch", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        let source = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                        let reference = frame == 0 ? surfaces.naturalB : surfaces.naturalA
                        try FinishingColorMatch.fit(source: source, reference: reference, rounds: 8, size: lattice, session: session, into: &graph).encode(
                            source: source, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                    }
                }
            }
        }
    }
}
