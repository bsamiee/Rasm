internal import BenchmarkSupport
internal import Color
internal import Containers
internal import CoreGraphics
internal import Darwin
internal import Effects
internal import EffectsLayout
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let across = Field.ramp(from: .zero, to: SIMD3(1, 0, 0))
private let blue = PerceptualColor(gamut: .sRGB, encoded: SIMD3(0, 0, 1))

private func strokes(_ count: Int) -> [imaging_warp_stroke] {
    (0..<count).map { index in
        let turn = 2.399_963_2 * Float(index)
        let away = 0.42 * ((Float(index) + 0.5) / Float(count)).squareRoot()
        let way = SIMD2<Float>(cos(turn), sin(turn))
        return imaging_warp_stroke(
            center: 0.5 + away * way, travel: SIMD2(0.03 * way.y, 0.03 * way.x), radius: 0.11, pressure: index.isMultiple(of: 3) ? 0.25 : 0, turn: index % 3 == 1 ? 0.2 : 0, falloff: 2, restored: 0,
            frozen: 0, resting: 0, reserved: 0)
    }
}

extension Stage { fileprivate var clipMotion: shading_motion_field { shading_motion_field_clip_space(SIMD2<Float>(size), 1.0 / 30) } }

// --- [BENCHMARKS] ----------------------------------------------------------------------

extension Workload {
    @ListBuilder<Workload> static var filters: [Self] {
        Self(Blur(radius: 4), "4-points").shows(detail: 0.08...0.3)
        Self(Blur(radius: 64), "64-points").shows(detail: 0.0007...0.004)
        Self(Blur(radius: 12, opening: .lens(.round)), "lens").shows(detail: 0.01...0.05)
        Self(ImageEffectChain(Array(repeating: Grade([.exposure(stops: 0.2)]), count: 3)), "3-effects").shows(light: 1.49...1.54, detail: 1.49...1.54)
        Self(Sharpen(strength: 1, contrast: 0.4...0.45), "adaptive").shows(light: 0.98...1.02, detail: 1.1...1.3)
        Self(EdgeMatte(threshold: 0.2, foreground: .white, background: .black), "scharr").shows(light: 0.25...0.42, detail: 1.2...1.7)
        Self(GuidedFilter(), "3-points").shows(light: 0.97...1.03, detail: 0.1...0.6)
        Self(GuidedFilter(radius: 16, tolerance: 0.08), "16-points").shows(light: 0.97...1.03, detail: 0.2...0.8)
        Self(LocalTone.clarity(), "clarity").shows(detail: 1.02...2.2)
        Self(
            LocalTone(details: [.init(width: 1, gain: 0.3), .init(width: 2, gain: 0.15), .init(width: 4, gain: -0.05), .init(width: 8, gain: 0.05)], shadows: 0.3, highlights: 0.3, edge: 0.12),
            "4-details"
        ).shows(light: 0.8...1.3, detail: 1.01...1.8)
        Self(LocalTone(haze: .init(strength: 0.85, air: SIMD3(0.85, 0.88, 0.92), minimumTransmission: 0.15)), "haze-measured").shows(light: 0.2...1, detail: 0.9...5, changed: 0.3...1)
        Self("haze-by-depth") { stage in
            let depth = LocalTone.Haze.Depth(distances: .texture(try await stage.distances()), density: 0.8, refinement: GuidedFilter(radius: 8, tolerance: 0.06))
            return LocalTone(haze: .init(strength: 0.85, air: SIMD3(0.85, 0.88, 0.92), minimumTransmission: 0.15, depth: depth))
        }.shows(light: 0.2...1, detail: 0.9...5, changed: 0.3...1)
        Self(Debanding(), "banded-ramp").with { banded in banded.subject = .gradient }.shows(light: 0.98...1.02, detail: 2...200, changed: 0.0005...0.9)
        Self(EdgeAntialias(threshold: 0.05, searchLength: 24), "24-texels").shows(detail: 0.4...1, changed: 0.1...1)
        Self("protected") { stage in EdgeAntialias(threshold: 0.05, searchLength: 24, protection: .texture(try await stage.waves())) }.shows(detail: 0.4...1, changed: 0.05...1)
    }

