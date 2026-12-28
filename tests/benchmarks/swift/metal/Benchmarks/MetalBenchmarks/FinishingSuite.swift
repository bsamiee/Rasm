internal import Effects
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let reliefMaps: [(name: String, relief: FinishingEffect.LineEngraving.Relief, texture: @Sendable (any MTLDevice, Int, Int, UInt32) throws(RenderingError) -> any MTLTexture)] = [
    ("height", .height, scalarR16Texture),
    (
        "encodedNormal", .encodedNormal,
        { device, width, height, frame throws(RenderingError) in try normalTexture(device: device, width: width, height: height, frame: frame) { normal in (normal + 1) * 0.5 } }
    )
]

private let engraving = FinishingEffect.LineEngraving(spacing: 6, bend: 0.4, ink: .black, paper: .white)

private let finishingEffects: KeyValuePairs<String, any DrawnEffect> = [
    "deband": FinishingEffect.Deband(), "edgeAntialias": FinishingEffect.EdgeAntialias(threshold: 0.05, searchLength: 24),
    "lineEngraving": engraving
]

private let mediaCatalog: KeyValuePairs<String, any ComputeEffect> = [
    "crtRaster": MediaEffect.CRTRaster(), "vhsStatic": MediaEffect.VHSStatic(), "blockGlitch": MediaEffect.BlockGlitch(),
    "jpegDegrade": MediaEffect.JPEGDegrade(), "mosaic": MediaEffect.Mosaic(), "asciiMosaic": MediaEffect.ASCIIMosaic()
]

private let filmStages: KeyValuePairs<String, WornFilm> = [
    "leak": WornFilm(leaks: [WornFilm.Leak(tint: .orange)], camera: nil, print: nil), "grain": WornFilm(print: nil), "damage": WornFilm(camera: nil),
    "gate": WornFilm(camera: nil, print: nil, gate: .projector), "whole": WornFilm(leaks: [WornFilm.Leak(tint: .orange)], gate: .projector)
]

private let ditherModes: KeyValuePairs<String, MediaEffect.DitherMode> = ["bayer": .bayer(), "blueNoise": .blueNoise, "whiteNoise": .whiteNoise]

private let gainChannels: KeyValuePairs<String, FinishingEffect.GainMap.Channels> = ["rgb": .rgb, "luminance": .luminance]

private func depth(_ surfaces: SharedSurfaces) throws(RenderingError) -> FinishingEffect.Depth {
    try FinishingEffect.Depth(texture: depthFloatTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0), discontinuity: 0.02)
}

