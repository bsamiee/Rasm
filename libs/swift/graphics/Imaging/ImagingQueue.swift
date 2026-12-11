public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
@unsafe @preconcurrency public import CoreVideo
public import Errors
internal import Foundation
internal import Host
@unsafe @preconcurrency public import IOSurface
@unsafe @preconcurrency public import Metal
public import MetalPipeline
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MemoryPressure: Sendable {
    case warning, critical

    static func systemLevels() -> some AsyncSequence<Self, Never> & Sendable {
        SystemPressure.levels(from: SystemPressure.changes()).compactMap { level -> Self? in
            switch (level.contains(.critical), level.contains(.warning)) {
                case (true, _): .critical
                case (false, true): .warning
                case (false, false): nil
            }
        }
    }
}

public enum PressurePolicy: Sendable {
    case manual, automatic
}

// --- [SERVICES] ------------------------------------------------------------------------

internal final class PressureSubscription: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    deinit {
        stop()
    }

    func observe<S: AsyncSequence<MemoryPressure, Never> & Sendable>(
        _ levels: S,
        handler: @escaping @Sendable (MemoryPressure) async -> Void,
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
    ) throws(DomainError<ImagingReason>) -> (context: CIContext, cache: PixelBufferTextureCache) {
        var textureCache: CVMetalTextureCache?
        let status = unsafe CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        guard status == kCVReturnSuccess, let textureCache else {
            throw DomainError<ImagingReason>(subject: "CVMetalTextureCache", reason: .renderFailed(nil))
        }
        var options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .allowLowPower: allowLowPower,
            .cvMetalTextureCache: textureCache,
            .name: label,
        ]
        options[.workingColorSpace] = workingSpace.map { $0 as Any }
        return (CIContext(mtlCommandQueue: queue, options: options), PixelBufferTextureCache(cache: textureCache))
    }

    func makeTexture(
        from pixelBuffer: sending CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        planeIndex: Int,
    ) throws(DomainError<ImagingReason>) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        let planeCount = isPlanar ? CVPixelBufferGetPlaneCount(pixelBuffer) : 1
        guard planeIndex >= 0, planeIndex < planeCount else {
            throw DomainError<ImagingReason>(subject: "CVPixelBuffer", reason: .invalidInput("plane \(planeIndex) outside \(planeCount) available planes"))
        }
        let width = isPlanar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, planeIndex) : CVPixelBufferGetWidth(pixelBuffer)
        let height = isPlanar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex) : CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else {
            throw DomainError<ImagingReason>(subject: "CVPixelBuffer", reason: .invalidInput("invalid dimensions \(width)x\(height)"))
        }
        var textureHandle: CVMetalTexture?
        let status = unsafe CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            pixelFormat,
            width,
            height,
            planeIndex,
            &textureHandle,
        )
        guard status == kCVReturnSuccess, let textureHandle, let metalTexture = CVMetalTextureGetTexture(textureHandle) else {
            throw DomainError<ImagingReason>(subject: "CVMetalTexture", reason: .allocationFailed("texture of \(width)x\(height) pixels"))
        }
        return (metalTexture, textureHandle)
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
        pressurePolicy: PressurePolicy = .manual,
        label: String = "Imaging.ImagingQueue",
    ) throws(DomainError<ImagingReason>) {
        guard let classicQueue = ring.device.makeCommandQueue() else {
            throw DomainError<ImagingReason>(subject: label, reason: .renderFailed(nil))
        }
        classicQueue.label = "\(label).Classic"
        guard let ciToMetal4Event = ring.device.makeSharedEvent() else {
            throw DomainError<ImagingReason>(subject: label, reason: .renderFailed(nil))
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
        switch pressurePolicy {
            case .manual: break
            case .automatic: observeSystemPressure()
        }
    }

    public convenience init(
        device: any MTLDevice,
        depth: RingDepth = .triple,
        colorContract: ColorContract = .sdr,
        allowLowPower: Bool = false,
        pressurePolicy: PressurePolicy = .manual,
        label: String = "Imaging.ImagingQueue",
    ) throws(DomainError<ImagingReason>) {
        let ring = try Self.makeRing(device: device, depth: depth, label: "\(label).FrameRing")
        try self.init(ring: ring, colorContract: colorContract, allowLowPower: allowLowPower, pressurePolicy: pressurePolicy, label: label)
    }

    private static func makeRing(device: any MTLDevice, depth: RingDepth, label: String) throws(DomainError<ImagingReason>) -> FrameRing {
        do throws(MetalPipelineError) {
            return try FrameRing(device: device, depth: depth, label: label)
        } catch {
            throw DomainError<ImagingReason>(subject: label, reason: .metalPipeline(error))
        }
    }

    // --- [RENDERING]

    public func render(
        _ image: CIImage,
        to destinationTexture: any MTLTexture,
        bounds: CGRect? = nil,
        role: ColorRole = .working,
        waitingFor metal4Submission: FrameSubmissionID? = nil,
        dithered: Bool = true,
    ) async throws(DomainError<ImagingReason>) -> CoreImageHandoff {
        try checkImagingCancellation(subject: "CoreImage.Render")
        guard destinationTexture.width > 0, destinationTexture.height > 0 else {
            throw DomainError<ImagingReason>(subject: "RenderTarget", reason: .invalidInput("invalid dimensions \(destinationTexture.width)x\(destinationTexture.height)"))
        }
        let sourceBounds = bounds ?? CGRect(x: 0, y: 0, width: destinationTexture.width, height: destinationTexture.height)
        guard sourceBounds.isFiniteNonEmpty else {
            throw DomainError<ImagingReason>(subject: "RenderBounds", reason: .invalidInput("empty or non-finite render bounds"))
        }
        guard let commandBuffer = classicQueue.makeCommandBuffer() else {
            throw DomainError<ImagingReason>(subject: "MTLCommandBuffer", reason: .renderFailed(nil))
        }
        if let metal4Submission {
            commandBuffer.encodeWaitForEvent(ring.completionEvent, value: metal4Submission.rawValue)
        }
        let destination = CIRenderDestination(mtlTexture: destinationTexture, commandBuffer: commandBuffer)
        try colorContract.configureDestination(destination, for: role, dithered: dithered)
        do {
            _ = try ciContext.startTask(toRender: image, from: sourceBounds, to: destination, at: .zero)
        } catch {
            throw DomainError<ImagingReason>(subject: "CIRenderTask", reason: .renderFailed(error as NSError))
        }

        let ticket = nextEventTicket.add(1, ordering: .relaxed).newValue
        commandBuffer.encodeSignalEvent(ciToMetal4Event, value: ticket)
        try await withContinuation(of: Void.self, throwing: DomainError<ImagingReason>.self) { continuation in
            let pending = Mutex<Continuation<Void, DomainError<ImagingReason>>?>(continuation)
            commandBuffer.addCompletedHandler { completed in
                let result: Result<Void, DomainError<ImagingReason>> =
                    (completed.error as NSError?).map { error in
                        .failure(DomainError<ImagingReason>(subject: "CoreImage.Render", reason: .renderFailed(error)))
                    } ?? .success(())
                pending.withLock { slot in slot.take() }?.resume(with: result)
            }
            commandBuffer.commit()
        }
        await flushTextureCache()
        return CoreImageHandoff(event: ciToMetal4Event, waitValue: ticket)
    }

    public func stageTile(
        bytes: RawSpan,
        bytesPerRow: Int,
        region: MTLRegion,
        to destinationTexture: any MTLTexture,
        label: String? = nil,
    ) async throws(DomainError<ImagingReason>) -> FrameSubmissionID {
        let width = region.size.width
        let height = region.size.height
        let depth = region.size.depth
        guard
            width > 0, height > 0, depth > 0, bytesPerRow > 0,
            region.origin.x >= 0, region.origin.y >= 0, region.origin.z >= 0,
            width <= destinationTexture.width, region.origin.x <= destinationTexture.width - width,
            height <= destinationTexture.height, region.origin.y <= destinationTexture.height - height,
            depth <= destinationTexture.depth, region.origin.z <= destinationTexture.depth - depth
        else {
            throw DomainError<ImagingReason>(subject: "StageTile", reason: .invalidInput("tile region outside texture or nonpositive row stride"))
        }
        let (bytesPerImage, imageOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        let (requiredBytes, totalOverflow) = bytesPerImage.multipliedReportingOverflow(by: depth)
        guard !imageOverflow, !totalOverflow, requiredBytes > 0 else {
            throw DomainError<ImagingReason>(subject: "StageTile", reason: .invalidInput("unrepresentable tile payload for \(width)x\(height)x\(depth) region"))
        }
        guard bytes.byteCount >= requiredBytes else {
            throw DomainError<ImagingReason>(subject: "StageTile", reason: .invalidInput("requires \(requiredBytes) bytes, received \(bytes.byteCount)"))
        }
        guard let stagingBuffer = device.makeBuffer(length: requiredBytes, options: .storageModeShared) else {
            throw DomainError<ImagingReason>(subject: "StageTile", reason: .allocationFailed("staging buffer of \(requiredBytes) bytes"))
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
    ) async throws(DomainError<ImagingReason>) -> FrameSubmissionID {
        do throws(MetalPipelineError) {
            let slot = try await ring.acquireSlot()
            let submission = try ring.submit(
                slot,
                label: label,
                waitingFor: handoff?.queueWait.map { wait in [wait] } ?? [],
                signaling: handoff?.queueSignal.map { signal in [signal] } ?? [],
                encode: encode,
            )
            _ = try await ring.awaitCompletion(submission)
            return submission
        } catch {
            throw DomainError<ImagingReason>(subject: label ?? "Metal4", reason: .metalPipeline(error))
        }
    }

    public func createCGImage(
        from image: CIImage,
        bounds: CGRect? = nil,
        role: ColorRole = .working,
    ) throws(DomainError<ImagingReason>) -> CGImage {
        let targetBounds = try (bounds ?? image.extent).finitePixelExtent(subject: "CreateCGImage").integral
        let space = try colorContract.colorSpace(for: role)
        guard let cgImage = ciContext.createCGImage(image, from: targetBounds, format: colorContract.ciFormat(for: role), colorSpace: space) else {
            throw DomainError<ImagingReason>(subject: "CreateCGImage", reason: .renderFailed(nil))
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
    ) throws(DomainError<ImagingReason>) -> any MTLTexture {
        guard width > 0, height > 0 else {
            throw DomainError<ImagingReason>(subject: "MTLTexture", reason: .invalidInput("invalid dimensions \(width)x\(height)"))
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
            throw DomainError<ImagingReason>(subject: "MTLTexture", reason: .allocationFailed("texture of \(width)x\(height) pixels"))
        }
        return texture
    }

    public func makeTexture(
        from surface: IOSurfaceRef,
        pixelFormat: MTLPixelFormat? = nil,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
    ) throws(DomainError<ImagingReason>) -> any MTLTexture {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else {
            throw DomainError<ImagingReason>(subject: "IOSurface", reason: .invalidInput("invalid dimensions \(width)x\(height)"))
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
            throw DomainError<ImagingReason>(subject: "IOSurface", reason: .allocationFailed("texture of \(width)x\(height) pixels"))
        }
        return texture
    }

    public func makeMetalTexture(
        from pixelBuffer: sending CVPixelBuffer,
        pixelFormat: MTLPixelFormat? = nil,
        planeIndex: Int = 0,
    ) async throws(DomainError<ImagingReason>) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        let format = pixelFormat ?? colorContract.pixelFormat(for: .working)
        return try await textureCache.makeTexture(from: pixelBuffer, pixelFormat: format, planeIndex: planeIndex)
    }

    public func flushTextureCache() async {
        await textureCache.flush()
    }

    public func observeSystemPressure() {
        observePressure(MemoryPressure.systemLevels())
    }

    @discardableResult
    public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in
            await self?.applyMemoryPressure(level)
        }
    }

    public func applyMemoryPressure(_: MemoryPressure) async {
        await flushTextureCache()
    }

    public func stopObservingPressure() {
        pressure.stop()
    }

    // --- [VALIDATION]

    public static func validateProcessorLibrary(
        _ library: any MTLLibrary,
        requiredFunctions: [String],
    ) throws(DomainError<ImagingReason>) {
        let missing = requiredFunctions.filter { name in !library.functionNames.contains(name) }
        guard missing.isEmpty else {
            throw DomainError<ImagingReason>(
                subject: library.label ?? "MTLLibrary",
                reason: .invalidInput("missing functions: \(missing.joined(separator: ", "))"),
            )
        }
    }
}