    @ListBuilder<Workload> static var camera: [Self] {
        Self(Defocus(.even(.share(0.006))), "even").shows(detail: 0.05...0.25)
        Self("by-depth") { stage in
            Defocus(.depth(Following(.picture(.texture(try await stage.distances()))))).with { defocus in
                defocus.look.lens.focus = imaging_lens_focus(focal_length: 0.015, f_number: 2, sensor_height: 0.024, distance: 0.4, tilt: .zero, curvature: 0)
            }
        }.shows(detail: 0.05...0.8)
        Self(Diffraction(), "needles").shows(light: 0.93...1.03, detail: 0.1...0.8)
        Self(MotionBlur(travel: 12), "line").shows(detail: 0.06...0.3)
        Self(MotionBlur(zoom: 20), "zoom").shows(detail: 0.08...0.4)
        Self(MotionBlur.spectralRainbow(12), "spectrum").shows(detail: 0.06...0.8)
        Self("by-motion") { stage in MotionBlur(motion: .init(.texture(try await stage.expansion()), field: shading_motion_field_clip_space(SIMD2<Float>(stage.size), 1), seconds: 2)) }.shows(
            detail: 0.1...0.8)
        Self("16-taps") { stage in try CameraMotionBlur(depth: .texture(await stage.depths()), camera: stage.camera(), previous: stage.camera(moved: 0.05), taps: 16, discontinuity: 0.02) }.shows(
            detail: 0.04...0.9)
        Self(Glare(), "halo").shows(light: 0.93...1.02, detail: 0.8...0.96)
        Self(Glare(from: .linear(start: .leading, end: .trailing)), "halo-by-field").shows(light: 0.93...1.02, detail: 0.8...0.99)
        Self(Glare.halation, "soft").shows(light: 0.95...1.02, detail: 0.85...1.02, changed: 0.02...1)
        Self(LensFlare(), "classic").shows(light: 1.0005...2, detail: 0.95...1.6, changed: 0.005...1)
        Self(LensFlare.pointGlare(), "star").shows(light: 1.0001...1.2, detail: 0.95...1.2, changed: 0.001...0.4)
        Self(
            LensFlare(
                lamps: (0..<64).map { index in
                    let place = UnitPoint(x: (0.618 * Double(index)).truncatingRemainder(dividingBy: 1), y: (Double(index) + 0.5) / 64)
                    return LensFlare.Lamp(position: .fixed(place), intensity: 1.0 / 64)
                }), "64-lamps"
        ).shows(light: 1.0005...2, detail: 0.95...1.6, changed: 0.005...1)
        Self(LightShafts(), "from-the-middle").shows(light: 1.001...3, detail: 0.9...1.6)
        Self("8-lamps") { stage in
            let lamps = (0..<8).map { index in
                let angle = Float(index) * .pi / 4
                return imaging_relighting_lamp(.distant(toward: SIMD3(cos(angle), sin(angle), 0.7), irradiance: SIMD3(0.9, 0.85, 0.8), angularRadius: 0.08), shadowDistance: 0.5, rim: 0.2)
            }
            return try Relight(depth: .texture(await stage.depths()), camera: stage.camera(), lamps: lamps, level: SIMD3(repeating: 0.35), discontinuity: 0.02, roughness: 0.4)
        }.shows(light: 0.2...6, detail: 0.2...6, changed: 0.8...1)
    }

    // --- [COLOR]

