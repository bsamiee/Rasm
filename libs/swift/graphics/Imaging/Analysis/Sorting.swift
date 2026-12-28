internal import Concurrency
internal import ImagingLayout
@unsafe @preconcurrency package import Metal
package import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ImageSorting: Sendable {
    package static func prepare(on device: any MTLDevice) async throws(RenderingError) {
        let library = try Renderer.shared(for: device).pipelineLibrary()
        _ = try await ["radix_count", "radix_offsets", "radix_scatter"].concurrentMap { name async throws(RenderingError) in try await library.pipeline(for: ComputeRequest(name)) }
    }

    package static func pairs(in keys: any MTLBuffer, at starts: [Int] = [0], count: Int, descending: Bool = false) throws(RenderingError) -> [Pass] {
        let blocks = 1 + (count - 1) / Int(Radix_pass.block)
        let digits = Int(Radix_pass.digits)
        let bits = digits.trailingZeroBitCount
        let spare = try keys.device.buffer(of: SIMD2<UInt32>.self, count: count, label: "Rendering.Sort.Pairs")
        let offsets = try keys.device.buffer(of: UInt32.self, count: digits * (blocks + 1), label: "Rendering.Sort.Offsets")
        let grid = Pass.Grid.threadgroups(MTLSize(width: blocks, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: Int(Radix_pass.threads), height: 1, depth: 1))
        return starts.flatMap { start in
            (0..<UInt32.bitWidth / bits).flatMap { turn in
                let ends = [Pass.Argument.buffer(keys, offset: start), .buffer(spare)]
                let shared: [Pass.Argument?] = [.buffer(offsets), .value(Radix_pass(count: UInt32(count), shift: UInt32(turn * bits), descending: descending ? 1 : 0))]
                return [
                    pass("radix_count", buffers: [ends[turn % 2]] + shared, grid: grid),
                    pass("radix_offsets", buffers: [nil] + shared, grid: .cooperative(MTLSize(width: digits, height: 1, depth: 1), simdgroups: 1)),
                    pass("radix_scatter", buffers: [ends[turn % 2]] + shared + [ends[(turn + 1) % 2]], grid: grid)
                ]
            }
        }
    }

    package static func rows(of input: any MTLTexture, by keys: any MTLTexture, into output: any MTLTexture, channel: Int32 = 0) throws(RenderingError) -> [Pass] {
        try (output.width <= Int(Spans_parameters.rowLimit) ? sortedRows : rankedRows)(input, keys, output, channel)
    }

    private static func sortedRows(_ input: any MTLTexture, _ keys: any MTLTexture, _ output: any MTLTexture, _ channel: Int32) throws(RenderingError) -> [Pass] {
        let (width, height) = (output.width, output.height)
        let size = 1 << (Int.bitWidth - max(1, width - 1).leadingZeroBitCount)
        let bindings = Pass.bindings([output, input, keys], buffers: [.value(channel)]).merging([.threadgroupMemory(0): .threadgroupMemory(size * MemoryLayout<SIMD2<UInt32>>.stride)]) { bound, _ in
            bound
        }
        let group = MTLSize(width: min(size / 2, 256), height: 1, depth: 1)
        return [Pass("sort_rows", bindings: bindings, library: .rendering, grid: .threadgroups(MTLSize(width: 1, height: height, depth: 1), threadsPerThreadgroup: group))]
    }

    private static func rankedRows(_ input: any MTLTexture, _ keys: any MTLTexture, _ output: any MTLTexture, _ channel: Int32) throws(RenderingError) -> [Pass] {
        let (width, height) = (output.width, output.height)
        let count = width * height
        let pairs = try output.device.buffer(of: SIMD2<UInt32>.self, count: count, label: "Rendering.Sort.Rows")
        let runs = try output.device.buffer(of: UInt32.self, count: count, label: "Rendering.Sort.Runs")
        let sorted = try Self.pairs(in: pairs, count: count)
        return [pass("row_ranks", textures: [keys], buffers: [.buffer(pairs), .buffer(runs), .value(channel)], grid: .cooperative(MTLSize(width: height, height: 1, depth: 1), simdgroups: 1))] + sorted
            + [pass("row_runs", buffers: [.buffer(pairs), .buffer(runs)], grid: .threads(MTLSize(width: count, height: 1, depth: 1)))] + sorted + [
                pass("row_texels", textures: [output, input], buffers: [.buffer(pairs)])
            ]
    }

    private static func pass(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument?], grid: Pass.Grid? = nil) -> Pass {
        Pass(function, bindings: Pass.bindings(textures, buffers: buffers), library: .rendering, grid: grid)
    }
}
