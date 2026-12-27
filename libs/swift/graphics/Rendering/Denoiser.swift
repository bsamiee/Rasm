internal import Algorithms
internal import Concurrency
public import Denoising
internal import Dispatch
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct Denoiser: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var libraryURL: URL? = nil
        public var defaultQuality: metal_denoise_quality = .balanced
        public var memoryBudgetMiB: UInt32? = nil
        public var jobLimit: Duration = .seconds(20)
    }

    public enum ColorEncoding: Sendable {
        case hdrLinear
        case ldrLinear
        case ldrSRGB

        fileprivate var flags: metal_denoise_flags {
            switch self {
            case .hdrLinear: []
            case .ldrLinear: .ldr_linear
            case .ldrSRGB: .ldr_srgb
            }
        }
    }

    @MemberwiseInit(.public) public struct Plane: Sendable {
        public let buffer: any MTLBuffer
        public var format: metal_pixel_format = .float4
        public var byteOffset: UInt64 = 0
        public var rowBytes: UInt64? = nil

        @unsafe fileprivate var native: metal_denoise_plane {
            unsafe .init(buffer: Unmanaged.passUnretained(buffer as AnyObject).toOpaque(), byte_offset: byteOffset, row_bytes: rowBytes ?? 0, format: format, reserved: 0)
        }
    }

    public enum Target: Sendable {
        case beauty(albedo: Plane? = nil, normal: Plane? = nil, cleanAuxiliary: Bool = false, encoding: ColorEncoding = .hdrLinear, inputScale: Float? = nil)
        case lightmap(directional: Bool = false, inputScale: Float? = nil)
        case albedo
        case normal
    }

    @MemberwiseInit(.public) public struct Job: Sendable {
        public let image: Plane
        public let width: Int
        public let height: Int
        public var output: Plane? = nil
        public var target: Target = .beauty()
        public var quality: metal_denoise_quality? = nil
    }

    public let device: any MTLDevice
    public let configuration: Configuration
    private let handle: DenoiserHandle

    public init(device: any MTLDevice, configuration: Configuration = .init()) throws(RenderingError) {
        let runtime = try DenoiserRuntime.load(explicitURL: configuration.libraryURL)
        let queue: any MTLCommandQueue =
            switch device.makeCommandQueue() {
            case let queue?: queue
            case nil: throw .unavailable(.commandQueue)
            }
        self.device = device
        self.configuration = configuration
        self.handle = try DenoiserHandle(runtime: runtime, queue: queue, limit: configuration.jobLimit)
    }

    @concurrent public func denoise(_ job: Job) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        try await handle.run(job, quality: job.quality ?? configuration.defaultQuality, memoryBudgetMiB: configuration.memoryBudgetMiB)
        try RenderingError.checkCancellation()
    }

    @concurrent public func denoise(
        image: any MTLTexture, into output: any MTLTexture, using renderer: Renderer, albedo: (any MTLTexture)? = nil, normal: (any MTLTexture)? = nil, cleanAuxiliary: Bool = false,
        encoding: ColorEncoding = .hdrLinear, inputScale: Float? = nil, quality: metal_denoise_quality? = nil
    ) async throws(RenderingError) {
        let inputs = [image, albedo, normal].compactMap(\.self)
        try ImageGPU.requireMatchingExtent(inputs, output)
        try RenderingError.require(output.device === device && renderer.device === device, .sameDevice)
        try RenderingError.require(([output] + inputs).allSatisfy { !$0.isFramebufferOnly && $0.storageMode != .memoryless }, .framebufferAccess)
        try RenderingError.require(output.pixelFormat == image.pixelFormat, .pixelFormat(output.pixelFormat))
        try RenderingError.require(albedo != nil || (normal == nil && !cleanAuxiliary), .parameters)
        let layout = try inputs.map { texture throws(RenderingError) -> (format: metal_pixel_format, row: Int, bytes: Int) in
            switch metal_pixel_format(texture: texture.pixelFormat) {
            case let format?:
                let row = texture.width * format.bytesPerPixel
                return (format, row, row * texture.height)
            case nil: throw .unmet(.pixelFormat(texture.pixelFormat))
            }
        }
        let alignment = layout.map(\.format.bytesPerPixel).max() ?? 1
        let copies = layout.reduce(into: (end: 0, offsets: [Int]())) { plan, plane in
            let offset = (plan.end + alignment - 1) / alignment * alignment
            plan.offsets.append(offset)
            plan.end = offset + plane.bytes
        }
        func allocate(_ bytes: Int) throws(RenderingError) -> any MTLBuffer { try device.buffer(of: UInt8.self, count: bytes, options: [.storageModePrivate, .hazardTrackingModeTracked]) }
        let (planes, buffers): ([Plane], [any MTLBuffer]) =
            switch copies.end <= device.maxBufferLength {
            case true:
                try { () throws(RenderingError) -> ([Plane], [any MTLBuffer]) in
                    let buffer = try allocate(copies.end)
                    let planes = zip(layout, copies.offsets).map { plane, offset in Plane(buffer: buffer, format: plane.format, byteOffset: UInt64(offset), rowBytes: UInt64(plane.row)) }
                    return (planes, [buffer])
                }()
            case false:
                try { () throws(RenderingError) -> ([Plane], [any MTLBuffer]) in
                    let planes = try layout.map { plane throws(RenderingError) in Plane(buffer: try allocate(plane.bytes), format: plane.format, rowBytes: UInt64(plane.row)) }
                    return (planes, planes.map(\.buffer))
                }()
            }
        let region = MTLRegionMake2D(0, 0, image.width, image.height)
        let upload = Pass.encode(label: "Denoiser.Upload", reads: inputs, writes: buffers, stages: .blit) { scope in
            zip(inputs, planes).forEach { texture, plane in
                scope.encoder.copy(
                    sourceTexture: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: region.origin, sourceSize: region.size, destinationBuffer: plane.buffer,
                    destinationOffset: Int(plane.byteOffset), destinationBytesPerRow: Int(plane.rowBytes ?? 0), destinationBytesPerImage: 0)
            }
        }
        _ = try await renderer.run([upload])
        let job = Job(
            image: planes[0], width: image.width, height: image.height,
            target: .beauty(albedo: planes.dropFirst().first, normal: planes.dropFirst(2).first, cleanAuxiliary: cleanAuxiliary, encoding: encoding, inputScale: inputScale), quality: quality)
        try await denoise(job)
        let primary = planes[0]
        let download = Pass.encode(label: "Denoiser.Download", reads: [primary.buffer], writes: [output], stages: .blit) { scope in
            scope.encoder.copy(
                sourceBuffer: primary.buffer, sourceOffset: Int(primary.byteOffset), sourceBytesPerRow: layout[0].row, sourceBytesPerImage: 0, sourceSize: region.size, destinationTexture: output,
                destinationSlice: 0, destinationLevel: 0, destinationOrigin: region.origin)
        }
        _ = try await renderer.run([download])
    }
}