    @ListBuilder<Workload> static var color: [Self] {
        Self(Grade([.exposure(stops: 0.5)]), "exposure").with { grade in grade.costs = [.timed, .instructions] }.shows(light: 1.4...1.43, detail: 1.4...1.43)
        Self(Grade([.exposure(stops: 0, .varying(\.stops, following: Following(across, at: [.init(0, 0), .init(1, 2)], blend: .linear)))]), "exposure-by-field").shows(
            light: 2.05...2.2, detail: 2.1...2.25)
        Self(Grade([.mixer(red: SIMD3(0.9, 0.1, 0), green: SIMD3(0.05, 0.9, 0.05), blue: SIMD3(0, 0.15, 0.85))]), "mixer").shows(light: 0.97...1.01, detail: 0.88...0.93)
        Self(Grade([.gamut(compressing: 1)]), "gamut").shows(light: 0.98...1.03, detail: 0.92...0.98, changed: 0.2...0.35)
        Self(Grade([.cdl(slope: SIMD3(1.1, 1, 0.9))]), "cdl").shows(light: 1.03...1.45, detail: 1.2...1.35)
        Self(Grade([.selective(chroma: 1.2, within: .canvas.keyed(near: blue, hue: 0.25))]), "selective").shows(detail: 0.9...1.3, changed: 0.02...1)
        Self(Grade([.primary(lift: SIMD3(repeating: 0.05), gamma: SIMD3(repeating: 1.1))]), "primary").shows(light: 0.95...0.99, detail: 0.95...0.99)
        Self(Grade([.curves(master: [SIMD3(0, 0, 1), SIMD3(0.5, 0.58, 1.1), SIMD3(1, 1, 1)])]), "curves").shows(light: 1.02...1.4, changed: 0.9...1)
        Self("cube") { _ in
            let (gain, lift) = (SIMD3<Float>(1.08, 1, 0.9), SIMD3<Float>(0.02, 0, -0.02))
            let side = 17
            let slice = side * side
            let warmed = (0..<(side * slice)).map { index -> SIMD3<Float> in
                let color = SIMD3<Float>(Float(index % side), Float(index / side % side), Float(index / slice)) / Float(side - 1)
                return (color * gain + lift).clamped(lowerBound: .zero, upperBound: .one)
            }
            return Grade([.cube(try ColorCube(size: side, samples: warmed), in: .light)])
        }.shows(light: 0.96...1.03, detail: 0.96...1.03)
        Self(Grade([.fill(PerceptualColor(gamut: .sRGB, linear: SIMD3(0.9, 0.3, 0.05), alpha: 0.5))]), "fill").shows(light: 0.89...0.92, detail: 0.49...0.51)
        Self(Grade([.gradient(ColorGradient(colors: [PerceptualColor.black, .white], interpolation: .oklab))]), "gradient").shows(light: 0.85...0.98, detail: 0.75...0.85)
        Self(Grade([.key(blue)]), "key").shows(light: 0.3...0.999, changed: 0.01...0.95)
        Self(Grade([.matte(background: .black)]), "matte").shows(light: 0.7...0.83, detail: 1.55...1.85)
        Self(Grade([.vignette()]), "vignette").shows(light: 0.72...0.76, detail: 0.72...0.76)
        Self(Grade([.tone(.aces)]), "aces").shows(light: 0.8...0.84, detail: 0.72...0.77)
        Self(Grade([.tone(.neutral)]), "neutral").shows(light: 0.89...0.93, detail: 0.92...0.98)
        Self(Grade([.tone(.reinhard())]), "reinhard").shows(light: 0.62...0.66, detail: 0.46...0.49)
        Self(Grade([.tone(.filmic())]), "filmic").shows(light: 0.3...0.7, detail: 0.3...0.6)
        Self(Grade([.display(peak: 203)]), "display").shows(light: 0.8...1.02, detail: 0.6...1.02, changed: 0.05...1)
        let patterns: KeyValuePairs<String, imaging_dither_thresholds> = [
            "bayer": .init(.dispersed, period: 1, doublings: 2), "blue-noise": .init(.sequence, period: 1), "white-noise": .init(.white, period: 1)
        ]
        patterns.map { name, pattern in Self(Grade([.quantized(levels: 6, amount: 0.85, by: pattern, curve: .linear, in: .light)]), name).shows(light: 0.95...1.05, detail: 1.05...4, changed: 0.95...1)
        }
        let gains: KeyValuePairs<String, GainMap.Channels> = ["rgb": .rgb, "luminance": .luminance]
        gains.flatMap { name, channels -> [Self] in
            let map = GainMap(minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, channels: channels)
            return [
                Self(GainMap.self, "show-\(name)") { stage in
                    let session = ComputeEffectSession(device: stage.device)
                    let frame = EffectFrame(covering: stage.output, context: EffectContext(headroom: 2))
                    return { step, graph throws(RenderingError) in
                        let shown = map.with { map in map.image = .texture(stage.photograph(at: step + 1)) }
                        try graph.encode(shown, EffectTextures(source: stage.photograph(at: step), destination: stage.output, session: session), in: frame)
                    }
                }.shows(light: 1.2...1.7, detail: 1.2...2),
                Self(GainMap.self, "measure-\(name)") { stage in
                    { step, graph throws(RenderingError) in try map.encodeGain(standard: stage.photograph(at: step), hdr: stage.photograph(at: step + 1), to: stage.output, into: &graph) }
                }.shows(light: 0.1...0.7, detail: 0.3...2)
            ]
        }
        Self(ColorMatch.self, "32-entries") { stage in
            let fit = imaging_match_fit(rounds: 8, side: 32, smoothing: 2, seed: 0, adaptation: 0.75, span: 1.25, clipping: 0.98, peak: 1)
            return { step, graph throws(RenderingError) in
                let match = ColorMatch(regions: [.init(references: [.init(picture: .texture(stage.photograph(at: step + 1)))])], fit: fit)
                try graph.encode(.plan(match.plan(of: stage.photograph(at: step), into: stage.output)))
            }
        }.shows(light: 0.8...1.2, changed: 0.8...1)
    }

