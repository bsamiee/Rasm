internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass {
    public static func upload(
        _ bytes: RawSpan, bytesPerRow: Int, to target: any MTLTexture, region: MTLRegion? = nil, slice: Int = 0, level: Int = 0, options: MTLBlitOption = []
    ) throws(RenderingError) -> Self {
        let region = region ?? MTLRegionMake3D(0, 0, 0, max(1, target.width >> level), max(1, target.height >> level), max(1, target.depth >> level))
        let transfer = try target.transfer(into: region, slice: slice, level: level, options: options, bytesPerRow: bytesPerRow)
        try RenderingError.require(bytes.byteCount >= transfer.required_bytes, .capacity(transfer.required_bytes, limit: bytes.byteCount))
        let staging = try target.device.buffer(copying: Span<UInt8>(viewing: bytes.extracting(first: transfer.required_bytes)), label: "Upload")
        let bytesPerImage = region.size.depth == 1 ? 0 : transfer.image_stride
        return .encode(label: "Upload", reads: [staging], writes: [target], stages: .blit) { scope in
            scope.encoder.copy(
                sourceBuffer: staging, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerImage, sourceSize: region.size, destinationTexture: target,
                destinationSlice: slice, destinationLevel: level, destinationOrigin: region.origin, options: options)
        }
    }
}

extension MTLTexture {
    fileprivate func transfer(into region: MTLRegion, slice: Int, level: Int, options: MTLBlitOption, bytesPerRow: Int) throws(RenderingError) -> imaging_pixel_transfer {
        let holdsSlice =
            switch textureType {
            case .typeCube, .typeCubeArray: slice >= 0 && slice / 6 < arrayLength
            case .type1DArray, .type2DArray: (0..<arrayLength).contains(slice)
            default: slice == 0
            }
        let (block, size, origin) = (imaging_pixel_layout(format: pixelFormat, options: options).block, region.size, region.origin)
        try RenderingError.require(sampleCount == 1, .sampleCount(1))
        try RenderingError.require(storageMode != .memoryless && !isFramebufferOnly && block.bytes > 0, .parameters)
        try RenderingError.require((0..<mipmapLevelCount).contains(level) && holdsSlice, .region)
        let axes = [(origin.x, size.width, width, block.width), (origin.y, size.height, height, block.height), (origin.z, size.depth, depth, 1)]
        let fits = axes.allSatisfy { first, length, extent, unit in
            let room = max(1, extent >> level) - first
            let isWhole = length.isMultiple(of: unit) || length == room
            return isWhole && first >= 0 && length > 0 && length <= room && first.isMultiple(of: unit)
        }
        try RenderingError.require(fits, .region)
        let (blocks, remainder) = bytesPerRow.quotientAndRemainder(dividingBy: block.bytes)
        try RenderingError.require(remainder == 0 && blocks >= imaging_pixel_transfer_row_blocks(block, size.width), .parameters)
        let mostBlocks = block.maximumRowBlocks(on: device, type: textureType)
        try RenderingError.require(blocks <= mostBlocks, .capacity(blocks, limit: mostBlocks))
        let transfer = imaging_pixel_transfer(block: block, extent: size, rowStride: bytesPerRow, imageStride: .init(packing: .pitched, bytes: 0))
        try RenderingError.require(transfer.required_bytes > 0 && transfer.required_bytes <= device.maxBufferLength, .capacity(transfer.required_bytes, limit: device.maxBufferLength))
        return transfer
    }
}