@safe public final class IlluminationFilter: Sendable {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        public let light: any MTLTexture
        public var albedo: (any MTLTexture)? = nil

        fileprivate var textures: [any MTLTexture] { [light, albedo].compactMap(\.self) }
        @unsafe fileprivate var native: metal_light_layer {
            unsafe .init(light: Unmanaged.passUnretained(light as AnyObject).toOpaque(), albedo: albedo.map { unsafe Unmanaged.passUnretained($0 as AnyObject).toOpaque() })
        }
    }

    @MemberwiseInit(.public) public struct Settings: Equatable, Sendable {
        public var inputScale: Float = 1
        public var depthTolerance: Float = 0.01
        public var normalExponent: Float = 128
        public var luminanceTolerance: Float = 4
        public var renewal: Float = 0.2
        public var rounds: Int = 5
    }

    public let device: any MTLDevice
    private let runtime: DenoiserRuntime
    private let handle: metal_illumination_filter

    public init(device: any MTLDevice, libraryURL: URL? = nil) throws(RenderingError) {
        let runtime = try DenoiserRuntime.load(explicitURL: libraryURL)
        self.device = device
        self.runtime = runtime
        unsafe handle = try runtime.make { filter, error in unsafe runtime.interface.illumination_filter_create(Unmanaged.passUnretained(device as AnyObject).toOpaque(), filter, error) }
    }

    deinit { withExtendedLifetime((runtime, device)) { unsafe runtime.interface.illumination_filter_destroy(handle) } }

    public func encode(
        _ diffuse: Layer, specular: Layer? = nil, depth: any MTLTexture, normal: any MTLTexture, motion: (any MTLTexture)? = nil, into output: any MTLTexture, settings: Settings = .init(),
        commands: any MTLCommandBuffer
    ) throws(RenderingError) {
        let inputs = diffuse.textures + (specular?.textures ?? []) + [depth, normal] + [motion].compactMap(\.self)
        try ImageGPU.requireMatchingExtent(inputs, output)
        try RenderingError.require(output.device === device && commands.device === device, .sameDevice)
        try RenderingError.require((Int(metal_illumination_fewest_rounds)...Int(metal_illumination_most_rounds)).contains(settings.rounds), .parameters)
        let request = unsafe metal_illumination_request(
            commands: Unmanaged.passUnretained(commands as AnyObject).toOpaque(), diffuse: diffuse.native, specular: specular?.native ?? .init(),
            linear_depth: Unmanaged.passUnretained(depth as AnyObject).toOpaque(), world_normal: Unmanaged.passUnretained(normal as AnyObject).toOpaque(),
            pixels_moved: motion.map { unsafe Unmanaged.passUnretained($0 as AnyObject).toOpaque() }, output: Unmanaged.passUnretained(output as AnyObject).toOpaque(),
            input_scale: settings.inputScale, depth_tolerance: settings.depthTolerance, normal_exponent: settings.normalExponent, luminance_tolerance: settings.luminanceTolerance,
            renewal: settings.renewal, rounds: UInt32(settings.rounds))
        defer { withExtendedLifetime((self, commands, inputs, output)) {} }
        try withUnsafePointer(to: request) { pointer throws(RenderingError) in try unsafe runtime.perform { error in unsafe runtime.interface.illumination_filter_encode(handle, pointer, error) } }
    }
}

