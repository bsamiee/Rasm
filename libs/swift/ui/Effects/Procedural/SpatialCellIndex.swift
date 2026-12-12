public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct SpatialCellIndex: Sendable {
    public let offsets: any MTLBuffer
    public let indices: any MTLBuffer
    public let size: SIMD2<UInt32>
    public let count: Int

    // --- [ENCODING]

    public static func encode(points: any MTLBuffer, count: Int, cellSize: Float, size: SIMD2<UInt32>, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> Self {
        let maximum = min(graph.commandQueue.device.maxBufferLength / MemoryLayout<UInt32>.stride, Int(UInt32.max))
        let product = UInt64(size.x) * UInt64(size.y)
        let valid =
            cellSize.isFinite && cellSize > 0 && product > 0 && product < UInt64(maximum) && count > 0 && count <= min(maximum, points.length / MemoryLayout<SIMD2<Float>>.stride)
            && points.device === graph.commandQueue.device
        try requireProcedural(valid, subject: "SpatialCellIndex", message: "Invalid cell dimensions or point buffer")
        let cells = Int(product)
        let allocator = ComputeEffectSession(device: points.device)
        let counts = try (0..<2).map { index throws(DomainError<MetalPipelineReason>) in
            try allocator.makeBuffer(length: cells * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.Counts.\(index)")
        }
        let ranks = try allocator.makeBuffer(length: count * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.LocalRanks")
        let offsets = try allocator.makeBuffer(length: (cells + 1) * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.Offsets")
        let indices = try allocator.makeBuffer(length: count * MemoryLayout<UInt32>.stride, options: .storageModePrivate, label: "Cells.Indices")
        let scale = try BufferBinding.address(graph.scratch.allocate(cellSize).gpuAddress)
        let grid = try BufferBinding.address(graph.scratch.allocate(size).gpuAddress)
        let cellGrid = MTLSize(width: cells, height: 1, depth: 1)
        let pointGrid = MTLSize(width: count, height: 1, depth: 1)
        let clear = ProceduralDispatch("cell_sort_clear", textures: [], buffers: [.buffer(counts[0])], reads: [], writes: [counts[0]], grid: cellGrid)
        let tally = ProceduralDispatch(
            "cell_sort_count", textures: [], buffers: [.buffer(points), .buffer(counts[0]), .buffer(ranks), scale, grid], reads: [points, counts[0]], writes: [counts[0], ranks], grid: pointGrid)
        let spans = sequence(first: 1) { 2 * $0 }.prefix(while: { $0 < cells })
        let scans = try spans.enumerated().map { index, span throws(DomainError<MetalPipelineReason>) in
            let distance = try graph.scratch.allocate(UInt32(span)).gpuAddress
            let previous = counts[index % 2]
            let next = counts[(index + 1) % 2]
            return ProceduralDispatch("cell_sort_scan", textures: [], buffers: [.buffer(previous), .buffer(next), .address(distance)], reads: [previous], writes: [next], grid: cellGrid)
        }
        let inclusive = counts[scans.count % 2]
        let prefix = ProceduralDispatch(
            "cell_sort_offsets", textures: [], buffers: [.buffer(inclusive), .buffer(offsets)], reads: [inclusive], writes: [offsets], grid: MTLSize(width: cells + 1, height: 1, depth: 1))
        let scatter = ProceduralDispatch(
            "cell_sort_scatter", textures: [], buffers: [.buffer(points), .buffer(offsets), .buffer(ranks), .buffer(indices), scale, grid], reads: [points, offsets, ranks], writes: [indices],
            grid: pointGrid)
        try ProceduralDispatch.encode([clear, tally] + scans + [prefix, scatter], into: &graph)
        return Self(offsets: offsets, indices: indices, size: size, count: count)
    }
}
