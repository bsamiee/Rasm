internal import Concurrency
internal import Darwin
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
        public var defaultQuality: DenoiseQuality = .balanced
        public var memoryBudgetMiB: UInt32? = nil
        public var jobLimit: Duration = .seconds(20)
    }

    public enum ColorEncoding: Sendable {
        case hdrLinear
        case ldrLinear
        case ldrSRGB

        fileprivate var flags: DenoiseFlags {
            switch self {
            case .hdrLinear: []
            case .ldrLinear: .ldrLinear
            case .ldrSRGB: .ldrSRGB
            }
        }
    }

    @MemberwiseInit(.public) public struct Plane: Sendable {
        public let buffer: any MTLBuffer
        public var format: DenoisePixelFormat = .float4
        public var byteOffset: UInt64 = 0
        public var rowBytes: UInt64? = nil

        @unsafe fileprivate var native: DenoisePlane {
            unsafe .init(buffer: Unmanaged.passUnretained(buffer as AnyObject).toOpaque(), byteOffset: byteOffset, rowBytes: rowBytes ?? 0, format: format, reserved: 0)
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
        public var quality: DenoiseQuality? = nil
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
        encoding: ColorEncoding = .hdrLinear, inputScale: Float? = nil, quality: DenoiseQuality? = nil
    ) async throws(RenderingError) {
        let inputs = [image, albedo, normal].compactMap(\.self)
        try ImageGPU.requireMatchingExtent(inputs, output)
        try RenderingError.require(output.device === device && renderer.device === device, .sameDevice)
        try RenderingError.require(([output] + inputs).allSatisfy { !$0.isFramebufferOnly && $0.storageMode != .memoryless }, .framebufferAccess)
        try RenderingError.require(output.pixelFormat == image.pixelFormat, .pixelFormat(output.pixelFormat))
        try RenderingError.require(albedo != nil || (normal == nil && !cleanAuxiliary), .parameters)
        let layout = try inputs.map { texture throws(RenderingError) -> (format: DenoisePixelFormat, row: Int, bytes: Int) in
            switch DenoisePixelFormat(texture: texture.pixelFormat) {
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

public final class IlluminationFilter: Sendable {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        public let light: any MTLTexture
        public var albedo: (any MTLTexture)? = nil

        fileprivate var textures: [any MTLTexture] { [light, albedo].compactMap(\.self) }
        @unsafe fileprivate var native: LightLayer {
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
    private let address: Mutex<UInt>

    public init(device: any MTLDevice, libraryURL: URL? = nil) throws(RenderingError) {
        let runtime = try DenoiserRuntime.load(explicitURL: libraryURL)
        let filter = try unsafe runtime.filter(device: device)
        self.device = device
        self.runtime = runtime
        self.address = Mutex(UInt(bitPattern: filter))
    }

    deinit { address.withLock { held in unsafe OpaquePointer(bitPattern: held).map { filter in unsafe runtime.destroy(filter: filter) } ?? () } }

    public func encode(
        _ diffuse: Layer, specular: Layer? = nil, depth: any MTLTexture, normal: any MTLTexture, motion: (any MTLTexture)? = nil, into output: any MTLTexture, settings: Settings = .init(),
        commands: any MTLCommandBuffer
    ) throws(RenderingError) {
        let inputs = diffuse.textures + (specular?.textures ?? []) + [depth, normal] + [motion].compactMap(\.self)
        try ImageGPU.requireMatchingExtent(inputs, output)
        try RenderingError.require(([output] + inputs).allSatisfy { $0.device === device } && commands.device === device, .sameDevice)
        try RenderingError.require((Int(metal_illumination_fewest_rounds)...Int(metal_illumination_most_rounds)).contains(settings.rounds), .parameters)
        let request = unsafe IlluminationRequest(
            commands: Unmanaged.passUnretained(commands as AnyObject).toOpaque(), layers: (diffuse.native, specular?.native ?? .init()),
            linearDepth: Unmanaged.passUnretained(depth as AnyObject).toOpaque(), worldNormal: Unmanaged.passUnretained(normal as AnyObject).toOpaque(),
            pixelsMoved: motion.map { unsafe Unmanaged.passUnretained($0 as AnyObject).toOpaque() }, output: Unmanaged.passUnretained(output as AnyObject).toOpaque(),
            inputScale: settings.inputScale, depthTolerance: settings.depthTolerance, normalExponent: settings.normalExponent, luminanceTolerance: settings.luminanceTolerance,
            renewal: settings.renewal, rounds: UInt32(settings.rounds))
        try address.withLock { held throws(RenderingError) in
            switch unsafe OpaquePointer(bitPattern: held) {
            case let filter?: try unsafe runtime.encode(filter, request: request)
            case nil: throw .unavailable(.denoiser)
            }
        }
        commands.addCompletedHandler { [inputs, output] _ in withExtendedLifetime((inputs, output)) {} }
    }
}

extension DenoisePixelFormat {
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

private final class DenoiserHandle: Sendable {
    private let runtime: DenoiserRuntime
    private let queue: any MTLCommandQueue
    private let worker = DispatchQueue(label: String(reflecting: DenoiserHandle.self), qos: .userInitiated)
    private let address: UInt
    private let schedule: FrameSchedule

    init(runtime: DenoiserRuntime, queue: any MTLCommandQueue, limit: Duration) throws(RenderingError) {
        let raw = try unsafe runtime.create(commandQueue: queue)
        self.address = UInt(bitPattern: raw)
        self.runtime = runtime
        self.queue = queue
        schedule = FrameSchedule(depth: 1, limit: limit, access: .process)
    }

    deinit {
        switch unsafe OpaquePointer(bitPattern: address) {
        case let raw?: unsafe runtime.destroy(raw)
        case nil: ()
        }
    }

    func run(_ job: Denoiser.Job, quality: DenoiseQuality, memoryBudgetMiB: UInt32?) async throws(RenderingError) {
        try await schedule.run(on: worker) { [self] () throws(RenderingError) in try execute(job, quality: quality, memoryBudgetMiB: memoryBudgetMiB) }
    }

    private func execute(_ job: Denoiser.Job, quality: DenoiseQuality, memoryBudgetMiB: UInt32?) throws(RenderingError) {
        let (kind, flags, inputScale, albedo, normal): (DenoiseKind, DenoiseFlags, Float, Denoiser.Plane?, Denoiser.Plane?) =
            switch job.target {
            case .beauty(let albedo, let normal, let clean, let encoding, let scale): (.beauty, encoding.flags.union(clean ? .cleanAux : []), scale ?? 0, albedo, normal)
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
        try withExtendedLifetime(job) { () throws(RenderingError) in
            let request = unsafe DenoiseRequest(
                image: job.image.native, output: job.output?.native ?? .init(), albedo: albedo?.native ?? .init(), normal: normal?.native ?? .init(), width: width, height: height,
                inputScale: inputScale, kind: kind, quality: quality, flags: flags, memoryBudgetMiB: memoryBudgetMiB ?? .max, reserved: 0)
            switch unsafe OpaquePointer(bitPattern: address) {
            case let raw?:
                try unsafe runtime.execute(raw, request: request)
                try unsafe runtime.sync(raw)
            case nil: throw .unavailable(.denoiser)
            }
        }
    }
}

@safe private final class DenoiserRuntime: Sendable {
    private static let cachedDefault = Mutex<DenoiserRuntime?>(nil)
    private static let libraryName = "librasm-denoising.dylib"

    typealias Handle = UnsafeMutablePointer<OpaquePointer?>

    private let handleAddress: UInt
    private let message: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
    private let release: @convention(c) (OpaquePointer?) -> Void
    private let open: @convention(c) (UInt64, UnsafeMutableRawPointer?, Handle?, Handle?) -> DenoiseStatus
    private let start: @convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, Handle?) -> DenoiseStatus
    private let finish: @convention(c) (OpaquePointer?, Handle?) -> DenoiseStatus
    private let close: @convention(c) (OpaquePointer?) -> Void
    private let build: @convention(c) (UnsafeMutableRawPointer?, Handle?) -> OpaquePointer?
    private let smooth: @convention(c) (OpaquePointer?, UnsafePointer<IlluminationRequest>?, Handle?) -> DenoiseStatus
    private let discard: @convention(c) (OpaquePointer?) -> Void

    @unsafe private init?(handle: UnsafeMutableRawPointer) {
        func symbol<Function>(_ name: String, as type: Function.Type = Function.self) -> Function? { unsafe dlsym(handle, name).map { address in unsafe unsafeBitCast(address, to: type) } }
        switch unsafe symbol("metal_denoiser_interface_digest", as: (@convention(c) () -> UInt64).self)?() {
        case denoisingInterfaceDigest: ()
        default: return nil
        }
        switch unsafe (
            (symbol("metal_error_message_read") as (@convention(c) (OpaquePointer?) -> UnsafePointer<CChar>)?), (symbol("metal_error_destroy") as (@convention(c) (OpaquePointer?) -> Void)?),
            (symbol("metal_denoiser_create") as (@convention(c) (UInt64, UnsafeMutableRawPointer?, Handle?, Handle?) -> DenoiseStatus)?),
            (symbol("metal_denoiser_execute") as (@convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, Handle?) -> DenoiseStatus)?),
            (symbol("metal_denoiser_sync") as (@convention(c) (OpaquePointer?, Handle?) -> DenoiseStatus)?), (symbol("metal_denoiser_destroy") as (@convention(c) (OpaquePointer?) -> Void)?),
            (symbol("metal_illumination_filter_create") as (@convention(c) (UnsafeMutableRawPointer?, Handle?) -> OpaquePointer?)?),
            (symbol("metal_illumination_filter_encode") as (@convention(c) (OpaquePointer?, UnsafePointer<IlluminationRequest>?, Handle?) -> DenoiseStatus)?),
            (symbol("metal_illumination_filter_destroy") as (@convention(c) (OpaquePointer?) -> Void)?)
        ) {
        case let (message?, release?, open?, start?, finish?, close?, build?, smooth?, discard?):
            self.handleAddress = UInt(bitPattern: handle)
            unsafe self.message = message
            unsafe self.release = release
            unsafe self.open = open
            unsafe self.start = start
            unsafe self.finish = finish
            unsafe self.close = close
            unsafe self.build = build
            unsafe self.smooth = smooth
            unsafe self.discard = discard
        default: return nil
        }
    }

    deinit {
        switch unsafe UnsafeMutableRawPointer(bitPattern: handleAddress) {
        case let handle?: _ = unsafe dlclose(handle)
        case nil: ()
        }
    }

    static func load(explicitURL: URL?) throws(RenderingError) -> DenoiserRuntime {
        switch explicitURL {
        case let url?: try open(candidates: [url.path(percentEncoded: false)])
        case nil:
            try cachedDefault.withLock { held throws(RenderingError) in
                switch held {
                case let existing?: return existing
                case nil:
                    let loaded = try open(candidates: defaultCandidates())
                    held = loaded
                    return loaded
                }
            }
        }
    }

    private static func defaultCandidates() -> [String?] {
        let bundled = Bundle.main.privateFrameworksURL?.appending(component: libraryName).path(percentEncoded: false)
        let adjacent = Bundle.main.executableURL?.deletingLastPathComponent().appending(component: libraryName).path(percentEncoded: false)
        return [nil, "@rpath/\(libraryName)", libraryName] + [bundled, adjacent].compactMap(\.self).map(Optional.some)
    }

    private static func open(candidates: [String?]) throws(RenderingError) -> DenoiserRuntime {
        let resolved: DenoiserRuntime? = candidates.lazy.compactMap { path in
            let opened =
                switch path {
                case nil: unsafe dlopen(nil, RTLD_LAZY)
                case let path?: unsafe dlopen(path, RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST)
                }
            return unsafe opened.flatMap { handle in
                switch unsafe DenoiserRuntime(handle: handle) {
                case let runtime?: return runtime
                case nil:
                    _ = unsafe dlclose(handle)
                    return nil
                }
            }
        }.first
        return switch resolved {
        case let runtime?: runtime
        case nil: throw .unavailable(.denoiser)
        }
    }

    @unsafe func create(commandQueue: any MTLCommandQueue) throws(RenderingError) -> OpaquePointer {
        var denoiser: OpaquePointer?
        var error: OpaquePointer?
        let queuePointer = unsafe Unmanaged.passUnretained(commandQueue as AnyObject).toOpaque()
        let status = unsafe open(denoisingInterfaceDigest, queuePointer, &denoiser, &error)
        try unsafe check(status, error: error)
        return switch unsafe denoiser {
        case let handle?: unsafe handle
        case nil: throw .unavailable(.denoiser)
        }
    }

    @unsafe func execute(_ denoiser: OpaquePointer, request: DenoiseRequest) throws(RenderingError) {
        var error: OpaquePointer?
        let status = withUnsafePointer(to: request) { pointer in unsafe start(denoiser, pointer, &error) }
        try unsafe check(status, error: error)
    }

    @unsafe func sync(_ denoiser: OpaquePointer) throws(RenderingError) {
        var error: OpaquePointer?
        let status = unsafe finish(denoiser, &error)
        try unsafe check(status, error: error)
    }

    @unsafe private func check(_ status: DenoiseStatus, error: OpaquePointer?) throws(RenderingError) {
        defer { unsafe release(error) }
        switch status {
        case .done: ()
        default:
            let text = unsafe error.map { unsafe String(cString: message($0)) }.flatMap { $0.isEmpty ? nil : $0 }
            let underlying = text.map { NSError(domain: "Denoising", code: Int(status.rawValue), userInfo: [NSLocalizedDescriptionKey: $0]) }
            let failure: RenderingError.DenoiseFailure =
                switch status {
                case .invalid: .invalidRequest
                case .unsupported: .unsupportedHardware
                case .outOfMemory: .outOfMemory
                case .failed, .done: .executionFailed
                }
            throw .denoisingFailed(failure, underlying)
        }
    }

    @unsafe func destroy(_ denoiser: OpaquePointer) { unsafe close(denoiser) }

    @unsafe func filter(device: any MTLDevice) throws(RenderingError) -> OpaquePointer {
        var error: OpaquePointer?
        let made = unsafe build(Unmanaged.passUnretained(device as AnyObject).toOpaque(), &error)
        try unsafe check(made == nil ? .unsupported : .done, error: error)
        return switch unsafe made {
        case let filter?: unsafe filter
        case nil: throw .unavailable(.denoiser)
        }
    }

    @unsafe func encode(_ filter: OpaquePointer, request: IlluminationRequest) throws(RenderingError) {
        var error: OpaquePointer?
        let status = withUnsafePointer(to: request) { pointer in unsafe smooth(filter, pointer, &error) }
        try unsafe check(status, error: error)
    }

    @unsafe func destroy(filter: OpaquePointer) { unsafe discard(filter) }
}
