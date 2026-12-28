internal import CoreGraphics
internal import Effects
internal import EffectsLayout
internal import Fixtures
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let mirror = Warp.Affine(transform: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0))
private let mirrored = equals(over: 0.99...1) { source, x, y in source[source.texels.width - 1 - x, y].rgb }

private func moved(by pixels: Int) -> @Sendable (_ source: Picture, _ output: Picture) -> [Claim] {
    equals(over: 0.98...1) { source, x, y in
        let (width, from) = (source.texels.width, x + pixels)
        return source[from < 0 ? -1 - from : from < width ? from : 2 * width - 1 - from, y].rgb
    }
}

private func even(_ way: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
    do { return try device.texture(.rgba16, 4, 4, usage: .shaderRead) { _, _ in SIMD4<Float16>(way) } } catch { throw .unavailable(.texture(width: 4, height: 4)) }
}

private func strokes(_ count: Int) -> [Warp_stroke] {
    (0..<count).map { index in
        let turn = 2.3999632 * Float(index)
        let away = 0.42 * ((Float(index) + 0.5) / Float(count)).squareRoot()
        return Warp_stroke(
            center: SIMD2(0.5 + away * cos(turn), 0.5 + away * sin(turn)), travel: 0.03 * SIMD2(sin(turn), cos(turn)), radius: 0.11, pressure: index % 3 == 0 ? 0.25 : 0, turn: index % 3 == 1 ? 0.2 : 0,
            falloff: 2, restored: 0, frozen: 0, resting: 0, reserved: 0)
    }
}

// --- [CASES] ---------------------------------------------------------------------------

private let chains = [
    EffectCase(mirror, ["steps": "1"], answer: mirrored),
    EffectCase(["steps": "3"], answer: mirrored) { surfaces throws(RenderingError) in
        let shift = Warp.Affine(transform: CGAffineTransform(translationX: 16 / CGFloat(surfaces.width), y: 0))
        return Warp {
            shift
            mirror
            shift
        }
    },
    EffectCase(
        Warp.Lattice(points: Warp.Lattice.resting(columns: 8, rows: 8).points.map { point in SIMD2(1 - point.x, point.y) }, columns: 8), ["nodes": "64"], answer: mirrored),
    EffectCase(
        Warp(exposure: .init(shutter: imaging_shutter(seconds: 1.0 / 48, opening: 0, closing: 0, phase: 0, readout: .zero))) {
            Warp.Shake()
            Warp.Brush(strokes: strokes(40))
        }, ["strokes": "40"], at: .running, answer: changes(light: 0.9...1.1, detail: 0.2...1.2, touched: 0.3...1))
]

private let planes = [
    EffectCase(["source": "offsets"], answer: moved(by: 16)) { surfaces throws(RenderingError) in
        Warp.Displacement(source: .offsets(.texture(try even(SIMD4(1, 0, 0, 1), on: surfaces.device))), strength: 16, axes: SIMD2(1, 0))
    },
    EffectCase(["source": "motion"], answer: moved(by: -16)) { surfaces throws(RenderingError) in
        let scale = 4 / Float(surfaces.width)
        return Warp.Motion(vectors: .texture(try even(SIMD4(16 * scale, 0, 1, 1), on: surfaces.device)), field: motion_field_displacement(1.0 / 24), seconds: 1.0 / 24)
    }, EffectCase(Warp.Displacement(source: .light), ["source": "light"], answer: changes(light: 0.9...1.1, touched: 0.2...1))
]

private let runs = [256, 1_024].map { length in
    EffectCase(PixelSort(low: 0, high: .greatestFiniteMagnitude, length: .points(Double(length))), ["length": "\(length)"], answer: { source, output in
        let light = { (x: Int, y: Int) in (simd_float3x3.sRGBFromDisplayP3 * output[x, y].rgb).luminance }
        let (width, height) = (output.texels.width, output.texels.height)
        let ordered = (0..<height).reduce(0) { held, y in held + (1..<width).count { x in x.isMultiple(of: length) || light(x - 1, y) <= light(x, y) + 0.004 } }
        return [
            Claim("share of neighbors in a run in order of light", Float(ordered) / Float(height * (width - 1)), in: 0.999...1), Claim("light against the source", output.light / source.light, in: 0.999...1.001)
        ]
    })
}

private let surfaces = [
    EffectCase(
        Ripple(waves: [Ripple.Wave(style: .init(speed: 1_600, trail: 900), origin: CGPoint(x: 300, y: 300), startTime: -0.5)]), at: .running, answer: changes(light: 0.9...1.4, touched: 0.05...1)),
    EffectCase(Emboss(), answer: changes(light: 0.8...1.2, detail: 1.01...6)),
    EffectCase(
        Emboss().varying(\effect_emboss.strength, following: Following(.ramp(from: .zero, to: SIMD3(1, 0, 0)), at: [.init(0.5, 0), .init(1, 1.25)], blend: .linear)), ["strength": "ramp"],
        answer: changes(light: 0.9...1.1, detail: 1.005...4, touched: 0.2...0.501))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerWarping() {
    registerEffects(chains + planes + runs + surfaces)
    registerMetalWorkload("Warp.Brush.encode", tags: ["strokes": "1000", "stroke": "growing"]) { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let session = ComputeEffectSession(device: surfaces.device)
        let settled = strokes(999)
        let frame = EffectFrame(covering: surfaces.output)
        return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.8...1.2, detail: 0.2...1.6, touched: 0.3...1)) { source, step, graph throws(RenderingError) in
            let growing = Warp_stroke(
                center: SIMD2(0.5, 0.5), travel: SIMD2(0.002 * Float(step % 100), 0), radius: 0.11, pressure: 0, turn: 0, falloff: 2, restored: 0, frozen: 0, resting: 0, reserved: 0)
            try Warp.Brush(strokes: settled + [growing]).encode(EffectTextures(source: source, destination: surfaces.output, session: session), in: frame, into: &graph)
        }
    }
}
