internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
@unsafe @preconcurrency public import CoreVideo
internal import Dispatch
internal import Foundation
public import Host
@unsafe @preconcurrency public import IOSurface
public import ImageIO
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum PressurePolicy: Sendable {
    case manual
    case automatic
}

public struct ImageTexture: Sendable {
    public let texture: any MTLTexture
    public let colorSpace: CGColorSpace?
    public let orientation: CGImagePropertyOrientation
    public let alpha: metal_pixel_alpha

    public init(_ texture: any MTLTexture, colorSpace: CGColorSpace?, orientation: CGImagePropertyOrientation, alpha: metal_pixel_alpha) {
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
        case nil: throw .unreadableImage(nil)
        }
    }
}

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
        default: throw .unavailable(.textureCache(status))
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
            default: throw .unmet(.parameters)
            }
        let format = pixelFormat ?? metalFormat(for: CVPixelBufferGetPixelFormatType(pixelBuffer), plane: planeIndex) ?? fallback
        var textureHandle: CVMetalTexture?
        let status =
            switch (width, height) {
            case (1..., 1...): unsafe CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, format, width, height, planeIndex, &textureHandle)
            default: throw .unmet(.parameters)
            }
        switch (status, textureHandle, textureHandle.flatMap(CVMetalTextureGetTexture)) {
        case (kCVReturnSuccess, let handle?, let texture?): return (texture, handle)
        default: throw .unavailable(status == kCVReturnSuccess ? .texture(width: width, height: height) : .textureCache(status))
        }
    }

    func flush() { CVMetalTextureCacheFlush(cache, 0) }
}

final class ImageResources: Sendable {
    private struct Context: Hashable {
        let device: ObjectIdentifier
        let space: PixelColorSpace
    }

    private static let contexts = Mutex<[Context: ImageResources]>([:])

    let queue: any MTLCommandQueue
    let context: CIContext
    let textureCache: PixelBufferTextureCache
    private let pressure = PressureSubscription()

    init(device: any MTLDevice, color: PixelContract, label: String) throws(RenderingError) {
        let queue: any MTLCommandQueue =
            switch device.makeCommandQueue() {
            case let queue?: queue
            case nil: throw .renderFailed(nil)
            }
        queue.label = "\(label).Classic"
        let working = try color.colorSpace(for: .working)
        let resources = try PixelBufferTextureCache.makeContext(queue: queue, device: device, workingSpace: working, label: label)
        self.queue = queue
        self.context = resources.context
        self.textureCache = resources.cache
    }

    static func shared(for device: any MTLDevice, color: PixelContract) throws(RenderingError) -> ImageResources {
        try contexts.withLock { contexts throws(RenderingError) in
            let key = Context(device: ObjectIdentifier(device), space: color.drawableColorSpace.linear)
            switch contexts[key] {
            case let resources?: return resources
            case nil:
                let resources = try ImageResources(device: device, color: color, label: "Imaging.Context")
                resources.observeSystemPressure()
                contexts[key] = resources
                return resources
            }
        }
    }

    func observeSystemPressure() { _ = pressure.observe(MemoryPressure.levels().filter { level in level > .normal }) { [weak self] level in await self?.applyMemoryPressure(level) } }

    func applyMemoryPressure(_ level: MemoryPressure) async {
        await textureCache.flush()
        switch level {
        case .normal, .warning: context.reclaimResources()
        case .critical: context.clearCaches()
        }
    }
}

public final class ImagingQueue: Sendable {
    public let ring: FrameRing
    public let colorContract: PixelContract
    private let resources: ImageResources
    private let pressure = PressureSubscription()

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

    public var device: any MTLDevice { ring.device }
    public var classicQueue: any MTLCommandQueue { resources.queue }
    public var ciContext: CIContext { resources.context }

    // --- [RENDERING]

