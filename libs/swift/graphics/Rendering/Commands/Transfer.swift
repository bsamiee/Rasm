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

        func upload(region: MTLRegion?, options: MTLBlitOption, bytesPerRow: Int, available: Int) throws(RenderingError) -> (region: MTLRegion, length: Int, bytesPerRow: Int, bytesPerImage: Int) {
            let region = region ?? MTLRegion(origin: start, size: size)
            let transfer = try texture.transfer(into: region, slice: slice, level: level, options: options, bytesPerRow: bytesPerRow)
            try RenderingError.require(available >= transfer.required_bytes, .capacity(transfer.required_bytes, limit: available))
            return (region, transfer.required_bytes, transfer.row_stride, region.size.depth == 1 ? 0 : transfer.image_stride)
        }

        fileprivate func usage(_ size: MTLSize, access: ResourceAccess) throws(RenderingError) -> PassResourceUsage {
            try RenderingError.require(texture.holds(MTLRegion(origin: start, size: size), level: level), .region)
            return try PassResourceUsage(subresource: texture, access: access, level: level, slice: slice, depthPlane: start.z, layers: size.depth)
        }
    }

    struct Rows: Sendable {
        let buffer: any MTLBuffer
        let offset: Int
        let bytesPerRow: Int
        let bytesPerImage: Int
        let options: MTLBlitOption

        fileprivate func prepared(_ size: MTLSize, beside place: Place, access: ResourceAccess) throws(RenderingError) -> (Rows, PassResourceUsage) {
            let region = MTLRegion(origin: place.start, size: size)
            let transfer = try place.texture.transfer(into: region, slice: place.slice, level: place.level, options: options, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage, offset: offset)
            let rows = Rows(buffer: buffer, offset: offset, bytesPerRow: transfer.row_stride, bytesPerImage: size.depth == 1 ? 0 : transfer.image_stride, options: options)
            return (rows, try PassResourceUsage(buffer: buffer, offset: offset, length: transfer.required_bytes, access: access))
        }
    }

    case texture(Place, to: Place, size: MTLSize?)
    case upload(Rows, to: Place, size: MTLSize)
    case read(Place, to: Rows, size: MTLSize)
    case buffer(any MTLBuffer, from: Int, to: any MTLBuffer, at: Int, size: Int)
    case tensor(TensorSlice, to: TensorSlice)
    case fill(any MTLBuffer, range: Range<Int>, value: UInt8)
    case mipmaps(any MTLTexture)
    case optimize(any MTLTexture, for: Pass.TextureAccess, subresource: (slice: Int, level: Int)?)
    case resetCommands(any MTLIndirectCommandBuffer, Range<Int>)
    case copyCommands(any MTLIndirectCommandBuffer, Range<Int>, to: any MTLIndirectCommandBuffer, at: Int)
    case optimizeCommands(any MTLIndirectCommandBuffer, Range<Int>)
    case structure(any MTLAccelerationStructure, to: any MTLAccelerationStructure, compactedSize: Int?, reading: [any MTLAllocation])
    case compactedSize(any MTLAccelerationStructure, to: any MTLBuffer, offset: Int, reading: [any MTLAllocation])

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
        case .mipmaps: "Generate mipmaps"
        case .optimize: "Optimize texture"
        case .resetCommands: "Reset commands"
        case .copyCommands: "Copy commands"
        case .optimizeCommands: "Optimize commands"
        case .structure(_, _, nil, _): "Acceleration structure copy"
        case .structure(_, _, .some, _): "Acceleration structure compaction"
        case .compactedSize: "Acceleration structure size"
        }
    }

    var bytes: Double {
        switch self {
        case .texture(let source, _, nil): Double(source.texture.allocatedSize)
        case .mipmaps(let texture), .optimize(let texture, _, nil): Double(texture.allocatedSize)
        case .optimize(let texture, _, let subresource?):
            Double(texture.allocatedSize) * Place(texture: texture, level: subresource.level).size.count / max(texture.wholeSize.count * Double(texture.sliceCount), 1)
        case .texture(let place, _, let size?): Double(place.texture.allocatedSize) * size.count / max(place.texture.wholeSize.count * Double(place.texture.sliceCount), 1)
        case .upload(let rows, let place, let size), .read(let place, let rows, let size):
            Double(
                imaging_pixel_transfer(
                    block: imaging_pixel_layout(format: place.texture.pixelFormat, options: rows.options).block, extent: size, rowStride: 0, imageStride: .init(packing: .tight, bytes: 0)
                ).required_bytes)
        case .buffer(_, _, _, _, let size): Double(size)
        case .tensor(_, let target): target.bytes
        case .fill(_, let range, _): Double(range.count)
        case .resetCommands(let buffer, let range), .optimizeCommands(let buffer, let range), .copyCommands(let buffer, let range, _, _):
            Double(buffer.allocatedSize) * Double(range.count) / Double(max(1, buffer.size))
        case .structure(let source, _, _, _), .compactedSize(let source, _, _, _): Double(source.size)
        }
    }

    func prepared() throws(RenderingError) -> (transfer: Self, usages: [PassResourceUsage]) {
        let (read, written, modified) = (ResourceAccess.read(stages: .blit), ResourceAccess.write(stages: .blit), ResourceAccess.readWrite(stages: .blit))
        func copy(_ from: PassResourceUsage, _ to: PassResourceUsage, with operation: Self, reading resources: [any MTLAllocation] = []) throws(RenderingError) -> (Self, [PassResourceUsage]) {
            try RenderingError.require(!StorageIdentity.overlaps(from.storageRegions, to.storageRegions), .disjointStorage)
            let inputs = resources.map { resource in PassResourceUsage(resource: resource, access: from.access) }
            try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input.storageRegions, to.storageRegions) }, .disjointStorage)
            return (operation, [from, to] + inputs)
        }
        switch self {
        case .texture(let source, let target, nil):
            try RenderingError.require(source.texture.canCopy(to: target.texture), .parameters)
            return try copy(PassResourceUsage(resource: source.texture, access: read), PassResourceUsage(resource: target.texture, access: written), with: self)
        case .texture(let source, let target, let size?):
            try RenderingError.require(source.texture.pixelFormat == target.texture.pixelFormat && source.texture.sampleCount == target.texture.sampleCount, .parameters)
            return try copy(source.usage(size, access: read), target.usage(size, access: written), with: self)
        case .upload(let rows, let place, let size):
            let (source, usage) = try rows.prepared(size, beside: place, access: read)
            return try copy(usage, place.usage(size, access: written), with: .upload(source, to: place, size: size))
        case .read(let place, let rows, let size):
            let (target, usage) = try rows.prepared(size, beside: place, access: written)
            return try copy(place.usage(size, access: read), usage, with: .read(place, to: target, size: size))
        case .buffer(let source, let start, let target, let offset, let size):
            let from = try PassResourceUsage(buffer: source, offset: start, length: size, access: read)
            let to = try PassResourceUsage(buffer: target, offset: offset, length: size, access: written)
            return try size == 0 ? (self, []) : copy(from, to, with: self)
        case .tensor(let source, let target):
            try RenderingError.require(source.type == target.type && source.count == target.count, .parameters)
            return try copy(PassResourceUsage(slice: source, access: read), PassResourceUsage(slice: target, access: written), with: self)
        case .fill(let buffer, let range, _):
            let usage = try buffer.usage(of: range, access: written)
            return (self, range.isEmpty ? [] : [usage])
        case .mipmaps(let texture):
            try RenderingError.require(texture.allows([]) && texture.mipmapLevelCount > 1 && texture.sampleCount == 1, .parameters)
            let format = texture.pixelFormat.layout
            try RenderingError.require(format.sampled != .none && !format.requiresTextureBuffer, .pixelFormat(texture.pixelFormat))
            var base = StorageIdentity.Subresources(texture)
            var generated = base
            let first = base.levels.lowerBound + 1
            base.levels = base.levels.lowerBound..<first
            generated.levels = first..<generated.levels.upperBound
            let source = PassResourceUsage(resource: texture, access: read, storageRegions: StorageIdentity.regions(of: texture, subresources: base))
            let target = PassResourceUsage(resource: texture, access: written, storageRegions: StorageIdentity.regions(of: texture, subresources: generated))
            return (self, [source, target])
        case .optimize(let texture, _, let subresource):
            try RenderingError.require(texture.allows([]), .parameters)
            let usage =
                try subresource.map { part throws(RenderingError) in
                    try PassResourceUsage(subresource: texture, access: modified, level: part.level, slice: part.slice, depthPlane: 0, layers: max(1, texture.depth >> part.level))
                } ?? PassResourceUsage(resource: texture, access: modified)
            return (self, [usage])
        case .resetCommands(let buffer, let range):
            let usage = try buffer.usage(of: range, access: written)
            return (self, range.isEmpty ? [] : [usage])
        case .optimizeCommands(let buffer, let range):
            let usage = try buffer.usage(of: range, access: modified)
            return (self, range.isEmpty ? [] : [usage])
        case .copyCommands(let buffer, let range, let target, let index):
            let source = try buffer.usage(of: range, access: read)
            try RenderingError.require((0...target.size).contains(index) && range.count <= target.size - index, .region)
            return try range.isEmpty ? (self, []) : copy(source, PassResourceUsage(resource: target, access: written), with: self)
        case .structure(let source, let target, let compacted, let resources):
            let bytes = compacted ?? source.size
            try RenderingError.require(bytes > 0 && bytes <= source.size, .parameters)
            try RenderingError.require(target.size >= bytes, .capacity(bytes, limit: target.size))
            let from = PassResourceUsage(resource: source, access: .read(stages: .accelerationStructure))
            return try copy(from, PassResourceUsage(resource: target, access: .write(stages: .accelerationStructure)), with: self, reading: resources)
        case .compactedSize(let source, let target, let offset, let resources):
            let from = PassResourceUsage(resource: source, access: .read(stages: .accelerationStructure))
            let to = try PassResourceUsage(buffer: target, offset: offset, length: MemoryLayout<UInt64>.size, access: .write(stages: .accelerationStructure), alignment: MemoryLayout<UInt64>.alignment)
            return try copy(from, to, with: self, reading: resources)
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
        case .mipmaps(let texture): encoder.generateMipmaps(texture: texture)
        case .optimize(let texture, .gpu, nil): encoder.optimizeContents(forGPUAccess: texture)
        case .optimize(let texture, .cpu, nil): encoder.optimizeContents(forCPUAccess: texture)
        case .optimize(let texture, .gpu, let part?): encoder.optimizeContents(forGPUAccess: texture, slice: part.slice, level: part.level)
        case .optimize(let texture, .cpu, let part?): encoder.optimizeContents(forCPUAccess: texture, slice: part.slice, level: part.level)
        case .resetCommands(let buffer, let range): encoder.resetCommands(buffer: buffer, range: range)
        case .copyCommands(let buffer, let range, let target, let index): encoder.copyCommands(sourceBuffer: buffer, sourceRange: range, destinationBuffer: target, destinationIndex: index)
        case .optimizeCommands(let buffer, let range): encoder.optimizeCommands(buffer: buffer, range: range)
        case .structure(let source, let target, nil, _): encoder.copy(sourceAccelerationStructure: source, destinationAccelerationStructure: target)
        case .structure(let source, let target, .some, _): encoder.copyAndCompact(sourceAccelerationStructure: source, destinationAccelerationStructure: target)
        case .compactedSize(let source, let target, let offset, _):
            let range = MTL4BufferRange(bufferAddress: target.gpuAddress + UInt64(offset), length: UInt64(MemoryLayout<UInt64>.size))
            encoder.writeCompactedSize(sourceAccelerationStructure: source, destinationBuffer: range)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass {
    public enum TextureAccess: Sendable { case cpu, gpu }

    public static func copy(from source: any MTLAccelerationStructure, to target: any MTLAccelerationStructure, compactedSize: Int? = nil, reading resources: [any MTLAllocation] = []) -> Self {
        Self(.transfer(.structure(source, to: target, compactedSize: compactedSize, reading: resources)))
    }

    public static func writeCompactedSize(of source: any MTLAccelerationStructure, to target: any MTLBuffer, offset: Int = 0, reading resources: [any MTLAllocation] = []) -> Self {
        Self(.transfer(.compactedSize(source, to: target, offset: offset, reading: resources)))
    }

    public static func generateMipmaps(for texture: any MTLTexture) -> Self { Self(.transfer(.mipmaps(texture))) }

    public static func optimizeContents(of texture: any MTLTexture, for access: TextureAccess, subresource: (slice: Int, level: Int)? = nil) -> Self {
        Self(.transfer(.optimize(texture, for: access, subresource: subresource)))
    }

    public static func resetCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) -> Self { Self(.transfer(.resetCommands(buffer, range))) }

    public static func copyCommands(sourceBuffer: any MTLIndirectCommandBuffer, sourceRange: Range<Int>, destinationBuffer: any MTLIndirectCommandBuffer, destinationIndex: Int) -> Self {
        Self(.transfer(.copyCommands(sourceBuffer, sourceRange, to: destinationBuffer, at: destinationIndex)))
    }

    public static func optimizeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>) -> Self { Self(.transfer(.optimizeCommands(buffer, range))) }

    public static func upload(
        _ bytes: RawSpan, bytesPerRow: Int, to target: any MTLTexture, region: MTLRegion? = nil, slice: Int = 0, level: Int = 0, options: MTLBlitOption = []
    ) throws(RenderingError) -> Self {
        let place = Transfer.Place(texture: target, level: level, slice: slice)
        let transfer = try place.upload(region: region, options: options, bytesPerRow: bytesPerRow, available: bytes.byteCount)
        let owned = bytes.extracting(first: transfer.length).withUnsafeBytes { source in unsafe Array(source) }
        return Self(
            .transient { pool throws(RenderingError) in
                let staging = try pool.buffer(copying: owned)
                let pass = Pass.copy(
                    from: staging, bytesPerRow: transfer.bytesPerRow, bytesPerImage: transfer.bytesPerImage, to: target, region: transfer.region, level: level, slice: slice, options: options)
                return (staging, .success([pass]))
            })
    }
}

