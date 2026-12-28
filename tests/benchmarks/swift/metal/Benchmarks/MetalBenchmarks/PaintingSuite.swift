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
        HatchedLines(layers: hatchLayers(count), ink: .black, paper: .white, hand: .degrees(30)), ["layers": "\(count)"],
        answer: changes(light: 0.4...2.03, detail: 0.2...8, touched: 0.95...1, balance: nil))
}

private func pigment(_ body: metal_pigment, grain: Float, density: Float) -> imaging_paint_pigment { imaging_paint_pigment(body: body, share: 0.5, grain: grain, density: density, staining: 0.3) }

private let watercolor = EffectCase(answer: changes(light: 0.5...2.03, detail: 0.02...1.5, touched: 0.95...1, balance: 0.1...1.6)) { _ throws(RenderingError) in
    var palette = imaging_paint_palette()
    (palette.pigments.0, palette.pigments.1) = (pigment(pigment_ultramarine, grain: 4, density: 2_350), pigment(pigment_yellow_ochre, grain: 4, density: 3_000))
    (palette.count, palette.binder, palette.roughness) = (2, 1.4, 0.9)
    var step = imaging_paint_step()
    (step.kind, step.seconds) = (.wash, .infinity)
    (step.wash.strength, step.wash.water, step.wash.unevenness, step.wash.pooling, step.wash.ending, step.wash.bare) = (1, 1.5e-4, 0.5, 0.03, 0.25, 0.05)
    var water = imaging_paint_water()
    (water.viscosity, water.drying, water.rim, water.rim_width, water.spreading, water.straying) = (1e-3, 600, 0.5, 2e-4, 1e-3, 0.5)
    var tooth = paper_tooth()
    (tooth.height, tooth.size, tooth.detail, tooth.roughness) = (6e-5, SIMD2(1.6e-3, 1.6e-3), 5, 0.6)
    let sheet = imaging_paint_sheet(color: .init(x: 0.9, y: 0.9, z: 0.85), pixel: 1e-4, tooth: tooth, grain: 0, sizing: 1)
    return Painting(painting: ImagePainting(palette: palette, sheet: sheet, water: water, steps: [step]))
}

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
