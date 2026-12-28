internal import Concurrency
package import CoreGraphics
@unsafe @preconcurrency package import CoreImage
internal import Dispatch
internal import Foundation
@unsafe @preconcurrency package import Metal
package import Rendering

// --- [VALUES] --------------------------------------------------------------------------

enum ImagingContextCache {
    static let renders = FrameSchedule(depth: 3, limit: .seconds(10), access: .process)
    static let displayP3 = context(.extendedLinearDisplayP3)
    static let linearSRGBUnpremultiplied = context(.extendedLinearSRGB, premultiplied: false)
    private static let deepDisplayP3 = context(.extendedLinearDisplayP3, format: .RGBAf)

    static func displayP3(for layout: BitmapLayout) -> CIContext {
        switch layout.depth {
        case .byte, .half: displayP3
        case .short, .float: deepDisplayP3
        }
    }

    private static func context(_ space: PixelColorSpace, format: CIFormat = .RGBAh, premultiplied: Bool = true) -> CIContext {
        let options: [CIContextOption: Any?] = [
            .workingColorSpace: space.cgColorSpace, .workingFormat: format.rawValue, .cacheIntermediates: false,
            .useSoftwareRenderer: MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) != true, .outputPremultiplied: premultiplied
        ]
        return CIContext(options: options.compactMapValues { $0 })
    }
}

// --- [SIZES] ---------------------------------------------------------------------------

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
    var hasFinitePixels: Bool { !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    package func finitePixelExtent() throws(RenderingError) -> (integral: CGRect, width: Int, height: Int) {
        try RenderingError.require(hasFinitePixels, .region)
        let rounded = integral
        return switch (Int(exactly: rounded.width), Int(exactly: rounded.height)) {
        case (let width?, let height?) where width > 0 && height > 0 && rounded.hasFinitePixels: (rounded, width, height)
        default: throw .unmet(.region)
        }
    }
}

extension CIImage {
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

// --- [RENDERING] -----------------------------------------------------------------------

extension CIContext {
    func samples<Sample: BitwiseCopyable & Sendable>(
        _: Sample.Type, perPixel count: Int = 1, of image: CIImage, in bounds: CGRect, format: CIFormat, within memory: PixelBudget = .memory,
        configure: @escaping @Sendable (CIRenderDestination) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> [Sample] {
        let (region, width, height) = try bounds.finitePixelExtent()
        let stride = count * MemoryLayout<Sample>.stride
        try memory.admit(width: width, height: height, bytesPerPixel: stride)
        return try await ImagingContextCache.renders.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) in
            try RenderingError.bridging(as: RenderingError.renderFailed) {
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

    package func floatPixels(
        of image: CIImage, in bounds: CGRect, colorSpace: CGColorSpace? = nil, alphaMode: CIRenderDestinationAlphaMode = .premultiplied
    ) async throws(RenderingError) -> [SIMD4<Float>] {
        try await samples(SIMD4<Float>.self, of: image, in: bounds, format: .RGBAf) { destination in
            destination.alphaMode = alphaMode
            destination.colorSpace = colorSpace
            destination.isFlipped = true
        }
    }

    package func cgImage(
        of image: CIImage, in bounds: CGRect, format: CIFormat, colorSpace: CGColorSpace?, calculatesHDRStats: Bool = false, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        let (_, width, height) = try bounds.finitePixelExtent()
        try memory.admit(width: width, height: height, bytesPerPixel: format.bytesPerPixel)
        return try await ImagingContextCache.renders.run(on: .global(qos: .userInitiated)) { [self] () throws(RenderingError) in
            switch createCGImage(image, from: bounds, format: format, colorSpace: colorSpace, deferred: false, calculateHDRStats: calculatesHDRStats) {
            case let rendered?: rendered
            case nil: throw .renderFailed(nil)
            }
        }
    }

    package func render(
        _ image: CIImage, to texture: any MTLTexture, bounds: CGRect?, on queue: any MTLCommandQueue, configure: (CIRenderDestination) throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        try RenderingError.require(texture.device === queue.device, .sameDevice)
        try RenderingError.require(texture.textureType == .type2D, .textureType(.type2D))
        try RenderingError.require(!texture.isFramebufferOnly && texture.storageMode != .memoryless, .parameters)
        let target = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let region = bounds ?? (image.extent.hasFinitePixels ? CGRect(origin: image.extent.integral.origin, size: target.size) : target)
        let source = try region.finitePixelExtent().integral
        try RenderingError.require(source.width <= target.width && source.height <= target.height, .region)
        try await ImagingContextCache.renders.run { finish throws(RenderingError) in
            let commands =
                switch queue.makeCommandBuffer() {
                case let buffer?: buffer
                case nil: throw RenderingError.renderFailed(nil)
                }
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commands)
            try configure(destination)
            _ = try RenderingError.bridging(as: RenderingError.renderFailed) { try startTask(toRender: image, from: source, to: destination, at: .zero) }
            commands.addCompletedHandler { [self] commands in
                withExtendedLifetime((self, queue, image, texture)) { finish(.init(start: commands.gpuStartTime, end: commands.gpuEndTime, error: commands.error as NSError?)) }
            }
            commands.commit()
        }
        try RenderingError.checkCancellation()
    }
}

extension CIFormat {
    fileprivate var bytesPerPixel: Int {
        switch self {
        case .RGBAf: 16
        case .RGBAh, .RGBA16, .LAf: 8
        case .LA8, .L16, .Lh: 2
        case .L8: 1
        default: 4
        }
    }
}
