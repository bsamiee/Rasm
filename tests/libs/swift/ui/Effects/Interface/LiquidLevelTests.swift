internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import SwiftUI
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct LiquidLevelTests {
    private static let funnel = Path { path in
        path.addLines([CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0.5, y: 1)])
        path.closeSubpath()
    }

    private static func record(of level: LiquidLevel, in size: CGSize, budget: EffectBudget = .full) -> effect_level {
        unsafe level.draw(in: EffectFrame(size: size, budget: budget)).record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: effect_level.self) }
    }

    @Test(arguments: [(LiquidLevel.Depth.flat, 2.0), (.round, 3.0)], [40.0, 2000.0]) func halfTheVolumeOfAFunnelLiesUnderItsSurface(shape: (depth: LiquidLevel.Depth, power: Double), side: Double) {
        let size = CGSize(width: side, height: 1.5 * side)
        let level = LiquidLevel(level: 0.5, vessel: .path(Self.funnel, drawnIn: CGSize(width: 1, height: 1)), depth: shape.depth)
        let surface = Self.record(of: level, in: size).surface
        let expected = 1 - pow(0.5, 1 / shape.power)
        #expect(abs(Double(surface.height) / size.height - expected) < 0.01)
    }

    @Test(arguments: [(0.25, 0.5), (0.5, 0.5.squareRoot()), (0.75, 2.0.squareRoot() - 0.5)]) func aLeaningBoxFillsFromItsCorner(share: Double, depth: Double) {
        let side = 200.0
        let level = LiquidLevel(level: share, vessel: .outline(.bounds), tilt: .degrees(45))
        let surface = Self.record(of: level, in: CGSize(width: side, height: side)).surface
        #expect(simd_distance(surface.down, SIMD2(repeating: Float(0.5.squareRoot()))) < 1e-5)
        #expect(abs(Double(surface.foot - surface.height) / side - depth) < 0.01)
    }

    @Test func aStillLevelKeepsItsLeanAndLosesItsWavesAndSway() {
        let level = LiquidLevel(level: 0.4, tilt: .degrees(20), sway: .degrees(9))
        let size = CGSize(width: 120, height: 160)
        let (moving, still) = (Self.record(of: level, in: size), Self.record(of: level, in: size, budget: .still))
        #expect(moving.amplitude > 0)
        expectNoDifference(still.amplitude, 0)
        #expect(simd_distance(still.surface.down, SIMD2(Float(sin(Double.pi / 9)), Float(cos(Double.pi / 9)))) < 1e-5)
        #expect(simd_distance(still.surface.down, moving.surface.down) > 0.1)
    }
}
