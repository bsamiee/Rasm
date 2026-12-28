internal import Fixtures
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct PixelSortTests {
    private static let size = (width: 24, height: 5)

    private static func light(_ x: Int, _ y: Int) -> Float { Float((7 * x + 11 * y) % size.width) / 32 }

    private static func sorted(row y: Int, within range: ClosedRange<Float>, runs length: Int) -> [Float] {
        let row = (0..<size.width).map { x in light(x, y) }
        let starts = row.indices.filter { x in x == 0 || x % length == 0 || range.contains(row[x]) != range.contains(row[x - 1]) } + [size.width]
        return zip(starts, starts.dropFirst()).flatMap { start, end in range.contains(row[start]) ? row[start..<end].sorted() : Array(row[start..<end]) }
    }

    @Test(arguments: [(0...2, 8), (0.2...0.6, 24)] as [(ClosedRange<Float>, Int)]) func everyRunOfALineStandsInOrderOfLight(_ range: ClosedRange<Float>, length: Int) async throws {
        let source = try GPU.current.device.texture(.rgba16, Self.size.width, Self.size.height) { x, y in SIMD4(Float16(Self.light(x, y)), Float16(Self.light(x, y)), Float16(Self.light(x, y)), 1) }
        let sort = PixelSort(low: range.lowerBound, high: range.upperBound, length: .points(Double(length)))
        let drawn = try await sort.drawn(over: source, as: .rgba16)
        let expected = Raster<SIMD4<Float16>>(width: Self.size.width, height: Self.size.height) { x, y in
            let level = Float16(Self.sorted(row: y, within: range, runs: length)[x])
            return SIMD4(level, level, level, 1)
        }
        try drawn.expect(matches: expected, within: 0.002)
    }
}
