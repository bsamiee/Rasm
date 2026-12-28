internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Denoising
internal import Dispatch
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class Denoiser: Sendable {
    @MemberwiseInit(.public) public struct Guides: Sendable {
        public var albedo: any MTLTexture
        public var normal: (any MTLTexture)? = nil
        public var state: denoising_guides = .noisy
    }

    public enum Subject: Sendable {
        case beauty(guides: Guides? = nil, encoding: denoising_encoding = .hdr, inputScale: Float? = nil)
        case lightmap(inputScale: Float? = nil)
        case directionalLightmap(inputScale: Float? = nil)
        case albedo
        case normal
    }

    @MemberwiseInit(.public) public struct Request: Sendable {
        @Init(label: "_") public var image: any MTLTexture
        @Init(label: "into") public var output: (any MTLTexture)? = nil
        public var subject: Subject = .beauty()
        public var quality: denoising_quality = .balanced
        public var memory: UInt64? = nil
    }

    public let queue: any MTLCommandQueue
    private let interface: denoising_interface
    private let filter: denoising_filter
    private let schedule: FrameSchedule
    private let worker = DispatchQueue(label: String(reflecting: Denoiser.self), qos: .userInitiated)

    public init(queue: any MTLCommandQueue, library: URL? = nil, limit: Duration = .seconds(20)) throws(RenderingError) {
        let interface = try denoising_interface.loaded(from: library)
        var made: denoising_filter?
        try unsafe RenderingError.settling { error in unsafe interface.filter_create(queue, &made, error) }
        switch unsafe made {
        case let made?: unsafe filter = made
        case nil: throw .unavailable(.denoiser)
        }
        self.queue = queue
        self.interface = interface
        schedule = FrameSchedule(depth: 1, limit: limit)
    }

    public convenience init(device: any MTLDevice, library: URL? = nil, limit: Duration = .seconds(20)) throws(RenderingError) {
        switch device.makeCommandQueue() {
        case let queue?: try self.init(queue: queue, library: library, limit: limit)
        case nil: throw .unavailable(.commandQueue)
        }
    }

    deinit { unsafe interface.filter_destroy(filter) }

    @unsafe package var cleaning: (filter: UnsafeRawPointer, execute: UnsafeRawPointer) {
        unsafe (unsafeBitCast(filter, to: UnsafeRawPointer.self), unsafeBitCast(interface.filter_execute, to: UnsafeRawPointer.self))
    }

    @concurrent public func denoise(_ request: Request, after producers: [GPUSubmission] = [], progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) {
        try await GPUSubmission.awaitSuccess(of: producers)
        let (cancelled, share) = (AtomicCell<UInt32>(0), AtomicCell(0.0))
        defer { cancelled.value = 1 }
        async let _ = AsyncTimerSequence(interval: .milliseconds(100), clock: .continuous).prefix(progress == nil ? 0 : .max).forEach { _ in await progress?(share.value) }
        try await withTaskCancellationHandler { () async throws(RenderingError) in
            try await schedule.run(on: worker) { [self] () throws(RenderingError) in try execute(request, sharing: progress == nil ? nil : share, until: cancelled) }
        } onCancel: {
            cancelled.value = 1
        }
    }

    @concurrent public func reach(guides: denoising_guides = .noisy) async throws(RenderingError) -> denoising_reach {
        try await schedule.run(on: worker) { [self] () throws(RenderingError) in
            var reach = denoising_reach()
            try unsafe RenderingError.settling { error in unsafe interface.filter_reach_read(filter, guides, &reach, error) }
            return reach
        }
    }

    private func execute(_ request: Request, sharing share: AtomicCell<Double>?, until cancelled: AtomicCell<UInt32>) throws(RenderingError) {
        let (kind, guides, encoding, inputScale): (denoising_kind, Guides?, denoising_encoding, Float?) =
            switch request.subject {
            case .beauty(let guides, let encoding, let scale): (.beauty, guides, encoding, scale)
            case .lightmap(let scale): (.lightmap, nil, .hdr, scale)
            case .directionalLightmap(let scale): (.directional_lightmap, nil, .hdr, scale)
            case .albedo: (.albedo, nil, .hdr, nil)
            case .normal: (.normal, nil, .hdr, nil)
            }
        @unsafe func unretained(_ texture: any MTLTexture) -> Unmanaged<any MTLTexture> { unsafe .passUnretained(texture) }
        let record = unsafe denoising_request(
            image: unretained(request.image), output: request.output.map(unretained), albedo: (guides?.albedo).map(unretained), normal: (guides?.normal).map(unretained),
            cancelled: cancelled.address, share: share?.address, finished: nil, context: nil, memory: request.memory ?? 0, kind: kind, quality: request.quality, encoding: encoding,
            guides: guides?.state ?? .noisy, input_scale: inputScale ?? 0)
        defer { withExtendedLifetime((self, request, share, cancelled)) {} }
        try withUnsafePointer(to: record) { record throws(RenderingError) in
            try unsafe RenderingError.settling { error in unsafe interface.filter_execute(filter, record, error) }
        }
    }
}

// --- [LIBRARY] -------------------------------------------------------------------------

extension denoising_interface {
    private static let name = "librasm-denoising.dylib"
    private static let found = Mutex<Self?>(nil)

    fileprivate static func loaded(from library: URL?) throws(RenderingError) -> Self {
        switch library {
        case let library?: try opened([library.path(percentEncoded: false)])
        case nil:
            try found.withLock { held throws(RenderingError) in
                let folders = [Bundle.main.privateFrameworksURL, Bundle.main.executableURL?.deletingLastPathComponent()].compactMap(\.self)
                let beside = folders.map { folder in Optional(folder.appending(component: name).path(percentEncoded: false)) }
                let table: Self =
                    switch held {
                    case let table?: table
                    case nil: try opened([nil, "@rpath/\(name)", name] + beside)
                    }
                held = table
                return table
            }
        }
    }

    private static func opened(_ paths: [String?]) throws(RenderingError) -> Self {
        let table = paths.firstNonNil { path in
            unsafe NativeLibrary.resolve("denoising_interface_resolve", as: denoising_interface_resolver.self, in: path, keepLoaded: true).flatMap { resolved in
                unsafe resolved.function(interfaceDigestForDenoising)?.pointee
            }
        }
        return switch table {
        case let table?: table
        case nil: throw .unavailable(.denoiser)
        }
    }
}
