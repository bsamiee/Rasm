internal import Concurrency
internal import Containers
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import CoreImage.CIFilterBuiltins
@unsafe @preconcurrency public import CoreVideo
internal import Dispatch
internal import Encoding
internal import Foundation
public import Host
@unsafe @preconcurrency public import IOSurface
public import ImageIO
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct PixelPlane: Sendable {
    public let buffer: CVReadOnlyPixelBuffer
    public let properties: CVPixelBufferPlaneProperties
    fileprivate let view: any MTLTexture

    public var index: Int { view.iosurfacePlane }
    public var pixelFormat: MTLPixelFormat { view.pixelFormat }

    public func texture(in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(graph.commandQueue.device === view.device, .sameDevice)
        graph.retain(object: buffer)
        graph.retain(view)
        return view
    }

    public func texture(in commands: any MTLCommandBuffer) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(commands.device === view.device, .sameDevice)
        commands.addCompletedHandler { _ in extendLifetime(self) }
        return view
    }
}

@MemberwiseInit(.public) public struct ImageTexture: Sendable {
    @Init(label: "_") public let texture: any MTLTexture
    public let colorSpace: CGColorSpace?
    public let orientation: CGImagePropertyOrientation
    public let alpha: shading_color_alpha

    var layout: BitmapLayout {
        let format = texture.pixelFormat
        let depth: BitmapLayout.Depth =
            switch format {
            case .bgr10a2Unorm, .rgb10a2Unorm: .short
            default: format.bitmap?.depth ?? .half
            }
        return BitmapLayout(depth, isGray: colorSpace?.model == .monochrome, isOpaque: alpha == .opaque || !format.layout.has_alpha)
    }

    public func image() throws(RenderingError) -> CIImage {
        let options: [CIImageOption: Any] = [.colorSpace: colorSpace.map { $0 as Any } ?? NSNull()]
        let source = try RenderingError.require(CIImage(mtlTexture: texture, options: options)?.oriented(orientation), or: .unreadable(nil))
        return switch alpha {
        case .premultiplied: source
        case .straight: source.premultiplyingAlpha()
        case .opaque: source.settingAlphaOne(in: source.extent)
        }
    }
}

public final class ImagingQueue: MemoryPressureResponder {
    public let ring: FrameRing
    public let colorContract: PixelContract
    public let pressure = PressureSubscription()
    private let resources: ImageResources
    private let origin: Renderer?

    private init(ring: FrameRing, colorContract: PixelContract, resources: ImageResources, origin: Renderer?) {
        (self.ring, self.colorContract, self.resources, self.origin) = (ring, colorContract, resources, origin)
    }

    fileprivate convenience init(ring: FrameRing, colorContract: PixelContract, of renderer: Renderer) throws(RenderingError) {
        try self.init(ring: ring, colorContract: colorContract, resources: .shared(for: ring, color: colorContract), origin: renderer)
    }

    public convenience init(ring: FrameRing, colorContract: PixelContract = .sdr, label: String = "Imaging.ImagingQueue") throws(RenderingError) {
        try self.init(ring: ring, colorContract: colorContract, resources: ImageResources(device: ring.device, color: colorContract, label: label), origin: nil)
        observeSystemPressure()
    }

    public convenience init(device: any MTLDevice, depth: RingDepth = .triple, colorContract: PixelContract = .sdr, label: String = "Imaging.ImagingQueue") throws(RenderingError) {
        try self.init(ring: FrameRing(device: device, depth: depth, label: "\(label).FrameRing"), colorContract: colorContract, label: label)
    }

    public var device: any MTLDevice { ring.device }
    public var commandQueue: any MTLCommandQueue { resources.queue }
    public var ciContext: CIContext { resources.context }

    public var renderer: Renderer { get throws(RenderingError) { try origin.orShared(for: device) } }

    public func applyMemoryPressure(_ level: MemoryPressure) { resources.release([ring], under: level) }

    // --- [RENDERING]

    public func render(
        _ image: CIImage, to destinationTexture: any MTLTexture, bounds: CGRect? = nil, role: ColorRole = .working, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = [],
        dithered: Bool = true, highlights: HighlightMapping? = nil
    ) async throws(RenderingError) {
        _ = try await producer?.completion()
        try await ring.waitForEvents(gpuWaits)
        let output = try colorContract.outputImage(image, for: role, highlights: highlights)
        try await render(output, to: destinationTexture, bounds: bounds) { destination throws(RenderingError) in try colorContract.configureDestination(destination, for: role, dithered: dithered) }
    }

