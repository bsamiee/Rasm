public import CoreGraphics
public import Encoding
public import Rendering
@unsafe @preconcurrency public import Metal
internal import ShaderLayout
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
    public enum Sampling: Sendable { case bounded, exact }

    public struct Pixels: Sendable {
        public enum Alpha: UInt32, Sendable { case premultiplied, straight, opaque }

        public let space: PixelColorSpace
        public let alpha: Alpha

        public init(space: PixelColorSpace = .extendedLinearSRGB, alpha: Alpha = .premultiplied) {
            self.space = space
            self.alpha = alpha
        }
    }

    // --- [STATE]

    private static let label = "Effects.SurfaceLumaSensor"
    public static let defaultMaxAnalysisDimension = 256

    public let maxAnalysisDimension: Int
    private let frameRing: FrameRing

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), maxAnalysisDimension: Int = defaultMaxAnalysisDimension) throws(DomainError<MetalPipelineReason>) {
        frameRing =
            switch device {
            case let device?: try Renderer.shared(for: device).offscreen
            case nil: throw .init(subject: Self.label, reason: .metal4Unsupported)
            }
        self.maxAnalysisDimension = max(1, maxAnalysisDimension)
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
    ) async throws(DomainError<MetalPipelineReason>) -> ColorScheme? { try await measureLuminance(of: texture, pixels: pixels, sampling: sampling).map(hysteresis.resolved(for:)) }

    @concurrent public func polarity(of image: CGImage, sampling: Sampling = .bounded, hysteresis: LumaHysteresis = LumaHysteresis()) async throws(DomainError<MetalPipelineReason>) -> ColorScheme? {
        try await measureLuminance(of: image, sampling: sampling).map(hysteresis.resolved(for:))
    }

    @concurrent public func measureLuminance(of texture: any MTLTexture, pixels: Pixels = .init(), sampling: Sampling = .bounded) async throws(DomainError<MetalPipelineReason>) -> Double? {
        switch texture.textureType {
        case _ where texture.device !== frameRing.device: throw .init(subject: Self.label, reason: .invalidPassUsage("Texture belongs to a different device"))
        case .type2D where !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)): try await reduce(texture, pixels: pixels, sampling: sampling)
        default: throw .init(subject: Self.label, reason: .invalidPassUsage("Luma analysis requires a shader-readable 2D texture"))
        }
    }

    @concurrent public func measureLuminance(of image: CGImage, sampling: Sampling = .bounded) async throws(DomainError<MetalPipelineReason>) -> Double? {
        let limit = sampling == .exact ? max(image.width, image.height) : maxAnalysisDimension
        let (width, height) =
            switch Self.analysisDimensions(width: image.width, height: image.height, limit: limit) {
            case let size?: size
            case nil: throw DomainError<MetalPipelineReason>(subject: Self.label, reason: .invalidPassUsage("Luma analysis requires a nonempty image"))
            }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let raster = PixelColorSpace.extendedLinearSRGB.cgColorSpace.flatMap { space in
            let bitmap = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            return unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, space: space, bitmapInfo: bitmap)
        }
        let (context, pixels, texture) =
            switch unsafe (raster, raster?.data, frameRing.device.makeTexture(descriptor: descriptor)) {
            case (let context?, let pixels?, let texture?): unsafe (context, pixels, texture)
            default: throw .init(subject: Self.label, reason: .resourceCreationFailed("Luma raster \(width)x\(height)"))
            }
        context.interpolationQuality = .high
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        withExtendedLifetime(context) { unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: context.bytesPerRow) }
        return try await reduce(texture, pixels: .init(), sampling: .exact)
    }

    private func reduce(_ texture: any MTLTexture, pixels: Pixels, sampling: Sampling) async throws(DomainError<MetalPipelineReason>) -> Double? {
        let pipeline = try EffectLibrary.computePipeline("surface_luma_reduce", device: frameRing.device)
        let extent = (width: texture.width, height: texture.height)
        let grid = sampling == .bounded ? Self.analysisDimensions(width: extent.width, height: extent.height, limit: maxAnalysisDimension) ?? extent : extent
        let controls = SIMD4(UInt32(grid.width), UInt32(grid.height), UInt32(pixels.space.textureEncoding(texture.pixelFormat)), pixels.alpha.rawValue)
        let result: any MTLBuffer =
            switch frameRing.device.makeBuffer(length: MemoryLayout<LumaReduceResult>.stride, options: .storageModeShared) {
            case let buffer?: buffer
            case nil: throw .init(subject: Self.label, reason: .resourceCreationFailed("Luma result buffer"))
            }
        unsafe result.contents().storeBytes(of: LumaReduceResult(), as: LumaReduceResult.self)
        let submission = try await frameRing.submit(label: Self.label) { graph throws(DomainError<MetalPipelineReason>) in
            let constants = try graph.scratch.allocate(controls)
            let table = try graph.argumentTable(buffers: [.buffer(result), .address(constants.gpuAddress)], textures: [texture])
            let usages = [PassResourceUsage(resource: texture, access: .read(stages: .dispatch)), PassResourceUsage(resource: result, access: .readWrite(stages: .dispatch))]
            try graph.computePass(label: Self.label, usages: usages) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchThreads(MTLSize(width: grid.width, height: grid.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            }
        }
        _ = try await frameRing.awaitCompletion(submission)
        let reduced = unsafe UnsafeRawPointer(result.contents()).load(as: LumaReduceResult.self)
        return reduced.sumWeight > 0 ? Double(reduced.sumLuma) / Double(reduced.sumWeight) : nil
    }
}
