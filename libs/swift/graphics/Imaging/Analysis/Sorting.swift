internal import Concurrency
internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ImageSorting: Sendable {
    package static func prepare(on device: any MTLDevice) async throws(RenderingError) {
        let library = try Renderer.shared(for: device).pipelineLibrary(bundle: .imaging)
        _ = try await ["imaging_radix_count", "imaging_radix_offsets", "imaging_radix_scatter"].concurrentMap { name async throws(RenderingError) in
            try await library.pipeline(for: ComputeRequest(name))
        }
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
                    pass("imaging_radix_count", buffers: [ends[turn % 2]] + shared, grid: grid),
                    pass("imaging_radix_offsets", buffers: [nil] + shared, grid: .cooperative(MTLSize(width: digits, height: 1, depth: 1), simdgroups: 1)),
                    pass("imaging_radix_scatter", buffers: [ends[turn % 2]] + shared + [ends[(turn + 1) % 2]], grid: grid)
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
        return [Pass("imaging_sort_rows", bindings: bindings, library: .imaging, grid: .threadgroups(MTLSize(width: 1, height: height, depth: 1), threadsPerThreadgroup: group))]
    }

    private static func rankedRows(_ input: any MTLTexture, _ keys: any MTLTexture, _ output: any MTLTexture, _ channel: Int32) throws(RenderingError) -> [Pass] {
        let (width, height) = (output.width, output.height)
        let count = width * height
        let pairs = try output.device.buffer(of: SIMD2<UInt32>.self, count: count, label: "Rendering.Sort.Rows")
        let runs = try output.device.buffer(of: UInt32.self, count: count, label: "Rendering.Sort.Runs")
        let sorted = try Self.pairs(in: pairs, count: count)
        return [pass("imaging_row_ranks", textures: [keys], buffers: [.buffer(pairs), .buffer(runs), .value(channel)], grid: .cooperative(MTLSize(width: height, height: 1, depth: 1), simdgroups: 1))]
            + sorted + [pass("imaging_row_runs", buffers: [.buffer(pairs), .buffer(runs)], grid: .threads(MTLSize(width: count, height: 1, depth: 1)))] + sorted + [
                pass("imaging_row_texels", textures: [output, input], buffers: [.buffer(pairs)])
            ]
    }

    private static func pass(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument?], grid: Pass.Grid? = nil) -> Pass {
        Pass(function, bindings: Pass.bindings(textures, buffers: buffers), library: .imaging, grid: grid)
    }
}

extension Spans_parameters: ImageKernel {
    public static let function = "imaging_sort_keys"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require([low, high, jitter, angle].allSatisfy(\.isFinite) && jitter >= 0 && (0...1).contains(raggedness) && length <= UInt32(Int32.max / 4), .parameters)
    }

    public func moves(of source: any MTLTexture, within mask: (any MTLTexture)? = nil, into moves: any MTLTexture) throws(RenderingError) -> [Pass] {
        try validate(into: moves)
        try ImageGPU.match([source], moves, sampling: [mask].compactMap(\.self))
        let upright = abs(sin(angle)) > abs(cos(angle))
        let (along, lines) = upright ? (source.height, source.width) : (source.width, source.height)
        let (keys, sorted) = (try ImageGPU.surface(source, width: along, height: lines), try ImageGPU.surface(source, width: along, height: lines))
        return try [ImageGPU.kernel(Self.function, into: keys, reading: [source, mask], buffers: [.value(self)])] + ImageSorting.rows(of: keys, by: keys, into: sorted) + [
            ImageGPU.kernel("imaging_sort_moves", into: moves, reading: [sorted], buffers: [.value(self)])
        ]
    }

    public func moves(
        of source: any MTLTexture, along motion: (picture: any MTLTexture, field: motion_field), within mask: (any MTLTexture)? = nil, into moves: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try validate(into: moves)
        try ImageGPU.match([source], moves, sampling: [mask, motion.picture].compactMap(\.self))
        return [ImageGPU.kernel("imaging_sort_walk", into: moves, reading: [source, mask, motion.picture], buffers: [.value(self), .value(motion.field)])]
    }
}

extension ImageSorting {
    package static func moved(
        _ source: any MTLTexture, by moves: any MTLTexture, share: metal_varying_parameters = .init(coverage: .init(handle: 0), value: 1, least: 1), into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source, moves], target)
        return [ImageGPU.kernel("imaging_sorted", into: target, reading: [source, moves], buffers: [.value(share)])]
    }
}
