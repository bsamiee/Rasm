internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
@unsafe @preconcurrency public import CoreVideo
public import Foundation
internal import Host
@unsafe @preconcurrency public import IOSurface
public import ImageIO
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MemoryPressure: Sendable {
    case warning
    case critical

    static func systemLevels() -> some AsyncSequence<Self, Never> & Sendable {
        SystemPressure.changes().compactMap { level -> Self? in
            switch (level.contains(.critical), level.contains(.warning)) {
            case (true, _): .critical
            case (false, true): .warning
            case (false, false): nil
            }
        }
    }
}

public enum PressurePolicy: Sendable {
    case manual
    case automatic
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageTexture: Sendable {
    public let texture: any MTLTexture
    public let colorSpace: CGColorSpace?
    public let orientation: CGImagePropertyOrientation
    public let alpha: PixelAlpha

    public init(_ texture: any MTLTexture, colorSpace: CGColorSpace?, orientation: CGImagePropertyOrientation, alpha: PixelAlpha) {
        self.texture = texture
        self.colorSpace = colorSpace
        self.orientation = orientation
        self.alpha = alpha
    }

    func image() throws(RenderingError) -> CIImage {
        let options: [CIImageOption: Any] = [.colorSpace: colorSpace.map { $0 as Any } ?? NSNull()]
        switch CIImage(mtlTexture: texture, options: options)?.oriented(orientation) {
        case let source?:
            return switch alpha {
            case .premultiplied: source
            case .straight: source.premultiplyingAlpha()
            case .opaque: source.settingAlphaOne(in: source.extent)
            }
        case nil: throw .init(.unreadableImage(nil))
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal final class PressureSubscription: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    deinit { stop() }

    func observe<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S, handler: @escaping @Sendable (MemoryPressure) async -> Void) -> Task<Void, Never> {
        let next = Task { await levels.prefix(while: { _ in !Task.isCancelled }).forEach(handler) }
        let previous = task.withLock { held in exchange(&held, with: next) }
        previous?.cancel()
        return next
    }

    func stop() { task.withLock { held in held.take() }?.cancel() }
}

actor PixelBufferTextureCache {
    private let cache: CVMetalTextureCache

    private init(cache: CVMetalTextureCache) { self.cache = cache }

    nonisolated static func makeContext(
        queue: any MTLCommandQueue, device: any MTLDevice, workingSpace: CGColorSpace?, label: String
    ) throws(RenderingError) -> (context: CIContext, cache: PixelBufferTextureCache) {
        var textureCache: CVMetalTextureCache?
        let status = unsafe CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        switch (status, textureCache) {
        case (kCVReturnSuccess, let cache?):
            var options: [CIContextOption: Any] = [.cacheIntermediates: false, .cvMetalTextureCache: cache, .name: label]
            options[.workingColorSpace] = workingSpace.map { $0 as Any }
            return (CIContext(mtlCommandQueue: queue, options: options), PixelBufferTextureCache(cache: cache))
        default: throw .init(.unavailable(.textureCache(status)))
        }
    }

    func makeTexture(
        from pixelBuffer: sending CVPixelBuffer, pixelFormat: MTLPixelFormat?, planeIndex: Int, fallback: MTLPixelFormat
    ) throws(RenderingError) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let planeCount = isPlanar ? CVPixelBufferGetPlaneCount(pixelBuffer) : 1
        let (width, height): (Int, Int) =
            switch planeIndex {
            case 0..<planeCount:
                isPlanar
                    ? (CVPixelBufferGetWidthOfPlane(pixelBuffer, planeIndex), CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex))
                    : (CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer))
            default: throw .init(.unmet(.parameters))
            }
        let format = pixelFormat ?? metalFormat(for: CVPixelBufferGetPixelFormatType(pixelBuffer), plane: planeIndex) ?? fallback
        var textureHandle: CVMetalTexture?
        let status =
            switch (width, height) {
            case (1..., 1...): unsafe CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, format, width, height, planeIndex, &textureHandle)
            default: throw .init(.unmet(.parameters))
            }
        switch (status, textureHandle, textureHandle.flatMap(CVMetalTextureGetTexture)) {
        case (kCVReturnSuccess, let handle?, let texture?): return (texture, handle)
        default: throw .init(.unavailable(status == kCVReturnSuccess ? .texture(width: width, height: height) : .textureCache(status)))
        }
    }

    func flush() { CVMetalTextureCacheFlush(cache, 0) }
}

