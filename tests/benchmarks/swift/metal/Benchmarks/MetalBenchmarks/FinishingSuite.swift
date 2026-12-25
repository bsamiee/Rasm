internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private enum ReliefMap: String, CaseIterable, Sendable {
    case height
    case encodedNormal

    func map(device: any MTLDevice, resolution: Resolution) throws(RenderingError) -> any MTLTexture {
        switch self {
        case .height: try scalarR16Texture(device: device, width: resolution.width, height: resolution.height, frame: 0)
        case .encodedNormal: try worldNormalTexture(device: device, width: resolution.width, height: resolution.height, frame: 0)
        }
    }

    var relief: FinishingEffect.LineEngraving.Relief {
        switch self {
        case .height: .height
        case .encodedNormal: .encodedNormal
        }
    }
}

private let engraving = FinishingEffect.LineEngraving(spacing: 6, primaryAngle: .degrees(30), crossAngle: .degrees(-45), bend: 0.4, ink: .black, paper: .white)

private let finishingEffects: KeyValuePairs<String, any DrawnEffect> = [
    "lightLeak": FinishingEffect.LightLeak(color: .orange), "deband": FinishingEffect.Deband(), "edgeAntialias": FinishingEffect.EdgeAntialias(threshold: 0.05, searchLength: 24),
    "lineEngraving": engraving
]

private let mediaCatalog: KeyValuePairs<String, any DrawnEffect> = [
    "grain": MediaEffect.Grain(), "damage": MediaEffect.Damage(), "crtRaster": MediaEffect.CRTRaster(), "vhsStatic": MediaEffect.VHSStatic(), "blockGlitch": MediaEffect.BlockGlitch(),
    "jpegDegrade": MediaEffect.JPEGDegrade(), "halftone": MediaEffect.Halftone(), "mosaic": MediaEffect.Mosaic(), "asciiMosaic": MediaEffect.ASCIIMosaic()
]

private let ditherModes: KeyValuePairs<String, MediaEffect.DitherMode> = ["bayer4x4": .bayer4x4, "interleavedGradientNoise": .interleavedGradientNoise, "pcgWhiteNoise": .pcgWhiteNoise]

private let gainChannels: KeyValuePairs<String, FinishingEffect.GainMap.Channels> = ["rgb": .rgb, "luminance": .luminance]

private func depth(_ surfaces: SharedSurfaces) throws(RenderingError) -> FinishingEffect.Depth {
    try FinishingEffect.Depth(texture: depthFloatTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0), direction: .forward, clearValue: 1, discontinuity: 0.02)
}

private func hatchLayers(_ count: Int) -> [FinishingEffect.HatchLayer] {
    (0..<count).map { index in
        let order = Float(index)
        return FinishingEffect.HatchLayer(
            angle: .degrees(30 * Double(index)), spacing: 6 - 0.5 * order, length: 24 - 2 * order, pressure: 0.85, onset: 0.75 - 0.12 * order, softness: 0.12, jitter: 0.15)
    }
}

