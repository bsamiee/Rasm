public import CoreGraphics
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import ShaderLayout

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
                case (.dark, highThreshold...): .light
                case (.light, ...lowThreshold): .dark
                default: polarity
            }
        return polarity
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor SurfaceLumaSensor {
    // --- [CONSTANTS]

    public static let defaultMaxAnalysisDimension = 256

    // --- [STATE]

    public nonisolated let device: any MTLDevice
    public nonisolated let maxAnalysisDimension: Int
    private let frameRing: FrameRing
    private let pipelineLibrary: PipelineLibrary

    public init(
        device: any MTLDevice,
        maxAnalysisDimension: Int = defaultMaxAnalysisDimension,
    ) throws(MetalPipelineError) {
        self.device = device
        self.maxAnalysisDimension = max(1, maxAnalysisDimension)
        self.frameRing = try FrameRing(device: device, depth: .double, label: "Effects.SurfaceLumaSensor")
        self.pipelineLibrary = try PipelineLibrary(device: device)
    }

    public init?(maxAnalysisDimension: Int = defaultMaxAnalysisDimension) {
        guard let resolvedDevice = MTLCreateSystemDefaultDevice() else { return nil }
        do {
            try self.init(device: resolvedDevice, maxAnalysisDimension: maxAnalysisDimension)
        } catch {
            return nil
        }
    }

    // --- [ANALYSIS]

    public func measureLuminance(of texture: any MTLTexture) async throws(MetalPipelineError) -> Double? {
        guard texture.device === device else {
            throw MetalPipelineError(subject: "Effects.SurfaceLumaSensor", reason: .invalidPassUsage("Texture belongs to a different device"))
        }
        guard texture.textureType == .type2D, !texture.isFramebufferOnly, texture.usage.isEmpty || texture.usage.contains(.shaderRead) else {
            throw MetalPipelineError(subject: "Effects.SurfaceLumaSensor", reason: .invalidPassUsage("Luma analysis requires a shader-readable 2D texture"))
        }
        let pipeline = try await pipelineLibrary.computePipeline(functionName: "surface_luma_reduce")
        guard let resultBuffer = device.makeBuffer(length: MemoryLayout<rasm_luma_reduce_result>.stride, options: .storageModeShared) else {
            throw MetalPipelineError(subject: "Effects.SurfaceLumaSensor", reason: .resourceCreationFailed("Luma result buffer"))
        }
        unsafe resultBuffer.contents().storeBytes(of: rasm_luma_reduce_result(), as: rasm_luma_reduce_result.self)
        let slot = try await frameRing.acquireSlot()
        let submissionID = try frameRing.submit(slot, label: "Effects.SurfaceLumaSensor") { graph throws(MetalPipelineError) in
            let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: 1))
            let writer = ArgumentTableWriter(table: table)
            writer.setTexture(texture, at: 0, residency: &graph.residency)
            writer.setBuffer(resultBuffer, at: 0, residency: &graph.residency)
            let usages = [
                PassResourceUsage(resource: ResourceID(0), access: .read(stages: .dispatch)),
                PassResourceUsage(resource: ResourceID(1), access: .readWrite(stages: .dispatch)),
            ]
            try graph.computePass(label: "Effects.SurfaceLumaSensor", usages: usages) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchThreads(
                    MTLSize(width: texture.width, height: texture.height, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1),
                )
            }
        }
        _ = try await frameRing.awaitCompletion(submissionID)
        let reduced = unsafe UnsafeRawPointer(resultBuffer.contents()).load(as: rasm_luma_reduce_result.self)
        return reduced.sum_weight > 0 ? Double(reduced.sum_luma) / Double(reduced.sum_weight) : nil
    }

    public func measureLuminance(of image: CGImage) async throws(MetalPipelineError) -> Double? {
        guard let sampledSize = Self.analysisDimensions(width: image.width, height: image.height, limit: maxAnalysisDimension) else {
            return nil
        }
        guard
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let cgContext = unsafe CGContext(
                data: nil,
                width: sampledSize.width,
                height: sampledSize.height,
                bitsPerComponent: 8,
                bytesPerRow: sampledSize.width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            )
        else {
            throw MetalPipelineError(subject: "Effects.SurfaceLumaSensor", reason: .resourceCreationFailed("Luma raster context"))
        }
        cgContext.interpolationQuality = .low
        cgContext.setBlendMode(.copy)
        cgContext.draw(image, in: CGRect(x: 0, y: 0, width: sampledSize.width, height: sampledSize.height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: sampledSize.width,
            height: sampledSize.height,
            mipmapped: false,
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor), let data = unsafe cgContext.data else {
            throw MetalPipelineError(subject: "Effects.SurfaceLumaSensor", reason: .resourceCreationFailed("Luma raster texture"))
        }
        withExtendedLifetime(cgContext) {
            unsafe texture.replace(
                region: MTLRegionMake2D(0, 0, sampledSize.width, sampledSize.height),
                mipmapLevel: 0,
                withBytes: data,
                bytesPerRow: cgContext.bytesPerRow,
            )
        }
        return try await measureLuminance(of: texture)
    }

    internal static func analysisDimensions(width: Int, height: Int, limit: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0, limit > 0 else { return nil }
        let longest = max(width, height)
        guard longest > limit else { return (width, height) }
        let scale = Double(limit) / Double(longest)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }
}
