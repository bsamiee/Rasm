@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum PyramidReduction: String, Sendable {
    case average = "pyramid_mean"
    case minimum = "pyramid_minimum"
    case maximum = "pyramid_maximum"
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImagePyramid: Sendable {
    package static let slots = 13

    public static func passes(
        of source: any MTLTexture, into levels: [(any MTLTexture)?], reduction: PyramidReduction, by kernel: (name: String, library: Pass.Library, settings: [Pass.Argument])? = nil
    ) throws(RenderingError) -> [Pass] {
        let (threads, reach, texel) = (16, 31, MemoryLayout<SIMD4<Float>>.stride)
        let tiles = MTLSize(width: max(1, source.width >> 6), height: max(1, source.height >> 6), depth: 1)
        let scratch = try source.device.buffer(of: SIMD4<Float>.self, count: 1 + tiles.width * tiles.height, options: .storageModePrivate, label: "Rendering.Pyramid")
        let images = levels.prefix(slots) + repeatElement(nil, count: max(0, slots - levels.count))
        let bindings = Pass.bindings(buffers: [.buffer(scratch)] + (kernel?.settings ?? [])).merging([
            .texture(0): .textures(Array(images)), .texture(slots): .texture(source), .threadgroupMemory(0): .threadgroupMemory(texel * (reach * reach + threads * threads + 1))
        ]) { _, bound in bound }
        let coarser: [Pass] =
            switch levels.count > slots ? levels[slots - 1] : nil {
            case let last?: try passes(of: last, into: [nil] + levels.dropFirst(slots), reduction: reduction)
            case nil: []
            }
        return [
            Pass.fill(scratch, range: 0..<texel, value: 0),
            Pass(
                kernel?.name ?? (source.pixelFormat.isDepth ? "\(reduction.rawValue)_depth" : reduction.rawValue), bindings: bindings, library: kernel?.library ?? .rendering,
                grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: threads, height: threads, depth: 1)))
        ] + coarser
    }

    static func level(_ level: Int, of source: any MTLTexture, reduction: PyramidReduction, format: MTLPixelFormat) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let levels = try (0..<slots).map { index throws(RenderingError) -> (any MTLTexture)? in
            index == level || index == 7 && level > index ? try ImageGPU.surface(source, width: max(1, source.width >> index), height: max(1, source.height >> index), format: format) : nil
        }
        return try levels[level].map { reduced throws(RenderingError) in (try passes(of: source, into: levels, reduction: reduction), reduced) } ?? ([], source)
    }

    package static func least(in source: any MTLTexture) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let last = min(Int.bitWidth - 1 - max(source.width, source.height).leadingZeroBitCount, slots - 1)
        switch last {
        case 0: return ([], source)
        default:
            let reduced = try level(last, of: source, reduction: .minimum, format: .r32Float)
            let rest = try least(in: reduced.texture)
            return (reduced.passes + rest.passes, rest.texture)
        }
    }
}

extension MTLPixelFormat {
    package var isDepth: Bool { [.depth16Unorm, .depth24Unorm_stencil8, .depth32Float, .depth32Float_stencil8].contains(self) }
}
