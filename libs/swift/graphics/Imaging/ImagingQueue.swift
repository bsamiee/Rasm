public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
@unsafe @preconcurrency public import CoreVideo
internal import Foundation
package import Host
@unsafe @preconcurrency public import IOSurface
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

internal final class PressureSubscription: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    deinit {
        stop()
    }

    func observe<S: AsyncSequence<SystemPressure.MemoryLevel, Never> & Sendable>(
        _ levels: S,
        handler: @escaping @Sendable (SystemPressure.MemoryLevel) async -> Void,
    ) -> Task<Void, Never> {
        let next = Task {
            for await level in levels {
                guard !Task.isCancelled else { break }
                await handler(level)
            }
        }
        let previous = task.withLock { held in exchange(&held, with: next) }
        previous?.cancel()
        return next
    }

    func stop() {
        task.withLock { held in held.take() }?.cancel()
    }
}

private actor PixelBufferTextureCache {
    private let cache: CVMetalTextureCache

    private init(cache: CVMetalTextureCache) {
        self.cache = cache
    }

    nonisolated static func makeContext(
        queue: any MTLCommandQueue,
        device: any MTLDevice,
        workingSpace: CGColorSpace?,
        allowLowPower: Bool,
        label: String,
    ) throws(ImagingError) -> (context: CIContext, cache: PixelBufferTextureCache) {
        var rawCache: CVMetalTextureCache?
        let status = unsafe CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &rawCache)
        guard status == kCVReturnSuccess, let rawCache else {
            throw ImagingError(subject: "CVMetalTextureCache", reason: .renderFailed(nil))
        }
        let options: [CIContextOption: Any] = [
            .workingColorSpace: workingSpace as Any,
            .cacheIntermediates: false,
            .allowLowPower: allowLowPower,
            .cvMetalTextureCache: rawCache,
            .name: label,
        ]
        return (CIContext(mtlCommandQueue: queue, options: options), PixelBufferTextureCache(cache: rawCache))
    }

    func makeTexture(
        from pixelBuffer: sending CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        planeIndex: Int,
    ) throws(ImagingError) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let planeCount = isPlanar ? CVPixelBufferGetPlaneCount(pixelBuffer) : 1
        guard planeIndex >= 0, planeIndex < planeCount else {
            throw ImagingError(subject: "CVPixelBuffer", reason: .invalidDimension(width: planeIndex, height: planeCount))
        }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, planeIndex)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex)
        guard width > 0, height > 0 else {
            throw ImagingError(subject: "CVPixelBuffer", reason: .invalidDimension(width: width, height: height))
        }
        var rawTexture: CVMetalTexture?
        let status = unsafe CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            pixelFormat,
            width,
            height,
            planeIndex,
            &rawTexture,
        )
        guard status == kCVReturnSuccess, let rawTexture, let metalTexture = CVMetalTextureGetTexture(rawTexture) else {
            throw ImagingError(subject: "CVMetalTexture", reason: .textureAllocationFailed(width: width, height: height))
        }
        return (metalTexture, rawTexture)
    }

    func flush() {
        CVMetalTextureCacheFlush(cache, 0)
    }
}

public final class ImagingQueue: Sendable {
    // --- [STATE]

    public let ring: FrameRing
    public let device: any MTLDevice
    public let classicQueue: any MTLCommandQueue
    public let ciContext: CIContext
    public let colorContract: ColorContract
    private let textureCache: PixelBufferTextureCache
    private let ciToMetal4Event: any MTLSharedEvent
    private let nextEventTicket = Atomic<UInt64>(0)
    private let pressure = PressureSubscription()

    public init(
        ring: FrameRing,
        colorContract: ColorContract = .sdr,
        allowLowPower: Bool = false,
        label: String = "Imaging.ImagingQueue",
    ) throws(ImagingError) {
        guard let classicQueue = ring.device.makeCommandQueue() else {
            throw ImagingError(subject: label, reason: .renderFailed(nil))
        }
        classicQueue.label = "\(label).Classic"
        guard let ciToMetal4Event = ring.device.makeSharedEvent() else {
            throw ImagingError(subject: label, reason: .renderFailed(nil))
        }
        let workingSpace = try colorContract.colorSpace(for: .working)
        let built = try PixelBufferTextureCache.makeContext(
            queue: classicQueue,
            device: ring.device,
            workingSpace: workingSpace,
            allowLowPower: allowLowPower,
            label: label,
        )
        self.ring = ring
        self.device = ring.device
        self.classicQueue = classicQueue
        self.ciContext = built.context
        self.colorContract = colorContract
        self.textureCache = built.cache
        self.ciToMetal4Event = ciToMetal4Event
        observeSystemPressure()
    }