private func inkPlates() -> [FinishingEffect.InkPlate] {
    [
        FinishingEffect.InkPlate(color: SIMD3(0.1, 0.75, 0.9), screen: .round, angle: .degrees(15), spacing: 6),
        FinishingEffect.InkPlate(color: SIMD3(0.92, 0.15, 0.55), screen: .ellipse, angle: .degrees(75), spacing: 6),
        FinishingEffect.InkPlate(color: SIMD3(0.98, 0.85, 0.12), screen: .diamond, angle: .zero, spacing: 6),
        FinishingEffect.InkPlate(color: SIMD3(0.12, 0.12, 0.14), screen: .cross, angle: .degrees(45), spacing: 6)
    ]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum FinishingSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        finishingEffects.forEach { name, effect in registerEffect("FinishingEffect.encode", tags: ["variant": name]) { _ in effect } }

        mediaCatalog.forEach { name, media in registerEffect("MediaEffect.encode", tags: ["variant": name]) { _ in media } }

        ditherModes.forEach { name, mode in registerEffect("MediaEffect.encode", tags: ["variant": "dither", "mode": name]) { _ in MediaEffect.Dither(mode: mode) } }

        [2, 8].forEach { count in
            registerEffect("FinishingRelight.encode", tags: ["lights": "\(count)"]) { surfaces throws(RenderingError) in
                let lights = (0..<count).map { index in
                    let angle = Float(index) * 2 * .pi / Float(count)
                    return FinishingEffect.Light(
                        emitter: .directional(toward: SIMD3(cos(angle), sin(angle), 0.7)), radiance: SIMD3(0.9, 0.85, 0.8), angularRadius: 0.08, shadowDistance: 0.5, rim: 0.2)
                }
                return try FinishingEffect.Relight(
                    depth: depth(surfaces), camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height), lights: lights, roughness: 0.4, priorIllumination: 0.35, shadowBias: 0.005)
            }
        }

        registerEffect("FinishingMotionBlur.encode") { surfaces throws(RenderingError) in
            try FinishingEffect.MotionBlur(
                depth: depth(surfaces), current: defaultViewportCamera(width: surfaces.width, height: surfaces.height),
                previous: defaultViewportCamera(width: surfaces.width, height: surfaces.height, shift: 0.05), shutterAngle: .degrees(180), maximumRadius: 24, taps: 16)
        }

        [UInt16(4), 16].forEach { radius in
            registerEffect("FinishingGuidedFilter.encode", tags: ["radius": "\(radius)"]) { _ in FinishingEffect.GuidedFilter(radius: radius, edgeTolerance: 0.08) }
        }

        registerEffect("FinishingDetail.encode") { _ in FinishingEffect.Detail(gains: [1.3, 1.15, 0.95, 1.05], edgeThreshold: 0.12, shadows: 0.3, highlights: 0.3) }

        [("darkChannel", false), ("depth", true)].forEach { haze, measured in
            registerEffect("FinishingDehaze.encode", tags: ["haze": haze]) { surfaces throws(RenderingError) in
                try FinishingEffect.Dehaze(
                    haze: measured ? .depth(depth(surfaces).texture, density: 0.8) : .darkChannel(radius: 7), air: SIMD3(0.85, 0.88, 0.92), strength: 0.85, minimumTransmission: 0.15,
                    refinement: FinishingEffect.GuidedFilter(radius: 8, edgeTolerance: 0.06))
            }
        }

        registerEffect("FinishingContours.encode") { _ in FinishingEffect.Contours(sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, ink: .black, paper: .white) }

        [2, 6].forEach { count in
            registerEffect("FinishingHatching.encode", tags: ["layers": "\(count)"]) { _ in
                FinishingEffect.Hatching(layers: hatchLayers(count), fallbackAngle: .degrees(30), ink: .black, paper: .white)
            }
        }

        registerEffect("FinishingSpotInk.encode") { _ in FinishingEffect.SpotInk(plates: inkPlates(), paper: SIMD3(0.96, 0.94, 0.9), grain: 0.15) }

        registerEffect("FinishingWatercolor.encode") { surfaces throws(RenderingError) in
            try FinishingEffect.Watercolor(
                paperHeight: scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0), flattenRadius: 6, edgeDarkening: 0.45, bleed: 3, granulation: 0.35, bloom: 0.25)
        }

        [1_024, 8_192].forEach { dots in
            registerEffect("FinishingStipple.encode", tags: ["dots": "\(dots)"], evolves: true) { _ throws(RenderingError) in
                try FinishingStipple(dotCount: dots, radius: 1...4, rounds: 4, ink: .black, paper: .white, seed: 9)
            }
        }

        gainChannels.forEach { name, channels in
            registerMetalWorkload("FinishingGainMap.encode", tags: ["channels": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let map = FinishingEffect.GainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Finishing.gainMap", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try map.encode(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, image: frame == 0 ? surfaces.naturalB : surfaces.naturalA, destination: surfaces.output,
                        context: EffectContext(headroom: 2), budget: .full, session: session, into: &graph)
                }
            }

            registerMetalWorkload("FinishingGainMap.encodeGain", tags: ["channels": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let map = FinishingEffect.GainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
                return WorkloadDescriptor(label: "Finishing.gainEncode", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    try map.encodeGain(standard: frame == 0 ? surfaces.naturalA : surfaces.naturalB, hdr: frame == 0 ? surfaces.naturalB : surfaces.naturalA, to: surfaces.output, into: &graph)
                }
            }
        }

        registerMetalWorkload("FinishingAntialiasing.encode", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let protection = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let antialiasing = FinishingEffect.EdgeAntialias(threshold: 0.05, searchLength: 24)
            let session = ComputeEffectSession(device: surfaces.device)
            return WorkloadDescriptor(label: "Finishing.antialiasing", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [protection]) { frame, graph throws(RenderingError) in
                try antialiasing.encode(
                    source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, image: protection, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
            }
        }

        ReliefMap.allCases.forEach { kind in
            registerMetalWorkload("FinishingEngraving.encode", tags: ["relief": kind.rawValue, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let map = try kind.map(device: surfaces.device, resolution: resolution)
                let engraving = engraving.with { engraving in engraving.relief = kind.relief }
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Finishing.engraving", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [map]) { frame, graph throws(RenderingError) in
                    try engraving.encode(
                        source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, image: map, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
                }
            }
        }

        [16, 32].forEach { lattice in
            registerMetalWorkload("ColorMatch.fit", tags: ["rounds": "8", "lattice": "\(lattice)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                return WorkloadDescriptor(label: "Finishing.colorMatch", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                    let source = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                    let reference = frame == 0 ? surfaces.naturalB : surfaces.naturalA
                    let (match, passes) = try ColorMatch.fit(source: source, reference: reference, by: .transport(size: lattice))
                    try graph.encode(passes + [match.pass(from: source, into: surfaces.output)])
                }
            }
        }
    }
}
