public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum PyramidReduction: Sendable {
    case average
    case minimum
    case maximum
    case range

    fileprivate var code: Pyramid_reduction {
        switch self {
        case .average: .pyramid_reduction_mean
        case .minimum: .pyramid_reduction_least
        case .maximum: .pyramid_reduction_greatest
        case .range: .pyramid_reduction_range
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ImagePyramid: Sendable {
    package static let slots = Int(pyramid_level_slots)

    public static func passes(
        of source: any MTLTexture, into levels: [(any MTLTexture)?], reduction: PyramidReduction, reading: Pyramid_reading = .pyramid_reading_picture, restraint: Float = 0,
        by kernel: (name: String, library: Pass.Library, settings: Pass.Argument?)? = nil
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(restraint.isFinite && restraint >= 0, .parameters)
        let (threads, tileLevels) = (Int(pyramid_tile_threads), UInt32(pyramid_tile_levels))
        let (width, height) = (UInt32(source.width), UInt32(source.height))
        let tiles = MTLSize(width: Int(pyramid_level_side(width, tileLevels)), height: Int(pyramid_level_side(height, tileLevels)), depth: 1)
        let scratch = try source.device.buffer(of: UInt8.self, count: Int(pyramid_scratch_bytes(width, height)), label: "Rendering.Pyramid")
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
                return try passes(of: next, into: [nil] + levels[slots...end], reduction: reduction, reading: reduction == .range ? .pyramid_reading_range : .pyramid_reading_picture)
            } ?? []
        let settings = kernel.map { $0.settings } ?? .value(Imaging_pyramid(reduction: reduction.code, reading: reading, restraint: restraint))
        let bindings = Pass.bindings(buffers: [settings, nil, .buffer(scratch)]).merging([
            .texture(0): .textures(images), .texture(slots): .texture(source), .threadgroupMemory(0): .threadgroupMemory(Int(pyramid_tile_bytes()))
        ]) { _, bound in bound }
        return [
            Pass.fill(scratch, range: 0..<MemoryLayout<Pyramid_scratch>.stride, value: 0),
            Pass(
                kernel?.name ?? "imaging_pyramid", bindings: bindings, library: kernel?.library ?? .rendering,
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
