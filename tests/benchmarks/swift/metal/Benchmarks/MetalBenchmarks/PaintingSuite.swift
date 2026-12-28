internal import Effects
internal import Fixtures
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let mosaics = [
    EffectCase(MediaEffect.Mosaic(), answer: changes(light: 0.95...1.05, detail: 0...0.05, touched: 0.95...1, balance: 0.9...1.1)),
    EffectCase(MediaEffect.ASCIIMosaic(), answer: changes(light: 0.05...1.2, detail: 0.02...4, touched: 0.95...1, balance: nil))
]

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

private let hatchings = [2, 6].map { count in
    EffectCase(
        FinishingEffect.Hatching(layers: hatchLayers(count), fallbackAngle: .degrees(30), ink: .black, paper: .white), ["layers": "\(count)"],
        answer: changes(light: 0.4...2.03, detail: 0.2...8, touched: 0.95...1, balance: nil))
}

private let watercolor = EffectCase(answer: changes(light: 0.5...2.03, detail: 0.02...1.5, touched: 0.95...1, balance: 0.1...1.6)) { surfaces throws(RenderingError) in
    try FinishingEffect.Watercolor(paperHeight: scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0), flattenRadius: 6, granulation: 0.35)
}

private let stipples = [1_024, 8_192].map { dots in
    EffectCase(FinishingEffect.Stipple(dotCount: dots, radius: 1...4, rounds: 4, ink: .black, paper: .white, seed: 9), ["dots": "\(dots)"]) { _, output in
        let largest = Float(dots) * Float.pi * 16 / Float(output.texels.width * output.texels.height)
        return [Claim("share of paper under ink", 1 - output.light, in: (0.05 * largest)...(1.05 * largest))]
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerPainting() { registerEffects(mosaics + hatchings + stipples + [watercolor]) }
