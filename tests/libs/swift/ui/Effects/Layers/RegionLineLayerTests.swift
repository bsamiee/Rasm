import Color
import CoreGraphics
import EffectsLayout
import QuartzCore
import SwiftUI
import Testing
import simd

@testable import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct RegionLineLayerTests {
    private static func drawing(_ look: effect_layer_line, colors: ColorGradient? = nil) -> RegionLineLayer.Drawing? {
        let bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
        let line = LayerStyle.stroke(RegionLine(look, thickness: 2, colors: colors, cyclesPerSecond: 1), color: .white)
        return RegionLineLayer.Drawing([line], in: bounds.size, around: bounds, context: .idle, frameRate: 30...60) { away in Path(bounds.insetBy(dx: -away, dy: -away)) }
    }

    @Test(arguments: [(-0.35, 0), (-0.15, 0.5), (-0.05, 0.926), (0.05, 0.5), (0.2, 0)]) func theStretchesOfABeamAddUpToItsLight(turn: Double, light: Double) {
        let clear = effect_layer_line.beam.stretches.filter { stretch in stretch.start <= turn && turn < stretch.start + stretch.length }.reduce(1) { clear, stretch in clear * (1 - stretch.opacity) }
        #expect(abs((1 - clear) - light) < 0.04)
    }

    @Test func aTurningBorderHasTheColorsOfItsShader() throws {
        let (edge, middle) = (SIMD3(1.0, 0, 0), SIMD3(0, 0, 1.0))
        let host = RegionLineLayer()
        host.show(try #require(Self.drawing(.rotating, colors: ColorGradient(colors: [edge, middle].map { color in PerceptualColor(gamut: .displayP3, linear: color) }, interpolation: .linear))))
        let tones = try #require(host.layer.cone).map { color in PerceptualColor(cgColor: color)?.linear(.displayP3) ?? .zero }
        #expect(tones.count > 2)
        #expect(simd_distance(tones[0], edge) < 1e-5)
        #expect(simd_distance(tones[tones.count / 2], middle) < 1e-5)
        #expect(simd_distance(tones[tones.count - 1], edge) < 1e-5)
    }

    @Test(arguments: [(.rotating, true), (.aurora, false)] as [(effect_layer_line, Bool)]) func aLineWithNoiseIsNoLayer(line: effect_layer_line, isLayered: Bool) { #expect((Self.drawing(line) != nil) == isLayered) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    fileprivate var cone: [CGColor]? { (self as? CAGradientLayer)?.colors as? [CGColor] ?? (sublayers ?? []).lazy.compactMap(\.cone).first }
}