private func hatchLayers(_ count: Int) -> [Hatch_layer] {
    (0..<count).map { index in
        let order = Float(index)
        var layer = Hatch_layer.pen
        layer.angle = .pi / 6 * order
        layer.spacing = 6 - 0.5 * order
        layer.marks.onset = 0.75 - 0.12 * order
        layer.marks.full = layer.marks.onset + 0.12
        return layer
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum FinishingSuite {
    internal static func register() {
        let resolution = Resolution.fullHD
        finishingEffects.forEach { name, effect in registerEffect("FinishingEffect.encode", tags: ["variant": name]) { _ in effect } }

        mediaCatalog.forEach { name, media in registerEffect("MediaEffect.encode", tags: ["variant": name]) { _ in media } }

        filmStages.forEach { name, film in registerEffect("WornFilm.encode", tags: ["stage": name]) { _ in film } }

        ditherModes.forEach { name, mode in registerEffect("MediaEffect.encode", tags: ["variant": "dither", "mode": name]) { _ in MediaEffect.Dither(mode: mode) } }

        [2, 8].forEach { count in
            registerEffect("Relight.encode", tags: ["lights": "\(count)"]) { surfaces throws(RenderingError) in
                let lamps = (0..<count).map { index in
                    let angle = Float(index) * 2 * .pi / Float(count)
                    return Relighting_lamp(
                        place: .init(x: cos(angle), y: sin(angle), z: 0.7), range: 0, radiance: .init(x: 0.9, y: 0.85, z: 0.8), angular_radius: 0.08, shadow_distance: 0.5, rim: 0.2)
                }
                return try Relight(
                    depth: depth(surfaces).texture, camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height), lamps: lamps, level: SIMD3(repeating: 0.35), discontinuity: 0.02,
                    roughness: 0.4)
            }
        }

        registerEffect("FinishingMotionBlur.encode") { surfaces throws(RenderingError) in
            try FinishingEffect.MotionBlur(
                depth: depth(surfaces), current: defaultViewportCamera(width: surfaces.width, height: surfaces.height),
                previous: defaultViewportCamera(width: surfaces.width, height: surfaces.height, shift: 0.05), shutterAngle: .degrees(180), maximumRadius: 24, taps: 16)
        }

        [UInt16(4), 16].forEach { radius in registerEffect("FinishingGuidedFilter.encode", tags: ["radius": "\(radius)"]) { _ in FinishingEffect.GuidedFilter(radius: radius, edgeTolerance: 0.08) } }

        registerEffect("FinishingDetail.encode") { _ in FinishingEffect.Detail(gains: [1.3, 1.15, 0.95, 1.05], edgeThreshold: 0.12, shadows: 0.3, highlights: 0.3) }

        [("measured", false), ("depth", true)].forEach { haze, measured in
            registerEffect("FinishingDehaze.encode", tags: ["haze": haze]) { surfaces throws(RenderingError) in
                try FinishingEffect.Dehaze(
                    haze: measured ? .depth(depth(surfaces).texture, density: 0.8) : .measured, air: SIMD3(0.85, 0.88, 0.92), strength: 0.85, minimumTransmission: 0.15,
                    refinement: FinishingEffect.GuidedFilter(radius: 8, edgeTolerance: 0.06))
            }
        }

        registerEffect("FinishingContours.encode") { _ in FinishingEffect.Contours(sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, ink: .black, paper: .white) }

        [2, 6].forEach { count in
            registerEffect("FinishingHatching.encode", tags: ["layers": "\(count)"]) { _ in
                FinishingEffect.Hatching(layers: hatchLayers(count), fallbackAngle: .degrees(30), ink: .black, paper: .white)
            }
        }

        registerEffect("FinishingWatercolor.encode") { surfaces throws(RenderingError) in
            try FinishingEffect.Watercolor(paperHeight: scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0), flattenRadius: 6, granulation: 0.35)
        }

        [1_024, 8_192].forEach { dots in
            registerEffect("FinishingEffect.Stipple.encode", tags: ["dots": "\(dots)"], evolves: true) { _ in
                FinishingEffect.Stipple(dotCount: dots, radius: 1...4, rounds: 4, ink: .black, paper: .white, seed: 9)
            }
        }

        gainChannels.forEach { name, channels in
            let map = FinishingEffect.GainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
            registerMetalWorkload("FinishingGainMap.encode", tags: ["channels": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Finishing.gainMap", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    try map.encode(
                        EffectTextures(source: surfaces.natural[frame], picture: surfaces.natural[1 - frame], destination: surfaces.output, session: session),
                        in: EffectFrame(covering: surfaces.output, context: EffectContext(headroom: 2)), into: &graph)
                }
            }

            registerMetalWorkload("FinishingGainMap.encodeGain", tags: ["channels": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                return WorkloadDescriptor(label: "Finishing.gainEncode", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    try map.encodeGain(standard: surfaces.natural[frame], hdr: surfaces.natural[1 - frame], to: surfaces.output, into: &graph)
                }
            }
        }

        registerMetalWorkload("FinishingAntialiasing.encode", tags: ["resolution": resolution.label]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let protection = try scalarR16Texture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 0)
            let antialiasing = FinishingEffect.EdgeAntialias(threshold: 0.05, searchLength: 24)
            let session = ComputeEffectSession(device: surfaces.device)
            return WorkloadDescriptor(label: "Finishing.antialiasing", outputTexture: surfaces.output, inputs: surfaces.natural + [protection]) { frame, graph throws(RenderingError) in
                try antialiasing.encode(
                    EffectTextures(source: surfaces.natural[frame], picture: protection, destination: surfaces.output, session: session), in: EffectFrame(covering: surfaces.output), into: &graph)
            }
        }

        reliefMaps.forEach { name, relief, texture in
            registerMetalWorkload("FinishingEngraving.encode", tags: ["relief": name, "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                let map = try texture(surfaces.device, resolution.width, resolution.height, 0)
                let engraving = engraving.with { $0.relief = relief }
                let session = ComputeEffectSession(device: surfaces.device)
                return WorkloadDescriptor(label: "Finishing.engraving", outputTexture: surfaces.output, inputs: surfaces.natural + [map]) { frame, graph throws(RenderingError) in
                    try engraving.encode(
                        EffectTextures(source: surfaces.natural[frame], picture: map, destination: surfaces.output, session: session), in: EffectFrame(covering: surfaces.output), into: &graph)
                }
            }
        }

        [16, 32].forEach { lattice in
            let fit = ColorMatch.Fit(rounds: 8, size: lattice)
            registerMetalWorkload("ColorMatch.fit", tags: ["rounds": "\(fit.rounds)", "lattice": "\(fit.size)", "resolution": resolution.label]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(resolution)
                return WorkloadDescriptor(label: "Finishing.colorMatch", outputTexture: surfaces.output, inputs: surfaces.natural) { frame, graph throws(RenderingError) in
                    let source = surfaces.natural[frame]
                    let reference = surfaces.natural[1 - frame]
                    let (match, passes) = try ColorMatch.fit(source: source, references: [reference], by: fit)
                    try graph.encode(passes + match.passes(from: source, into: surfaces.output))
                }
            }
        }
    }
}
