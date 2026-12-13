internal import ImagingLayout
@unsafe @preconcurrency internal import Metal

// --- [MODELS] --------------------------------------------------------------------------

struct TextureUpload {
    let block: PixelBlock
    let bytesPerImage: Int
    let requiredBytes: Int

    init(device: any MTLDevice, destination: any MTLTexture, region: MTLRegion, slice: Int, level: Int, options: MTLBlitOption, bytesPerRow: Int, byteCount: Int) throws(ImagingError) {
        let slices =
            switch destination.textureType {
            case .typeCube, .typeCubeArray: 6 * destination.arrayLength
            case .type1DArray, .type2DArray: destination.arrayLength
            default: 1
            }
        let compatible = destination.device === device && !destination.isFramebufferOnly && destination.sampleCount == 1 && destination.storageMode != .memoryless
        let validSubresource = (0..<destination.mipmapLevelCount).contains(level) && (0..<slices).contains(slice)
        let block = PixelBlock(format: destination.pixelFormat, options: options)
        switch (compatible && validSubresource, block.bytes) {
        case (true, 1...): ()
        case (true, _): throw .init(subject: "StageTile", reason: .invalidInput("Unsupported upload pixel format or blit option"))
        default: throw .init(subject: "StageTile", reason: .invalidInput("Invalid destination device, texture, or subresource"))
        }
        let width = max(1, destination.width >> level)
        let height = max(1, destination.height >> level)
        let depth = max(1, destination.depth >> level)
        let size = region.size
        let origin = region.origin
        switch Self.fits(origin.x, size.width, limit: width, block: block.width) && Self.fits(origin.y, size.height, limit: height, block: block.height)
            && Self.fits(origin.z, size.depth, limit: depth, block: 1)
        {
        case true: ()
        case false: throw .init(subject: "StageTile", reason: .invalidInput("Tile region is outside its subresource or misaligned to its pixel blocks"))
        }

        let rowBlocks = 1 + (size.width - 1) / block.width
        let blockRows = 1 + (size.height - 1) / block.height
        let maximumRowBlocks = pixelTransferMaximumRowBlocks(device, type: destination.textureType, block: block)
        let (strideBlocks, remainder) = bytesPerRow.quotientAndRemainder(dividingBy: block.bytes)
        switch (strideBlocks, remainder) {
        case (rowBlocks..., 0) where strideBlocks <= maximumRowBlocks: ()
        default: throw .init(subject: "StageTile", reason: .invalidInput("Row stride is too short, too large, or not aligned to a pixel block"))
        }
        let rowBytes = rowBlocks * block.bytes
        let imageBytes = size.depth == 1 ? 0 : bytesPerRow * blockRows
        let (precedingImages, imageOverflow) = imageBytes.multipliedReportingOverflow(by: size.depth - 1)
        let lastImageBytes = bytesPerRow * (blockRows - 1) + rowBytes
        let (requiredBytes, totalOverflow) = precedingImages.addingReportingOverflow(lastImageBytes)
        switch (imageOverflow, totalOverflow, requiredBytes <= device.maxBufferLength) {
        case (false, false, true): ()
        default: throw .init(subject: "StageTile", reason: .invalidInput("Tile payload is too large"))
        }
        switch byteCount {
        case requiredBytes...: ()
        default: throw .init(subject: "StageTile", reason: .invalidInput("Requires \(requiredBytes) bytes, received \(byteCount)"))
        }
        self.block = block
        self.requiredBytes = requiredBytes
        self.bytesPerImage = imageBytes
    }

    private static func fits(_ origin: Int, _ length: Int, limit: Int, block: Int) -> Bool {
        origin >= 0 && length > 0 && length <= limit && origin <= limit - length && origin.isMultiple(of: block) && (length.isMultiple(of: block) || origin == limit - length)
    }
}