final class ImageResources: Sendable {
    let queue: any MTLCommandQueue
    let context: CIContext
    let textureCache: PixelBufferTextureCache
    private let pressure = PressureSubscription()

    init(device: any MTLDevice, color: PixelContract, label: String) throws(RenderingError) {
        let queue: any MTLCommandQueue =
            switch device.makeCommandQueue() {
            case let queue?: queue
            case nil: throw .init(.renderFailed(nil))
            }
        queue.label = "\(label).Classic"
        let working = try color.colorSpace(for: .working)
        let resources = try PixelBufferTextureCache.makeContext(queue: queue, device: device, workingSpace: working, label: label)
        self.queue = queue
        self.context = resources.context
        self.textureCache = resources.cache
    }

    func observeSystemPressure() { _ = pressure.observe(MemoryPressure.systemLevels()) { [weak self] level in await self?.applyMemoryPressure(level) } }

    func applyMemoryPressure(_ level: MemoryPressure) async {
        await textureCache.flush()
        switch level {
        case .warning: context.reclaimResources()
        case .critical: context.clearCaches()
        }
    }
}

public final class ImagingQueue: Sendable {
    // --- [STATE]

    public let ring: FrameRing
    public let colorContract: PixelContract
    private let resources: ImageResources
    private let pressure = PressureSubscription()

    public var device: any MTLDevice { ring.device }
    public var classicQueue: any MTLCommandQueue { resources.queue }
    public var ciContext: CIContext { resources.context }

    fileprivate init(ring: FrameRing, colorContract: PixelContract, resources: ImageResources) {
        self.ring = ring
        self.colorContract = colorContract
        self.resources = resources
    }

    public convenience init(ring: FrameRing, colorContract: PixelContract = .sdr, pressurePolicy: PressurePolicy = .manual, label: String = "Imaging.ImagingQueue") throws(RenderingError) {
        let resources = try ImageResources(device: ring.device, color: colorContract, label: label)
        self.init(ring: ring, colorContract: colorContract, resources: resources)
        switch pressurePolicy {
        case .manual: ()
        case .automatic: observeSystemPressure()
        }
    }

    public convenience init(
        device: any MTLDevice, depth: RingDepth = .triple, colorContract: PixelContract = .sdr, pressurePolicy: PressurePolicy = .manual, label: String = "Imaging.ImagingQueue"
    ) throws(RenderingError) { try self.init(ring: FrameRing(device: device, depth: depth, label: "\(label).FrameRing"), colorContract: colorContract, pressurePolicy: pressurePolicy, label: label) }

    // --- [RENDERING]

    public func render(
        _ image: CIImage, to destinationTexture: any MTLTexture, bounds: CGRect? = nil, role: ColorRole = .working, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = [],
        dithered: Bool = true, highlights: HighlightMapping? = nil
    ) async throws(RenderingError) {
        try await waitForInput(producer, gpuWaits: gpuWaits)
        let output = try colorContract.outputImage(image, for: role, highlights: highlights)
        try await commit(renderCommandBuffer(output, to: destinationTexture, bounds: bounds, role: role, dithered: dithered))
    }

    public func toneMappedForDisplay(_ image: CIImage, displayHeadroom: Float? = nil, preferredDynamicRange: CIDynamicRangeOption? = nil) throws(RenderingError) -> CIImage {
        let headroom = displayHeadroom ?? colorContract.dynamicRange.effectiveHeadroom
        let supported: ClosedRange<Float> = 1...Float.greatestFiniteMagnitude
        try RenderingError.require(supported.contains(headroom), .headroom(supported))
        let measured: CIImage? =
            switch (image.contentHeadroom, image.contentAverageLightLevel) {
            case (supported, let mean) where mean > 0 && mean.isFinite: image
            default: ciContext.calculateHDRStats(for: image)
            }
        let filter = CIFilter.systemToneMap()
        filter.inputImage =
            switch measured {
            case let source?: source
            case nil: throw RenderingError(.unmet(.region))
            }
        filter.displayHeadroom = headroom
        filter.preferredDynamicRange = preferredDynamicRange ?? (colorContract.dynamicRange.isExtended ? .high : .standard)
        return switch filter.outputImage {
        case let mapped?: mapped
        case nil: throw RenderingError(.renderFailed(nil))
        }
    }

