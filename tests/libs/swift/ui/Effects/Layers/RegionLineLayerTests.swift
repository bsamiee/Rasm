internal import Color
internal import CoreGraphics
internal import EffectsLayout
internal import QuartzCore
internal import SwiftUI
internal import Testing
internal import simd

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private struct LeadingBar: InsettableShape {
    let layoutDirectionBehavior: LayoutDirectionBehavior
    var margin: CGFloat = 0

    func path(in region: CGRect) -> Path { Path(CGRect(x: region.minX, y: region.minY, width: 20, height: region.height).insetBy(dx: margin, dy: margin)) }

    func inset(by amount: CGFloat) -> Self { Self(layoutDirectionBehavior: layoutDirectionBehavior, margin: margin + amount) }
}

extension CALayer { fileprivate var cone: [CGColor]? { (self as? CAGradientLayer)?.colors as? [CGColor] ?? (sublayers ?? []).lazy.compactMap(\.cone).first } }

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct RegionLineLayerTests {
    private static func drawing(_ look: effect_layer_line, colors: ColorGradient? = nil) -> RegionLineLayer.Drawing? {
        let bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
        let line = LayerStyle.stroke(RegionLine(look, thickness: 2, colors: colors, cyclesPerSecond: 1), color: .white)
        return RegionLineLayer.Drawing([line], in: bounds.size, along: Rectangle(), over: bounds, context: .idle, frameRate: 30...60)
    }

    @Test(arguments: [(-0.35, 0), (-0.15, 0.5), (-0.05, 0.926), (0.05, 0.5), (0.2, 0)]) func theStretchesOfABeamAddUpToItsLight(turn: Double, light: Double) {
        let clear = effect_layer_line.beam.stretches(bands: 32).filter { stretch in stretch.start <= turn && turn < stretch.start + stretch.length }.reduce(1) { clear, stretch in
            clear * (1 - stretch.opacity)
        }
        #expect(abs((1 - clear) - light) < 0.04)
    }

    @Test func aTurningBorderHasTheColorsOfItsShader() throws {
        let (edge, middle) = (SIMD3(1.0, 0, 0), SIMD3(0, 0, 1.0))
        let host = RegionLineLayer()
        host.show(Self.drawing(.rotating, colors: ColorGradient(colors: [edge, middle].map { color in PerceptualColor(gamut: .displayP3, linear: color) }, interpolation: .linear)))
        let tones = try #require(host.layer.cone).map { color in PerceptualColor(cgColor: color)?.linear(.displayP3) ?? .zero }
        #expect(tones.count > 2)
        #expect(simd_distance(tones[0], edge) < 1e-5)
        #expect(simd_distance(tones[tones.count / 2], middle) < 1e-5)
        #expect(simd_distance(tones[tones.count - 1], edge) < 1e-5)
    }

    @Test(arguments: [(.rotating, true), (.aurora, false)] as [(effect_layer_line, Bool)]) func aLineWithNoiseIsNoLayer(line: effect_layer_line, isLayered: Bool) {
        #expect((Self.drawing(line) != nil) == isLayered)
    }

    @Test(arguments: [(64, true), (0, false), (.max, false)] as [(Int, Bool)]) func aLineThatAsksForMoreSamplesThanACycleHoldsIsNoLayer(samples: Int, isLayered: Bool) {
        let line = LayerStyle.stroke(RegionLine(.rotating, thickness: 2, cyclesPerSecond: 1, samplesPerCycle: samples), color: .white)
        let bounds = CGRect(x: 0, y: 0, width: 80, height: 48)
        #expect((RegionLineLayer.Drawing([line], in: bounds.size, along: Rectangle(), over: bounds, context: .idle) != nil) == isLayered)
    }

    @Test(arguments: [(LayoutDirectionBehavior.mirrors, 120...140), (.fixed, 40...60)] as [(LayoutDirectionBehavior, ClosedRange<CGFloat>)]) func aLineTurnsAroundWithTheOutlineItFollows(
        behavior: LayoutDirectionBehavior, span: ClosedRange<CGFloat>
    ) throws {
        let line = LayerStyle.stroke(RegionLine(.rotating, thickness: 2, side: 0, cyclesPerSecond: 1), color: .white)
        let region = CGRect(x: 40, y: 0, width: 100, height: 48)
        let host = RegionLineLayer()
        host.show(RegionLineLayer.Drawing([line], in: CGSize(width: 180, height: 48), along: LeadingBar(layoutDirectionBehavior: behavior), over: region, context: EffectContext(isRTL: true)))
        let stroke = try #require(host.layer.sublayers?.first?.mask?.sublayers?.last as? CAShapeLayer)
        let frame: CGRect = try #require(stroke.path).boundingBoxOfPath
        #expect(frame.minX == span.lowerBound)
        #expect(frame.maxX == span.upperBound)
    }

    @Test func anOutlineKeepsItsCornerAndCurveAtEveryScale() {
        let edges = [1, 0x1p-80, 0x1p80].map { (side: Double) -> [effect_layer_side] in
            let contour = Path { path in
                path.move(to: .zero)
                path.addQuadCurve(to: CGPoint(x: side, y: side), control: CGPoint(x: side, y: 0))
                path.closeSubpath()
            }
            return PathOutline(contour, drawnIn: CGSize(width: side, height: side)).edge(in: EffectFrame(size: CGSize(width: 64, height: 64))).sides
        }
        #expect(edges[0].contains { side in side.bulge != 0 })
        #expect(edges[0].first?.corner == edges[0].last?.corner)
        let counts: [Int] = edges.map(\.count)
        #expect(counts.allSatisfy { count in count == counts[0] })
        edges.forEach { sides in
            let moved: [Float] = zip(sides, edges[0]).map { side, reference in simd_distance(side.corner, reference.corner) }
            let bent: [Float] = zip(sides, edges[0]).map { side, reference in abs(side.bulge - reference.bulge) }
            #expect(moved.allSatisfy { distance in distance < 1e-3 })
            #expect(bent.allSatisfy { change in change < 1e-5 })
        }
    }
}
