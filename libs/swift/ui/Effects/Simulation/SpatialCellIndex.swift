internal import Algorithms
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct SpatialCellIndex: Sendable {
    public let offsets: any MTLBuffer
    public let indices: any MTLBuffer
    public let size: SIMD2<UInt32>
    public let count: Int

    private static let kernels = (count: "neighbor_grid_count", reduce: "prefix_reduce", scan: "prefix_scan", scatter: "neighbor_grid_scatter")
    internal static let pipelines: [EffectLibrary.Pipeline] = [kernels.count, kernels.reduce, kernels.scan, kernels.scatter].map { .compute($0) }

    public static func encode(points: any MTLBuffer, count: Int, cellSize: Float, size: SIMD2<UInt32>, into graph: inout PassGraph, session: ComputeEffectSession? = nil) throws(RenderingError) -> Self
    {
        let maximum = min(graph.commandQueue.device.maxBufferLength / MemoryLayout<UInt32>.stride, Int(UInt32.max))
        let product = UInt64(size.x) * UInt64(size.y)
        try RenderingError.require(points.device === graph.commandQueue.device, .sameDevice)
        try RenderingError.require(product < UInt64(maximum), .capacity(Int(clamping: product), limit: maximum))
        try RenderingError.require(cellSize.isFinite && cellSize > 0 && product > 0 && count > 0 && count <= min(maximum, points.length / MemoryLayout<SIMD2<Float>>.stride), .parameters)
        let session = session ?? ComputeEffectSession(device: points.device)
        let (levels, slots, indices) = try session.resources(of: Self.self, for: (product, count), in: graph) { allocator throws(RenderingError) in
            let reduce = try EffectLibrary.computePipeline(kernels.reduce, device: points.device)
            let scan = try EffectLibrary.computePipeline(kernels.scan, device: points.device)
            let blockLanes = min(reduce.threadExecutionWidth, scan.threadExecutionWidth)
            let blockLength = SIMD4<UInt32>.scalarCount * blockLanes
            func blockCount(covering entries: Int) -> Int { (entries - 1) / blockLength + 1 }
            let group = MTLSize(width: blockLanes, height: 1, depth: 1)
            let levels = try sequence(first: Int(product) + 1) { entries in entries > blockLength ? blockCount(covering: entries) : nil }.map { entries throws(RenderingError) in
                let blocks = blockCount(covering: entries)
                let grid = Pass.Grid.threadgroups(MTLSize(width: blocks, height: 1, depth: 1), threadsPerThreadgroup: group)
                return (grid: grid, entries: entries, sums: try allocator.buffer(of: UInt32.self, count: blocks * blockLength, label: "Cells.Offsets"))
            }
            return (levels, try allocator.buffer(of: SIMD2<UInt32>.self, count: count, label: "Cells.Slots"), try allocator.buffer(of: UInt32.self, count: count, label: "Cells.Indices"))
        }
        let offsets = levels[0].sums
        let pointGrid = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        let clear = levels.enumerated().compactMap { index, level in
            let start = index == 0 ? 0 : level.entries * MemoryLayout<UInt32>.stride
            return start < level.sums.length ? Pass.fill(level.sums, range: start..<level.sums.length, value: 0) : nil
        }
        let cells = NeighborGrid(
            lower: .init(x: 0, y: 0, z: 0), reach: cellSize, cells: (size.x, size.y, 1), stride: UInt32(SIMD2<Float>.scalarCount))
        func pass(_ kernel: String, buffers: [Pass.Argument], grid: Pass.Grid) -> Pass {
            let origin = [Pass.Binding.buffer(Int(grid_origin_slot)): Pass.Argument.value(SIMD3<UInt32>.zero)]
            return Pass(kernel, bindings: Pass.bindings(buffers: buffers).merging(origin) { bound, _ in bound }, library: .bundle(EffectLibrary.bundle), grid: grid)
        }
        let tally = pass(kernels.count, buffers: [.buffer(points), .buffer(offsets), .buffer(slots), .value(cells)], grid: pointGrid)
        let reductions = levels.adjacentPairs().map { lower, upper in pass(kernels.reduce, buffers: [.buffer(lower.sums), .buffer(upper.sums)], grid: lower.grid) }
        let carries = levels.dropFirst().map { level in Pass.Argument.buffer(level.sums) } + [.value(UInt32.zero)]
        let scans = zip(levels, carries).reversed().map { level, carry in pass(kernels.scan, buffers: [.buffer(level.sums), carry], grid: level.grid) }
        let scatter = pass(kernels.scatter, buffers: [.buffer(offsets), .buffer(slots), .buffer(indices)], grid: pointGrid)
        try EffectLibrary.encode(clear + [tally] + reductions + scans + [scatter], into: &graph)
        return Self(offsets: offsets, indices: indices, size: size, count: count)
    }
}