    package func render(
        _ image: CIImage, to texture: any MTLTexture, bounds: CGRect?, holding grant: Reservation? = nil, configure: (CIRenderDestination) throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        try RenderingError.require(texture.device === device, .sameDevice)
        try RenderingError.require(texture.textureType == .type2D, .textureType(.type2D))
        try RenderingError.require(texture.allows([]), .parameters)
        let target = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let region = bounds ?? (image.extent.hasFinitePixels ? CGRect(origin: image.extent.integral.origin, size: target.size) : target)
        let source = try region.finitePixelExtent().integral
        try RenderingError.require(source.width <= target.width && source.height <= target.height, .region)
        try await resources.renders.run { finish throws(RenderingError) in
            let commands = try RenderingError.require(commandQueue.makeCommandBuffer(), or: .renderFailed(nil))
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: commands)
            try configure(destination)
            _ = try RenderingError.bridging(as: RenderingError.renderFailed) { try ciContext.startTask(toRender: image, from: source, to: destination, at: .zero) }
            commands.addCompletedHandler { [resources] commands in
                withExtendedLifetime((resources, image, texture, grant)) { finish(.init(start: commands.gpuStartTime, end: commands.gpuEndTime, error: commands.error as NSError?)) }
            }
            commands.commit()
        }
        try RenderingError.checkCancellation()
    }

    public func toneMappedForDisplay(_ image: CIImage, displayHeadroom: Float? = nil, preferredDynamicRange: CIDynamicRangeOption? = nil) async throws(RenderingError) -> CIImage {
        let headroom = displayHeadroom ?? colorContract.dynamicRange.effectiveHeadroom
        let supported: ClosedRange<Float> = 1...Float.greatestFiniteMagnitude
        try RenderingError.require(supported.contains(headroom), .headroom(supported))
        let measured: CIImage? =
            switch (image.contentHeadroom, image.contentAverageLightLevel) {
            case (supported, let mean) where mean > 0 && mean.isFinite: image
            default: try await ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { [ciContext] in ciContext.calculateHDRStats(for: image) }
            }
        let filter = CIFilter.systemToneMap()
        filter.inputImage = try RenderingError.require(measured, or: .unmet(.region))
        filter.displayHeadroom = headroom
        filter.preferredDynamicRange = preferredDynamicRange ?? (colorContract.dynamicRange.isExtended ? .high : .standard)
        return try RenderingError.require(filter.outputImage, or: .renderFailed(nil))
    }

    public func createCGImage(
        from image: CIImage, bounds: CGRect? = nil, role: ColorRole = .working, highlights: HighlightMapping? = nil, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage { try await createCGImage(from: image, bounds: bounds, role: role, highlights: highlights, within: memory, holding: nil) }

    func createCGImage(
        from image: CIImage, bounds: CGRect?, role: ColorRole = .working, highlights: HighlightMapping? = nil, within memory: PixelBudget, holding held: Reservation?
    ) async throws(RenderingError) -> CGImage {
        let extent = try (bounds ?? image.extent).finitePixelExtent()
        let output = try colorContract.outputImage(image, for: role, highlights: highlights)
        switch role {
        case .mask:
            let samples = try await ciContext.samples(UInt8.self, of: output, in: extent.integral, format: colorContract.ciFormat(for: role), within: memory, holding: held) {
                [colorContract] destination throws(RenderingError) in try colorContract.configureDestination(destination, for: role)
            }
            let mask = BitmapLayout(.byte, isGray: true, isOpaque: true).image(of: Data(samples), width: extent.width, height: extent.height, in: CGColorSpaceCreateDeviceGray())
            return try RenderingError.require(mask, or: .renderFailed(nil))
        case .working, .drawable:
            let space = try colorContract.colorSpace(for: role)
            let format = colorContract.ciFormat(for: role)
            let bitmapFormat = format == .RGB10 ? CIFormat.RGBA16 : format
            let hdr = colorContract.dynamicRange.isExtended || (role == .working && image.contentHeadroom > 1)
            return try await ciContext.cgImage(of: output, in: extent.integral, format: bitmapFormat, colorSpace: space, calculatesHDRStats: hdr, within: memory, holding: held)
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

    public func pyramid(of revision: RasterRevision, levels: Int = .max, reducing reduction: imaging_pyramid_reduction = .mean) async throws(RenderingError) -> MipPyramid {
        let (image, width, height) = try revision.image().fitted(longestSide: .max)
        let pyramid = try MipPyramid(width: width, height: height, pixelFormat: colorContract.pixelFormat(for: .working), levels: levels, on: device)
        try await render(image, to: pyramid.texture)
        try await pyramid.reduce(on: self, by: reduction)
        return pyramid
    }

    public func texture(of picture: FieldPicture, isMipmapped: Bool = true, within memory: PixelBudget = .memory) async throws(RenderingError) -> any MTLTexture {
        let (revision, name): (RasterRevision, String) =
            switch picture.source {
            case .file(let url): (try await ImageSource.file(url).revision(at: picture.page, holds: picture.holds, within: memory), url.lastPathComponent)
            case .image(let drawn): (RasterRevision(drawn, holds: picture.holds), "The image")
            case .content, .made, .texture: throw .unmet(.requiredInput)
            }
        let layout = revision.layout
        let image = revision.image(in: picture.region)
        let bounds = try image.extent.finitePixelExtent()
        let (format, space): (MTLPixelFormat, PixelColorSpace?) =
            switch picture.holds {
            case .data: (layout.metalFormat, nil)
            case .color where layout.depth == .byte && revision.colorSpace?.base == PixelColorSpace.sRGB.cgColorSpace: (.rgba8Unorm, .sRGB)
            case .color: (.rgba16Float, .extendedLinearSRGB)
            }
        let isEncoded = space == .sRGB
        let isSingle = format.layout.channels == 1
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: bounds.width, height: bounds.height, mipmapped: isMipmapped && format.canFilter(on: device))
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.usage.formUnion(isEncoded ? .pixelFormatView : [])
        descriptor.storageMode = .private
        let grant = try await reserve(descriptor, holding: name, within: memory)
        defer { extendLifetime(grant) }
        let texture = try device.texture(descriptor, label: name)
        try RenderingError.require(texture.allocatedSize <= memory.bytes, .capacity(texture.allocatedSize, limit: memory.bytes))
        let most = CGFloat(Float16.greatestFiniteMagnitude)
        let output = try format == .rgba16Float && layout.depth == .float ? image.clampingRGB(to: -most...most) : image
        try await render(output, to: texture, bounds: bounds.integral, holding: grant) { destination in destination.store(in: space?.cgColorSpace, alpha: isSingle ? .none : .unpremultiplied) }
        let swizzle = isSingle ? MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .one) : texture.swizzle
        let view =
            isEncoded || isSingle
            ? texture.makeTextureView(pixelFormat: isEncoded ? .rgba8Unorm_srgb : format, textureType: .type2D, levels: 0..<texture.mipmapLevelCount, slices: 0..<1, swizzle: swizzle) : texture
        let shown = try RenderingError.require(view, or: .unavailable(.texture(width: bounds.width, height: bounds.height)))
        let pyramid = try texture.mipmapLevelCount > 1 ? MipPyramid(isEncoded ? shown : texture) : nil
        try await pyramid?.reduce(on: self, holding: grant)
        return shown
    }

    private func reserve(_ descriptor: MTLTextureDescriptor, holding name: String, within memory: PixelBudget) async throws(RenderingError) -> Reservation {
        let extent = device.maximumTexture2DExtent
        try RenderingError.require(
            max(descriptor.width, descriptor.height) <= extent, .outside(1...Double(extent)),
            stating: "\(name) is \(descriptor.width) by \(descriptor.height) pixels, and this GPU takes \(extent) a side")
        let (bytes, room) = (device.heapTextureSizeAndAlign(descriptor: descriptor).size, memory.bytes)
        try RenderingError.require(
            bytes <= room, .outside(0...Double(room)),
            stating: "\(name) takes \(bytes.formatted(.byteCount(style: .memory))) on the GPU, and a picture gets up to \(room.formatted(.byteCount(style: .memory))) here")
        return try await memory.reserve(bytes)
    }

    // --- [TEXTURES]

    public func makeTexture(
        width: Int, height: Int, role: ColorRole = .working, pixelFormat: MTLPixelFormat? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
        storageMode: MTLStorageMode = .private
    ) throws(RenderingError) -> any MTLTexture { try device.texture(width: width, height: height, format: pixelFormat ?? colorContract.pixelFormat(for: role), storage: storageMode, usage: usage) }

    public func makeTexture(
        from surface: IOSurfaceRef, pixelFormat: MTLPixelFormat? = nil, planeIndex: Int = 0, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let planes = IOSurfaceGetPlaneCount(surface)
        try RenderingError.require((0..<max(planes, 1)).contains(planeIndex), .parameters)
        let (width, height) = planes > 0 ? (IOSurfaceGetWidthOfPlane(surface, planeIndex), IOSurfaceGetHeightOfPlane(surface, planeIndex)) : (IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface))
        let fourCC = IOSurfaceGetPixelFormat(surface)
        let format = try planeFormat(for: fourCC, at: planeIndex, as: pixelFormat)
        return try device.texture(width: width, height: height, format: format, storage: .shared, usage: usage, over: (surface, planeIndex))
    }

    public func makeTexture(
        from pixelBuffer: CVPixelBuffer, pixelFormat: MTLPixelFormat? = nil, planeIndex: Int = 0, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> (texture: any MTLTexture, buffer: CVPixelBuffer) {
        let surface = try RenderingError.require(unsafe CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue(), or: .unmet(.storageMode(.shared)))
        return (try makeTexture(from: surface, pixelFormat: pixelFormat, planeIndex: planeIndex, usage: usage), pixelBuffer)
    }

    public func makeTexture(from buffer: CVReadOnlyPixelBuffer, planeIndex: Int = 0) throws(RenderingError) -> PixelPlane {
        let planes = buffer.planeProperties
        try RenderingError.require(planes.indices.contains(planeIndex), .parameters)
        return try buffer.withSurface { surface throws(RenderingError) in try plane(planeIndex, properties: planes[planeIndex], of: buffer, over: surface) }
    }

    public func makeTextures(from buffer: CVReadOnlyPixelBuffer) throws(RenderingError) -> [PixelPlane] {
        try buffer.withSurface { surface throws(RenderingError) in
            try buffer.planeProperties.enumerated().map { index, properties throws(RenderingError) in try plane(index, properties: properties, of: buffer, over: surface) }
        }
    }

    private func plane(_ index: Int, properties: CVPixelBufferPlaneProperties, of buffer: CVReadOnlyPixelBuffer, over surface: IOSurfaceRef) throws(RenderingError) -> PixelPlane {
        let format = try planeFormat(for: buffer.pixelFormatType.rawValue, at: index)
        let view = try device.texture(width: properties.size.width, height: properties.size.height, format: format, storage: .shared, usage: .shaderRead, over: (surface, index))
        return PixelPlane(buffer: buffer, properties: properties, view: view)
    }

    private func planeFormat(for fourCC: OSType, at index: Int, as format: MTLPixelFormat? = nil) throws(RenderingError) -> MTLPixelFormat {
        try RenderingError.require(
            format ?? CVPixelFormatType(rawValue: fourCC).plane(at: index)?.format, or: .refused(.init(.unsupported, stating: "No texture reads plane \(index) of the pixel format \(fourCC)")))
    }

    public func picture(rendered texture: any MTLTexture, role: ColorRole = .working) throws(RenderingError) -> ImageTexture {
        let alpha: shading_color_alpha = colorContract.alphaMode(for: role) == .premultiplied ? .premultiplied : .opaque
        return ImageTexture(texture, colorSpace: try colorContract.colorSpace(for: role), orientation: .downMirrored, alpha: alpha)
    }
}

