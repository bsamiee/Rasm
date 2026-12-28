internal import CoreGraphics
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct RippleTests {
    private static let size = (width: 128, height: 32)
    private static let wave = WarpEffect.Ripple.Wave(style: .init(highlight: 0), origin: CGPoint(x: size.width / 2, y: size.height / 2))

    @Test func aRippleMovesNothingAheadOfItsFront() async throws {
        let time = 0.1
        let positions = try await WarpEffect.Ripple(waves: [Self.wave]).sampledPositions(width: Self.size.width, height: Self.size.height, time: time)
        let origin = SIMD2(Float(Self.wave.origin.x), Float(Self.wave.origin.y))
        let front = Float(Self.wave.style.speed) * Float(time - Self.wave.startTime)
        #expect(try positions.farthest { simd_distance($0, origin) > front + 1 } < 0.5)
        #expect(try positions.farthest { simd_distance($0, origin) < front - 1 } > 1)
    }

    @Test(arguments: [true, false]) func aRippleDentsTheEdgeWhenItMovesTheOutline(_ movesOutline: Bool) async throws {
        let positions = try await WarpEffect.Ripple(waves: [Self.wave], movesOutline: movesOutline).sampledPositions(width: Self.size.width, height: Self.size.height, time: 0.15)
        #expect((0..<positions.width).contains { x in positions[x, 0] == .zero } == movesOutline)
    }
}
