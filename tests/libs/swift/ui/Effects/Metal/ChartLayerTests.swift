internal import CoreGraphics
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ChartLayerTests {
    private static let unit = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

    private func drawn(_ colors: ColorScale, on frame: ChartFrame = unit) async throws -> Raster<SIMD4<Float>> {
        let device = try GPU.current.device
        let place = try ChartColumn([Float](repeating: 0.5, count: 4), on: device)
        return try await device.drawn(.rgba32, 64, 64) { output, graph throws(RenderingError) in
            let cells = MarkLayer(ChartRows(across: place, up: place), shapes: [], cells: ChartCells(colors: colors))
            try frame.encode([cells], into: output, size: CGSize(width: output.width, height: output.height), in: .idle, session: ComputeEffectSession(device: device), graph: &graph)
        }
    }

    @Test(arguments: [-.infinity...0, 0...(.infinity), -.greatestFiniteMagnitude...(.greatestFiniteMagnitude)] as [ClosedRange<Float>]) func aSpanWithoutMeaningIsRefused(
        _ span: ClosedRange<Float>
    ) async {
        let axis = ChartAxis(from: Double(span.lowerBound), to: Double(span.upperBound))
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(ColorScale(0...1, colors: [.one]), on: ChartFrame(across: axis, up: Self.unit.up)) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(ColorScale(span, colors: [.one])) }
    }

    @Test(arguments: [([], false), ([.one], true)] as [([SIMD4<Float>], Bool)]) func aRampWithoutColorsDrawsNothing(colors: [SIMD4<Float>], isShown: Bool) async throws {
        let picture = try await drawn(ColorScale(0...1, colors: colors))
        #expect(picture.values.contains { pixel in pixel != .zero } == isShown)
    }

    @Test func aColumnKeepsItsRowsWhileItsSignalRunsOn() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let signal = try ChartSignal<Float>(keeping: 2, on: device)
        let columns = try [[1, 2], [3, 4], [5, 6]].map { (values: [Float]) in try signal.append(values) }
        let first: [Double?] = [try await columns[0].number(at: 0, on: renderer), try await columns[0].number(at: 1, on: renderer)]
        let last: [Double?] = [try await columns[2].number(at: 0, on: renderer), try await columns[2].number(at: 1, on: renderer)]
        #expect(columns.map(\.firstRow) == [0, 2, 4])
        #expect(first == [1, 2])
        #expect(last == [5, 6])
    }

    @Test func aLineLeavesTheGapOfAMissingValueClearAndUnpicked() async throws {
        let (device, size) = (try GPU.current.device, CGSize(width: 64, height: 64))
        let across = try ChartColumn([0, 0.25, 0.5, 0.75, 1] as [Float], on: device)
        let up = try ChartColumn([0.5, 0.5, .nan, 0.5, 0.5] as [Float], on: device)
        let layer = SeriesLayer([SeriesLayer.Line(up, across: across, width: 6, color: .white)])
        let picture = try await device.drawn(.rgba32, 64, 64) { output, graph throws(RenderingError) in
            try Self.unit.encode([layer], into: output, size: size, in: .idle, session: ComputeEffectSession(device: device), graph: &graph)
        }
        let hits = [try await Self.unit.hit(at: CGPoint(x: 8, y: 32), of: [layer], size: size), try await Self.unit.hit(at: CGPoint(x: 32, y: 32), of: [layer], size: size)]
        #expect(picture[8, 32].w > 0.5 && picture[56, 32].w > 0.5)
        #expect(picture[32, 32] == .zero)
        #expect(hits.map { hit in hit != nil } == [true, false])
    }

    @Test func aBorrowedColumnSkipsTheRowsItsBitsLeaveOut() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let bytes: [UInt8] = ([1, 2, 3] as [Float]).flatMap { value -> [UInt8] in [0] + (0..<4).map { byte in UInt8(truncatingIfNeeded: value.bitPattern >> UInt32(8 * byte)) } }
        let (numbers, bits) = (try device.buffer(bytes), try device.buffer([0, 0, 0b101] as [UInt8]))
        let column = try ChartColumn(numbers, of: Float.self, count: 3, offset: 1, stride: 5, present: (buffer: bits, offset: 2))
        let read: [Double?] = [try await column.number(at: 0, on: renderer), try await column.number(at: 1, on: renderer), try await column.number(at: 2, on: renderer)]
        #expect(read == [1, nil, 3])
    }
}