extension metal_pixel_format {
    fileprivate init?(texture format: MTLPixelFormat) {
        switch format {
        case .rgba32Float: self = .float4
        case .rgba16Float: self = .half4
        default: return nil
        }
    }

    public var metalPixelFormat: MTLPixelFormat {
        switch self {
        case .float4: .rgba32Float
        case .half4: .rgba16Float
        }
    }

    public var bytesPerPixel: Int {
        switch self {
        case .float4: MemoryLayout<SIMD4<Float>>.stride
        case .half4: MemoryLayout<SIMD4<UInt16>>.stride
        }
    }
}

@safe private final class DenoiserHandle: Sendable {
    private let runtime: DenoiserRuntime
    private let queue: any MTLCommandQueue
    private let worker = DispatchQueue(label: String(reflecting: DenoiserHandle.self), qos: .userInitiated)
    private let handle: metal_denoiser
    private let schedule: FrameSchedule

    init(runtime: DenoiserRuntime, queue: any MTLCommandQueue, limit: Duration) throws(RenderingError) {
        unsafe handle = try runtime.make { denoiser, error in unsafe runtime.interface.create(interfaceDigestForDenoising, Unmanaged.passUnretained(queue as AnyObject).toOpaque(), denoiser, error) }
        self.runtime = runtime
        self.queue = queue
        schedule = FrameSchedule(depth: 1, limit: limit, access: .process)
    }

    deinit { unsafe runtime.retire(handle) }

    func run(_ job: Denoiser.Job, quality: metal_denoise_quality, memoryBudgetMiB: UInt32?) async throws(RenderingError) {
        try await schedule.run(on: worker) { [self] () throws(RenderingError) in try execute(job, quality: quality, memoryBudgetMiB: memoryBudgetMiB) }
    }

    private func execute(_ job: Denoiser.Job, quality: metal_denoise_quality, memoryBudgetMiB: UInt32?) throws(RenderingError) {
        let (kind, flags, inputScale, albedo, normal): (metal_denoise_kind, metal_denoise_flags, Float, Denoiser.Plane?, Denoiser.Plane?) =
            switch job.target {
            case .beauty(let albedo, let normal, let clean, let encoding, let scale): (.beauty, encoding.flags.union(clean ? .clean_aux : []), scale ?? 0, albedo, normal)
            case .lightmap(let directional, let scale): (.lightmap, directional ? .directional : [], scale ?? 0, nil, nil)
            case .albedo: (.albedo, [], 0, nil, nil)
            case .normal: (.normal, [], 0, nil, nil)
            }
        let device = queue.device
        try RenderingError.require([job.image, job.output, albedo, normal].allSatisfy { $0.map { $0.buffer.device === device } ?? true }, .sameDevice)
        let (width, height): (UInt32, UInt32) =
            switch (UInt32(exactly: job.width), UInt32(exactly: job.height)) {
            case (let wide?, let high?) where wide > 0 && high > 0: (wide, high)
            default: throw .unmet(.parameters)
            }
        defer { withExtendedLifetime((self, job)) {} }
        let request = unsafe metal_denoise_request(
            image: job.image.native, output: job.output?.native ?? .init(), albedo: albedo?.native ?? .init(), normal: normal?.native ?? .init(), width: width, height: height, input_scale: inputScale,
            kind: kind, quality: quality, flags: flags, memory_budget_mib: memoryBudgetMiB ?? .max, reserved: 0)
        try withUnsafePointer(to: request) { pointer throws(RenderingError) in try unsafe runtime.perform { error in unsafe runtime.interface.execute(handle, pointer, error) } }
        try unsafe runtime.perform { error in unsafe runtime.interface.sync(handle, error) }
    }
}