    // --- [FILM_AND_VIDEO]

    @ListBuilder<Workload> static var film: [Self] {
        Self(WornFilm(leaks: [.init(tint: .stated(.orange))], camera: nil, print: nil), "leak").shows(light: 1.001...4, detail: 0.9...1.6, changed: 0.02...1)
        Self(WornFilm(print: nil), "grain").shows(light: 0.8...1.2, detail: 1.001...6, changed: 0.3...1)
        Self(WornFilm(camera: nil), "marks").with { marks in marks.costs = [.timed, .instructions] }.shows(light: 0.8...1.2, detail: 0.9...1.2, changed: 0.0001...0.5)
        Self(WornFilm(camera: nil, print: nil, gate: .projector), "gate").shows(light: 0.7...1.1, detail: 0.4...1.2)
        Self(FilmPhotograph(camera: .init(grain: SIMD3(repeating: 1))), "development").shows(light: 0.3...3, detail: 0.3...6)
        Self(FilmPhotograph(stop: imaging_film_stop(start: 0, length: 0, crawl: 0, settling: 0), burn: .stuckFrame), "burn").shows(light: 0.01...3, detail: 0.01...6)
        Self(DisplayFace(display: .pvm_20m4u), "tube").shows(light: 0.1...1.5, detail: 0.3...8, changed: 0.95...1)
        Self(PlayedVideo(display: imaging_display()), "tape").shows(light: 0.7...1.3, detail: 0.02...0.95, changed: 0.95...1)
        Self(BlockGlitch(), "blocks").shows(light: 0.7...1.5, detail: 0.7...1.5, changed: 0.02...0.95)
        Self("blocks-by-motion") { stage in
            var damage = imaging_glitch_settings.shifted
            (damage.motion, damage.carried) = (stage.clipMotion, 0.1)
            return BlockGlitch(damage: damage, motion: .texture(try await stage.expansion()))
        }.shows(light: 0.7...1.5, detail: 0.7...1.5, changed: 0.02...0.95)
        Self("dragged") { stage in
            var stream = imaging_codec_stream.datamosh
            (stream.drag.field, stream.damage.pictures, stream.group) = (stage.clipMotion, .zero, 48)
            return Datamosh(stream: stream, drag: .picture(.texture(try await stage.expansion())))
        }.shows(light: 0.7...1.3, detail: 0.2...2, changed: 0.3...1)
        Self(SavedPicture(), "quality-75").shows(light: 0.95...1.05, detail: 0.4...1.05)
    }

