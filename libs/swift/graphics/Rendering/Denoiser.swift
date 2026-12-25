internal import Concurrency
internal import Darwin
internal import Denoising
internal import Dispatch
public import Foundation
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct Denoiser: Sendable {
    public struct Configuration: Equatable, Sendable {
        public let libraryURL: URL?
        public let defaultQuality: Quality
        public let memoryBudgetMiB: UInt32?
        public let jobLimit: Duration

        public init(libraryURL: URL? = nil, defaultQuality: Quality = .balanced, memoryBudgetMiB: UInt32? = nil, jobLimit: Duration = .seconds(60)) {
            self.libraryURL = libraryURL
            self.defaultQuality = defaultQuality
            self.memoryBudgetMiB = memoryBudgetMiB
            self.jobLimit = jobLimit
        }
    }

    public enum PixelFormat: Sendable {
        case float4
        case half4

        fileprivate init?(metal format: MTLPixelFormat) {
            switch format {
            case .rgba32Float: self = .float4
            case .rgba16Float: self = .half4
            default: return nil
            }
        }

        fileprivate var native: DenoisePixelFormat {
            switch self {
            case .float4: .float4
            case .half4: .half4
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

    public enum Quality: Sendable {
        case fast
        case balanced
        case high

        fileprivate var native: DenoiseQuality {
            switch self {
            case .fast: .fast
            case .balanced: .balanced
            case .high: .high
            }
        }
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

    public struct Plane: Sendable {
        public let buffer: any MTLBuffer
        public let format: PixelFormat
        public let byteOffset: UInt64
        public let rowBytes: UInt64?

        public init(buffer: any MTLBuffer, format: PixelFormat = .float4, byteOffset: UInt64 = 0, rowBytes: UInt64? = nil) {
            self.buffer = buffer
            self.format = format
            self.byteOffset = byteOffset
            self.rowBytes = rowBytes
        }

        @unsafe fileprivate var native: DenoisePlane {
            unsafe .init(buffer: Unmanaged.passUnretained(buffer as AnyObject).toOpaque(), byteOffset: byteOffset, rowBytes: rowBytes ?? 0, format: format.native, reserved: 0)
        }
    }

    public enum Target: Sendable {
        case beauty(albedo: Plane? = nil, normal: Plane? = nil, cleanAuxiliary: Bool = false, encoding: ColorEncoding = .hdrLinear, inputScale: Float? = nil)
        case lightmap(directional: Bool = false, inputScale: Float? = nil)
        case albedo
        case normal
    }

    public struct Job: Sendable {
        public let image: Plane
        public let output: Plane?
        public let width: Int
        public let height: Int
        public let target: Target
        public let quality: Quality?

        public init(image: Plane, width: Int, height: Int, output: Plane? = nil, target: Target = .beauty(), quality: Quality? = nil) {
            self.image = image
            self.output = output
            self.width = width
            self.height = height
            self.target = target
            self.quality = quality
        }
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
        encoding: ColorEncoding = .hdrLinear, inputScale: Float? = nil, quality: Quality? = nil
    ) async throws(RenderingError) {
        let inputs = [image, albedo, normal].compactMap(\.self)
        try ImageGPU.requireMatchingExtent(inputs, output)
        try RenderingError.require(output.device === device && renderer.device === device, .sameDevice)
        try RenderingError.require(([output] + inputs).allSatisfy { !$0.isFramebufferOnly && $0.storageMode != .memoryless }, .framebufferAccess)
        try RenderingError.require(output.pixelFormat == image.pixelFormat, .pixelFormat(output.pixelFormat))
        try RenderingError.require(albedo != nil || (normal == nil && !cleanAuxiliary), .parameters)
        let layout = try inputs.map { texture throws(RenderingError) -> (format: PixelFormat, row: Int, bytes: Int) in
            switch PixelFormat(metal: texture.pixelFormat) {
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

    func run(_ job: Denoiser.Job, quality: Denoiser.Quality, memoryBudgetMiB: UInt32?) async throws(RenderingError) {
        try await schedule.settled()
        _ = try schedule.clearFault()
        let slot = try await schedule.acquire()
        let result = Deferred<Void, RenderingError>()
        do {
            let id = try schedule.begin(on: slot, answer: { _, outcome in result.resolve(with: outcome.map { _ in }) }, retire: {})
            worker.async { [self] in
                result.resolve(with: Result { () throws(RenderingError) in try execute(job, quality: quality, memoryBudgetMiB: memoryBudgetMiB) })
                schedule.complete(id, with: .init(start: 0, end: 0, error: nil))
            }
        } catch {
            schedule.release(slot)
            throw error
        }
        try await result.value()
    }

    private func execute(_ job: Denoiser.Job, quality: Denoiser.Quality, memoryBudgetMiB: UInt32?) throws(RenderingError) {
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
                inputScale: inputScale, kind: kind, quality: quality.native, flags: flags, memoryBudgetMiB: memoryBudgetMiB ?? .max, reserved: 0)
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

    private let handleAddress: UInt
    private let errorMessageFn: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
    private let errorDestroyFn: @convention(c) (OpaquePointer?) -> Void
    private let createFn: @convention(c) (UInt64, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus
    private let destroyFn: @convention(c) (OpaquePointer?) -> Void
    private let executeFn: @convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus
    private let syncFn: @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus

    @unsafe private init(
        handle: UnsafeMutableRawPointer, errorMessageFn: @escaping @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>, errorDestroyFn: @escaping @convention(c) (OpaquePointer?) -> Void,
        createFn: @escaping @convention(c) (UInt64, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus,
        destroyFn: @escaping @convention(c) (OpaquePointer?) -> Void,
        executeFn: @escaping @convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus,
        syncFn: @escaping @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus
    ) {
        self.handleAddress = UInt(bitPattern: handle)
        unsafe self.errorMessageFn = errorMessageFn
        unsafe self.errorDestroyFn = errorDestroyFn
        unsafe self.createFn = createFn
        unsafe self.destroyFn = destroyFn
        unsafe self.executeFn = executeFn
        unsafe self.syncFn = syncFn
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
                switch unsafe resolveSymbols(in: handle) {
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

    @unsafe private static func resolveSymbols(in handle: UnsafeMutableRawPointer) -> DenoiserRuntime? {
        func symbol<Fn>(_ name: String, as type: Fn.Type) -> Fn? { unsafe dlsym(handle, name).map { pointer in unsafe unsafeBitCast(pointer, to: type) } }
        let digest = symbol("metal_denoiser_interface_digest", as: (@convention(c) () -> UInt64).self).map { $0() }
        return
            switch unsafe (
                digest, symbol("metal_error_message_read", as: (@convention(c) (OpaquePointer?) -> UnsafePointer<CChar>).self),
                symbol("metal_error_destroy", as: (@convention(c) (OpaquePointer?) -> Void).self),
                symbol(
                    "metal_denoiser_create", as: (@convention(c) (UInt64, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus).self
                ), symbol("metal_denoiser_destroy", as: (@convention(c) (OpaquePointer?) -> Void).self),
                symbol("metal_denoiser_execute", as: (@convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus).self),
                symbol("metal_denoiser_sync", as: (@convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus).self)
            )
        {
        case (let digest?, let message?, let errorDestroy?, let create?, let destroy?, let execute?, let sync?) where digest == denoisingInterfaceDigest:
            unsafe DenoiserRuntime(handle: handle, errorMessageFn: message, errorDestroyFn: errorDestroy, createFn: create, destroyFn: destroy, executeFn: execute, syncFn: sync)
        default: nil
        }
    }

    @unsafe func create(commandQueue: any MTLCommandQueue) throws(RenderingError) -> OpaquePointer {
        var denoiser: OpaquePointer?
        var error: OpaquePointer?
        let queuePointer = unsafe Unmanaged.passUnretained(commandQueue as AnyObject).toOpaque()
        let status = unsafe createFn(denoisingInterfaceDigest, queuePointer, &denoiser, &error)
        try unsafe check(status, error: error)
        return switch unsafe denoiser {
        case let handle?: unsafe handle
        case nil: throw .unavailable(.denoiser)
        }
    }

    @unsafe func execute(_ denoiser: OpaquePointer, request: DenoiseRequest) throws(RenderingError) {
        var error: OpaquePointer?
        let status = withUnsafePointer(to: request) { pointer in unsafe executeFn(denoiser, pointer, &error) }
        try unsafe check(status, error: error)
    }

    @unsafe func sync(_ denoiser: OpaquePointer) throws(RenderingError) {
        var error: OpaquePointer?
        let status = unsafe syncFn(denoiser, &error)
        try unsafe check(status, error: error)
    }

    @unsafe private func check(_ status: DenoiseStatus, error: OpaquePointer?) throws(RenderingError) {
        defer {
            switch unsafe error {
            case let error?: unsafe errorDestroyFn(error)
            case nil: ()
            }
        }
        switch status {
        case .done: ()
        default:
            let message = unsafe error.map { unsafe String(cString: errorMessageFn($0)) }.flatMap { $0.isEmpty ? nil : $0 }
            let underlying = message.map { NSError(domain: "Denoising", code: Int(status.rawValue), userInfo: [NSLocalizedDescriptionKey: $0]) }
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

    @unsafe func destroy(_ denoiser: OpaquePointer) { unsafe destroyFn(denoiser) }
}
