package import CoreGraphics
@unsafe @preconcurrency package import CoreImage
internal import Dispatch
internal import Encoding
internal import Foundation
package import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SIZES]

extension CGSize {
    package func fittedPixels(longestSide: Int) throws(RenderingError) -> (width: Int, height: Int) {
        try RenderingError.require(longestSide > 0 && width > 0 && height > 0 && width.isFinite && height.isFinite, .parameters)
        return try scaledPixels(by: min(1, CGFloat(longestSide) / max(width, height)))
    }

    func scaledPixels(by scale: CGFloat) throws(RenderingError) -> (width: Int, height: Int) {
        switch (Int(exactly: (width * scale).rounded()), Int(exactly: (height * scale).rounded())) {
        case (let w?, let h?): (max(1, w), max(1, h))
        default: throw .unmet(.region)
        }
    }
}

extension CGRect {
    var hasFinitePixels: Bool { size.width > 0 && size.height > 0 && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    package func finitePixelExtent() throws(RenderingError) -> (integral: CGRect, width: Int, height: Int) {
        try RenderingError.require(hasFinitePixels, .region)
        let rounded = integral
        return switch (Int(exactly: rounded.width), Int(exactly: rounded.height)) {
        case (let width?, let height?) where width > 0 && height > 0 && rounded.hasFinitePixels: (rounded, width, height)
        default: throw .unmet(.region)
        }
    }

    func selecting(_ topLeftRegion: CGRect?) -> CGRect {
        topLeftRegion.map { region in
            let local = region.hasFinitePixels ? region.intersection(CGRect(origin: .zero, size: size)).integral : .null
            return local.hasFinitePixels ? CGRect(x: minX + local.minX, y: maxY - local.maxY, width: local.width, height: local.height) : .null
        } ?? self
    }
}

extension CIImage {
    static func composite(_ images: ArraySlice<CIImage>) -> CIImage {
        let middle = images.startIndex + images.count / 2
        return switch images.count {
        case 0: .empty()
        case 1: images[images.startIndex]
        default: composite(images[..<middle]).composited(over: composite(images[middle...]))
        }
    }

    package func fitted(longestSide: Int) throws(RenderingError) -> (image: CIImage, width: Int, height: Int) {
        let bounds = try extent.finitePixelExtent().integral
        let (width, height) = try bounds.size.fittedPixels(longestSide: longestSide)
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        let transform = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
        let scale = CGAffineTransform(scaleX: target.width / bounds.width, y: target.height / bounds.height)
        let image = clampedToExtent().transformed(by: transform.concatenating(scale), highQualityDownsample: target.size != bounds.size)
        return (image.cropped(to: target), width, height)
    }
}

// --- [RENDERING]

extension CIRenderDestination { func store(in space: CGColorSpace?, alpha: CIRenderDestinationAlphaMode) { (colorSpace, alphaMode, isFlipped) = (space, alpha, true) } }

extension CIContext {
    package func floatPixels(
        of image: CIImage, in bounds: CGRect, colorSpace: CGColorSpace? = nil, alphaMode: CIRenderDestinationAlphaMode = .premultiplied
    ) async throws(RenderingError) -> [SIMD4<Float>] {
        try await samples(SIMD4<Float>.self, of: image, in: bounds, format: .RGBAf) { destination in destination.store(in: colorSpace, alpha: alphaMode) }
    }

    package func cgImage(
        of image: CIImage, in bounds: CGRect, format: CIFormat, colorSpace: CGColorSpace?, calculatesHDRStats: Bool = false, within memory: PixelBudget = .memory, holding held: Reservation? = nil
    ) async throws(RenderingError) -> CGImage {
        let (_, width, height) = try bounds.finitePixelExtent()
        let bytesPerPixel = try RenderingError.require(format.bytesPerPixel, or: .unmet(.parameters))
        let reservation = try await memory.reserve(memory.admit(width: width, height: height, bytesPerPixel: bytesPerPixel), unless: held)
        return try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) in
            defer { extendLifetime(reservation) }
            let rendered = createCGImage(image, from: bounds, format: format, colorSpace: colorSpace, deferred: false, calculateHDRStats: calculatesHDRStats)
            return try RenderingError.require(rendered, or: .renderFailed(nil))
        }
    }

    func rows(upTo most: Int, of image: CIImage, format: CIFormat, within memory: PixelBudget = .memory, configure: (CIRenderDestination) throws(RenderingError) -> Void) throws(RenderingError) -> Int
    {
        let (region, width, height) = try image.extent.finitePixelExtent()
        let stride = try memory.admit(width: width, height: 1, bytesPerPixel: RenderingError.require(format.bytesPerPixel, or: .unmet(.parameters)))
        let rows = max(1, min(most, height, memory.bytes / stride))
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: rows * stride, alignment: MemoryLayout<SIMD4<Float>>.alignment)
        defer { unsafe bytes.deallocate() }
        let destination = unsafe CIRenderDestination(bitmapData: bytes, width: width, height: rows, bytesPerRow: stride, format: format)
        try configure(destination)
        let strip = CGRect(x: region.minX, y: region.maxY - CGFloat(rows), width: region.width, height: CGFloat(rows))
        let megabytes = (try? estimateRender(image, from: strip, to: destination, at: .zero))?.plannedPeakMemory ?? 0
        return max(1, min(rows, Int(clamping: Int128(rows) * Int128(memory.bytes) / max(1, Int128(megabytes) * 1_000_000))))
    }

    func samples<Sample: BitwiseCopyable & Sendable>(
        _: Sample.Type, perPixel count: Int = 1, of image: CIImage, in bounds: CGRect, format: CIFormat, within memory: PixelBudget = .memory, holding held: Reservation? = nil,
        configure: @escaping @Sendable (CIRenderDestination) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> [Sample] {
        let (region, width, height) = try bounds.finitePixelExtent()
        let stride = try RenderingError.require(format.bytesPerPixel, or: .unmet(.parameters))
        try RenderingError.require(Int128(count) * Int128(MemoryLayout<Sample>.stride) == Int128(stride), .parameters)
        let reservation = try await memory.reserve(memory.admit(width: width, height: height, bytesPerPixel: stride), unless: held)
        return try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) in
            defer { extendLifetime(reservation) }
            return try RenderingError.bridging(as: RenderingError.renderFailed) {
                try unsafe [Sample](unsafeUninitializedCapacity: width * height * count) { samples, initialized in
                    let destination = unsafe CIRenderDestination(
                        bitmapData: UnsafeMutableRawPointer(samples.baseAddress.unsafelyUnwrapped), width: width, height: height, bytesPerRow: width * stride, format: format)
                    try configure(destination)
                    _ = try startTask(toRender: image, from: region, to: destination, at: .zero).waitUntilCompleted()
                    initialized = width * height * count
                }
            }
        }
    }
}
