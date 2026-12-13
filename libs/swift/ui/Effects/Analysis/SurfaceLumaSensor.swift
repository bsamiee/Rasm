public import CoreGraphics
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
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
    public struct Configuration: Equatable, Sendable {
        public var maxAnalysisDimension: Int
        public var threadgroupExtent: Int

        public static let standard = Self()

        public init(maxAnalysisDimension: Int = 256, threadgroupExtent: Int = 16) {
            self.maxAnalysisDimension = max(1, maxAnalysisDimension)
            self.threadgroupExtent = max(1, threadgroupExtent)
        }
    }

    public enum Sampling: Sendable {
        case bounded
        case exact
    }

    public struct Pixels: Sendable {
        public enum Alpha: UInt32, Sendable {
            case premultiplied
            case straight
            case opaque
        }

        public let space: PixelColorSpace
        public let alpha: Alpha

        public init(space: PixelColorSpace = .extendedLinearSRGB, alpha: Alpha = .premultiplied) {
            self.space = space
            self.alpha = alpha
        }
    }

    // --- [STATE]

    public static let defaultMaxAnalysisDimension = Configuration.standard.maxAnalysisDimension

    public let maxAnalysisDimension: Int
    private let threadgroupExtent: Int
    private let renderer: Renderer

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), maxAnalysisDimension: Int = defaultMaxAnalysisDimension) throws(RenderingError) {
        try self.init(device: device, configuration: Configuration(maxAnalysisDimension: maxAnalysisDimension))
    }

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), configuration: Configuration) throws(RenderingError) {
        renderer =
            switch device {
            case let device?: try Renderer.shared(for: device)
            case nil: throw .init(.metal4Unsupported)
            }
        self.maxAnalysisDimension = configuration.maxAnalysisDimension
        self.threadgroupExtent = configuration.threadgroupExtent
    }

    // --- [ANALYSIS]

    internal static func analysisDimensions(width: Int, height: Int, limit: Int) -> (width: Int, height: Int)? {
        let scale = min(1, Double(limit) / Double(max(width, height, 1)))
        let scaled = SIMD2(Double(width), Double(height)) * scale
        return switch min(width, height, limit) {
        case 1...: (max(1, Int(exactly: scaled.x.rounded()) ?? limit), max(1, Int(exactly: scaled.y.rounded()) ?? limit))
        default: nil
        }
    }

    @concurrent public func polarity(
        of texture: any MTLTexture, pixels: Pixels = .init(), sampling: Sampling = .bounded, hysteresis: LumaHysteresis = LumaHysteresis()
    ) async throws(RenderingError) -> ColorScheme? { try await measureLuminance(of: texture, pixels: pixels, sampling: sampling).map(hysteresis.resolved(for:)) }

    @concurrent public func polarity(of image: CGImage, sampling: Sampling = .bounded, hysteresis: LumaHysteresis = LumaHysteresis()) async throws(RenderingError) -> ColorScheme? {
        try await measureLuminance(of: image, sampling: sampling).map(hysteresis.resolved(for:))
    }

    @concurrent public func measureLuminance(of texture: any MTLTexture, pixels: Pixels = .init(), sampling: Sampling = .bounded) async throws(RenderingError) -> Double? {
        switch texture.textureType {
        case _ where texture.device !== renderer.device: throw .init(.unmet(.sameDevice))
        case .type2D where !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)): try await reduce(texture, pixels: pixels, sampling: sampling)
        case .type2D: throw .init(.unmet(.textureUsage(texture.usage)))
        case let type: throw .init(.unmet(.textureType(type)))
        }
    }

    @concurrent public func measureLuminance(of image: CGImage, sampling: Sampling = .bounded) async throws(RenderingError) -> Double? {
        let limit = sampling == .exact ? max(image.width, image.height) : maxAnalysisDimension
        let (width, height) =
            switch Self.analysisDimensions(width: image.width, height: image.height, limit: limit) {
            case let size?: size
            case nil: throw RenderingError(.unmet(.parameters))
            }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let raster = unsafe CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, space: PixelColorSpace.extendedLinearSRGB.cgColorSpace,
            bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little))
        let (context, pixels, texture) =
            switch unsafe (raster, raster?.data, renderer.device.makeTexture(descriptor: descriptor)) {
            case (let context?, let pixels?, let texture?): unsafe (context, pixels, texture)
            case (_, _, .some): throw .init(.unavailable(.bitmapContext(width: width, height: height)))
            case (_, _, nil): throw .init(.unavailable(.texture(width: width, height: height)))
            }
        context.interpolationQuality = .high
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        withExtendedLifetime(context) { unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: context.bytesPerRow) }
        return try await reduce(texture, pixels: .init(), sampling: .exact)
    }

    private func reduce(_ texture: any MTLTexture, pixels: Pixels, sampling: Sampling) async throws(RenderingError) -> Double? {
        let extent = (width: texture.width, height: texture.height)
        let grid = sampling == .bounded ? Self.analysisDimensions(width: extent.width, height: extent.height, limit: maxAnalysisDimension) ?? extent : extent
        let controls = SIMD4(UInt32(grid.width), UInt32(grid.height), UInt32(pixels.space.textureEncoding(texture.pixelFormat)), pixels.alpha.rawValue)
        let result: any MTLBuffer =
            switch renderer.device.makeBuffer(length: MemoryLayout<LumaReduceResult>.stride, options: .storageModeShared) {
            case let buffer?: buffer
            case nil: throw .init(.unavailable(.buffer(bytes: MemoryLayout<LumaReduceResult>.stride)))
            }
        unsafe result.contents().storeBytes(of: LumaReduceResult(), as: LumaReduceResult.self)
        let pass = EffectLibrary.pass(
            "surface_luma_reduce", textures: [texture], buffers: [.buffer(result), .value(controls)],
            grid: .threads(MTLSize(width: grid.width, height: grid.height, depth: 1), threadsPerThreadgroup: MTLSize(width: threadgroupExtent, height: threadgroupExtent, depth: 1)))
        _ = try await renderer.run([pass], bundle: EffectLibrary.bundle)
        let reduced = unsafe UnsafeRawPointer(result.contents()).load(as: LumaReduceResult.self)
        return reduced.sumWeight > 0 ? Double(reduced.sumLuma) / Double(reduced.sumWeight) : nil
    }
}
