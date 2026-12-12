internal import Encoding
@unsafe @preconcurrency internal import Metal

// --- [MODELS] --------------------------------------------------------------------------

struct PixelBlockLayout: Sendable {
    let bytes: Int
    let width: Int
    let height: Int

    init(_ bytes: Int, width: Int = 1, height: Int = 1) {
        self.bytes = bytes
        self.width = width
        self.height = height
    }

    init?(format: MTLPixelFormat, options: MTLBlitOption = []) {
        switch (format, options) {
        case (.depth32Float_stencil8, .depthFromDepthStencil):
            self.init(4)
            return
        case (.depth32Float_stencil8, .stencilFromDepthStencil):
            self.init(1)
            return
        case (_, []): break
        default: return nil
        }
        let layout: Self? =
            switch format {
            case .a8Unorm, .r8Unorm, .r8Unorm_srgb, .r8Snorm, .r8Uint, .r8Sint, .stencil8: Self(1)
            case .r16Unorm, .r16Snorm, .r16Uint, .r16Sint, .r16Float, .rg8Unorm, .rg8Unorm_srgb, .rg8Snorm, .rg8Uint, .rg8Sint, .b5g6r5Unorm, .a1bgr5Unorm, .abgr4Unorm, .bgr5A1Unorm, .depth16Unorm:
                Self(2)
            case .rgb8Unorm, .rgb8Snorm, .rgb8Uint, .rgb8Sint: Self(3)
            case .r32Uint, .r32Sint, .r32Float, .rg16Unorm, .rg16Snorm, .rg16Uint, .rg16Sint, .rg16Float, .rgba8Unorm, .rgba8Unorm_srgb, .rgba8Snorm, .rgba8Uint, .rgba8Sint, .bgra8Unorm,
                .bgra8Unorm_srgb, .rgb10a2Unorm, .rgb10a2Uint, .rg11b10Float, .rgb9e5Float, .bgr10a2Unorm, .bgr10_xr, .bgr10_xr_srgb, .depth32Float:
                Self(4)
            case .rgb16Unorm, .rgb16Snorm, .rgb16Uint, .rgb16Sint, .rgb16Float: Self(6)
            case .rg32Uint, .rg32Sint, .rg32Float, .rgba16Unorm, .rgba16Snorm, .rgba16Uint, .rgba16Sint, .rgba16Float, .bgra10_xr, .bgra10_xr_srgb: Self(8)
            case .rgb32Uint, .rgb32Sint, .rgb32Float: Self(12)
            case .rgba32Uint, .rgba32Sint, .rgba32Float: Self(16)
            case .gbgr422, .bgrg422: Self(4, width: 2)
            case .bc1_rgba, .bc1_rgba_srgb, .bc4_rUnorm, .bc4_rSnorm, .eac_r11Unorm, .eac_r11Snorm, .etc2_rgb8, .etc2_rgb8_srgb, .etc2_rgb8a1, .etc2_rgb8a1_srgb: Self(8, width: 4, height: 4)
            case .bc2_rgba, .bc2_rgba_srgb, .bc3_rgba, .bc3_rgba_srgb, .bc5_rgUnorm, .bc5_rgSnorm, .bc6H_rgbFloat, .bc6H_rgbuFloat, .bc7_rgbaUnorm, .bc7_rgbaUnorm_srgb, .eac_rg11Unorm, .eac_rg11Snorm,
                .eac_rgba8, .eac_rgba8_srgb, .astc_4x4_srgb, .astc_4x4_ldr, .astc_4x4_hdr:
                Self(16, width: 4, height: 4)
            case .astc_5x4_srgb, .astc_5x4_ldr, .astc_5x4_hdr: Self(16, width: 5, height: 4)
            case .astc_5x5_srgb, .astc_5x5_ldr, .astc_5x5_hdr: Self(16, width: 5, height: 5)
            case .astc_6x5_srgb, .astc_6x5_ldr, .astc_6x5_hdr: Self(16, width: 6, height: 5)
            case .astc_6x6_srgb, .astc_6x6_ldr, .astc_6x6_hdr: Self(16, width: 6, height: 6)
            case .astc_8x5_srgb, .astc_8x5_ldr, .astc_8x5_hdr: Self(16, width: 8, height: 5)
            case .astc_8x6_srgb, .astc_8x6_ldr, .astc_8x6_hdr: Self(16, width: 8, height: 6)
            case .astc_8x8_srgb, .astc_8x8_ldr, .astc_8x8_hdr: Self(16, width: 8, height: 8)
            case .astc_10x5_srgb, .astc_10x5_ldr, .astc_10x5_hdr: Self(16, width: 10, height: 5)
            case .astc_10x6_srgb, .astc_10x6_ldr, .astc_10x6_hdr: Self(16, width: 10, height: 6)
            case .astc_10x8_srgb, .astc_10x8_ldr, .astc_10x8_hdr: Self(16, width: 10, height: 8)
            case .astc_10x10_srgb, .astc_10x10_ldr, .astc_10x10_hdr: Self(16, width: 10, height: 10)
            case .astc_12x10_srgb, .astc_12x10_ldr, .astc_12x10_hdr: Self(16, width: 12, height: 10)
            case .astc_12x12_srgb, .astc_12x12_ldr, .astc_12x12_hdr: Self(16, width: 12, height: 12)
            default: nil
            }
        switch layout {
        case let layout?: self = layout
        case nil: return nil
        }
    }
}