    public func render(
        _ image: CIImage, to destinationTexture: any MTLTexture, bounds: CGRect? = nil, role: ColorRole = .working, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = [],
        dithered: Bool = true, highlights: HighlightMapping? = nil
    ) async throws(RenderingError) {
        try await waitForInput(producer, gpuWaits: gpuWaits)
        let output = try colorContract.outputImage(image, for: role, highlights: highlights)
        try await ciContext.render(output, to: destinationTexture, bounds: bounds, on: classicQueue) { destination throws(RenderingError) in
            try colorContract.configureDestination(destination, for: role, dithered: dithered)
        }
    }

    fileprivate func waitForInput(_ producer: GPUSubmission?, gpuWaits: [QueueEventWait]) async throws(RenderingError) {
        _ = try await producer?.completion()
        try await ring.waitForEvents(gpuWaits)
    }

    public func toneMappedForDisplay(_ image: CIImage, displayHeadroom: Float? = nil, preferredDynamicRange: CIDynamicRangeOption? = nil) async throws(RenderingError) -> CIImage {
        let headroom = displayHeadroom ?? colorContract.dynamicRange.effectiveHeadroom
        let supported: ClosedRange<Float> = 1...Float.greatestFiniteMagnitude
        try RenderingError.require(supported.contains(headroom), .headroom(supported))
        let measured: CIImage? =
            switch (image.contentHeadroom, image.contentAverageLightLevel) {
            case (supported, let mean) where mean > 0 && mean.isFinite: image
            default: try await ImagingContextCache.renders.run(on: .global(qos: .userInitiated)) { [ciContext] in ciContext.calculateHDRStats(for: image) }
            }
        let filter = CIFilter.systemToneMap()
        filter.inputImage =
            switch measured {
            case let source?: source
            case nil: throw RenderingError.unmet(.region)
            }
        filter.displayHeadroom = headroom
        filter.preferredDynamicRange = preferredDynamicRange ?? (colorContract.dynamicRange.isExtended ? .high : .standard)
        return switch filter.outputImage {
        case let mapped?: mapped
        case nil: throw RenderingError.renderFailed(nil)
        }
    }

    public func createCGImage(
        from image: CIImage, bounds: CGRect? = nil, role: ColorRole = .working, highlights: HighlightMapping? = nil, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        let extent = try (bounds ?? image.extent).finitePixelExtent()
        let output = try colorContract.outputImage(image, for: role, highlights: highlights)
        switch role {
        case .mask: return try await maskImage(output, bounds: extent.integral, width: extent.width, height: extent.height, within: memory)
        case .working, .intermediate, .drawable:
            let space = try colorContract.colorSpace(for: role)
            let format = colorContract.ciFormat(for: role)
            let bitmapFormat = format == .RGB10 && colorContract.alphaMode(for: role) != .none ? CIFormat.RGBA16 : format
            let hdr = role == .drawable ? colorContract.dynamicRange.isExtended : colorContract.dynamicRange.isExtended || image.contentHeadroom > 1
            return try await ciContext.cgImage(of: output, in: extent.integral, format: bitmapFormat, colorSpace: space, calculatesHDRStats: hdr, within: memory)
        }
    }

    private func maskImage(_ image: CIImage, bounds: CGRect, width: Int, height: Int, within memory: PixelBudget) async throws(RenderingError) -> CGImage {
        let samples = try await ciContext.samples(UInt8.self, of: image, in: bounds, format: colorContract.ciFormat(for: .mask), within: memory) { [colorContract] destination throws(RenderingError) in
            try colorContract.configureDestination(destination, for: .mask)
        }
        let bytes = Data(samples)
        let bitmap = CGDataProvider(data: bytes as CFData).flatMap { provider in
            unsafe CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(alpha: .none),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        return switch bitmap {
        case let image?: image
        case nil: throw .renderFailed(nil)
        }
    }

    // --- [VALIDATION]

    public static func validateProcessorLibrary(_ library: any MTLLibrary, requiredFunctions: [String]) throws(RenderingError) {
        let available = Set(library.functionNames)
        let missing = requiredFunctions.filter { name in !available.contains(name) }
        switch missing.isEmpty {
        case true: ()
        case false: throw .functionNotFound(missing)
        }
    }

    // --- [TEXTURES]

    public func makeTexture(
        width: Int, height: Int, role: ColorRole = .working, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], storageMode: MTLStorageMode = .private
    ) throws(RenderingError) -> any MTLTexture {
        try makeTexture(width: width, height: height, pixelFormat: colorContract.pixelFormat(for: role), usage: usage, storageMode: storageMode, surface: nil)
    }