    fileprivate func waitForInput(_ producer: GPUSubmission?, gpuWaits: [QueueEventWait]) async throws(RenderingError) {
        _ = try await producer?.completion()
        try await ring.waitForEvents(gpuWaits)
    }

    private func renderCommandBuffer(_ image: CIImage, to destinationTexture: any MTLTexture, bounds: CGRect?, role: ColorRole, dithered: Bool) throws(RenderingError) -> any MTLCommandBuffer {
        try RenderingError.checkCancellation()
        try RenderingError.require(destinationTexture.device === device, .sameDevice)
        try RenderingError.require(destinationTexture.textureType == .type2D, .textureType(.type2D))
        try RenderingError.require(!destinationTexture.isFramebufferOnly && destinationTexture.storageMode != .memoryless, .parameters)
        let targetBounds = CGRect(x: 0, y: 0, width: destinationTexture.width, height: destinationTexture.height)
        let sourceRegion = bounds ?? (image.extent.hasFinitePixels ? CGRect(origin: image.extent.integral.origin, size: targetBounds.size) : targetBounds)
        let sourceBounds = try sourceRegion.finitePixelExtent().integral
        try RenderingError.require(sourceBounds.width <= targetBounds.width && sourceBounds.height <= targetBounds.height, .region)
        let commandBuffer: any MTLCommandBuffer =
            switch classicQueue.makeCommandBuffer() {
            case let buffer?: buffer
            case nil: throw .init(.renderFailed(nil))
            }
        let destination = CIRenderDestination(mtlTexture: destinationTexture, commandBuffer: commandBuffer)
        try colorContract.configureDestination(destination, for: role, dithered: dithered)
        _ = try RenderingError.bridging(as: RenderingError.Reason.renderFailed, { try ciContext.startTask(toRender: image, from: sourceBounds, to: destination, at: .zero) })
        return commandBuffer
    }

    private func commit(_ commandBuffer: any MTLCommandBuffer) async throws(RenderingError) {
        let result: Result<Void, RenderingError> = await withCheckedContinuation { continuation in
            commandBuffer.addCompletedHandler { completed in
                let result: Result<Void, RenderingError> =
                    switch completed.status {
                    case .completed: .success(())
                    default: .failure(.init(.renderFailed(completed.error as NSError?)))
                    }
                continuation.resume(returning: result)
            }
            commandBuffer.commit()
        }
        try result.get()
        try RenderingError.checkCancellation()
    }

    public func stageTile(
        bytes: RawSpan, bytesPerRow: Int, region: MTLRegion, to destinationTexture: any MTLTexture, slice: Int = 0, level: Int = 0, options: MTLBlitOption = [], label: String? = nil
    ) async throws(RenderingError) -> GPUSubmission {
        let upload = try TextureUpload(
            device: device, destination: destinationTexture, region: region, slice: slice, level: level, options: options, bytesPerRow: bytesPerRow, byteCount: bytes.byteCount)
        let submission = try await ring.submit(label: label ?? "Imaging.StageTile") { graph throws(RenderingError) in
            let payload = bytes.extracting(first: upload.requiredBytes)
            let staging: ScratchSlice =
                switch upload.block.bytes.nonzeroBitCount {
                case 1: try graph.scratch.allocate(bytes: payload, alignment: upload.block.bytes)
                default: try ScratchSlice(buffer: device.buffer(copying: Span<UInt8>(viewing: payload)), offset: 0, byteCount: payload.byteCount)
                }
            let usages = [PassResourceUsage(resource: staging.buffer, access: .read(stages: .blit)), PassResourceUsage(resource: destinationTexture, access: .write(stages: .blit))]
            try graph.computePass(label: "StageTileCopy", usages: usages) { pass in
                pass.encoder.copy(
                    sourceBuffer: staging.buffer, sourceOffset: staging.offset, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: upload.bytesPerImage, sourceSize: region.size,
                    destinationTexture: destinationTexture, destinationSlice: slice, destinationLevel: level, destinationOrigin: region.origin, options: options)
            }
        }
        _ = try await ring.awaitCompletion(submission)
        return submission
    }

