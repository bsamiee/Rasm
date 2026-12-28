internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct TextureUpload {
    let bytesPerImage: Int
    let requiredBytes: Int

    init(device: any MTLDevice, destination: any MTLTexture, region: MTLRegion, slice: Int, level: Int, options: MTLBlitOption, bytesPerRow: Int, byteCount: Int) throws(RenderingError) {
        let validSlice =
            switch destination.textureType {
            case .typeCube, .typeCubeArray: slice >= 0 && slice / 6 < destination.arrayLength
            case .type1DArray, .type2DArray: (0..<destination.arrayLength).contains(slice)
            default: slice == 0
            }
        let block = pixel_layout(format: destination.pixelFormat, options: options).block
        try RenderingError.require(destination.device === device, .sameDevice)
        try RenderingError.require(destination.sampleCount == 1, .sampleCount(1))
        try RenderingError.require(destination.storageMode != .memoryless && !destination.isFramebufferOnly, .parameters)
        try RenderingError.require((0..<destination.mipmapLevelCount).contains(level) && validSlice, .region)
        try RenderingError.require(block.bytes > 0, .parameters)
        let width = max(1, destination.width >> level)
        let height = max(1, destination.height >> level)
        let depth = max(1, destination.depth >> level)
        let size = region.size
        let origin = region.origin
        try RenderingError.require(
            Self.fits(origin.x, size.width, limit: width, block: block.width) && Self.fits(origin.y, size.height, limit: height, block: block.height)
                && Self.fits(origin.z, size.depth, limit: depth, block: 1), .region)

        let (strideBlocks, remainder) = bytesPerRow.quotientAndRemainder(dividingBy: block.bytes)
        try RenderingError.require(remainder == 0 && strideBlocks >= pixel_transfer_row_blocks(block, size.width), .parameters)
        let maximumRowBlocks = block.maximumRowBlocks(on: device, type: destination.textureType)
        try RenderingError.require(strideBlocks <= maximumRowBlocks, .capacity(strideBlocks, limit: maximumRowBlocks))
        let transfer = pixel_transfer(block: block, extent: size, rowStride: bytesPerRow, imageStride: .init(packing: .pitched, bytes: 0))
        let required = transfer.required_bytes
        try RenderingError.require(required > 0 && required <= device.maxBufferLength, .capacity(required, limit: device.maxBufferLength))
        try RenderingError.require(byteCount >= required, .capacity(required, limit: byteCount))
        requiredBytes = required
        bytesPerImage = size.depth == 1 ? 0 : transfer.image_stride
    }

    private static func fits(_ origin: Int, _ length: Int, limit: Int, block: Int) -> Bool {
        origin >= 0 && length > 0 && length <= limit && origin <= limit - length && origin.isMultiple(of: block) && (length.isMultiple(of: block) || origin == limit - length)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass {
    public static func upload(
        _ bytes: RawSpan, bytesPerRow: Int, to target: any MTLTexture, region: MTLRegion? = nil, slice: Int = 0, level: Int = 0, options: MTLBlitOption = []
    ) throws(RenderingError) -> Self {
        let region = region ?? MTLRegionMake3D(0, 0, 0, max(1, target.width >> level), max(1, target.height >> level), max(1, target.depth >> level))
        let device = target.device
        let upload = try TextureUpload(device: device, destination: target, region: region, slice: slice, level: level, options: options, bytesPerRow: bytesPerRow, byteCount: bytes.byteCount)
        let staging = try device.buffer(copying: Span<UInt8>(viewing: bytes.extracting(first: upload.requiredBytes)), label: "Upload")
        let bytesPerImage = upload.bytesPerImage
        return .encode(label: "Upload", reads: [staging], writes: [target], stages: .blit) { scope in
            scope.encoder.copy(
                sourceBuffer: staging, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerImage, sourceSize: region.size, destinationTexture: target,
                destinationSlice: slice, destinationLevel: level, destinationOrigin: region.origin, options: options)
        }
    }
}
