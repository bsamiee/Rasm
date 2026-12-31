internal import Containers
internal import Encoding
@unsafe @preconcurrency public import Metal
internal import SchedulingLayout
package import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

enum Transfer: Sendable {
    struct Place: Sendable {
        let texture: any MTLTexture
        var level = 0
        var slice = 0
        var origin: MTLOrigin?

        var start: MTLOrigin { origin ?? MTLOrigin() }
        var size: MTLSize { MTLSize(width: max(1, texture.width >> level), height: max(1, texture.height >> level), depth: max(1, texture.depth >> level)) }

        fileprivate func usage(_ size: MTLSize, access: ResourceAccess) throws(RenderingError) -> PassResourceUsage {
            try RenderingError.require(texture.holds(MTLRegion(origin: start, size: size), level: level) && texture.allows([]), .region)
            return try PassResourceUsage(subresource: texture, access: access, level: level, slice: slice, depthPlane: start.z, layers: size.depth)
        }
    }

    struct Rows: Sendable {
        let buffer: any MTLBuffer
        let offset: Int
        let bytesPerRow: Int
        let bytesPerImage: Int
        let options: MTLBlitOption

        fileprivate func usage(_ size: MTLSize, beside place: Place, access: ResourceAccess) throws(RenderingError) -> PassResourceUsage {
            let region = MTLRegion(origin: place.start, size: size)
            let transfer = try place.texture.transfer(
                into: region, slice: place.slice, level: place.level, options: options, bytesPerRow: bytesPerRow, bytesPerImage: size.depth == 1 ? 0 : bytesPerImage)
            return try PassResourceUsage(buffer: buffer, offset: offset, length: transfer.required_bytes, access: access)
        }
    }

    case texture(Place, to: Place, size: MTLSize?)
    case upload(Rows, to: Place, size: MTLSize)
    case read(Place, to: Rows, size: MTLSize)
    case buffer(any MTLBuffer, from: Int, to: any MTLBuffer, at: Int, size: Int)
    case tensor(TensorSlice, to: TensorSlice)
    case fill(any MTLBuffer, range: Range<Int>, value: UInt8)

    init(copying source: any MTLTexture, region: MTLRegion?, level: Int, slice: Int, to target: any MTLTexture, at origin: MTLOrigin?, destinationLevel: Int, destinationSlice: Int) {
        let read = Place(texture: source, level: level, slice: slice, origin: region?.origin)
        let written = Place(texture: target, level: destinationLevel, slice: destinationSlice, origin: origin)
        let whole = region == nil && origin == nil && level == 0 && slice == 0 && destinationLevel == 0 && destinationSlice == 0
        self = .texture(read, to: written, size: whole ? nil : region?.size ?? read.size)
    }

    var label: String {
        switch self {
        case .texture: "Texture copy"
        case .upload: "Texture upload"
        case .read: "Texture read"
        case .buffer: "Buffer copy"
        case .tensor: "Tensor copy"
        case .fill: "Buffer fill"
        }
    }

    var bytes: Double {
        switch self {
        case .texture(let source, _, nil): Double(source.texture.allocatedSize)
        case .texture(let place, _, let size?), .upload(_, let place, let size), .read(let place, _, let size):
            Double(place.texture.allocatedSize) * size.count / max(place.texture.wholeSize.count * Double(place.texture.arrayLength), 1)
        case .buffer(_, _, _, _, let size): Double(size)
        case .tensor(_, let target): target.bytes
        case .fill(_, let range, _): Double(range.count)
        }
    }

    func usages() throws(RenderingError) -> [PassResourceUsage] {
        let (read, written) = (ResourceAccess.read(stages: .blit), ResourceAccess.write(stages: .blit))
        let usages: [PassResourceUsage] =
            switch self {
            case .texture(let source, let target, nil): [PassResourceUsage(resource: source.texture, access: read), PassResourceUsage(resource: target.texture, access: written)]
            case .texture(let source, let target, let size?): [try source.usage(size, access: read), try target.usage(size, access: written)]
            case .upload(let rows, let place, let size): [try rows.usage(size, beside: place, access: read), try place.usage(size, access: written)]
            case .read(let place, let rows, let size): [try place.usage(size, access: read), try rows.usage(size, beside: place, access: written)]
            case .buffer(let source, let start, let target, let offset, let size):
                [try PassResourceUsage(buffer: source, offset: start, length: size, access: read), try PassResourceUsage(buffer: target, offset: offset, length: size, access: written)]
            case .tensor(let source, let target): [PassResourceUsage(slice: source, access: read), PassResourceUsage(slice: target, access: written)]
            case .fill(let buffer, let range, _): [try PassResourceUsage(buffer: buffer, offset: range.lowerBound, length: range.count, access: written)]
            }
        let matches: Bool =
            switch self {
            case .texture(let source, let target, nil): source.texture.canCopy(to: target.texture)
            case .texture(let source, let target, .some): source.texture.pixelFormat == target.texture.pixelFormat && source.texture.sampleCount == target.texture.sampleCount
            case .tensor(let source, let target): source.type == target.type && source.count == target.count
            case .upload, .read, .buffer, .fill: true
            }
        try RenderingError.require(matches, .parameters)
        try RenderingError.require(usages.dropFirst().allSatisfy { target in !StorageIdentity.overlaps(usages[0].storageRegions, target.storageRegions) }, .disjointStorage)
        return switch self {
        case .buffer(_, _, _, _, 0): []
        case .fill(_, let range, _) where range.isEmpty: []
        default: usages
        }
    }