final class ImageResources: MemoryPressureResponder {
    private struct Context: Hashable {
        let device: ObjectIdentifier
        let space: PixelColorSpace
        let isDeep: Bool
    }

    private struct Presented { weak var ring: FrameRing? }

    static let bitmaps = FrameSchedule(depth: 3, limit: .seconds(10), access: .process)
    private static let contexts = Mutex(BoundedCache<Context, ImageResources>())

    private static let defaultDevice = Renderer.defaultDevice.flatMap { device in device.supportsFamily(.metal4) ? device : nil }
    private static let software = CIContext(options: [
        .workingColorSpace: PixelColorSpace.extendedLinearDisplayP3.cgColorSpace as Any, .workingFormat: CIFormat.RGBAf.rawValue, .cacheIntermediates: false, .useSoftwareRenderer: true
    ])

    let queue: any MTLCommandQueue
    let context: CIContext
    let pressure = PressureSubscription()
    fileprivate let renders = FrameSchedule(depth: 3, limit: .seconds(10), access: .process)
    private let rings = Mutex<[Presented]>([])

    fileprivate init(device: any MTLDevice, color: PixelContract, label: String) throws(RenderingError) {
        queue = try RenderingError.require(device.makeCommandQueue(), or: .unavailable(.commandQueue))
        queue.label = "\(label).Classic"
        var options: [CIContextOption: Any] = [.cacheIntermediates: false, .name: label, .workingFormat: color.ciFormat(for: .working).rawValue]
        options[.workingColorSpace] = try color.colorSpace(for: .working).map { space in space as Any }
        context = CIContext(mtlCommandQueue: queue, options: options)
    }