    public func submitMetal4(
        label: String? = nil, after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], encode: (inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        let submission = try await ring.submit(label: label, after: producers, waitingFor: waitingFor, signaling: signaling, encode: encode)
        _ = try await ring.awaitCompletion(submission)
        return submission
    }

    public func createCGImage(from image: CIImage, bounds: CGRect? = nil, role: ColorRole = .working, highlights: HighlightMapping? = nil) throws(RenderingError) -> CGImage {
        let extent = try (bounds ?? image.extent).finitePixelExtent()
        let output = try colorContract.outputImage(image, for: role, highlights: highlights)
        switch role {
        case .mask: return try maskImage(output, bounds: extent.integral, width: extent.width, height: extent.height)
        case .working, .intermediate, .drawable:
            let space = try colorContract.colorSpace(for: role)
            let format = colorContract.ciFormat(for: role)
            let bitmapFormat = format == .RGB10 && colorContract.alphaMode(for: role) != .none ? CIFormat.RGBA16 : format
            let hdr = role == .drawable ? colorContract.dynamicRange.isExtended : colorContract.dynamicRange.isExtended || image.contentHeadroom > 1
            return switch ciContext.createCGImage(output, from: extent.integral, format: bitmapFormat, colorSpace: space, deferred: false, calculateHDRStats: hdr) {
            case let image?: image
            case nil: throw .init(.renderFailed(nil))
            }
        }
    }

    private func maskImage(_ image: CIImage, bounds: CGRect, width: Int, height: Int) throws(RenderingError) -> CGImage {
        let length: Int =
            switch width.multipliedFullWidth(by: height) {
            case (0, let bytes) where bytes <= UInt(Int.max): Int(bytes)
            default: throw .init(.unavailable(.bitmapContext(width: width, height: height)))
            }
        var bytes = Data(count: length)
        try RenderingError.bridging(
            as: RenderingError.Reason.renderFailed,
            {
                try unsafe bytes.withUnsafeMutableBytes { storage in
                    switch storage.baseAddress {
                    case let base?:
                        let destination = unsafe CIRenderDestination(bitmapData: base, width: width, height: height, bytesPerRow: width, format: colorContract.ciFormat(for: .mask))
                        try colorContract.configureDestination(destination, for: .mask)
                        _ = try ciContext.startTask(toRender: image, from: bounds, to: destination, at: .zero).waitUntilCompleted()
                    case nil: throw RenderingError(.unavailable(.bitmapContext(width: width, height: height)))
                    }
                }
            })
        let bitmap = CGDataProvider(data: bytes as CFData).flatMap { provider in
            unsafe CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(alpha: .none),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        return switch bitmap {
        case let image?: image
        case nil: throw .init(.renderFailed(nil))
        }
    }

    // --- [RESOURCES]

    public func makeTexture(
        width: Int, height: Int, role: ColorRole = .working, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storageMode: MTLStorageMode = .private
    ) throws(RenderingError) -> any MTLTexture {
        try makeTexture(width: width, height: height, pixelFormat: colorContract.pixelFormat(for: role), usage: usage, storageMode: storageMode, surface: nil)
    }

    public func makeTexture(from surface: IOSurfaceRef, pixelFormat: MTLPixelFormat? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws(RenderingError) -> any MTLTexture {
        let (width, height) =
            IOSurfaceGetPlaneCount(surface) > 0 ? (IOSurfaceGetWidthOfPlane(surface, 0), IOSurfaceGetHeightOfPlane(surface, 0)) : (IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface))
        let format = pixelFormat ?? metalFormat(for: IOSurfaceGetPixelFormat(surface), plane: 0) ?? colorContract.pixelFormat(for: .working)
        return try makeTexture(width: width, height: height, pixelFormat: format, usage: usage, storageMode: .shared, surface: surface)
    }

    private func makeTexture(width: Int, height: Int, pixelFormat: MTLPixelFormat, usage: MTLTextureUsage, storageMode: MTLStorageMode, surface: IOSurfaceRef?) throws(RenderingError) -> any MTLTexture
    {
        let limit = device.maximumTexture2DExtent
        try RenderingError.require(width > 0 && height > 0, .parameters)
        try RenderingError.require(max(width, height) <= limit, .capacity(max(width, height), limit: limit))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storageMode
        descriptor.usage = usage
        let texture: (any MTLTexture)? =
            switch surface {
            case let surface?: device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
            case nil: device.makeTexture(descriptor: descriptor)
            }
        return switch texture {
        case let texture?: texture
        case nil: throw .init(.unavailable(.texture(width: width, height: height)))
        }
    }

    public func makeMetalTexture(
        from pixelBuffer: sending CVPixelBuffer, pixelFormat: MTLPixelFormat? = nil, planeIndex: Int = 0
    ) async throws(RenderingError) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        try await resources.textureCache.makeTexture(from: pixelBuffer, pixelFormat: pixelFormat, planeIndex: planeIndex, fallback: colorContract.pixelFormat(for: .working))
    }

