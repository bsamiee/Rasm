@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct SpatialCellIndex: Sendable {
    public let offsets: any MTLBuffer
    public let indices: any MTLBuffer
    public let size: SIMD2<UInt32>
    public let count: Int

    // --- [ENCODING]

    public static func encode(points: any MTLBuffer, count: Int, cellSize: Float, size: SIMD2<UInt32>, into graph: inout PassGraph) throws(RenderingError) -> Self {
        let maximum = min(graph.commandQueue.device.maxBufferLength / MemoryLayout<UInt32>.stride, Int(UInt32.max))
        let product = UInt64(size.x) * UInt64(size.y)
        try RenderingError.require(points.device === graph.commandQueue.device, .sameDevice)
        try RenderingError.require(product < UInt64(maximum), .capacity(Int(clamping: product), limit: maximum))
        try RenderingError.require(cellSize.isFinite && cellSize > 0 && product > 0 && count > 0 && count <= min(maximum, points.length / MemoryLayout<SIMD2<Float>>.stride), .parameters)
        let cells = Int(product)
        let allocator = ComputeEffectSession(device: points.device)
        let counts = try (0..<2).map { index throws(RenderingError) in
            try allocator.makeBuffer(length: cells * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.Counts.\(index)")
        }
        let ranks = try allocator.makeBuffer(length: count * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.LocalRanks")
        let offsets = try allocator.makeBuffer(length: (cells + 1) * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.Offsets")
        let indices = try allocator.makeBuffer(length: count * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.Indices")
        let cellGrid = Pass.Grid.threads(MTLSize(width: cells, height: 1, depth: 1))
        let pointGrid = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let clear = EffectLibrary.pass("cell_sort_clear", buffers: [.buffer(counts[0])], grid: cellGrid)
        let tally = EffectLibrary.pass("cell_sort_count", buffers: [.buffer(points), .buffer(counts[0]), .buffer(ranks), .value(cellSize), .value(size)], grid: pointGrid)
        let spans = sequence(first: 1) { 2 * $0 }.prefix(while: { $0 < cells })
        let scans = spans.enumerated().map { index, span in
            EffectLibrary.pass("cell_sort_scan", buffers: [.buffer(counts[index % 2]), .buffer(counts[(index + 1) % 2]), .value(UInt32(span))], grid: cellGrid)
        }
        let inclusive = counts[scans.count % 2]
        let prefix = EffectLibrary.pass("cell_sort_offsets", buffers: [.buffer(inclusive), .buffer(offsets)], grid: .threads(MTLSize(width: cells + 1, height: 1, depth: 1)))
        let scatter = EffectLibrary.pass(
            "cell_sort_scatter", buffers: [.buffer(points), .buffer(offsets), .buffer(ranks), .buffer(indices), .value(cellSize), .value(size)], grid: pointGrid)
        try EffectLibrary.encode([clear, tally] + scans + [prefix, scatter], into: &graph)
        return Self(offsets: offsets, indices: indices, size: size, count: count)
    }
}