    public func makeTexture(
        from surface: IOSurfaceRef, pixelFormat: MTLPixelFormat? = nil, planeIndex: Int = 0, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let planes = IOSurfaceGetPlaneCount(surface)
        try RenderingError.require((0..<max(planes, 1)).contains(planeIndex), .parameters)
        let (width, height) = planes > 0 ? (IOSurfaceGetWidthOfPlane(surface, planeIndex), IOSurfaceGetHeightOfPlane(surface, planeIndex)) : (IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface))
        let format = pixelFormat ?? metalFormat(for: IOSurfaceGetPixelFormat(surface), plane: planeIndex) ?? colorContract.pixelFormat(for: .working)
        return try makeTexture(width: width, height: height, pixelFormat: format, usage: usage, storageMode: .shared, surface: surface, planeIndex: planeIndex)
    }

    private func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, usage: MTLTextureUsage, storageMode: MTLStorageMode, surface: IOSurfaceRef?, planeIndex: Int = 0
    ) throws(RenderingError) -> any MTLTexture {
        let limit = device.maximumTexture2DExtent
        try RenderingError.require(width > 0 && height > 0, .parameters)
        try RenderingError.require(max(width, height) <= limit, .capacity(max(width, height), limit: limit))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = storageMode
        descriptor.usage = usage
        let texture: (any MTLTexture)? =
            switch surface {
            case let surface?: device.makeTexture(descriptor: descriptor, iosurface: surface, plane: planeIndex)
            case nil: device.makeTexture(descriptor: descriptor)
            }
        return switch texture {
        case let texture?: texture
        case nil: throw .unavailable(.texture(width: width, height: height))
        }
    }

    public func makeMetalTexture(
        from pixelBuffer: sending CVPixelBuffer, pixelFormat: MTLPixelFormat? = nil, planeIndex: Int = 0
    ) async throws(RenderingError) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        try await resources.textureCache.makeTexture(from: pixelBuffer, pixelFormat: pixelFormat, planeIndex: planeIndex, fallback: colorContract.pixelFormat(for: .working))
    }

    public func flushTextureCache() async { await resources.textureCache.flush() }

    // --- [MEMORY_PRESSURE]

    public func observeSystemPressure() { observePressure(MemoryPressure.levels().filter { level in level > .normal }) }

    @discardableResult public func observePressure<S: AsyncSequence<MemoryPressure, Never> & Sendable>(_ levels: S) -> Task<Void, Never> {
        pressure.observe(levels) { [weak self] level in await self?.applyMemoryPressure(level) }
    }

    public func applyMemoryPressure(_ level: MemoryPressure) async {
        await resources.applyMemoryPressure(level)
        switch level {
        case .normal, .warning: ()
        case .critical: ring.residency.flushPendingTransientReleases()
        }
    }

    public func stopObservingPressure() { pressure.stop() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CIContext {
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
        let schedule = ImagingContextCache.renders
        try await schedule.settled()
        _ = try schedule.clearFault()
        let slot = try await schedule.acquire()
        let result = Deferred<Void, RenderingError>()
        do throws(RenderingError) {
            let commands =
                switch queue.makeCommandBuffer() {
                case let buffer?: buffer
                case nil: throw RenderingError.unavailable(.commandBuffer(slot))
                }
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commands)
            try configure(destination)
            _ = try RenderingError.bridging(as: RenderingError.renderFailed) { try startTask(toRender: image, from: source, to: destination, at: .zero) }
            let ticket = try schedule.begin(
                on: slot, answer: { _, outcome in result.resolve(with: outcome.map { _ in () }) }, retire: { [self] in withExtendedLifetime((self, queue, image, texture)) {} })
            commands.addCompletedHandler { commands in schedule.complete(ticket, with: .init(start: commands.gpuStartTime, end: commands.gpuEndTime, error: commands.error as NSError?)) }
            commands.commit()
        } catch {
            schedule.release(slot)
            throw error
        }
        try await withTaskCancellationShield { () async throws(RenderingError) in try await result.value() }
        try RenderingError.checkCancellation()
    }
}

