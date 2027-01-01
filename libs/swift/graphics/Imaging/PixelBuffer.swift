internal import CoreVideo
internal import IOSurface
internal import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CVPixelFormatType {
    fileprivate var layouts: [CVPixelFormatDescription.PixelLayout] {
        switch CVPixelFormatDescription.Registry.shared[self]?.planeConfiguration {
        case .nonPlanar(let plane)?: [plane]
        case .planar(let planes)?: planes
        default: []
        }
    }

    var componentDepth: Int? {
        let planes = layouts
        let depths = planes.enumerated().compactMap { index, layout in layout.bitsPerComponent ?? plane(at: index)?.depth }
        return planes.isEmpty ? plane(at: 0)?.depth : depths.count == planes.count ? depths.min() : nil
    }

    func plane(at plane: Int) -> (format: MTLPixelFormat, depth: Int)? {
        switch (rawValue, plane) {
        case (kCVPixelFormatType_32BGRA, 0): (.bgra8Unorm, 8)
        case (kCVPixelFormatType_ARGB2101010LEPacked, 0): (.bgr10a2Unorm, 10)
        case (kCVPixelFormatType_422YpCbCr8, 0), (kCVPixelFormatType_422YpCbCr_4A_8BiPlanar, 0): (.bgrg422, 8)
        case (kCVPixelFormatType_422YpCbCr8_yuvs, 0), (kCVPixelFormatType_422YpCbCr8FullRange, 0): (.gbgr422, 8)
        case (kCVPixelFormatType_32RGBA, 0): (.rgba8Unorm, 8)
        case (kCVPixelFormatType_64RGBALE, 0): (.rgba16Unorm, 16)
        case (kCVPixelFormatType_64RGBAHalf, 0): (.rgba16Float, 16)
        case (kCVPixelFormatType_128RGBAFloat, 0): (.rgba32Float, 32)
        case (kCVPixelFormatType_OneComponent8, 0), (kCVPixelFormatType_422YpCbCr_4A_8BiPlanar, 1), (kCVPixelFormatType_420YpCbCr8Planar, 0...2), (kCVPixelFormatType_420YpCbCr8PlanarFullRange, 0...2):
            (.r8Unorm, 8)
        case (kCVPixelFormatType_TwoComponent8, 0): (.rg8Unorm, 8)
        case (kCVPixelFormatType_OneComponent10, 0): (.r16Unorm, 10)
        case (kCVPixelFormatType_OneComponent12, 0): (.r16Unorm, 12)
        case (kCVPixelFormatType_OneComponent16, 0): (.r16Unorm, 16)
        case (kCVPixelFormatType_TwoComponent16, 0): (.rg16Unorm, 16)
        case (kCVPixelFormatType_OneComponent16Half, 0), (kCVPixelFormatType_DepthFloat16, 0), (kCVPixelFormatType_DisparityFloat16, 0): (.r16Float, 16)
        case (kCVPixelFormatType_OneComponent32Float, 0), (kCVPixelFormatType_DepthFloat32, 0), (kCVPixelFormatType_DisparityFloat32, 0): (.r32Float, 32)
        case (kCVPixelFormatType_TwoComponent16Half, 0): (.rg16Float, 16)
        case (kCVPixelFormatType_TwoComponent32Float, 0): (.rg32Float, 32)
        case (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 0...1), (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 0...1), (kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, 0...1),
            (kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, 0...1), (kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, 0...1), (kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, 0...1),
            (kCVPixelFormatType_420YpCbCr8VideoRange_8A_TriPlanar, 0...2):
            (plane == 1 ? .rg8Unorm : .r8Unorm, 8)
        case (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 0...1), (kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, 0...1), (kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, 0...1),
            (kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, 0...1), (kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, 0...1), (kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, 0...1):
            (plane == 1 ? .rg16Unorm : .r16Unorm, 10)
        case (kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, 0...1), (kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, 0...1), (kCVPixelFormatType_444YpCbCr16VideoRange_16A_TriPlanar, 0...2):
            (plane == 1 ? .rg16Unorm : .r16Unorm, 16)
        default: nil
        }
    }
}

extension CVPixelBufferCreationAttributes {
    var estimatedBytes: Int128 {
        let limit = Int128(Int.max) + 1
        let planes = pixelFormatType.layouts
        let padding = extendedPixels ?? .zero
        let width = min(limit, max(0, Int128(size.width) + Int128(padding.left) + Int128(padding.right)))
        let height = min(limit, max(0, Int128(size.height) + Int128(padding.top) + Int128(padding.bottom)))
        let row = IOSurfaceGetPropertyAlignment(planes.count > 1 ? kIOSurfacePlaneBytesPerRow : kIOSurfaceBytesPerRow)
        let offset = IOSurfaceGetPropertyAlignment(kIOSurfacePlaneOffset)
        func blocks(_ length: Int128, of unit: Int128) -> Int128 { unit > 1 ? (length + unit - 1) / unit : length }
        func aligned(_ length: Int128, to alignment: Int) -> Int128 {
            let unit = Int128(max(1, alignment))
            return min(limit, blocks(length, of: unit) * unit)
        }
        let bytes = planes.reduce(Int128.zero) { start, plane in
            let across = blocks(width, of: Int128(plane.subsampling.horizontal) * Int128(plane.blockSize.width))
            let down = blocks(height, of: Int128(plane.subsampling.vertical) * Int128(plane.blockSize.height))
            let packed = blocks(across * Int128(max(0, plane.bitsPerBlock)), of: Int128(UInt8.bitWidth))
            let pitch = aligned(packed, to: max(row, bytesPerRowAlignment ?? row))
            return aligned(start, to: max(offset, planeAlignment ?? offset)) + pitch * down
        }
        return aligned(max(bytes, width * height), to: IOSurfaceGetPropertyAlignment(kIOSurfaceAllocSize))
    }
}

extension CVPixelBufferRepresentable where Self: ~Copyable {
    var allocatedBytes: Int128 {
        withUnsafeBackingIOSurfaceIfPresent { surface in Int128(surface.allocationSize) }
            ?? planeProperties.reduce(Int128.zero) { total, plane in total + Int128(plane.bytesPerRow) * Int128(plane.size.height) }
    }
}