    public convenience init(
        device: any MTLDevice,
        depth: RingDepth = .triple,
        colorContract: ColorContract = .sdr,
        allowLowPower: Bool = false,
        label: String = "Imaging.ImagingQueue",
    ) throws(ImagingError) {
        let ringLabel = "\(label).FrameRing"
        let ring = try Result { () throws(MetalPipelineError) in
            try FrameRing(device: device, depth: depth, label: ringLabel)
        }
        .mapError { error in ImagingError(subject: ringLabel, reason: .metalPipeline(error)) }
        .get()
        try self.init(ring: ring, colorContract: colorContract, allowLowPower: allowLowPower, label: label)
    }

    // --- [RENDERING]

    public func render(
        _ image: CIImage,
        to destinationTexture: any MTLTexture,
        bounds: CGRect? = nil,
        role: ColorRole = .working,
        waitingFor metal4Submission: FrameSubmissionID? = nil,
        dithered: Bool = true,
    ) async throws(ImagingError) -> CoreImageHandoff {
        guard !Task.isCancelled else {
            throw ImagingError(subject: "CoreImage.Render", reason: .cancelled)
        }
        guard destinationTexture.width > 0, destinationTexture.height > 0 else {
            throw ImagingError(subject: "RenderTarget", reason: .invalidDimension(width: destinationTexture.width, height: destinationTexture.height))
        }
        let sourceBounds = bounds ?? CGRect(x: 0, y: 0, width: destinationTexture.width, height: destinationTexture.height)
        guard sourceBounds.isFiniteNonEmpty else {
            throw ImagingError(subject: "RenderBounds", reason: .invalidDimension(width: 0, height: 0))
        }
        guard let commandBuffer = classicQueue.makeCommandBuffer() else {
            throw ImagingError(subject: "MTLCommandBuffer", reason: .renderFailed(nil))
        }
        if let metal4Submission {
            commandBuffer.encodeWaitForEvent(ring.completionEvent, value: metal4Submission.rawValue)
        }
        let destination = CIRenderDestination(mtlTexture: destinationTexture, commandBuffer: commandBuffer)
        try colorContract.configureDestination(destination, for: role, dithered: dithered)
        _ = try Result { () throws -> CIRenderTask in
            try ciContext.startTask(toRender: image, from: sourceBounds, to: destination, at: .zero)
        }
        .mapError { error in ImagingError(subject: "CIRenderTask", reason: .renderFailed(error as NSError)) }
        .get()

        let ticket = nextEventTicket.add(1, ordering: .relaxed).newValue
        commandBuffer.encodeSignalEvent(ciToMetal4Event, value: ticket)
        let outcome: Result<Void, ImagingError> = await withCheckedContinuation { continuation in
            commandBuffer.addCompletedHandler { completed in
                let result: Result<Void, ImagingError> =
                    (completed.error as NSError?).map { error in
                        .failure(ImagingError(subject: "CoreImage.Render", reason: .renderFailed(error)))
                    } ?? .success(())
                continuation.resume(returning: result)
            }
            commandBuffer.commit()
        }
        try outcome.get()
        await flushTextureCache()
        return CoreImageHandoff(event: ciToMetal4Event, waitValue: ticket)
    }

