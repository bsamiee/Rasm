internal import AsyncAlgorithms
internal import ChartsLayout
internal import CoreGraphics
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import Vector
internal import VectorLayout

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ChartLayerTests {
    private let renderer: Renderer
    private var device: any MTLDevice { renderer.device }

    init() throws { renderer = try Renderer.shared(for: GPU.current.device) }

    private static let unit = ChartFrame(across: ChartAxis(from: 0, to: 1), up: ChartAxis(from: 0, to: 1))

    private let side = 64

    private func hit(_ layer: some ChartLayer, on frame: ChartFrame = unit, at point: CGPoint = CGPoint(x: 32, y: 32)) async throws -> ChartHit? {
        try await frame.hit(at: point, of: [layer], size: CGSize(width: side, height: side), on: renderer)
    }

    private func drawn(_ layer: some ChartLayer, on frame: ChartFrame = unit) async throws -> Raster<SIMD4<Float>> {
        try await renderer.offscreen.drawn(.rgba32, side, side) { output, graph throws(RenderingError) in
            try frame.encode([layer], into: output, size: CGSize(width: output.width, height: output.height), in: .idle, session: ComputeEffectSession(device: device), graph: &graph)
        }
    }

    private func cells(_ colors: ColorScale) -> MarkLayer { MarkLayer(ChartRows(across: .number(0.5), up: .number(0.5), count: 4), shapes: [], cells: ChartCells(colors: colors)) }

    private func numbers(in column: ChartColumn) async throws -> [Double?] {
        let count = try #require(column.count)
        return try await Array((0..<count).async.map { row in try await column.number(at: row, on: renderer) })
    }

    @Test(arguments: [-.infinity...0, 0...(.infinity), -.greatestFiniteMagnitude...(.greatestFiniteMagnitude)] as [ClosedRange<Float>]) func aSpanWithoutMeaningIsRefused(
        _ span: ClosedRange<Float>
    ) async {
        let axis = ChartAxis(from: Double(span.lowerBound), to: Double(span.upperBound))
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(cells(ColorScale(0...1, colors: [.one])), on: ChartFrame(across: axis, up: Self.unit.up)) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(cells(ColorScale(span, colors: [.one]))) }
    }

    @Test(arguments: [([], false), ([.one], true)] as [([SIMD4<Float>], Bool)]) func aRampWithoutColorsDrawsNothing(colors: [SIMD4<Float>], isShown: Bool) async throws {
        let picture = try await drawn(cells(ColorScale(0...1, colors: colors)))
        #expect(picture.values.allSatisfy { pixel in pixel.w.isFinite })
        #expect(picture.values.contains { pixel in pixel.w > 0.5 } == isShown)
        #expect(picture[0, 0] == .zero)
    }

    @Test func aColumnKeepsItsRowsWhileItsSignalRunsOn() async throws {
        let signal = try ChartSignal<Int32>(keeping: 2, on: device)
        let columns = try [[Int32(1), 2], [3, 4], [5, 6]].map { batch in try signal.append(batch) }
        #expect(columns.map(\.firstRow) == [0, 2, 4])
        #expect(try await numbers(in: columns[0]) == [1, 2])
        #expect(try await numbers(in: columns[2]) == [5, 6])
    }

    @Test func anEscapedReaderKeepsItsSamplesWhenALongerBatchReplacesTheWindow() async throws {
        let signal = try ChartSignal<Int32>(keeping: 2, on: device)
        let first = try await signal.append([1, 2]).reader(using: renderer.offscreen)
        try signal.append([3, 4])
        let latest = try signal.append([5, 6, 7])
        let last = try await latest.reader(using: renderer.offscreen)
        #expect(latest.firstRow == 5)
        #expect([first(0, 0), first(1, 0), last(0, 0), last(1, 0)] == [1, 2, 6, 7])
    }

    @Test func aSignalBecomesContinuousAsSoonAsTheGapLeavesItsWindow() throws {
        let signal = try ChartSignal<Float>(keeping: 512, on: device)
        let columns = try [0...511, 512...767, 768...768, 769...1024].map { rows in try signal.append(rows.map { row in row == 256 ? Float.nan : Float(row) }) }
        let projections = try columns.map { column in try #require(column.projection(over: 512, from: 0)) }
        #expect(columns.map(\.firstRow) == [0, 256, 257, 513])
        #expect(projections.map(\.isContinuous) == [false, false, true, true])
        #expect(projections.map(\.range) == [0...511, 257...767, 257...768, 513...1024])
    }

    @Test func aPictureRingCommitsOnlySubmittedColumnsAndWrapsInReadingOrder() async throws {
        let signal = try ChartSignal<Int32>(keeping: 2, on: device)
        let ring = try PictureRing(columns: 2, rows: 2, on: device)
        let first = try ring.appending(signal.append([1, 2]))
        let second = try first.next.appending(signal.append([3, 4]))
        let dropped = try second.next.appending(signal.append([5, 6]))
        let third = try second.next.appending(signal.append([7, 8]))
        #expect(dropped.next.revision == 3)
        #expect(second.next.head == 0)
        #expect(second.next.revision == 2)
        #expect(third.next.columns == 1..<3)
        let before = try device.output(.r32, 2, 2)
        let after = try device.output(.r32, 2, 2)
        _ = try await renderer.run([first.pass, second.pass, .copy(from: ring.texture, to: before), third.pass, .copy(from: ring.texture, to: after)])
        #expect(try before.raster(.r32).values == [1, 3, 2, 4])
        #expect(try after.raster(.r32).values == [7, 3, 8, 4])
    }

    @Test(arguments: [6, (1 << 32) + 6], [false, true]) func aPictureWrapsAtTheStorageWidthForBothDrawingAndPicking(start: Int, falls: Bool) async throws {
        let values = Raster<Float>(width: 4, height: 2, values: [1, 2, 3, 4, 5, 6, 7, 8])
        let compact = try device.texture(.r32, values)
        let width = 2 * values.width
        let wide = try device.texture(.r32, width, values.height) { x, y in
            let column = (x + 2) % width
            return column < values.width ? values[column, y] : 100
        }
        func layer(_ texture: any MTLTexture, columns: Range<Int>? = nil) -> PictureLayer {
            let picture = ChartPicture(texture, across: 0...1, up: 0...1, rows: falls ? .falling : .rising, columns: columns)
            return PictureLayer(picture, colors: ColorScale(0...8, colors: [SIMD4(0, 0, 0, 1), .one]))
        }
        let wrapped = layer(wide, columns: start..<(start + values.width))
        let shown = try await drawn(wrapped)
        try await shown.expect(matches: drawn(layer(compact)), within: 1e-5)
        let hit = try await self.hit(wrapped, at: CGPoint(x: 40, y: 16))
        #expect(hit?.value == (falls ? 3 : 7))
    }

    @Test(arguments: [-1..<3, 4..<4, 0..<9]) func aPictureRejectsInvalidColumnWindows(columns: Range<Int>) async throws {
        let texture = try device.texture(.r32, 8, 2) { _, _ in Float(1) }
        let layer = PictureLayer(ChartPicture(texture, across: 0...1, up: 0...1, columns: columns), colors: ColorScale(0...1, colors: [.one]))
        await #expect(throws: RenderingError.unmet(.parameters)) { try await drawn(layer) }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await hit(layer) }
    }

    @Test func aPeriodicMiddleSampleThatOverflowsInPixelsBreaksTheStroke() async throws {
        let across = try ChartColumn([0, 1, 2] as [Float], on: device)
        let up = try ChartColumn([0, 0x1p125, 0x1p126] as [Float], on: device)
        let layer = SeriesLayer([SeriesLayer.Line(up, across: across, width: 2, color: .white)])
        var axis = Self.unit.up
        axis.scale.period = 0x1p126
        let frame = ChartFrame(across: ChartAxis(from: 0, to: 2), up: axis)
        let size = CGSize(width: 16, height: 16)
        let picture: Raster<SIMD4<Float>> = try await renderer.offscreen.drawn(.rgba32, 16, 16) { output, graph throws(RenderingError) in
            try frame.encode([layer], into: output, size: size, in: .idle, session: ComputeEffectSession(device: device), graph: &graph)
        }
        #expect((0..<16).allSatisfy { picture[8, $0].w == 0 })
        let hit = try await frame.hit(at: CGPoint(x: 8, y: 15), of: [layer], size: size, reach: 1, on: renderer)
        #expect(hit == nil)
    }

    @Test(arguments: [-1, 65, Int(UInt32.max) + 1]) func invalidStationCountsRetainTheSuppliedNumber(stations: Int) throws {
        let texture = try device.texture(.r32, 2, 2) { _, _ in Float(1) }
        let field = FlowField(ChartPicture(texture, across: 0...1, up: 0...1))
        let layer = TrailLayer(field, time: 0, stations: stations, colors: ColorScale(0...1, colors: [.one]))
        let refusals = layer.refusals(in: EffectFrame(covering: texture))
        #expect(refusals.compactMap(\.value) == [Double(stations)])
    }

    @Test func neighboringDoublesReachSeparatePixelsAtTheEndOfAnExponent() async throws {
        let values: [Double] = [1 - 0x1p-52, 1 - 0x1p-53, 1]
        let across = try ChartColumn(values, on: device)
        let up = try ChartColumn([0.25, 0.5, 0.75] as [Float], on: device)
        let layer = MarkLayer(ChartRows(across: across, up: up, color: .color(.white)), shapes: [chart_shape.disk])
        let frame = ChartFrame(across: ChartAxis(from: values[0], to: 1), up: Self.unit.up)
        let picture = try await drawn(layer, on: frame)
        #expect([picture[0, 48], picture[32, 32], picture[63, 16]].allSatisfy { pixel in pixel.w > 0.9 })
        #expect([picture[0, 32], picture[32, 16], picture[63, 32]].allSatisfy { pixel in pixel == .zero })
    }

    @Test(arguments: [Float.nan, .infinity, -.infinity]) func aCollapsedAxisDoesNotTurnAMissingCoordinateIntoACenterPoint(absent: Float) async throws {
        let across = try ChartColumn([5, absent, 5], on: device)
        let layer = MarkLayer(ChartRows(across: across, up: .number(0.5)), shapes: [], cells: ChartCells(size: 64, colors: ColorScale(0...3, colors: [.one])))
        let frame = ChartFrame(across: ChartAxis(from: 5, to: 5), up: Self.unit.up)
        let hit = try await self.hit(layer, on: frame)
        #expect(hit?.rows == 2)
        #expect(hit?.value == 2)
    }

    @Test func aLineLeavesTheGapOfAMissingValueClearAndUnpicked() async throws {
        let across = try ChartColumn([0, 0.25, 0.5, 0.75, 1] as [Float], on: device)
        let up = try ChartColumn([0.5, 0.5, .nan, 0.5, 0.5] as [Float], on: device)
        let layer = SeriesLayer([SeriesLayer.Line(up, across: across, width: 6, color: .white)])
        let picture = try await drawn(layer)
        let hit = try await self.hit(layer, at: CGPoint(x: 12, y: 32))
        let missing = try await self.hit(layer)
        #expect(picture[8, 32].w > 0.5)
        #expect(picture[56, 32].w > 0.5)
        #expect(picture[32, 32] == .zero)
        #expect(hit == ChartHit(row: 1, across: 0.25...0.25, up: 0.5...0.5, value: 0.5))
        #expect(missing == nil)
    }

    @Test(arguments: [0.0, 0x1p-20]) func aGapInsideOneBucketSeparatesBothStrokesAndHits(offset: Double) async throws {
        let across = try ChartColumn([0.5, 0.5, 0.5, 0.5 + offset, 0.5 + offset], on: device)
        let up = try ChartColumn([0.125, 0.25, .nan, 0.75, 0.875] as [Float], on: device)
        let layer = SeriesLayer([SeriesLayer.Line(up, across: across, width: 4, color: .white)])
        let picture = try await drawn(layer)
        #expect(picture[32, 12].w > 0.5)
        #expect(picture[32, 52].w > 0.5)
        #expect((22...41).allSatisfy { y in picture[32, y] == .zero })
        let gap = try await hit(layer)
        #expect(gap == nil)
    }

    @Test func intersectingColumnsReportOriginalRowsAndIndependentOrdinates() async throws {
        let across = try ChartColumn(device.buffer([10, 20, 30, 40] as [Float]), of: Float.self, count: 4, firstRow: 4)
        let up = try ChartColumn(device.buffer([0.25, 0.5, 0.75, 1] as [Float]), of: Float.self, count: 4, firstRow: 6)
        let lines = SeriesLayer([SeriesLayer.Line(up, across: across), SeriesLayer.Line(up)])
        let end = ChartHit(item: 1, row: 9, across: 9...9, up: 1...1, value: 1)
        #expect(try await lines.samples(at: 30, on: renderer) == [ChartHit(row: 6, across: 30...30, up: 0.25...0.25, value: 0.25), end])
        #expect(try await lines.samples(at: 40, on: renderer) == [ChartHit(row: 7, across: 40...40, up: 0.5...0.5, value: 0.5), end])
    }

    @Test(arguments: [shading_value_transfer.linear, .logarithmic], [(8.0, nil, true), (8, 0b110, false), (8.5, nil, false)] as [(Double, UInt8?, Bool)]) func aCollapsedWaveformUsesOnlyTheSelectedRow(
        transfer: shading_value_transfer, selection: (row: Double, mask: UInt8?, visible: Bool)
    ) async throws {
        let values = try device.buffer([2, 200, 100] as [Float])
        let bits = try selection.mask.map { (buffer: try device.buffer([$0]), offset: 0) }
        let samples = try ChartColumn(values, of: Float.self, count: 3, first: 2, capacity: 3, present: bits, firstRow: 7)
        let layer = WaveformLayer(samples, bar: 8, gap: 0, played: .white, remaining: .white, contrast: 1)
        let frame = ChartFrame(across: ChartAxis(from: selection.row, to: selection.row, transfer: transfer), up: ChartAxis(from: -4, to: 4))
        let picture = try await drawn(layer, on: frame)
        let hit = try await self.hit(layer, on: frame, at: CGPoint(x: 32, y: 20))
        let covered = selection.visible ? [picture[32, 20], picture[32, 44]] : []
        let clear = selection.visible ? [picture[32, 8], picture[32, 56], picture[24, 32]] : picture.values
        #expect(covered.allSatisfy { $0.w > 0.5 })
        #expect(clear.allSatisfy { $0 == .zero })
        #expect(hit == (selection.visible ? ChartHit(row: 8, across: 8...8, up: 2...2, value: 2) : nil))
    }

    @Test func aWrappedColumnSharesOnePrivateSourceWithItsPresenceBits() async throws {
        let bytes: [UInt8] = [99, 42, 3, 4, 5, 6, 7, 8, 0b10000001, 0b10, 10, 11, 12]
        let storage = try device.buffer(of: UInt8.self, count: bytes.count, options: .storageModePrivate)
        _ = try await renderer.run([.copy(from: device.buffer(bytes), to: storage, size: bytes.count)])
        let column = try ChartColumn(storage, of: UInt8.self, count: 6, offset: 1, first: 7, capacity: 12, present: (buffer: storage, offset: 8))
        let read = try await column.reader(using: renderer.offscreenRing())
        #expect((0..<6).map { read($0, 0) } == [129, nil, 10, nil, nil, 42])
    }

    @Test func separateCopiedBuffersCompareByTheirVisibleBytes() throws {
        let left = try ChartColumn([1, 2, 3] as [Int32], on: device)
        let right = try ChartColumn([0, 2, 3] as [Int32], on: device)
        #expect(left != right)
        #expect(left.sliced(to: 1..<3) == right.sliced(to: 1..<3))
    }

    @Test(arguments: [false, true]) func aBorrowedColumnSkipsTheRowsItsBitsLeaveOut(isPrivate: Bool) async throws {
        let values: [Float] = [1, 2, 3]
        let bytes: [UInt8] = values.flatMap { value in
            let raw = RawSpan(bytesOf: value)
            return [0] + raw.byteOffsets.map { raw[$0] }
        }
        let mask: [UInt8] = [0, 0, 0b101]
        let options: MTLResourceOptions = isPrivate ? .storageModePrivate : .storageModeShared
        let samples = try device.buffer(of: UInt8.self, count: bytes.count, options: options)
        let bits = try device.buffer(of: UInt8.self, count: mask.count, options: options)
        _ = try await renderer.run([.copy(from: device.buffer(bytes), to: samples, size: bytes.count), .copy(from: device.buffer(mask), to: bits, size: mask.count)])
        let column = try ChartColumn(samples, of: Float.self, count: values.count, offset: 1, stride: MemoryLayout<Float>.stride + 1, present: (buffer: bits, offset: mask.count - 1))
        #expect(try await numbers(in: column) == [1, nil, 3])
    }
}