@safe private final class DenoiserRuntime: Sendable {
    private static let cachedDefault = AtomicLazyReference<DenoiserRuntime>()
    private static let libraryName = "librasm-denoising.dylib"
    private let library: NativeLibrary
    let interface: metal_denoiser_interface

    private init?(library: NativeLibrary, resolve: metal_denoiser_interface_resolver) {
        defer { withExtendedLifetime(library) {} }
        switch unsafe resolve(interfaceDigestForDenoising) {
        case let table?:
            self.library = library
            self.interface = unsafe table.pointee
        case nil: return nil
        }
    }

    static func load(explicitURL: URL?) throws(RenderingError) -> DenoiserRuntime {
        switch explicitURL {
        case let url?: try open(candidates: [url.path(percentEncoded: false)])
        case nil:
            switch cachedDefault.load() {
            case let runtime?: runtime
            case nil: cachedDefault.storeIfNil(try open(candidates: defaultCandidates()))
            }
        }
    }

    private static func defaultCandidates() -> [String?] {
        let bundled = Bundle.main.privateFrameworksURL?.appending(component: libraryName).path(percentEncoded: false)
        let adjacent = Bundle.main.executableURL?.deletingLastPathComponent().appending(component: libraryName).path(percentEncoded: false)
        return [nil, "@rpath/\(libraryName)", libraryName] + [bundled, adjacent].compactMap(\.self).map(Optional.some)
    }

    private static func open(candidates: [String?]) throws(RenderingError) -> DenoiserRuntime {
        let resolved = candidates.firstNonNil { path in
            unsafe NativeLibrary.resolve("metal_denoiser_interface_resolve", as: metal_denoiser_interface_resolver.self, in: path).flatMap { resolved in
                unsafe DenoiserRuntime(library: resolved.library, resolve: resolved.function)
            }
        }
        return switch resolved {
        case let runtime?: runtime
        case nil: throw .unavailable(.denoiser)
        }
    }

    @unsafe func make<Handle>(_ call: (UnsafeMutablePointer<Handle?>, UnsafeMutablePointer<metal_error?>) -> metal_status) throws(RenderingError) -> Handle {
        var handle: Handle?
        try unsafe perform { error in unsafe call(&handle, error) }
        return switch handle {
        case let made?: made
        case nil: throw .unavailable(.denoiser)
        }
    }

    @unsafe func perform(_ call: (UnsafeMutablePointer<metal_error?>) -> metal_status) throws(RenderingError) {
        var error: metal_error?
        defer { withExtendedLifetime(library) { unsafe interface.error_destroy(error) } }
        let status = unsafe call(&error)
        let failure: RenderingError.DenoiseFailure? =
            switch status {
            case .done: nil
            case .invalid: .invalidRequest
            case .unsupported: .unsupportedHardware
            case .out_of_memory: .outOfMemory
            case .endless: .timedOut
            case .failed: .executionFailed
            }
        switch failure {
        case nil: ()
        case let failure?:
            let text = unsafe String(cString: interface.error_message_read(error))
            let underlying = text.isEmpty ? nil : NSError(domain: "Denoising", code: Int(status.rawValue), userInfo: [NSLocalizedDescriptionKey: text])
            throw .denoisingFailed(failure, underlying)
        }
    }

    @unsafe func retire(_ denoiser: metal_denoiser) {
        let context = unsafe Unmanaged.passRetained(self).toOpaque()
        unsafe interface.retire(denoiser, context) { context in
            switch unsafe context {
            case let context?: unsafe Unmanaged<DenoiserRuntime>.fromOpaque(context).release()
            case nil: ()
            }
        }
        withExtendedLifetime(self) {}
    }
}