    public func flushTextureCache() async { await resources.textureCache.flush() }

    public func observeSystemPressure() { observePressure(MemoryPressure.systemLevels()) }

    @discardableResult public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in await self?.applyMemoryPressure(level) }
    }

    public func applyMemoryPressure(_ level: MemoryPressure) async {
        await resources.applyMemoryPressure(level)
        switch level {
        case .warning: ()
        case .critical: ring.residency.flushPendingTransientReleases()
        }
    }

    public func stopObservingPressure() { pressure.stop() }

    // --- [VALIDATION]

    public static func validateProcessorLibrary(_ library: any MTLLibrary, requiredFunctions: [String]) throws(RenderingError) {
        let available = Set(library.functionNames)
        let missing = requiredFunctions.filter { name in !available.contains(name) }
        switch missing.isEmpty {
        case true: ()
        case false: throw .init(.functionNotFound(missing))
        }
    }
}

// --- [RENDERER] ------------------------------------------------------------------------

extension Renderer {
    public func image(
        from image: CIImage, bounds: CGRect? = nil, bundle: Bundle? = nil, color: PixelContract = .sdr, outputRole: ColorRole = .working, highlights: HighlightMapping? = nil,
        program: ((ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass]))? = nil
    ) async throws(RenderingError) -> CGImage {
        let queue = try imageContext(color: color)
        let extent = try (bounds ?? image.extent).finitePixelExtent()
        switch program {
        case nil: return try await queue.materialize(image, role: outputRole, highlights: highlights, bounds: extent.integral)
        case let program?:
            let texture = try queue.makeTexture(width: extent.width, height: extent.height, role: .working)
            let source = ImageTexture(texture, colorSpace: try color.colorSpace(for: .working), orientation: .downMirrored, alpha: .premultiplied)
            let evaluated = try program(source, queue)
            try await queue.render(image, to: texture, bounds: extent.integral, role: .working)
            return try await complete(evaluated, using: queue, bundle: bundle, outputRole: outputRole, highlights: highlights)
        }
    }

    public func image(
        from image: CGImage, bundle: Bundle? = nil, color: PixelContract = .sdr, outputRole: ColorRole = .working, highlights: HighlightMapping? = nil,
        program: ((ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass]))? = nil
    ) async throws(RenderingError) -> CGImage { try await self.image(from: CIImage(cgImage: image), bundle: bundle, color: color, outputRole: outputRole, highlights: highlights, program: program) }

    public func image(
        from source: ImageTexture, bundle: Bundle? = nil, color: PixelContract = .sdr, outputRole: ColorRole = .working, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = [],
        highlights: HighlightMapping? = nil, program: ((ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass]))? = nil
    ) async throws(RenderingError) -> CGImage {
        switch ObjectIdentifier(source.texture.device) {
        case ObjectIdentifier(device):
            let queue = try imageContext(color: color)
            try await queue.waitForInput(producer, gpuWaits: gpuWaits)
            let evaluated = try program?(source, queue) ?? (source, [])
            return try await complete(evaluated, using: queue, bundle: bundle, outputRole: outputRole, highlights: highlights)
        default: throw .init(.unmet(.sameDevice))
        }
    }

    public func imageContext(color: PixelContract = .sdr) throws(RenderingError) -> ImagingQueue {
        let resources = try imageContexts.withLock { contexts throws(RenderingError) in
            let key = color.prefersDisplayP3
            switch contexts[key] {
            case let context?: return context
            case nil:
                let context = try ImageResources(device: device, color: color, label: "Rendering.Image")
                context.observeSystemPressure()
                contexts[key] = context
                return context
            }
        }
        return ImagingQueue(ring: offscreen, colorContract: color, resources: resources)
    }

    private func complete(
        _ program: (output: ImageTexture, passes: [Pass]), using queue: ImagingQueue, bundle: Bundle?, outputRole: ColorRole, highlights: HighlightMapping?
    ) async throws(RenderingError) -> CGImage {
        let result: CIImage =
            switch ObjectIdentifier(program.output.texture.device) {
            case ObjectIdentifier(device): try program.output.image()
            default: throw .init(.unmet(.sameDevice))
            }
        _ = try await program.passes.isEmpty ? nil : submit(program.passes, bundle: bundle).completion()
        return try await queue.materialize(result, role: outputRole, highlights: highlights)
    }
}

