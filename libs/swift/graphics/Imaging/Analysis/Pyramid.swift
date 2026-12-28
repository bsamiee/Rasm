internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum PyramidReduction: String, Sendable {
    case average = "pyramid_mean"
    case minimum = "pyramid_minimum"
    case maximum = "pyramid_maximum"
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImagePyramid: Sendable {
    package static let slots = Int(pyramid_level_slots)

    public static func passes(
        of source: any MTLTexture, into levels: [(any MTLTexture)?], reduction: PyramidReduction, by kernel: (name: String, library: Pass.Library, settings: [Pass.Argument])? = nil
    ) throws(RenderingError) -> [Pass] {
        let (threads, reach) = (Int(pyramid_tile_threads), Int(pyramid_tile_reach))
        let (header, texel) = (MemoryLayout<Pyramid_scratch>.stride, MemoryLayout<SIMD4<Float>>.stride)
        let tiles = MTLSize(width: max(1, source.width >> pyramid_tile_levels), height: max(1, source.height >> pyramid_tile_levels), depth: 1)
        let scratch = try source.device.buffer(of: UInt8.self, count: header + texel * tiles.width * tiles.height, label: "Rendering.Pyramid")
        var images = Array(levels.prefix(slots) + repeatElement(nil, count: max(0, slots - levels.count)))
        let coarser: [Pass] =
            try levels.dropFirst(slots).lastIndex { $0 != nil }.map { end throws(RenderingError) -> [Pass] in
                let last = slots - 1
                let next =
                    switch images[last] {
                    case let supplied?: supplied
                    case nil: try ImageGPU.surface(source, width: max(1, source.width >> last), height: max(1, source.height >> last))
                    }
                images[last] = next
                return try passes(of: next, into: [nil] + levels[slots...end], reduction: reduction)
            } ?? []
        let bindings = Pass.bindings(buffers: [.buffer(scratch)] + (kernel?.settings ?? [])).merging([
            .texture(0): .textures(images), .texture(slots): .texture(source), .threadgroupMemory(0): .threadgroupMemory(texel * (reach * reach + threads * threads + 1))
        ]) { _, bound in bound }
        return [
            Pass.fill(scratch, range: 0..<header, value: 0),
            Pass(
                kernel?.name ?? (source.pixelFormat.isDepth ? "\(reduction.rawValue)_depth" : reduction.rawValue), bindings: bindings, library: kernel?.library ?? .rendering,
                grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: threads, height: threads, depth: 1)))
        ] + coarser
    }

    static func level(_ level: Int, of source: any MTLTexture, reduction: PyramidReduction, format: MTLPixelFormat) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let reduced = try ImageGPU.surface(source, width: max(1, source.width >> level), height: max(1, source.height >> level), format: format)
        let levels: [(any MTLTexture)?] = Array(repeating: nil, count: level) + [reduced]
        return (try passes(of: source, into: levels, reduction: reduction), reduced)
    }

    package static func least(in source: any MTLTexture) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let last = Int.bitWidth - 1 - max(source.width, source.height).leadingZeroBitCount
        return last == 0 ? ([], source) : try level(last, of: source, reduction: .minimum, format: .r32Float)
    }
}

extension MTLPixelFormat { package var isDepth: Bool { [.depth16Unorm, .depth32Float, .depth32Float_stencil8].contains(self) } }