    static func context(on device: any MTLDevice) throws(RenderingError) -> CIContext { try shared(on: device, color: PixelContract(keeping: .rgba32Float)).context }

    static func bitmapContext(for layout: BitmapLayout = .rgba16Float) -> CIContext {
        let resources = defaultDevice.flatMap { device in try? shared(on: device, color: PixelContract(keeping: layout)) }
        return resources?.context ?? software
    }

    fileprivate static func shared(for ring: FrameRing, color: PixelContract) throws(RenderingError) -> ImageResources {
        let resources = try shared(on: ring.device, color: color)
        resources.rings.withLock { held in held = held.filter { entry in entry.ring != nil && entry.ring !== ring } + [Presented(ring: ring)] }
        return resources
    }

    private static func shared(on device: any MTLDevice, color: PixelContract) throws(RenderingError) -> ImageResources {
        let key = Context(device: ObjectIdentifier(device), space: color.drawableColorSpace.linear, isDeep: color.isDeep)
        let entry = try contexts.withLock { cache throws(RenderingError) in
            try cache.resolve(forKey: key) { () throws(RenderingError) in
                let resources = try ImageResources(device: device, color: color, label: "Imaging.Context")
                resources.observeSystemPressure()
                return resources
            }
        }
        extendLifetime(entry.displaced)
        return entry.value
    }