    public func stageTile(
        bytes: RawSpan,
        bytesPerRow: Int,
        region: MTLRegion,
        to destinationTexture: any MTLTexture,
        label: String? = nil,
    ) async throws(ImagingError) -> FrameSubmissionID {
        let width = region.size.width
        let height = region.size.height
        let depth = region.size.depth
        guard
            width > 0, height > 0, depth > 0, bytesPerRow > 0,
            region.origin.x >= 0, region.origin.y >= 0, region.origin.z >= 0,
            region.origin.x + width <= destinationTexture.width,
            region.origin.y + height <= destinationTexture.height,
            region.origin.z + depth <= destinationTexture.depth
        else {
            throw ImagingError(subject: "StageTile", reason: .invalidDimension(width: width, height: height))
        }
        let (bytesPerImage, imageOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        let (requiredBytes, totalOverflow) = bytesPerImage.multipliedReportingOverflow(by: depth)
        guard !imageOverflow, !totalOverflow, requiredBytes > 0 else {
            throw ImagingError(subject: "StageTile", reason: .invalidDimension(width: width, height: height))
        }
        guard bytes.byteCount >= requiredBytes else {
            throw ImagingError(subject: "StageTile", reason: .invalidByteStride(expectedAtLeast: requiredBytes, actual: bytes.byteCount))
        }
        guard let stagingBuffer = device.makeBuffer(length: requiredBytes, options: .storageModeShared) else {
            throw ImagingError(subject: "StageTile", reason: .stagingBufferAllocationFailed(requiredBytes))
        }
        bytes.extracting(first: requiredBytes).withUnsafeBytes { source in
            if let base = source.baseAddress {
                unsafe stagingBuffer.contents().copyMemory(from: base, byteCount: requiredBytes)
            }
        }
        let usages: [PassResourceUsage] = [PassResourceUsage(resource: ResourceID(1), access: .write(stages: .blit))]
        return try await submitMetal4(label: label ?? "Imaging.StageTile") { graph throws(MetalPipelineError) in
            graph.residency.retain([stagingBuffer, destinationTexture])
            try graph.computePass(label: "StageTileCopy", usages: usages) { pass throws(MetalPipelineError) in
                pass.encoder.copy(
                    sourceBuffer: stagingBuffer,
                    sourceOffset: 0,
                    sourceBytesPerRow: bytesPerRow,
                    sourceBytesPerImage: bytesPerImage,
                    sourceSize: region.size,
                    destinationTexture: destinationTexture,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: region.origin,
                )
            }
        }
    }

    public func submitMetal4(
        waitingFor handoff: CoreImageHandoff? = nil,
        label: String? = nil,
        encode: (inout PassGraph) throws(MetalPipelineError) -> Void,
    ) async throws(ImagingError) -> FrameSubmissionID {
        do throws(MetalPipelineError) {
            let slot = try await ring.acquireSlot()
            let submission = try ring.submit(slot, label: label) { graph throws(MetalPipelineError) in
                if let handoff {
                    graph.coreImageBarrierPass(handoff: handoff)
                }
                try encode(&graph)
            }
            _ = try await ring.awaitCompletion(submission)
            return submission
        } catch {
            throw ImagingError(subject: label ?? "Metal4", reason: .metalPipeline(error))
        }
    }

    public func createCGImage(
        from image: CIImage,
        bounds: CGRect? = nil,
        role: ColorRole = .working,
    ) throws(ImagingError) -> CGImage {
        let targetBounds = try (bounds ?? image.extent).finitePixelExtent(subject: "CreateCGImage").integral
        let space = try colorContract.colorSpace(for: role)
        guard let cgImage = ciContext.createCGImage(image, from: targetBounds, format: colorContract.ciFormat(for: role), colorSpace: space) else {
            throw ImagingError(subject: "CreateCGImage", reason: .renderFailed(nil))
        }
        return cgImage
    }

    // --- [RESOURCES]

    public func makeTexture(
        width: Int,
        height: Int,
        role: ColorRole = .working,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
        storageMode: MTLStorageMode = .private,
    ) throws(ImagingError) -> any MTLTexture {
        guard width > 0, height > 0 else {
            throw ImagingError(subject: "MTLTexture", reason: .invalidDimension(width: width, height: height))
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: colorContract.pixelFormat(for: role),
            width: width,
            height: height,
            mipmapped: false,
        )
        descriptor.storageMode = storageMode
        descriptor.usage = usage
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw ImagingError(subject: "MTLTexture", reason: .textureAllocationFailed(width: width, height: height))
        }
        return texture
    }

    public func makeTexture(
        from surface: IOSurfaceRef,
        pixelFormat: MTLPixelFormat? = nil,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
    ) throws(ImagingError) -> any MTLTexture {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else {
            throw ImagingError(subject: "IOSurface", reason: .invalidDimension(width: width, height: height))
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat ?? colorContract.pixelFormat(for: .working),
            width: width,
            height: height,
            mipmapped: false,
        )
        descriptor.storageMode = .shared
        descriptor.usage = usage
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else {
            throw ImagingError(subject: "IOSurface", reason: .textureAllocationFailed(width: width, height: height))
        }
        return texture
    }

    public func makeMetalTexture(
        from pixelBuffer: sending CVPixelBuffer,
        pixelFormat: MTLPixelFormat? = nil,
        planeIndex: Int = 0,
    ) async throws(ImagingError) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        let format = pixelFormat ?? colorContract.pixelFormat(for: .working)
        return try await textureCache.makeTexture(from: pixelBuffer, pixelFormat: format, planeIndex: planeIndex)
    }

    public func flushTextureCache() async {
        await textureCache.flush()
    }

    public func observeSystemPressure() {
        observePressure(SystemPressure.levels(from: SystemPressure.changes()))
    }

    @discardableResult
    package func observePressure<S: AsyncSequence<SystemPressure.MemoryLevel, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in
            await self?.applyMemoryPressure(level)
        }
    }

    package func applyMemoryPressure(_ level: SystemPressure.MemoryLevel) async {
        guard level.contains(.warning) || level.contains(.critical) else { return }
        await flushTextureCache()
    }

    public func stopObservingPressure() {
        pressure.stop()
    }

    // --- [VALIDATION]

    public static func validateProcessorLibrary(
        _ library: any MTLLibrary,
        requiredFunctions: [String],
    ) throws(ImagingError) {
        let missing = requiredFunctions.filter { name in !library.functionNames.contains(name) }
        guard missing.isEmpty else {
            throw ImagingError(
                subject: library.label ?? "MTLLibrary",
                reason: .processorValidationFailed(missing.joined(separator: ", ")),
            )
        }
    }
}