    func encode(in encoder: any MTL4ComputeCommandEncoder) {
        switch self {
        case .texture(let source, let target, nil): encoder.copy(sourceTexture: source.texture, destinationTexture: target.texture)
        case .texture(let source, let target, let size?):
            encoder.copy(
                sourceTexture: source.texture, sourceSlice: source.slice, sourceLevel: source.level, sourceOrigin: source.start, sourceSize: size, destinationTexture: target.texture,
                destinationSlice: target.slice, destinationLevel: target.level, destinationOrigin: target.start)
        case .upload(let rows, let place, let size):
            encoder.copy(
                sourceBuffer: rows.buffer, sourceOffset: rows.offset, sourceBytesPerRow: rows.bytesPerRow, sourceBytesPerImage: rows.bytesPerImage, sourceSize: size, destinationTexture: place.texture,
                destinationSlice: place.slice, destinationLevel: place.level, destinationOrigin: place.start, options: rows.options)
        case .read(let place, let rows, let size):
            encoder.copy(
                sourceTexture: place.texture, sourceSlice: place.slice, sourceLevel: place.level, sourceOrigin: place.start, sourceSize: size, destinationBuffer: rows.buffer,
                destinationOffset: rows.offset, destinationBytesPerRow: rows.bytesPerRow, destinationBytesPerImage: rows.bytesPerImage, options: rows.options)
        case .buffer(let source, let start, let target, let offset, let size): encoder.copy(sourceBuffer: source, sourceOffset: start, destinationBuffer: target, destinationOffset: offset, size: size)
        case .tensor(let source, let target):
            encoder.copy(
                sourceTensor: source.tensor, sourceOrigin: source.origin, sourceDimensions: source.extent, sourcePlane: source.plane, destinationTensor: target.tensor,
                destinationOrigin: target.origin, destinationDimensions: target.extent, destinationPlane: target.plane)
        case .fill(let buffer, let range, let value): encoder.fill(buffer: buffer, range: range, value: value)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass {
    public static func upload(
        _ bytes: RawSpan, bytesPerRow: Int, to target: any MTLTexture, region: MTLRegion? = nil, slice: Int = 0, level: Int = 0, options: MTLBlitOption = []
    ) throws(RenderingError) -> Self {
        try RenderingError.require((0..<target.mipmapLevelCount).contains(level), .region)
        let region = region ?? MTLRegion(origin: MTLOrigin(), size: Transfer.Place(texture: target, level: level).size)
        let transfer = try target.transfer(into: region, slice: slice, level: level, options: options, bytesPerRow: bytesPerRow)
        try RenderingError.require(bytes.byteCount >= transfer.required_bytes, .capacity(transfer.required_bytes, limit: bytes.byteCount))
        let owned = bytes.extracting(first: transfer.required_bytes).withUnsafeBytes { source in unsafe Array(source) }
        let bytesPerImage = region.size.depth == 1 ? 0 : transfer.image_stride
        return Self(
            .transient { [stride = transfer.row_stride] pool throws(RenderingError) in
                let staging = try pool.buffer(copying: owned)
                let pass = Pass.copy(from: staging, bytesPerRow: stride, bytesPerImage: bytesPerImage, to: target, region: region, level: level, slice: slice, options: options)
                return (staging, .success([pass]))
            })
    }
}

extension MTLTexture {
    var wholeSize: MTLSize { MTLSize(width: width, height: height, depth: depth) }

    package func transfer(into region: MTLRegion, slice: Int, level: Int, options: MTLBlitOption, bytesPerRow: Int, bytesPerImage: Int? = nil) throws(RenderingError) -> imaging_pixel_transfer {
        let block = imaging_pixel_layout(format: pixelFormat, options: options).block
        try RenderingError.require(holds(region, level: level) && 0..<sliceCount ~= slice, .region)
        try RenderingError.require(block.bytes > 0 && bytesPerRow > 0 && bytesPerRow.isMultiple(of: block.bytes) && bytesPerRow / block.bytes >= block.rowBlocks(width: region.size.width), .parameters)
        let stride = imaging_pixel_image_stride(packing: bytesPerImage.map { bytes in bytes == 0 ? .tight : .supplied } ?? .pitched, bytes: bytesPerImage ?? 0)
        let transfer = imaging_pixel_transfer(block: block, extent: region.size, rowStride: bytesPerRow, imageStride: stride)
        try RenderingError.require(transfer.required_bytes > 0, .parameters)
        return transfer
    }

    fileprivate func holds(_ region: MTLRegion, level: Int) -> Bool {
        let start = SIMD3(region.origin.x, region.origin.y, region.origin.z)
        let size = 0..<mipmapLevelCount ~= level ? Transfer.Place(texture: self, level: level).size.sides : .zero
        return all(start .>= .zero) && all(region.size.sides .> .zero) && all(region.size.sides .<= size) && all(start .<= size &- region.size.sides)
    }
}

extension MTLBuffer {
    package func sortPairs(at starts: [Int] = [0], count: Int, descending: Bool = false) throws(RenderingError) -> [Pass] {
        let (length, overflows) = count.multipliedReportingOverflow(by: MemoryLayout<SIMD2<UInt32>>.stride)
        let capacity = try RenderingError.require(overflows ? nil : UInt32(exactly: count), or: .unmet(.capacity(count, limit: Int(UInt32.max))))
        let sort = scheduling_sort(capacity: capacity, first: 0, last: UInt32(UInt32.bitWidth), descending: descending ? 1 : 0)
        return starts.map { start in
            let place = Pass.Plan.Resource.buffer(self, offset: start, length: length)
            return .plan(Pass.Plan(unsafe scheduling_sort_plan, sort, reading: [scheduling_sort_role.pairs: place], writing: [.sorted: place], library: .rendering))
        }
    }
}