    // --- [PAINTING_AND_PRINT]

    @ListBuilder<Workload> static var painting: [Self] {
        Self(Mosaic(), "even-rows").shows(light: 0.3...1.05, detail: 0...6, changed: 0.95...1)
        Self(Mosaic(work: .tessellatum), "rows-by-form").shows(light: 0.3...1.5, detail: 0.02...6, changed: 0.95...1)
        Self(GlyphMosaic(), "characters").shows(light: 0.05...1.2, detail: 0.02...4, changed: 0.95...1)
        Self(Kuwahara(), "anisotropic").shows(detail: 0.01...0.6)
        Self(Contours(width: 1.8, threshold: 0.08), "ink").shows(light: 0.4...2.03, detail: 0.05...8, changed: 0.95...1)
        Self(
            HatchedLines(
                layers: (0..<6).map { index in
                    let order = Float(index)
                    var layer = imaging_hatch_layer.pen
                    (layer.angle, layer.spacing) = (.pi / 6 * order, 6 - 0.5 * order)
                    (layer.marks.onset, layer.marks.full) = (0.75 - 0.12 * order, 0.87 - 0.12 * order)
                    return layer
                }, course: .form(hand: .pi / 6)), "6-layers"
        ).shows(light: 0.4...2.03, detail: 0.2...8, changed: 0.95...1)
        Self(HatchedLines.engraving(spacing: 6).with { lines in lines.bend = 0.4 }, "bent-by-light").shows(light: 0.4...2.1, detail: 0.8...12, changed: 0.95...1)
        Self("bent-by-normals") { stage in
            let normals = try await stage.picture(.rgba16) { place in SIMD4<Float16>(SIMD4(0.5 * (Stage.normal(place) + 1), 1)) }
            return HatchedLines.engraving(spacing: 6).with { lines in (lines.bend, lines.relief, lines.map) = (0.4, imaging_hatch_relief_normal, .texture(normals)) }
        }.shows(light: 0.4...2.1, detail: 0.8...12, changed: 0.95...1)
        Self(Painting(painting: ImagePainting(sheet: .coldPressed, media: [.watercolor], steps: [.washed])), "watercolor").shows(light: 0.5...2.03, detail: 0.02...1.5, changed: 0.95...1)
        Self(Stipple(least: 1, greatest: 4).with { stipple in (stipple.drawing.dots, stipple.drawing.rounds, stipple.drawing.seed) = (8_192, 4, 9) }, "8192-dots").shows(
            light: 1.6...2.03, detail: 0.02...4, changed: 0.95...1)
        Self(PrintedSheet(steps: [.print(unsafe ImagePrint(.risograph, inks: [.risographFluorescentPink, .risographBlue], on: .cotton))]), "print").shows(
            light: 0.3...3, detail: 0.3...12, changed: 0.95...1)
        Self(PrintedSheet(steps: [.scan(.flatbed, printing: .office, times: 2)]), "copy-twice").shows(light: 0.2...4, detail: 0.05...12, changed: 0.95...1)
        Self("newsprint") { stage in HalftonePrint(screens: try await unsafe ImagePrint(.newsprint).screens(using: stage.renderer)) }.shows(light: 0.3...3, detail: 0.3...12, changed: 0.95...1)
    }

    // --- [WARPING]

