internal import CustomDump
internal import EffectsLayout
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private let shape = Raster<Bool>(width: 41, height: 27) { x, y in
    let (body, notch, hole) = (6..<29 ~= x && 4..<22 ~= y, 21..<29 ~= x && 14..<22 ~= y, 12..<16 ~= x && 9..<13 ~= y)
    return body && !notch && !hole
}

private func styled(_ styles: [LayerStyle]) async throws -> Raster<SIMD4<Float>> {
    let source = try GPU.current.device.texture(.rgba32, shape.width, shape.height) { x, y in shape[x, y] ? SIMD4<Float>(0, 0, 1, 1) : .zero }
    return try await LayerBody(outline: .content, surface: nil, styles: styles).drawn(over: source, as: .rgba32, context: EffectContext(destination: .extendedLinearSRGB))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct LayerStyleTests {
    @Test(arguments: [(-1, -3...0), (0, -1.5...1.5), (1, 0...3)] as [(Float, ClosedRange<Float>)]) func aStrokeCoversItsWidthFromTheOutline(
        _ side: Float, _ band: ClosedRange<Float>
    ) async throws {
        var line = RegionLine(thickness: 3)
        line.line.side = side
        let drawn = try await styled([.stroke(line, color: .light(SIMD4(1, 0, 0, 1)))])
        let expected = shape.signedDistances.map { distance in
            let edge = distance < 0 ? distance + 0.5 : distance - 0.5
            let covered = max(0, min(edge + 0.5, band.upperBound) - max(edge - 0.5, band.lowerBound))
            let blue: Float = distance < 0 ? 1 - covered : 0
            return SIMD4(covered, 0, blue, covered + blue)
        }
        expectNoDifference(drawn.snapped(to: expected, within: 0.002), expected)
    }
}