struct TextureUpload {
    let block: PixelBlockLayout
    let bytesPerImage: Int
    let requiredBytes: Int

    init(device: any MTLDevice, destination: any MTLTexture, region: MTLRegion, slice: Int, level: Int, options: MTLBlitOption, bytesPerRow: Int, byteCount: Int) throws(DomainError<ImagingReason>) {
        let slices =
            switch destination.textureType {
            case .typeCube, .typeCubeArray: 6 * destination.arrayLength
            case .type1DArray, .type2DArray: destination.arrayLength
            default: 1
            }
        let compatible = destination.device === device && !destination.isFramebufferOnly && destination.sampleCount == 1 && destination.storageMode != .memoryless
        let validSubresource = (0..<destination.mipmapLevelCount).contains(level) && (0..<slices).contains(slice)
        let block: PixelBlockLayout =
            switch (compatible, validSubresource, PixelBlockLayout(format: destination.pixelFormat, options: options)) {
            case (true, true, let layout?): layout
            case (true, true, nil): throw .init(subject: "StageTile", reason: .invalidInput("Unsupported upload pixel format or blit option"))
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

        let rowBytes = (1 + (size.width - 1) / block.width) * block.bytes
        let rows = 1 + (size.height - 1) / block.height
        let maximumWidth =
            switch destination.textureType {
            case .typeTextureBuffer: destination.width
            case .type3D: 2_048
            default: 16_384
            }
        let maximumRowBytes = (1 + (maximumWidth - 1) / block.width) * block.bytes
        switch bytesPerRow {
        case rowBytes... where bytesPerRow <= maximumRowBytes && bytesPerRow.isMultiple(of: block.bytes): ()
        default: throw .init(subject: "StageTile", reason: .invalidInput("Row stride is too short, too large, or not aligned to a pixel block"))
        }
        let (imageBytes, imageOverflow) = bytesPerRow.multipliedReportingOverflow(by: rows)
        let (totalBytes, totalOverflow) = imageBytes.multipliedReportingOverflow(by: size.depth)
        switch (imageOverflow, totalOverflow) {
        case (false, false): ()
        default: throw .init(subject: "StageTile", reason: .invalidInput("Tile payload is too large"))
        }
        let requiredBytes = totalBytes - (bytesPerRow - rowBytes)
        switch byteCount {
        case requiredBytes...: ()
        default: throw .init(subject: "StageTile", reason: .invalidInput("Requires \(requiredBytes) bytes, received \(byteCount)"))
        }
        self.block = block
        self.requiredBytes = requiredBytes
        self.bytesPerImage = size.depth == 1 ? 0 : imageBytes
    }

    private static func fits(_ origin: Int, _ length: Int, limit: Int, block: Int) -> Bool {
        origin >= 0 && length > 0 && length <= limit && origin <= limit - length && origin.isMultiple(of: block) && (length.isMultiple(of: block) || origin == limit - length)
    }
}
