internal import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct TextureUpload {
    let block: PixelBlock
    let bytesPerImage: Int
    let requiredBytes: Int

    init(device: any MTLDevice, destination: any MTLTexture, region: MTLRegion, slice: Int, level: Int, options: MTLBlitOption, bytesPerRow: Int, byteCount: Int) throws(RenderingError) {
        let slices =
            switch destination.textureType {
            case .typeCube, .typeCubeArray: 6 * destination.arrayLength
            case .type1DArray, .type2DArray: destination.arrayLength
            default: 1
            }
        let validSubresource = (0..<destination.mipmapLevelCount).contains(level) && (0..<slices).contains(slice)
        let block = PixelLayout(format: destination.pixelFormat, options: options).block
        try RenderingError.require(destination.device === device, .sameDevice)
        try RenderingError.require(destination.sampleCount == 1, .sampleCount(1))
        try RenderingError.require(destination.storageMode != .memoryless && !destination.isFramebufferOnly, .parameters)
        try RenderingError.require(validSubresource, .region)
        try RenderingError.require(block.bytes > 0, .parameters)
        let width = max(1, destination.width >> level)
        let height = max(1, destination.height >> level)
        let depth = max(1, destination.depth >> level)
        let size = region.size
        let origin = region.origin
        try RenderingError.require(
            Self.fits(origin.x, size.width, limit: width, block: block.width) && Self.fits(origin.y, size.height, limit: height, block: block.height)
                && Self.fits(origin.z, size.depth, limit: depth, block: 1), .region)

        let rowBlocks = 1 + (size.width - 1) / block.width
        let blockRows = 1 + (size.height - 1) / block.height
        let maximumRowBlocks = block.maximumRowBlocks(on: device, type: destination.textureType)
        let (strideBlocks, remainder) = bytesPerRow.quotientAndRemainder(dividingBy: block.bytes)
        try RenderingError.require(remainder == 0 && strideBlocks >= rowBlocks, .parameters)
        try RenderingError.require(strideBlocks <= maximumRowBlocks, .capacity(strideBlocks, limit: maximumRowBlocks))
        let rowBytes = rowBlocks * block.bytes
        let imageBytes = size.depth == 1 ? 0 : bytesPerRow * blockRows
        let (precedingImages, imageOverflow) = imageBytes.multipliedReportingOverflow(by: size.depth - 1)
        let lastImageBytes = bytesPerRow * (blockRows - 1) + rowBytes
        let (requiredBytes, totalOverflow) = precedingImages.addingReportingOverflow(lastImageBytes)
        try RenderingError.require(!imageOverflow && !totalOverflow && requiredBytes <= device.maxBufferLength, .capacity(requiredBytes, limit: device.maxBufferLength))
        try RenderingError.require(byteCount >= requiredBytes, .capacity(requiredBytes, limit: byteCount))
        self.block = block
        self.requiredBytes = requiredBytes
        self.bytesPerImage = imageBytes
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
