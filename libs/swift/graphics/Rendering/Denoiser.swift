internal import Darwin
internal import Denoising
public import Foundation
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct Denoiser: Sendable {
    public struct Configuration: Equatable, Sendable {
        public let libraryURL: URL?
        public let defaultQuality: Quality

        public init(libraryURL: URL? = nil, defaultQuality: Quality = .balanced) {
            self.libraryURL = libraryURL
            self.defaultQuality = defaultQuality
        }
    }

    public enum PixelFormat: Sendable {
        case float4
        case half4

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

        fileprivate init?(metal format: MTLPixelFormat) {
            switch format {
            case .rgba32Float: self = .float4
            case .rgba16Float: self = .half4
            default: return nil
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

    public enum Target: Sendable {
        case beauty(albedo: (any MTLBuffer)? = nil, normal: (any MTLBuffer)? = nil, cleanAuxiliary: Bool = false, ldrSRGB: Bool = false, inputScale: Float? = nil)
        case lightmap(directional: Bool = false, inputScale: Float? = nil)
        case albedo
        case normal

        fileprivate var kind: DenoiseKind {
            switch self {
            case .beauty: .beauty
            case .lightmap: .lightmap
            case .albedo: .albedo
            case .normal: .normal
            }
        }

        fileprivate var flags: DenoiseFlags {
            switch self {
            case .beauty(_, _, let clean, let srgb, _): DenoiseFlags(rawValue: (clean ? DenoiseFlags.cleanAux.rawValue : 0) | (srgb ? DenoiseFlags.ldrSRGB.rawValue : 0))
            case .lightmap(let directional, _): directional ? .directional : .none
            case .albedo, .normal: .none
            }
        }

        fileprivate var inputScale: Float {
            switch self {
            case .beauty(_, _, _, _, let scale), .lightmap(_, let scale): scale ?? 0
            case .albedo, .normal: 0
            }
        }

        fileprivate var guides: (albedo: (any MTLBuffer)?, normal: (any MTLBuffer)?) {
            switch self {
            case .beauty(let albedo, let normal, _, _, _): (albedo, normal)
            case .lightmap, .albedo, .normal: (nil, nil)
            }
        }
    }

    public struct Job: Sendable {
        public let image: any MTLBuffer
        public let output: (any MTLBuffer)?
        public let width: Int
        public let height: Int
        public let format: PixelFormat
        public let target: Target
        public let quality: Quality?

        public init(image: any MTLBuffer, width: Int, height: Int, output: (any MTLBuffer)? = nil, format: PixelFormat = .float4, target: Target = .beauty(), quality: Quality? = nil) {
            self.image = image
            self.output = output
            self.width = width
            self.height = height
            self.format = format
            self.target = target
            self.quality = quality
        }
    }

    // --- [STATE]

    public let device: any MTLDevice
    public let configuration: Configuration
    private let handle: DenoiserHandle

    public init(device: any MTLDevice, configuration: Configuration = .init()) throws(RenderingError) {
        let runtime = try DenoiserRuntime.load(explicitURL: configuration.libraryURL)
        let queue: any MTLCommandQueue =
            switch device.makeCommandQueue() {
            case let queue?: queue
            case nil: throw .init(.unavailable(.commandQueue))
            }
        self.device = device
        self.configuration = configuration
        self.handle = try DenoiserHandle(runtime: runtime, queue: queue)
    }

    // --- [OPERATIONS]

    @concurrent public func denoise(_ job: Job) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        try handle.run(job, quality: job.quality ?? configuration.defaultQuality)
    }

    @concurrent public func denoise(
        image: any MTLTexture, into output: any MTLTexture, using renderer: Renderer, albedo: (any MTLTexture)? = nil, normal: (any MTLTexture)? = nil, cleanAuxiliary: Bool = false,
        ldrSRGB: Bool = false, inputScale: Float? = nil, quality: Quality? = nil
    ) async throws(RenderingError) {
        let inputs = [image, albedo, normal].compactMap(\.self)
        try ImageGPU.requireMatchingExtent(inputs, output)
        try RenderingError.require(output.device === device && renderer.device === device, .sameDevice)
        try RenderingError.require(([output] + inputs).allSatisfy { !$0.isFramebufferOnly && $0.storageMode != .memoryless }, .framebufferAccess)
        let format: PixelFormat =
            switch PixelFormat(metal: image.pixelFormat) {
            case let matched? where output.pixelFormat == image.pixelFormat && inputs.allSatisfy { $0.pixelFormat == image.pixelFormat }: matched
            default: throw .init(.unmet(.pixelFormat(image.pixelFormat)))
            }
        let bytesPerRow = image.width * format.bytesPerPixel
        let byteCount = bytesPerRow * image.height
        func makeBuffer() throws(RenderingError) -> any MTLBuffer {
            switch device.makeBuffer(length: byteCount, options: .storageModePrivate) {
            case let buffer?: buffer
            case nil: throw .init(.unavailable(.buffer(bytes: byteCount)))
            }
        }
        let imageBuffer = try makeBuffer()
        let albedoPair = try albedo.map { texture throws(RenderingError) in (texture, try makeBuffer()) }
        let normalPair = try normal.map { texture throws(RenderingError) in (texture, try makeBuffer()) }
        let region = MTLRegionMake2D(0, 0, image.width, image.height)
        let copyPairs = [(image, imageBuffer)] + [albedoPair, normalPair].compactMap(\.self)
        let upload = Pass.encode(label: "Denoiser.Upload", reads: copyPairs.map(\.0), writes: copyPairs.map(\.1), stages: .blit) { scope in
            copyPairs.forEach { texture, buffer in
                scope.encoder.copy(
                    sourceTexture: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: region.origin, sourceSize: region.size, destinationBuffer: buffer, destinationOffset: 0,
                    destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: 0)
            }
        }
        _ = try await renderer.run([upload])
        let job = Job(
            image: imageBuffer, width: image.width, height: image.height, format: format,
            target: .beauty(albedo: albedoPair?.1, normal: normalPair?.1, cleanAuxiliary: cleanAuxiliary, ldrSRGB: ldrSRGB, inputScale: inputScale), quality: quality)
        try await denoise(job)
        let download = Pass.encode(label: "Denoiser.Download", reads: [imageBuffer], writes: [output], stages: .blit) { scope in
            scope.encoder.copy(
                sourceBuffer: imageBuffer, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: 0, sourceSize: region.size, destinationTexture: output, destinationSlice: 0,
                destinationLevel: 0, destinationOrigin: region.origin)
        }
        _ = try await renderer.run([download])
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@safe private final class DenoiserHandle: @unchecked Sendable {
    private let runtime: DenoiserRuntime
    private let queue: any MTLCommandQueue
    private let lock = Mutex<Void>(())
    @unsafe private let pointer: OpaquePointer

    init(runtime: DenoiserRuntime, queue: any MTLCommandQueue) throws(RenderingError) {
        self.pointer = try unsafe runtime.create(commandQueue: queue)
        self.runtime = runtime
        self.queue = queue
    }

    deinit { unsafe runtime.destroy(pointer) }

    func run(_ job: Denoiser.Job, quality: Denoiser.Quality) throws(RenderingError) {
        let (albedo, normal) = job.target.guides
        try RenderingError.require([job.image, job.output, albedo, normal].allSatisfy { $0.map { $0.device === queue.device } ?? true }, .sameDevice)
        let (width, height): (UInt32, UInt32) =
            switch (UInt32(exactly: job.width), UInt32(exactly: job.height)) {
            case (let wide?, let high?) where wide > 0 && high > 0: (wide, high)
            default: throw .init(.unmet(.parameters))
            }
        try withExtendedLifetime(job) { () throws(RenderingError) in
            let request = unsafe DenoiseRequest(
                imageBuffer: Unmanaged.passUnretained(job.image as AnyObject).toOpaque(), outputBuffer: job.output.map { unsafe Unmanaged.passUnretained($0 as AnyObject).toOpaque() },
                albedoBuffer: albedo.map { unsafe Unmanaged.passUnretained($0 as AnyObject).toOpaque() }, normalBuffer: normal.map { unsafe Unmanaged.passUnretained($0 as AnyObject).toOpaque() },
                width: width, height: height, inputScale: job.target.inputScale, format: job.format.native, kind: job.target.kind, quality: quality.native, flags: job.target.flags, reserved: 0)
            try lock.withLock { _ throws(RenderingError) in
                try unsafe runtime.execute(pointer, request: request)
                try unsafe runtime.sync(pointer)
            }
        }
    }
}

@safe private final class DenoiserRuntime: @unchecked Sendable {
    private static let cachedDefault = Mutex<DenoiserRuntime?>(nil)
    private static let libraryName = "librasm-denoising.dylib"

    @unsafe private let ownedHandle: UnsafeMutableRawPointer?
    private let digestFn: @convention(c) () -> UInt64
    private let errorMessageFn: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>
    private let errorDestroyFn: @convention(c) (OpaquePointer?) -> Void
    private let createFn: @convention(c) (UInt64, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus
    private let destroyFn: @convention(c) (OpaquePointer?) -> Void
    private let executeFn: @convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus
    private let syncFn: @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus

    @unsafe private init(
        ownedHandle: UnsafeMutableRawPointer?, digestFn: @escaping @convention(c) () -> UInt64, errorMessageFn: @escaping @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>,
        errorDestroyFn: @escaping @convention(c) (OpaquePointer?) -> Void,
        createFn: @escaping @convention(c) (UInt64, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus,
        destroyFn: @escaping @convention(c) (OpaquePointer?) -> Void,
        executeFn: @escaping @convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus,
        syncFn: @escaping @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus
    ) {
        unsafe self.ownedHandle = ownedHandle
        self.digestFn = digestFn
        unsafe self.errorMessageFn = errorMessageFn
        unsafe self.errorDestroyFn = errorDestroyFn
        unsafe self.createFn = createFn
        unsafe self.destroyFn = destroyFn
        unsafe self.executeFn = executeFn
        unsafe self.syncFn = syncFn
    }

    deinit {
        switch unsafe ownedHandle {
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
            let opened: (handle: UnsafeMutableRawPointer, owned: Bool)? =
                switch path {
                case nil: unsafe UnsafeMutableRawPointer(bitPattern: -2).map { unsafe ($0, false) }
                case let path?: unsafe dlopen(path, RTLD_LAZY | RTLD_LOCAL).map { unsafe ($0, true) }
                }
            return unsafe opened.flatMap { image in
                switch unsafe resolveSymbols(in: image.handle, owned: image.owned) {
                case let runtime?: return runtime
                case nil:
                    _ = unsafe image.owned ? dlclose(image.handle) : 0
                    return nil
                }
            }
        }.first
        return switch resolved {
        case let runtime?: runtime
        case nil: throw .init(.unavailable(.denoiser))
        }
    }

    @unsafe private static func resolveSymbols(in handle: UnsafeMutableRawPointer, owned: Bool) -> DenoiserRuntime? {
        func symbol<Fn>(_ name: String, as type: Fn.Type) -> Fn? { unsafe dlsym(handle, name).map { pointer in unsafe unsafeBitCast(pointer, to: type) } }
        return
            switch unsafe (
                symbol("rasm_metal_denoiser_interface_digest", as: (@convention(c) () -> UInt64).self),
                symbol("rasm_metal_error_message_read", as: (@convention(c) (OpaquePointer?) -> UnsafePointer<CChar>).self),
                symbol("rasm_metal_error_destroy", as: (@convention(c) (OpaquePointer?) -> Void).self),
                symbol(
                    "rasm_metal_denoiser_create",
                    as: (@convention(c) (UInt64, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus).self),
                symbol("rasm_metal_denoiser_destroy", as: (@convention(c) (OpaquePointer?) -> Void).self),
                symbol("rasm_metal_denoiser_execute", as: (@convention(c) (OpaquePointer?, UnsafePointer<DenoiseRequest>?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus).self),
                symbol("rasm_metal_denoiser_sync", as: (@convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> DenoiseStatus).self)
            )
        {
        case (let digest?, let message?, let errorDestroy?, let create?, let destroy?, let execute?, let sync?):
            unsafe DenoiserRuntime(
                ownedHandle: owned ? handle : nil, digestFn: digest, errorMessageFn: message, errorDestroyFn: errorDestroy, createFn: create, destroyFn: destroy, executeFn: execute, syncFn: sync)
        default: nil
        }
    }

    @unsafe func create(commandQueue: any MTLCommandQueue) throws(RenderingError) -> OpaquePointer {
        var denoiser: OpaquePointer?
        var error: OpaquePointer?
        let queuePointer = unsafe Unmanaged.passUnretained(commandQueue as AnyObject).toOpaque()
        let status = unsafe createFn(digestFn(), queuePointer, &denoiser, &error)
        try unsafe check(status, error: error)
        return switch unsafe denoiser {
        case let handle?: unsafe handle
        case nil: throw .init(.unavailable(.denoiser))
        }
    }

    @unsafe func destroy(_ denoiser: OpaquePointer) { unsafe destroyFn(denoiser) }

    @unsafe func execute(_ denoiser: OpaquePointer, request: DenoiseRequest) throws(RenderingError) {
        var error: OpaquePointer?
        let status = unsafe withUnsafePointer(to: request) { pointer in unsafe executeFn(denoiser, pointer, &error) }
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
            throw .init(.denoisingFailed(failure, underlying))
        }
    }
}