private func metalFormat(for fourCC: OSType, plane: Int) -> MTLPixelFormat? {
    switch (fourCC, plane) {
    case (kCVPixelFormatType_32BGRA, 0): .bgra8Unorm
    case (kCVPixelFormatType_32RGBA, 0): .rgba8Unorm
    case (kCVPixelFormatType_64RGBALE, 0): .rgba16Unorm
    case (kCVPixelFormatType_64RGBAHalf, 0): .rgba16Float
    case (kCVPixelFormatType_128RGBAFloat, 0): .rgba32Float
    case (kCVPixelFormatType_OneComponent8, 0): .r8Unorm
    case (kCVPixelFormatType_TwoComponent8, 0): .rg8Unorm
    case (kCVPixelFormatType_OneComponent10, 0), (kCVPixelFormatType_OneComponent12, 0), (kCVPixelFormatType_OneComponent16, 0): .r16Unorm
    case (kCVPixelFormatType_TwoComponent16, 0): .rg16Unorm
    case (kCVPixelFormatType_OneComponent16Half, 0), (kCVPixelFormatType_DepthFloat16, 0), (kCVPixelFormatType_DisparityFloat16, 0): .r16Float
    case (kCVPixelFormatType_OneComponent32Float, 0), (kCVPixelFormatType_DepthFloat32, 0), (kCVPixelFormatType_DisparityFloat32, 0): .r32Float
    case (kCVPixelFormatType_TwoComponent16Half, 0): .rg16Float
    case (kCVPixelFormatType_TwoComponent32Float, 0): .rg32Float
    case (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, _), (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, _), (kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, _),
        (kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, _), (kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, _), (kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, _),
        (kCVPixelFormatType_420YpCbCr8VideoRange_8A_TriPlanar, _):
        plane == 1 ? .rg8Unorm : .r8Unorm
    case (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, _), (kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, _), (kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, _),
        (kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, _), (kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, _), (kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, _),
        (kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, _), (kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, _):
        plane == 1 ? .rg16Unorm : .r16Unorm
    default: nil
    }
}

extension ImagingQueue {
    @concurrent fileprivate func materialize(_ image: CIImage, role: ColorRole, highlights: HighlightMapping?, bounds: CGRect? = nil) async throws(RenderingError) -> CGImage {
        try RenderingError.checkCancellation()
        return try createCGImage(from: image, bounds: bounds, role: role, highlights: highlights)
    }
}
