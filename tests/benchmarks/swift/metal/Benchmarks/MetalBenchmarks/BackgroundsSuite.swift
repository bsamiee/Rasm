internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Backdrop: Sendable {
    let name: String
    let tags: [String: String]
    let frames: [any BackgroundEffect]

    init<Drawn: BackgroundEffect>(_ variant: String? = nil, _ make: (_ phase: Float) -> Drawn) {
        (name, tags, frames) = (encodeName(Drawn.self), variant.map { name in ["variant": name] } ?? [:], [make(0), make(1)])
    }
}

private let backdrops = [
    Backdrop { phase in
        let drift = SIMD2<Float>(0.05, -0.04) * (1 + phase)
        return PointGradient(
            points: [
                .init(position: SIMD2(0.2, 0.25), color: .blue, drift: drift), .init(position: SIMD2(0.8, 0.3), color: .purple, drift: -drift),
                .init(position: SIMD2(0.5, 0.8), color: .orange, drift: SIMD2(drift.y, drift.x))
            ], speed: 0.4)
    }, Backdrop("girih") { phase in Ornament(strap: .girih.with { strap in strap.contact += 0.2 * phase }) }, Backdrop { phase in StudioSweep(horizon: 0.5 + 0.1 * phase) },
    Backdrop { phase in Aurora(altitude: 0.6 + 0.1 * phase) }, Backdrop { phase in Silk(angle: .degrees(22 + 20 * Double(phase))) }, Backdrop { phase in LightThreads(spread: 0.4 + 0.1 * phase) },
    Backdrop("hexPulse") { phase in
        Ornament.hexPulse.with { ornament in ornament.pulses = [.init(origin: SIMD2(0.5, 0.5), time: 0), .init(origin: SIMD2(0.3 + 0.2 * phase, 0.7), time: 0.2, strength: 0.8)] }
    }, Backdrop("truchet") { phase in Ornament.truchet.with { ornament in ornament.strap.phase = phase } }, Backdrop("foldedColor") { phase in Silk.foldedColor.with { silk in silk.scale = 8 + phase } }, Backdrop { phase in LayeredRidges(sunHeight: 0.45 + 0.2 * phase) }
]

private let patterns = [
    EffectCase(ThemeBackdrop(), answer: changes(light: 0.1...2, detail: 0.1...1.1, touched: 0.7...1, balance: nil)),
    EffectCase(NoiseField(), answer: changes(light: 0.6...2, detail: 0.3...1.2, touched: 0.2...1, balance: nil)),
    EffectCase(Plasma(), answer: changes(light: 0.2...2, detail: 0.1...1.2, touched: 0.5...1, balance: nil)),
    EffectCase(PlasmaBands(), answer: changes(light: 0.2...2, detail: 0.1...1.2, touched: 0.2...1, balance: nil)),
    EffectCase(ShapeComposer(), answer: changes(light: 0.9...1.1, detail: 0.95...1.1, touched: 0.0003...0.1))
]

private let gridPatterns: KeyValuePairs<String, PatternGrid.Pattern> = ["grid": .grid, "dots": .dots, "checker": .checker, "brick": .brick, "hexagon": .hexagon, "triangle": .triangle]

private let grids = gridPatterns.map { name, pattern in EffectCase(PatternGrid(pattern: pattern), ["pattern": name], answer: changes(light: 0.7...1.3, detail: 0.7...1.1, touched: 0.0002...1)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerBackgrounds() {
    registerEffects(patterns + grids)

    backdrops.forEach { backdrop in
        registerMetalWorkload(backdrop.name, tags: backdrop.tags) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            return Workload(into: output) { step, graph throws(RenderingError) in
                try backdrop.frames[cycling: step].encode(to: output, into: &graph, context: EffectContext(time: Double(step % 2) * 0.75 + 0.5))
            } answer: { _, picture in
                [Claim("light", picture.light, in: 1e-4...4), Claim("detail against light", picture.detail / picture.light, in: 1e-6...1)]
            }
        }
    }
}
