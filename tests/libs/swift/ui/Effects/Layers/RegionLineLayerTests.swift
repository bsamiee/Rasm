import CoreGraphics
import EffectsLayout
import QuartzCore
import SwiftUI
import Testing

@testable import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct RegionLineLayerTests {
    private static func drawing(_ look: effect_layer_line, frameRate: ClosedRange<Float>? = 30...60) -> RegionLineLayer.Drawing? {
        let bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
        let line = LayerStyle.stroke(RegionLine(look, thickness: 2, cyclesPerSecond: 1), color: .white)
        return RegionLineLayer.Drawing([line], in: bounds.size, around: bounds, context: .idle, frameRate: frameRate) { away in Path(bounds.insetBy(dx: -away, dy: -away)) }
    }

    @Test(arguments: [(-0.35, 0), (-0.15, 0.5), (-0.05, 0.926), (0.05, 0.5), (0.2, 0)]) func theStretchesOfABeamAddUpToItsLight(turn: Double, light: Double) {
        let clear = effect_layer_line.beam.stretches.filter { stretch in stretch.start <= turn && turn < stretch.start + stretch.length }.reduce(1) { clear, stretch in clear * (1 - stretch.opacity) }
        #expect(abs((1 - clear) - light) < 0.04)
    }

    @Test(
        arguments: [
            (.solid, true), (.rotating, true), (.sheen, true), (.dashed, true), (.beam, true), (.breathing, true), (.aurora, false), (.neon, false), (.brackets, false), (.ring, false)
        ] as [(effect_layer_line, Bool)]) func onlyALineWhoseWaveMovesAlongOneWayRunsWithoutTheApp(line: effect_layer_line, isLayered: Bool)
    { #expect((Self.drawing(line) != nil) == isLayered) }

    @Test func aLineThatHoldsStillMovesNothing() throws {
        let host = RegionLineLayer()
        host.show(try #require(Self.drawing(.rotating, frameRate: nil)))
        #expect(host.layer.motions == [])
        host.show(try #require(Self.drawing(.rotating)))
        #expect(host.layer.motions == ["transform.rotation.z"])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    fileprivate var motions: [String] { (animationKeys() ?? []) + ((sublayers ?? []) + [mask].compactMap(\.self)).flatMap(\.motions) }
}
