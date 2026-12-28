internal import AsyncAlgorithms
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

    public func image() throws(RenderingError) -> CIImage {
        let options: [CIImageOption: Any] = [.colorSpace: colorSpace.map { $0 as Any } ?? NSNull()]
        switch CIImage(mtlTexture: texture, options: options)?.oriented(orientation) {
        case let source?:
            return switch alpha {
            case .premultiplied: source
            case .straight: source.premultiplyingAlpha()
            case .opaque: source.settingAlphaOne(in: source.extent)
            }
        case nil: throw .unreadable(nil)
        }
    }
}

actor PixelBufferTextureCache {
    private let cache: CVMetalTextureCache

    private init(cache: CVMetalTextureCache) { self.cache = cache }

    nonisolated static func makeContext(
        queue: any MTLCommandQueue, device: any MTLDevice, color: PixelContract, label: String
    ) throws(RenderingError) -> (context: CIContext, cache: PixelBufferTextureCache) {
        var textureCache: CVMetalTextureCache?
        let status = unsafe CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        switch (status, textureCache) {
        case (kCVReturnSuccess, let cache?):
            var options: [CIContextOption: Any] = [
                .cacheIntermediates: false, .cvMetalTextureCache: cache, .name: label, .workingFormat: color.ciFormat(for: .working).rawValue
            ]
            options[.workingColorSpace] = try color.colorSpace(for: .working).map { space in space as Any }
            return (CIContext(mtlCommandQueue: queue, options: options), PixelBufferTextureCache(cache: cache))
        default: throw .unavailable(.textureCache(status))
        }
    }

    func makeTexture(
        from pixelBuffer: sending CVPixelBuffer, pixelFormat: MTLPixelFormat?, planeIndex: Int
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
        let format = try metalFormat(pixelFormat, for: CVPixelBufferGetPixelFormatType(pixelBuffer), plane: planeIndex)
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

final class ImageResources: MemoryPressureResponder {
    private struct Context: Hashable {
        let device: ObjectIdentifier
        let space: PixelColorSpace
        let isDeep: Bool
    }

    private static let contexts = Mutex<[Context: ImageResources]>([:])

    let queue: any MTLCommandQueue
    let context: CIContext
    let textureCache: PixelBufferTextureCache
    let pressure = PressureSubscription()

    init(device: any MTLDevice, color: PixelContract, label: String) throws(RenderingError) {
        let queue: any MTLCommandQueue =
            switch device.makeCommandQueue() {
            case let queue?: queue
            case nil: throw .renderFailed(nil)
            }
        queue.label = "\(label).Classic"
        let resources = try PixelBufferTextureCache.makeContext(queue: queue, device: device, color: color, label: label)
        self.queue = queue
        self.context = resources.context
        self.textureCache = resources.cache
    }

    static func shared(for device: any MTLDevice, color: PixelContract) throws(RenderingError) -> ImageResources {
        try contexts.withLock { contexts throws(RenderingError) in
            let key = Context(device: ObjectIdentifier(device), space: color.drawableColorSpace.linear, isDeep: color.isDeep)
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

    func applyMemoryPressure(_ level: MemoryPressure) async {
        await textureCache.flush()
        switch level {
        case .normal, .warning: context.reclaimResources()
        case .critical: context.clearCaches()
        }
    }
}

public final class ImagingQueue: MemoryPressureResponder {
    public let ring: FrameRing
    public let colorContract: PixelContract
    public let pressure = PressureSubscription()
    private let resources: ImageResources

    fileprivate init(ring: FrameRing, colorContract: PixelContract, resources: ImageResources) {
        self.ring = ring
        self.colorContract = colorContract
        self.resources = resources
    }

    public convenience init(ring: FrameRing, colorContract: PixelContract = .sdr, label: String = "Imaging.ImagingQueue") throws(RenderingError) {
        try self.init(ring: ring, colorContract: colorContract, resources: ImageResources(device: ring.device, color: colorContract, label: label))
        observeSystemPressure()
    }

    public convenience init(
        device: any MTLDevice, depth: RingDepth = .triple, colorContract: PixelContract = .sdr, label: String = "Imaging.ImagingQueue"
    ) throws(RenderingError) { try self.init(ring: FrameRing(device: device, depth: depth, label: "\(label).FrameRing"), colorContract: colorContract, label: label) }

    public var device: any MTLDevice { ring.device }
    public var commandQueue: any MTLCommandQueue { resources.queue }
    public var ciContext: CIContext { resources.context }

    // --- [RENDERING]

    public func render(
        _ image: CIImage, to destinationTexture: any MTLTexture, bounds: CGRect? = nil, role: ColorRole = .working, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = [],
        dithered: Bool = true, highlights: HighlightMapping? = nil
    ) async throws(RenderingError) {
        _ = try await producer?.completion()
        try await ring.waitForEvents(gpuWaits)
        let output = try colorContract.outputImage(image, for: role, highlights: highlights)
        try await ciContext.render(output, to: destinationTexture, bounds: bounds, on: commandQueue) { destination throws(RenderingError) in
            try colorContract.configureDestination(destination, for: role, dithered: dithered)
        }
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
        return switch BitmapLayout(.byte, isGray: true, isOpaque: true).image(of: Data(samples), width: width, height: height, in: CGColorSpaceCreateDeviceGray()) {
        case let image?: image
        case nil: throw .renderFailed(nil)
        }
    }

    // --- [PICTURES]

    public func picture(
        of revision: RasterRevision, longestSide: Int? = nil, role: ColorRole = .working, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = []
    ) async throws(RenderingError) -> ImageTexture {
        let (image, width, height) = try revision.image().fitted(longestSide: longestSide ?? .max)
        let texture = try makeTexture(width: width, height: height, role: role)
        try await render(image, to: texture, role: role, waitingFor: producer, gpuWaits: gpuWaits)
        return try picture(rendered: texture, role: role)
    }

    public func pyramid(of revision: RasterRevision, levels: Int = .max) async throws(RenderingError) -> [any MTLTexture] {
        try RenderingError.require(levels > 0, .parameters)
        let largest = try await picture(of: revision).texture
        let (width, height) = (largest.width, largest.height)
        var textures = [largest]
        try await (1..<min(levels, MipPyramid.levelCount(width: width, height: height))).async.forEach { level async throws(RenderingError) in
            let larger = textures[level - 1]
            let texture = try makeTexture(width: max(1, width >> level), height: max(1, height >> level), role: .working)
            let filter = CIFilter.lanczosScaleTransform()
            filter.inputImage = try picture(rendered: larger).image().clampedToExtent()
            filter.scale = Float(texture.height) / Float(larger.height)
            filter.aspectRatio = Float(texture.width) / Float(larger.width) / filter.scale
            switch filter.outputImage {
            case let scaled?: try await render(scaled, to: texture, bounds: CGRect(x: 0, y: 0, width: texture.width, height: texture.height))
            case nil: throw .renderFailed(nil)
            }
            textures.append(texture)
        }
        return textures
    }

    // --- [TEXTURES]

    public func makeTexture(
        width: Int, height: Int, role: ColorRole = .working, pixelFormat: MTLPixelFormat? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
        storageMode: MTLStorageMode = .private
    ) throws(RenderingError) -> any MTLTexture {
        try ImageGPU.texture(on: device, width: width, height: height, format: pixelFormat ?? colorContract.pixelFormat(for: role), storage: storageMode, usage: usage)
    }

    public func makeTexture(
        from surface: IOSurfaceRef, pixelFormat: MTLPixelFormat? = nil, planeIndex: Int = 0, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let planes = IOSurfaceGetPlaneCount(surface)
        try RenderingError.require((0..<max(planes, 1)).contains(planeIndex), .parameters)
        let (width, height) = planes > 0 ? (IOSurfaceGetWidthOfPlane(surface, planeIndex), IOSurfaceGetHeightOfPlane(surface, planeIndex)) : (IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface))
        let format = try metalFormat(pixelFormat, for: IOSurfaceGetPixelFormat(surface), plane: planeIndex)
        return try ImageGPU.texture(on: device, width: width, height: height, format: format, storage: .shared, usage: usage, over: (surface, planeIndex))
    }

    public func makeMetalTexture(
        from pixelBuffer: sending CVPixelBuffer, pixelFormat: MTLPixelFormat? = nil, planeIndex: Int = 0
    ) async throws(RenderingError) -> sending (texture: any MTLTexture, handle: CVMetalTexture) {
        try await resources.textureCache.makeTexture(from: pixelBuffer, pixelFormat: pixelFormat, planeIndex: planeIndex)
    }

    public func picture(rendered texture: any MTLTexture, role: ColorRole = .working) throws(RenderingError) -> ImageTexture {
        let alpha: metal_pixel_alpha = colorContract.alphaMode(for: role) == .premultiplied ? .premultiplied : .opaque
        return ImageTexture(texture, colorSpace: try colorContract.colorSpace(for: role), orientation: .downMirrored, alpha: alpha)
    }

    public func flushTextureCache() async { await resources.textureCache.flush() }

    // --- [MEMORY_PRESSURE]

    public func applyMemoryPressure(_ level: MemoryPressure) async {
        await resources.applyMemoryPressure(level)
        switch level {
        case .normal, .warning: ()
        case .critical: ring.releaseIdleMemory()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Renderer {
    public func edited(
        _ revision: RasterRevision, color: PixelContract? = nil, bundle: ShaderBundle? = nil, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = [],
        program: (ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass])
    ) async throws(RenderingError) -> RasterRevision {
        let queue = try imageContext(color: color ?? PixelContract(keeping: revision.layout))
        let (output, passes) = try await program(queue.picture(of: revision, waitingFor: producer, gpuWaits: gpuWaits), queue)
        try RenderingError.require(output.texture.device === device, .sameDevice)
        _ = try await passes.isEmpty ? nil : run(passes, bundle: bundle)
        return try revision.edited { _ throws(RenderingError) in
            try output.image().transformed(by: CGAffineTransform(translationX: revision.bounds.minX, y: revision.bounds.minY))
        }
    }

    public func imageContext(color: PixelContract = .sdr) throws(RenderingError) -> ImagingQueue {
        ImagingQueue(ring: offscreen, colorContract: color, resources: try .shared(for: device, color: color))
    }
}

private func metalFormat(_ stated: MTLPixelFormat?, for fourCC: OSType, plane: Int) throws(RenderingError) -> MTLPixelFormat {
    switch stated ?? metalFormat(for: fourCC, plane: plane) {
    case let format?: format
    case nil: throw .refused(RenderingError.Refusal(.unsupported, stating: "No texture reads plane \(plane) of the pixel format \(fourCC)"))
    }
}

private func metalFormat(for fourCC: OSType, plane: Int) -> MTLPixelFormat? {
    switch (fourCC, plane) {
    case (kCVPixelFormatType_32BGRA, 0): .bgra8Unorm
    case (kCVPixelFormatType_ARGB2101010LEPacked, 0): .bgr10a2Unorm
    case (kCVPixelFormatType_422YpCbCr8, 0): .bgrg422
    case (kCVPixelFormatType_422YpCbCr8_yuvs, 0): .gbgr422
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
