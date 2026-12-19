public import CoreGraphics
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct LumaHysteresis: Equatable, Sendable {
    public let deadband: ClosedRange<Double>
    public private(set) var polarity: ColorScheme

    public init(initial: ColorScheme = .dark, deadband: ClosedRange<Double> = 0.4...0.6) {
        self.deadband = deadband.clamped(to: 0...1)
        polarity = initial
    }

    public mutating func update(luminance: Double) -> ColorScheme {
        polarity = resolved(for: luminance)
        return polarity
    }

    public func resolved(for luminance: Double) -> ColorScheme {
        switch luminance {
        case deadband.upperBound...: .light
        case ...deadband.lowerBound: .dark
        default: polarity
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct SurfaceLumaSensor: Sendable {
    public enum Sampling: Sendable {
        case bounded
        case exact
    }

    // --- [STATE]

    public let maxAnalysisDimension: Int
    private let threadsPerThreadgroup: MTLSize?
    private let renderer: Renderer

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), maxAnalysisDimension: Int = 256, threadsPerThreadgroup: MTLSize? = nil) throws(RenderingError) {
        renderer =
            switch device {
            case let device?: try Renderer.shared(for: device)
            case nil: throw .init(.metal4Unsupported)
            }
        self.maxAnalysisDimension = max(1, maxAnalysisDimension)
        self.threadsPerThreadgroup = threadsPerThreadgroup
    }

    // --- [ANALYSIS]

    @concurrent public func polarity(
        of texture: any MTLTexture, pixels: PixelEncoding = .init(space: .extendedLinearSRGB), sampling: Sampling = .bounded, hysteresis: LumaHysteresis = LumaHysteresis()
    ) async throws(RenderingError) -> ColorScheme? { try await measureLuminance(of: texture, pixels: pixels, sampling: sampling).map(hysteresis.resolved(for:)) }

    @concurrent public func polarity(of image: CGImage, sampling: Sampling = .bounded, hysteresis: LumaHysteresis = LumaHysteresis()) async throws(RenderingError) -> ColorScheme? {
        try await measureLuminance(of: image, sampling: sampling).map(hysteresis.resolved(for:))
    }

    @concurrent public func measureLuminance(
        of texture: any MTLTexture, pixels: PixelEncoding = .init(space: .extendedLinearSRGB), sampling: Sampling = .bounded
    ) async throws(RenderingError) -> Double? {
        switch texture.textureType {
        case _ where texture.device !== renderer.device: throw .init(.unmet(.sameDevice))
        case .type2D where !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)): try await reduce(texture, pixels: pixels, sampling: sampling)
        case .type2D: throw .init(.unmet(.textureUsage(texture.usage)))
        case let type: throw .init(.unmet(.textureType(type)))
        }
    }

    @concurrent public func measureLuminance(of image: CGImage, sampling: Sampling = .bounded) async throws(RenderingError) -> Double? {
        let device = renderer.device
        let limit = sampling == .exact ? max(image.width, image.height) : maxAnalysisDimension
        let (width, height) = try CGSize(width: image.width, height: image.height).fittedPixels(longestSide: limit)
        let extent = max(width, height)
        try RenderingError.require(extent <= device.maximumTexture2DExtent, .capacity(extent, limit: device.maximumTexture2DExtent))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let alignment = device.minimumLinearTextureAlignment(for: descriptor.pixelFormat)
        let pitch = (width * MemoryLayout<SIMD4<Float>>.stride + alignment - 1) / alignment * alignment
        let storage = try device.buffer(of: UInt8.self, count: pitch * height, options: .storageModeShared)
        let space = PixelColorSpace.extendedLinearSRGB
        let bitmap = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little)
        let context = space.cgColorSpace.flatMap { color in
            unsafe CGContext(data: storage.contents(), width: width, height: height, bitsPerComponent: MemoryLayout<Float>.size * UInt8.bitWidth, bytesPerRow: pitch, space: color, bitmapInfo: bitmap)
        }
        switch (context, storage.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: pitch)) {
        case (let canvas?, let texture?):
            canvas.setBlendMode(.copy)
            canvas.interpolationQuality = .high
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return try await reduce(texture, pixels: .init(space: space), sampling: .exact)
        case (nil, _): throw .init(.unreadableImage(nil))
        case (_, nil): throw .init(.unavailable(.texture(width: width, height: height)))
        }
    }

    private func reduce(_ texture: any MTLTexture, pixels: PixelEncoding, sampling: Sampling) async throws(RenderingError) -> Double? {
        let grid = try sampling == .bounded ? CGSize(width: texture.width, height: texture.height).fittedPixels(longestSide: maxAnalysisDimension) : (width: texture.width, height: texture.height)
        let record = LumaSamplingRecord(grid: SIMD2(UInt32(grid.width), UInt32(grid.height)), pixels: pixels.stored(in: texture.pixelFormat))
        let result = try renderer.device.buffer(copying: LumaReduceResult())
        let pass = EffectLibrary.pass(
            "surface_luma_reduce", textures: [texture], buffers: [.buffer(result), .value(record)],
            grid: .threads(MTLSize(width: grid.width, height: grid.height, depth: 1), threadsPerThreadgroup: threadsPerThreadgroup))
        _ = try await renderer.run([pass], bundle: EffectLibrary.bundle)
        let reduced = unsafe UnsafeRawPointer(result.contents()).load(as: LumaReduceResult.self)
        return reduced.sumWeight > 0 ? Double(reduced.sumLuma) / Double(reduced.sumWeight) : nil
    }
}