    func applyMemoryPressure(_ level: MemoryPressure) { release(rings.withLock { held in held.compactMap(\.ring) }, under: level) }

    fileprivate func release(_ rings: [FrameRing], under level: MemoryPressure) {
        switch level {
        case .normal, .warning: context.reclaimResources()
        case .critical:
            context.clearCaches()
            rings.forEach { ring in ring.releaseIdleMemory() }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CVReadOnlyPixelBuffer {
    fileprivate func withSurface<Value: Sendable>(_ read: (IOSurfaceRef) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        let result = withUnsafeBackingIOSurfaceIfPresent { surface in Result { () throws(RenderingError) in try read(IOSurfaceRef(surface)) } }
        return try RenderingError.require(result, or: .unmet(.storageMode(.shared))).get()
    }
}

extension MipPyramid {
    fileprivate func reduce(on queue: ImagingQueue, by reduction: imaging_pyramid_reduction = .mean, holding grant: Reservation? = nil) async throws(RenderingError) {
        let work = try reductions(by: reduction)
        let label = "Imaging.Pyramid"
        let passes =
            grant.map { grant in
                [
                    Pass.recorded(label, filling: texture) { graph throws(RenderingError) in
                        graph.retain(object: grant)
                        try graph.encode(work)
                    }
                ]
            } ?? work
        _ = try await passes.isEmpty ? nil : queue.renderer.submit(passes, on: queue.ring, label: label).completion()
    }
}

extension Renderer {
    public func edited(
        _ revision: RasterRevision, color: PixelContract? = nil, bundle: ShaderBundle? = nil, waitingFor producer: GPUSubmission? = nil, gpuWaits: [QueueEventWait] = [],
        program: (ImageTexture, ImagingQueue) throws(RenderingError) -> (output: ImageTexture, passes: [Pass])
    ) async throws(RenderingError) -> RasterRevision {
        let queue = try imageContext(color: color ?? PixelContract(keeping: revision.layout))
        let (output, passes) = try await program(queue.picture(of: revision, waitingFor: producer, gpuWaits: gpuWaits), queue)
        try RenderingError.require(output.texture.device === device, .sameDevice)
        _ = try await passes.isEmpty ? nil : submit(passes, on: queue.ring, bundle: bundle).completion()
        return try revision.replacing(with: output.image().transformed(by: CGAffineTransform(translationX: revision.bounds.minX, y: revision.bounds.minY)))
    }

    public func imageContext(color: PixelContract = .sdr) throws(RenderingError) -> ImagingQueue { try ImagingQueue(ring: offscreenRing(), colorContract: color, of: self) }
}