extension MTLTexture {
    var wholeSize: MTLSize { MTLSize(width: width, height: height, depth: depth) }

    package func transfer(
        into region: MTLRegion, slice: Int, level: Int, options: MTLBlitOption, bytesPerRow: Int, bytesPerImage: Int? = nil, offset: Int = 0
    ) throws(RenderingError) -> imaging_pixel_transfer {
        let block = imaging_pixel_layout(format: pixelFormat, options: options).block
        try RenderingError.require(holds(region, level: level) && 0..<sliceCount ~= slice, .region)
        try RenderingError.require(sampleCount == 1, .sampleCount(1))
        try RenderingError.require(
            block.bytes > 0 && offset >= 0 && offset.isMultiple(of: block.bytes) && bytesPerRow > 0 && bytesPerRow / block.bytes <= block.maximumRowBlocks(on: device, type: textureType), .parameters)
        let image = region.size.depth == 1 ? 0 : bytesPerImage
        try RenderingError.require((image ?? 0) >= 0, .parameters)
        let stride = imaging_pixel_image_stride(packing: image.map { bytes in bytes == 0 ? .tight : .supplied } ?? .pitched, bytes: image ?? 0)
        let transfer = imaging_pixel_transfer(block: block, extent: region.size, rowStride: bytesPerRow, imageStride: stride)
        try RenderingError.require(transfer.required_bytes > 0 && transfer.image_stride > 0, .parameters)
        return transfer
    }

    fileprivate func holds(_ region: MTLRegion, level: Int) -> Bool {
        let start = SIMD3(region.origin.x, region.origin.y, region.origin.z)
        let size = 0..<mipmapLevelCount ~= level ? Transfer.Place(texture: self, level: level).size.sides : .zero
        let block = pixelFormat.layout.block
        func covers(_ origin: Int, _ length: Int, _ edge: Int, _ unit: Int) -> Bool { unit <= 1 || origin.isMultiple(of: unit) && (length.isMultiple(of: unit) || length == edge - origin) }
        return allows([]) && all(start .>= .zero) && all(region.size.sides .> .zero) && all(region.size.sides .<= size) && all(start .<= size &- region.size.sides)
            && covers(start.x, region.size.width, size.x, block.width) && covers(start.y, region.size.height, size.y, block.height)
    }
}

extension MTLBuffer {
    fileprivate func usage(of range: Range<Int>, access: ResourceAccess) throws(RenderingError) -> PassResourceUsage {
        try RenderingError.require(range.lowerBound >= 0 && range.upperBound <= length, .region)
        return PassResourceUsage(buffer: self, bytes: range, access: access)
    }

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
