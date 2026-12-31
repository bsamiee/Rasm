internal import AsyncAlgorithms
internal import Concurrency
public import Denoising
internal import Dispatch
internal import Encoding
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
    private let binary: NativeLibrary
    private let interface: denoising_interface
    private let filter: denoising_filter
    private let schedule: FrameSchedule
    private let worker = DispatchQueue(label: String(reflecting: Denoiser.self), qos: .userInitiated)

    public init(queue: any MTLCommandQueue, library: URL? = nil, limit: Duration = .seconds(20)) throws(RenderingError) {
        let (binary, interface) = try denoising_interface.loaded(from: library)
        defer { extendLifetime(binary) }
        unsafe filter = try RenderingError.made(.denoiser) { made throws(RenderingError) in try unsafe RenderingError.settling { error in unsafe interface.filter_create(queue, made, error) } }
        self.queue = queue
        self.binary = binary
        self.interface = interface
        schedule = FrameSchedule(depth: 1, limit: limit)
    }

    public convenience init(device: any MTLDevice, library: URL? = nil, limit: Duration = .seconds(20)) throws(RenderingError) {
        try self.init(queue: RenderingError.require(device.makeCommandQueue(), or: .unavailable(.commandQueue)), library: library, limit: limit)
    }

    deinit {
        unsafe interface.filter_destroy(filter)
        extendLifetime((binary, queue))
    }

    @concurrent public func denoise(
        _ request: Request, after producers: [GPUSubmission] = [], progressInterval: Duration = .milliseconds(100), progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) {
        try await GPUSubmission.awaitSuccess(of: producers)
        try RenderingError.checkCancellation()
        let cancelled = AtomicCell<UInt32>(0)
        defer { cancelled.cancel() }
        func run(sharing share: AtomicCell<Double>?) async throws(RenderingError) {
            try await withTaskCancellationHandler { () async throws(RenderingError) in
                try await schedule.run(on: worker) { [self] () throws(RenderingError) in try execute(request, sharing: share, until: cancelled) }
            } onCancel: {
                cancelled.cancel()
            }
        }
        switch progress {
        case nil: try await run(sharing: nil)
        case let progress?:
            let share = AtomicCell<Double>()
            try RenderingError.require(progressInterval > .zero, .parameters)
            async let _: Void = AsyncTimerSequence(interval: progressInterval, clock: .continuous).forEach { _ in await progress(share.progress) }
            try await run(sharing: share)
        }
    }

    @concurrent public func reach(guides: denoising_guides = .noisy) async throws(RenderingError) -> denoising_reach {
        try await schedule.run(on: worker) { [self] () throws(RenderingError) in
            defer { extendLifetime(self) }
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
        defer { extendLifetime((self, request)) }
        try cancelled.withValue { signal throws(RenderingError) in
            @unsafe func filterImage(_ progress: UnsafeMutablePointer<Double>?) throws(RenderingError) {
                let record = unsafe denoising_request(
                    image: unretained(request.image), output: request.output.map(unretained), albedo: (guides?.albedo).map(unretained), normal: (guides?.normal).map(unretained), cancelled: signal,
                    share: progress, finished: nil, context: nil, memory: request.memory ?? 0, kind: kind, quality: request.quality, encoding: encoding, guides: guides?.state ?? .noisy,
                    input_scale: inputScale ?? 0)
                try withUnsafePointer(to: record) { record throws(RenderingError) in try unsafe RenderingError.settling { error in unsafe interface.filter_execute(filter, record, error) } }
            }
            switch share {
            case let share?: try share.withValue { progress throws(RenderingError) in try unsafe filterImage(progress) }
            case nil: try unsafe filterImage(nil)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension denoising_interface {
    private static let name = "lib\(libraryNameForDenoising).dylib"
    private static let found = Mutex<(library: NativeLibrary, table: Self)?>(nil)

    fileprivate static func loaded(from library: URL?) throws(RenderingError) -> (library: NativeLibrary, table: Self) {
        switch (library, found.withLock(\.self)) {
        case (let library?, _): return try opened([library.path(percentEncoded: false)])
        case (nil, let loaded?): return loaded
        case (nil, nil):
            let folders = [Bundle.main.privateFrameworksURL, Bundle.main.executableURL?.deletingLastPathComponent()].compactMap(\.self)
            let beside = folders.map { folder in Optional(folder.appending(component: name).path(percentEncoded: false)) }
            let loaded = try opened([nil, "@rpath/\(name)", name] + beside)
            defer { extendLifetime(loaded) }
            return found.withLock { held in
                let kept = held ?? loaded
                held = kept
                return kept
            }
        }
    }

    private static func opened(_ paths: [String?]) throws(RenderingError) -> (library: NativeLibrary, table: Self) {
        try unsafe NativeLibrary.interface(
            "denoising", for: .denoiser, in: paths, verifier: denoising_interface_verifier.self, reader: denoising_interface_reader.self, verify: { $0(interfaceDigestForDenoising) },
            read: { unsafe $0().pointee })
    }
}
