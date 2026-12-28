internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private struct PrepareProbe: Sendable {
    let ring: FrameRing
    let textures: [any MTLTexture]
}

private let blurs = [
    EffectCase(BlurEffect.Gaussian(radius: 4), ["radius": "4"], answer: changes(detail: 0.05...0.3)), EffectCase(BlurEffect.Gaussian(radius: 16), ["radius": "16"], answer: changes(detail: 0...0.1)),
    EffectCase(BlurEffect.DualKawase(radius: 24, passes: 2), ["passes": "2"], answer: changes(detail: 0...0.3)),
    EffectCase(BlurEffect.DualKawase(radius: 24, passes: 4), ["passes": "4"], answer: changes(detail: 0...0.3)),
    EffectCase(BlurEffect.Progressive(radius: Varying(24, follows: .linear(start: .top, end: .bottom))), answer: changes(detail: 0.01...0.6)),
    EffectCase(BlurEffect.Backdrop(radius: 28), answer: changes(detail: 0...0.2, balance: 1.15...1.5))
]

private func scharr(_ picture: Picture, _ x: Int, _ y: Int) -> Float {
    let level = { (across: Int, down: Int) in
        (simd_float3x3.sRGBFromDisplayP3 * picture[min(max(x + across, 0), picture.texels.width - 1), min(max(y + down, 0), picture.texels.height - 1)].rgb).luminance
    }
    let across = 10 * (level(1, 0) - level(-1, 0)) + 3 * (level(1, 1) - level(-1, 1) + level(1, -1) - level(-1, -1))
    let down = 10 * (level(0, 1) - level(0, -1)) + 3 * (level(1, 1) - level(1, -1) + level(-1, 1) - level(-1, -1))
    return simd_length(SIMD2(across, down)) / 16
}

private let details = [
    EffectCase(OpticsEffect.AnisotropicKuwahara(), answer: changes(detail: 0.01...0.6)), EffectCase(OpticsEffect.AdaptiveSharpen(), answer: changes(detail: 1.02...3)),
    EffectCase(OpticsEffect.Bilateral(), answer: changes(detail: 0.1...0.45)), EffectCase(ColorGradeEffect.Clarity(), answer: changes(detail: 1.02...2.2, balance: 0.6...1.6)),
    EffectCase(
        ColorGradeEffect.Threshold(mode: .edgeContour, threshold: 0.2, foreground: .white, background: .black), ["mode": "edgeContour"],
        answer: equals(within: 0.01) { source, x, y in SIMD3(repeating: simd_smoothstep(0.15, 0.25, scharr(source, x, y))) }),
    EffectCase(FinishingEffect.GuidedFilter(radius: 4, edgeTolerance: 0.08), ["radius": "4"], answer: changes(light: 0.97...1.03, detail: 0.2...0.55)),
    EffectCase(FinishingEffect.GuidedFilter(radius: 16, edgeTolerance: 0.08), ["radius": "16"], answer: changes(light: 0.97...1.03, detail: 0.25...0.65)),
    EffectCase(
        FinishingEffect.Detail(
            gains: zip([0.3, 0.15, -0.05, 0.05, 0], 0...).map { gain, octave in Detail_gain(width: Float(1 << octave) / 1080, gain: gain) }, edgeThreshold: 0.12, shadows: 0.3,
            highlights: 0.3), answer: changes(light: 0.8...1.3, detail: 1.01...1.8))
]

private let dehazes = [("measured", false), ("depth", true)].map { haze, readsDepth in
    EffectCase(["haze": haze], answer: changes(light: 0.2...1, detail: 0.9...5, touched: 0.3...1, balance: nil)) { surfaces throws(RenderingError) in
        try FinishingEffect.Dehaze(
            haze: readsDepth ? .depth(surfaces.depth(), density: 0.8) : .measured, air: SIMD3(0.85, 0.88, 0.92), strength: 0.85, minimumTransmission: 0.15,
            refinement: FinishingEffect.GuidedFilter(radius: 8, edgeTolerance: 0.06))
    }
}

private let edges = [
    EffectCase(FinishingEffect.Deband(), over: .gradient, answer: changes(light: 0.98...1.02, detail: 2...200, touched: 0.0005...0.9, balance: 0.95...1.05)),
    EffectCase(FinishingEffect.EdgeAntialias(threshold: 0.05, searchLength: 24), ["protection": "none"], answer: changes(detail: 0.4...1, touched: 0.1...1)),
    EffectCase(
        FinishingEffect.EdgeAntialias(threshold: 0.05, searchLength: 24), ["protection": "texture"],
        reading: { surfaces throws(RenderingError) in try scalarR16Texture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) },
        answer: changes(detail: 0.4...1, touched: 0.05...1)),
    EffectCase(
        FinishingEffect.Contours(sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, ink: .black, paper: .white), answer: changes(light: 0.4...2.03, detail: 0.05...8, touched: 0.95...1, balance: nil))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerFilters() {
    registerEffects(blurs + details + dehazes + edges)

    let resolution = Resolution.fullHD
    Benchmark("BlurEffect.prepareSource", configuration: Measurement.current.configuration(tags: ["resolution": resolution.label])) { (benchmark: Benchmark, probe: PrepareProbe) in
        let source = probe.textures[cycling: benchmark.currentIteration]
        blackHole(try await BlurEffect.prepareSource(source, colorSpace: .extendedLinearDisplayP3, revision: UInt64(benchmark.currentIteration), using: probe.ring))
    } setup: {
        let device = try Renderer.shared.device
        let textures = try await resolution.preparedSources(on: device)
        return try PrepareProbe(ring: FrameRing(device: device, label: "MetalBench.BlurPrepare"), textures: textures)
    }?.afterMeasuring(PrepareProbe.self) { probe in
        let output = try resolution.output()
        let session = ComputeEffectSession(device: output.device)
        let prepared = try await BlurEffect.prepareSource(probe.textures[0], colorSpace: .extendedLinearDisplayP3, revision: 0, using: probe.ring)
        let blurred = try await probe.ring.submit { graph throws(RenderingError) in
            try BlurEffect.Gaussian(radius: 64).encode(source: .prepared(prepared), destination: output, budget: .full, session: session, into: &graph)
        }
        _ = try await blurred.completion()
        try hold(changes(light: 0.9...1.02, detail: 0...0.05)(Picture(probe.textures[0]), Picture(output)), for: "BlurEffect.prepareSource", at: 0)
    }
}