    @ListBuilder<Workload> static var warping: [Self] {
        Self(
            Warp {
                Warp.Affine(transform: CGAffineTransform(translationX: 0.01, y: 0))
                Warp.Affine(transform: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0))
                Warp.Affine(transform: CGAffineTransform(translationX: 0.01, y: 0))
            }, "3-steps"
        ).shows(light: 0.99...1.01, detail: 0.9...1.1)
        Self(Warp.Lattice(points: Warp.Lattice.resting(columns: 8, rows: 8).points.map { point in SIMD2(1 - point.x, point.y) }, columns: 8), "64-nodes").shows(light: 0.99...1.01, detail: 0.9...1.1)
        Self(
            Warp(exposure: .init(shutter: imaging_shutter(seconds: 1.0 / 48, opening: 0, closing: 0, phase: 0, readout: .zero))) {
                Warp.Shake()
                Warp.Brush(strokes: strokes(40))
            }, "5-moments"
        ).shows(detail: 0.2...1.2, changed: 0.3...1)
        Self(Warp.Brush.self, "1000-strokes") { stage in
            let (settled, session, frame) = (strokes(999), ComputeEffectSession(device: stage.device), EffectFrame(covering: stage.output))
            return { step, graph throws(RenderingError) in
                let growing = imaging_warp_stroke(
                    center: SIMD2(0.5, 0.5), travel: SIMD2(0.002 * Float(step % 100), 0), radius: 0.11, pressure: 0, turn: 0, falloff: 2, restored: 0, frozen: 0, resting: 0, reserved: 0)
                try graph.encode(Warp.Brush(strokes: settled + [growing]), EffectTextures(source: stage.photograph(at: step), destination: stage.output, session: session), in: frame)
            }
        }.shows(light: 0.8...1.2, detail: 0.2...1.6, changed: 0.3...1)
        Self("by-offsets") { stage in
            let way = try await stage.picture(.rgba16, SIMD2(4, 4)) { _ in SIMD4(1, 0, 0, 1) }
            return Warp.Displacement(source: .offsets(.picture(.texture(way))), strength: 16, axes: SIMD2(1, 0))
        }.shows(light: 0.99...1.01, detail: 0.9...1.1)
        Self(Warp.Displacement(source: .light), "by-light").shows(changed: 0.2...1)
        Self("by-motion") { stage in
            let way = try await stage.picture(.rgba16, SIMD2(4, 4)) { _ in SIMD4(1.0 / 30, 0, 1, 1) }
            return Warp.Motion(vectors: .picture(.texture(way)), field: shading_motion_field_displacement(1.0 / 24), seconds: 1.0 / 24)
        }.shows(light: 0.99...1.01, detail: 0.9...1.1)
        Self.passes(ImageWarp.self, "4-planes") { stage in
            let contents: [imaging_warp_content] = [.color, .depth, .normal, .averaged]
            let mirrored = packed_float4x4(rows: (SIMD4(-1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(Float(stage.size.x), 0, 0, 1)))
            let warp = try ImageWarp(.init(.linear)) { _ throws(RenderingError) in [.init(imaging_warp_homography(map: .init(), matrix: mirrored))] }
            let beside = try await [stage.picture(.rgba16) { _ in .zero }, stage.picture(.rgba16) { _ in .zero }, stage.picture(.rgba16) { _ in .zero }]
            return { step throws(RenderingError) in [.plan(try warp.plan(of: contents.map { content in .init(stage.photograph(at: step), holding: content) }, into: [stage.output] + beside))] }
        }.shows(light: 0.99...1.01, detail: 0.9...1.1)
        Self(PixelSort(low: 0, high: .greatestFiniteMagnitude, length: 1_024), "1024-points").shows(light: 0.999...1.001, detail: 0.3...1, changed: 0.9...1)
        Self(Ripple(waves: [Ripple.Wave(style: .init(speed: 1_600, trail: 900), origin: CGPoint(x: 300, y: 300), startTime: -0.5)]), "1-wave").shows(light: 0.9...1.4, changed: 0.05...1)
        Self(Emboss(), "even").shows(light: 0.8...1.2, detail: 1.01...6)
        Self(Emboss().varying(\effect_emboss.strength, following: .clouds(scale: 0.15)), "by-noise").shows(light: 0.8...1.2, detail: 1.005...6)
    }
}
