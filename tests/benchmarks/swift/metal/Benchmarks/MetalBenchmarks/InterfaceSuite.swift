internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private struct LumaProbe: Sendable {
    let sensor: SurfaceLumaSensor
    let textures: [any MTLTexture]
    let sampling: SurfaceLumaSensor.Sampling
}

private let samplings: KeyValuePairs<String, (sampling: SurfaceLumaSensor.Sampling, tolerance: Float)> = ["bounded": (.bounded, 0.03), "exact": (.exact, 0.002)]

private let extent = CGSize(width: Resolution.fullHD.width, height: Resolution.fullHD.height)
private let center = CGPoint(x: extent.width / 2, y: extent.height / 2)
private let marker = Image(size: CGSize(width: 1, height: 1)) { _ in }

private let interfaceEffects = [
    EffectCase(InterfaceEffect.PointerLight(pointer: .init(position: center)), answer: changes(light: 1.00001...1.2, detail: 0.95...1.05, touched: 0.002...0.2)),
    EffectCase(InterfaceEffect.ContrastVeil(text: .white), answer: changes(light: 0.05...0.999, detail: 0.05...1.1, touched: 0.05...1, balance: 0.02...1.3)),
    EffectCase(
        InterfaceEffect.Spotlight(regions: [SurfaceRegion(CGRect(x: 0.3 * extent.width, y: 0.3 * extent.height, width: 0.4 * extent.width, height: 0.4 * extent.height), radius: 12)]),
        answer: changes(light: 0.15...0.7, detail: 0.1...0.8, touched: 0.7...0.95, balance: 0.05...0.9)),
    EffectCase(InterfaceEffect.VoiceOrb(activity: VoiceOrbActivity(state: .speaking, level: 0.6)), answer: changes(light: 0.5...2, detail: 0.3...1.1, touched: 0.05...0.98, balance: 0.2...1.6)),
    EffectCase(InterfaceEffect.PixelLoupe(center: center, zoom: 8), answer: changes(light: 0.8...1.2, detail: 0.7...1.1, touched: 0.0005...0.5)),
    EffectCase(InterfaceEffect.LiquidLevel(level: 0.55), answer: changes(light: 0.4...1.6, detail: 0.3...1.1, touched: 0.4...0.75, balance: 0.2...1.4)),
    EffectCase(InterfaceEffect.HoldFill(progress: 0.6, press: center), answer: changes(light: 0.4...1.8, detail: 0.2...1.1, touched: 0.05...0.98, balance: 0.1...1.4)),
    EffectCase(
        InterfaceEffect.ScanReveal(progress: 0.5, analysis: marker),
        reading: { surfaces throws(RenderingError) in
            try distanceTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) { distance in SIMD4(Float16(max(0, 1 - abs(distance))), distance < 0 ? 1 : 0, 0, 1) }
        }, answer: changes(light: 0.3...2, detail: 0.3...1.5, touched: 0.001...1, balance: nil))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerInterface() {
    registerEffects(interfaceEffects)

    let resolution = Resolution.fullHD
    samplings.forEach { mode, row in
        let name = "SurfaceLumaSensor.measureLuminance"
        Benchmark(name, configuration: Measurement.current.configuration(tags: ["sampling": mode, "resolution": resolution.label])) { (benchmark: Benchmark, probe: LumaProbe) in
            blackHole(try await probe.sensor.measureLuminance(of: probe.textures[cycling: benchmark.currentIteration], sampling: probe.sampling))
        } setup: {
            let device = try Renderer.shared.device
            let sensor = try SurfaceLumaSensor(device: device)
            return try await LumaProbe(sensor: sensor, textures: resolution.preparedSources(on: device), sampling: row.sampling)
        }?.afterMeasuring(LumaProbe.self) { probe in
            func luminance(of step: Int) async throws(any Error) -> Claim {
                let expected = simd_dot(try Picture(probe.textures[step]).mean(), SIMD4(0.2126, 0.7152, 0.0722, 0))
                let measured = try await probe.sensor.measureLuminance(of: probe.textures[step], sampling: probe.sampling)
                return Claim("luminance of picture \(step)", measured.map { value in Float(value) } ?? .nan, in: (expected - row.tolerance)...(expected + row.tolerance))
            }
            try hold([await luminance(of: 0), await luminance(of: 1)], for: name, at: 0)
        }
    }
}
