internal import Effects
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let mosaics = [
    EffectCase(Mosaic(), answer: changes(light: 0.95...1.05, detail: 0...0.05, touched: 0.95...1, balance: 0.9...1.1)),
    EffectCase(Mosaic(work: .tessellatum), ["rows": "form"], answer: changes(light: 0.3...1.5, detail: 0.02...6, touched: 0.95...1, balance: nil)),
    EffectCase(GlyphMosaic(), answer: changes(light: 0.05...1.2, detail: 0.02...4, touched: 0.95...1, balance: nil))
]

private let brush = EffectCase(Kuwahara(), answer: changes(detail: 0.01...0.6))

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
        HatchedLines(layers: hatchLayers(count), ink: .black, paper: .white, course: .form(hand: .pi / 6)), ["layers": "\(count)"],
        answer: changes(light: 0.4...2.03, detail: 0.2...8, touched: 0.95...1, balance: nil))
}

private let watercolor = EffectCase(
    Painting(painting: ImagePainting(palette: .watercolor, sheet: .coldPressed, water: .watercolor, steps: [.washed])), answer: changes(light: 0.5...2.03, detail: 0.02...1.5, touched: 0.95...1, balance: 0.1...1.6))

private let stipples = [1_024, 8_192].map { dots in
    EffectCase(
        Stipple(least: 1, greatest: 4).with { stipple in (stipple.drawing.dots, stipple.drawing.rounds, stipple.drawing.seed) = (UInt32(dots), 4, 9) }, ["dots": "\(dots)"]
    ) { _, output in
        let largest = Float(dots) * Float.pi * 16 / Float(output.texels.width * output.texels.height)
        return [Claim("share of paper under ink", 1 - output.light, in: (0.05 * largest)...(1.05 * largest))]
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerPainting() { registerEffects(mosaics + hatchings + stipples + [brush, watercolor]) }