extension Renderer {
    public func image(
        from image: CIImage, bounds: CGRect? = nil, bundle: ShaderBundle? = nil, color: PixelContract = .sdr, outputRole: ColorRole = .working, highlights: HighlightMapping? = nil,
        program: ((ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass]))? = nil
    ) async throws(RenderingError) -> CGImage {
        let queue = try imageContext(color: color)
        let extent = try (bounds ?? image.extent).finitePixelExtent()
        switch program {
        case nil: return try await queue.createCGImage(from: image, bounds: extent.integral, role: outputRole, highlights: highlights)
        case let program?:
            let texture = try queue.makeTexture(width: extent.width, height: extent.height, role: .working)
            let source = ImageTexture(texture, colorSpace: try color.colorSpace(for: .working), orientation: .downMirrored, alpha: .premultiplied)
            let evaluated = try program(source, queue)
            try await queue.render(image, to: texture, bounds: extent.integral, role: .working)
            return try await complete(evaluated, using: queue, bundle: bundle, outputRole: outputRole, highlights: highlights)
        }
    }

    public func image(
        from image: CGImage, bundle: ShaderBundle? = nil, color: PixelContract = .sdr, outputRole: ColorRole = .working, highlights: HighlightMapping? = nil,
        program: ((ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass]))? = nil
    ) async throws(RenderingError) -> CGImage { try await self.image(from: CIImage(cgImage: image), bundle: bundle, color: color, outputRole: outputRole, highlights: highlights, program: program) }

    public func image(
        from source: ImageTexture, bundle: ShaderBundle? = nil, color: PixelContract = .sdr, outputRole: ColorRole = .working, waitingFor producer: GPUSubmission? = nil,
        gpuWaits: [QueueEventWait] = [], highlights: HighlightMapping? = nil, program: ((ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass]))? = nil
    ) async throws(RenderingError) -> CGImage {
        switch ObjectIdentifier(source.texture.device) {
        case ObjectIdentifier(device):
            let queue = try imageContext(color: color)
            try await queue.waitForInput(producer, gpuWaits: gpuWaits)
            let evaluated = try program?(source, queue) ?? (source, [])
            return try await complete(evaluated, using: queue, bundle: bundle, outputRole: outputRole, highlights: highlights)
        default: throw .unmet(.sameDevice)
        }
    }

    public func imageContext(color: PixelContract = .sdr) throws(RenderingError) -> ImagingQueue {
        ImagingQueue(ring: offscreen, colorContract: color, resources: try .shared(for: device, color: color))
    }

    private func complete(
        _ program: (output: ImageTexture, passes: [Pass]), using queue: ImagingQueue, bundle: ShaderBundle?, outputRole: ColorRole, highlights: HighlightMapping?
    ) async throws(RenderingError) -> CGImage {
        let result: CIImage =
            switch ObjectIdentifier(program.output.texture.device) {
            case ObjectIdentifier(device): try program.output.image()
            default: throw .unmet(.sameDevice)
            }
        _ = try await program.passes.isEmpty ? nil : submit(program.passes, bundle: bundle).completion()
        return try await queue.createCGImage(from: result, role: outputRole, highlights: highlights)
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
