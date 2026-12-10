public import CoreGraphics
@unsafe @preconcurrency public import Metal
internal import MetalPipeline
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceLumaPolarity: String, Hashable, CaseIterable, Sendable {
    case light
    case dark
}

// --- [MODELS] --------------------------------------------------------------------------

public struct LumaHysteresis: Equatable, Sendable {
    public let lowThreshold: Double
    public let highThreshold: Double
    public private(set) var polarity: SurfaceLumaPolarity

    public init(
        initial: SurfaceLumaPolarity = .dark,
        lowThreshold: Double = 0.4,
        highThreshold: Double = 0.6,
    ) {
        let clampedLow = min(max(lowThreshold, 0), 1)
        let clampedHigh = max(clampedLow, min(max(highThreshold, 0), 1))
        self.polarity = initial
        self.lowThreshold = clampedLow
        self.highThreshold = clampedHigh
    }

    public mutating func update(luminance: Double) -> SurfaceLumaPolarity {
        guard luminance.isFinite else { return polarity }
        polarity =
            switch (polarity, luminance) {
                case (.dark, highThreshold...):
                    .light
                case (.light, ...lowThreshold):
                    .dark
                default:
                    polarity
            }
        return polarity
    }
}

private struct LumaReduceResult: BitwiseCopyable {
    var sumLumaFixed: UInt32
    var sumWeightFixed: UInt32
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class SurfaceLumaSensor: Sendable {
    public nonisolated let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLComputePipelineState
    private let resultBuffer: any MTLBuffer
    private let executionLock: Mutex<Void> = Mutex(())

    public init?(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) {
        guard
            let resolvedDevice = device,
            case .success(let library) = Result(catching: { () throws(MetalPipelineError) in
                try EffectLibrary.makeMetalLibrary(device: resolvedDevice)
            }),
            let function = library.makeFunction(name: "surface_luma_reduce"),
            case .success(let pipeline) = Result(catching: {
                try resolvedDevice.makeComputePipelineState(function: function)
            }),
            let queue = resolvedDevice.makeCommandQueue(),
            let buffer = resolvedDevice.makeBuffer(length: MemoryLayout<LumaReduceResult>.stride, options: .storageModeShared)
        else { return nil }
        self.device = resolvedDevice
        self.queue = queue
        self.pipeline = pipeline
        self.resultBuffer = buffer
    }

    public func measureLuminance(of texture: any MTLTexture) -> Double? {
        guard texture.width > 0, texture.height > 0 else { return nil }
        return executionLock.withLock { _ in
            unsafe resultBuffer.contents().storeBytes(of: LumaReduceResult(sumLumaFixed: 0, sumWeightFixed: 0), as: LumaReduceResult.self)
            guard
                let commandBuffer = queue.makeCommandBuffer(),
                let encoder = commandBuffer.makeComputeCommandEncoder()
            else { return nil }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(texture, index: 0)
            encoder.setBuffer(resultBuffer, offset: 0, index: 0)
            let threadgroup = MTLSize(width: 16, height: 16, depth: 1)
            let threadgroups = MTLSize(
                width: (texture.width + threadgroup.width - 1) / threadgroup.width,
                height: (texture.height + threadgroup.height - 1) / threadgroup.height,
                depth: 1,
            )
            encoder.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadgroup)
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            let reduced = unsafe UnsafeRawPointer(resultBuffer.contents()).load(as: LumaReduceResult.self)
            guard reduced.sumWeightFixed > 0 else { return nil }
            return Double(reduced.sumLumaFixed) / Double(reduced.sumWeightFixed)
        }
    }

    public func measureLuminance(of image: CGImage) -> Double? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let cgContext = unsafe CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            )
        else { return nil }
        cgContext.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { rawBytes in
            guard let baseAddress = rawBytes.baseAddress else { return }
            unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: baseAddress, bytesPerRow: bytesPerRow)
        }
        return measureLuminance(of: texture)
    }
}
