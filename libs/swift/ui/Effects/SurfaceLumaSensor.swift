public import CoreGraphics
public import Errors
@unsafe @preconcurrency public import Metal
public import MetalPipeline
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
        polarity =
            switch luminance {
            case deadband.upperBound...: .light
            case ...deadband.lowerBound: .dark
            default: polarity
            }
        return polarity
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct SurfaceLumaSensor: Sendable {
    // --- [STATE]

    private static let label = "Effects.SurfaceLumaSensor"

    public let maxAnalysisDimension: Int
    private let frameRing: FrameRing

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), maxAnalysisDimension: Int = 256) throws(DomainError<MetalPipelineReason>) {
        frameRing =
            switch device {
            case let device?: try FrameRing(device: device, depth: .double, label: Self.label)
            case nil: throw .init(subject: Self.label, reason: .metal4Unsupported)
            }
        self.maxAnalysisDimension = max(1, maxAnalysisDimension)
    }

    // --- [ANALYSIS]

    @concurrent public func measureLuminance(of texture: any MTLTexture) async throws(DomainError<MetalPipelineReason>) -> Double? {
        switch texture.textureType {
        case _ where texture.device !== frameRing.device: throw .init(subject: Self.label, reason: .invalidPassUsage("Texture belongs to a different device"))
        case .type2D where !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)): try await reduce(texture)
        default: throw .init(subject: Self.label, reason: .invalidPassUsage("Luma analysis requires a shader-readable 2D texture"))
        }
    }

    @concurrent public func measureLuminance(of image: CGImage) async throws(DomainError<MetalPipelineReason>) -> Double? {
        let scale = min(1, Double(maxAnalysisDimension) / Double(max(image.width, image.height)))
        let (width, height) = (max(1, Int((Double(image.width) * scale).rounded())), max(1, Int((Double(image.height) * scale).rounded())))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let raster = CGColorSpace(name: CGColorSpace.sRGB).flatMap { space in
            unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        let (context, pixels, texture) =
            switch unsafe (raster, raster?.data, frameRing.device.makeTexture(descriptor: descriptor)) {
            case (let context?, let pixels?, let texture?): unsafe (context, pixels, texture)
            default: throw .init(subject: Self.label, reason: .resourceCreationFailed("Luma raster \(width)x\(height)"))
            }
        context.interpolationQuality = .low
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        withExtendedLifetime(context) { unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: context.bytesPerRow) }
        return try await reduce(texture)
    }

    private func reduce(_ texture: any MTLTexture) async throws(DomainError<MetalPipelineReason>) -> Double? {
        let pipeline = try EffectLibrary.cachedComputePipeline(functionName: "surface_luma_reduce", subject: Self.label, device: frameRing.device)
        let result: any MTLBuffer =
            switch frameRing.device.makeBuffer(length: MemoryLayout<rasm_luma_reduce_result>.stride, options: .storageModeShared) {
            case let buffer?: buffer
            case nil: throw .init(subject: Self.label, reason: .resourceCreationFailed("Luma result buffer"))
            }
        let slot = try await frameRing.acquireSlot()
        let submission = try frameRing.submit(slot, label: Self.label) { graph throws(DomainError<MetalPipelineReason>) in
            let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: 1))
            let writer = ArgumentTableWriter(table: table)
            writer.setTexture(texture, at: 0, residency: &graph.residency)
            writer.setBuffer(result, at: 0, residency: &graph.residency)
            let usages = [
                PassResourceUsage(resource: ResourceID(texture), access: .read(stages: .dispatch)), PassResourceUsage(resource: ResourceID(result), access: .readWrite(stages: .dispatch))
            ]
            try graph.computePass(label: Self.label, usages: usages) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchThreads(MTLSize(width: texture.width, height: texture.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            }
        }
        _ = try await frameRing.awaitCompletion(submission)
        let reduced = unsafe UnsafeRawPointer(result.contents()).load(as: rasm_luma_reduce_result.self)
        return reduced.sum_weight > 0 ? Double(reduced.sum_luma) / Double(reduced.sum_weight) : nil
    }
}
