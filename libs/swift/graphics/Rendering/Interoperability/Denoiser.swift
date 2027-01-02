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
    private let library: Library
    private let filter: denoising_filter
    private let limit: Duration
    private let schedule: FrameSchedule
    private let worker = DispatchSerialQueue(label: String(reflecting: Denoiser.self), qos: .userInitiated)

    public init(queue: any MTLCommandQueue, library: URL? = nil, limit: Duration = .seconds(20)) throws(RenderingError) {
        let loaded = try Library.loaded(from: library)
        unsafe filter = try RenderingError.made(.denoiser) { made throws(RenderingError) in try unsafe RenderingError.settling { error in unsafe loaded.table.filter_create(queue, made, error) } }
        self.queue = queue
        self.library = loaded
        self.limit = max(.zero, limit)
        schedule = FrameSchedule(depth: 1, limit: self.limit, returnsOnCancellation: true)
    }

    public convenience init(device: any MTLDevice, library: URL? = nil, limit: Duration = .seconds(20)) throws(RenderingError) {
        try self.init(queue: RenderingError.require(device.makeCommandQueue(), or: .unavailable(.commandQueue)), library: library, limit: limit)
    }

    deinit { withExtendedLifetime((library.binary, queue)) { unsafe library.table.filter_destroy(filter) } }

    @concurrent public func denoise(
        _ request: Request, after producers: [GPUSubmission] = [], progressInterval: Duration = .milliseconds(100), progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) {
        try await perform { [self] () async throws(RenderingError) in
            try await GPUSubmission.awaitSuccess(of: producers)
            try RenderingError.checkCancellation()
            try await AtomicCell.reporting(progress, every: progressInterval) { share async throws(RenderingError) in
                let cancelled = AtomicCell<UInt32>(0)
                do throws(RenderingError) {
                    try await withTaskCancellationHandler { () async throws(RenderingError) in
                        try await schedule.run(on: worker) { [self] () throws(RenderingError) in try execute(request, sharing: share, until: cancelled) }
                    } onCancel: {
                        cancelled.cancel()
                    }
                } catch {
                    cancelled.cancel()
                    throw error
                }
            }
        }
    }

    @concurrent public func reach(guides: denoising_guides = .noisy) async throws(RenderingError) -> denoising_reach {
        try await perform { [self] () async throws(RenderingError) in
            try await schedule.run(on: worker) { [self] () throws(RenderingError) in
                defer { extendLifetime(self) }
                var reach = denoising_reach()
                try unsafe RenderingError.settling { error in unsafe library.table.filter_reach_read(filter, guides, &reach, error) }
                return reach
            }
        }
    }

    private func perform<Value: Sendable>(_ work: @escaping @Sendable () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try RenderingError.checkCancellation()
        let value = try await Task.withDeadline(in: limit, or: RenderingError.renderTimedOut(limit), work)
        try RenderingError.checkCancellation()
        return value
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
            try AtomicCell.withProgress(share) { progress throws(RenderingError) in
                let record = unsafe denoising_request(
                    image: unretained(request.image), output: request.output.map(unretained), albedo: (guides?.albedo).map(unretained), normal: (guides?.normal).map(unretained), cancelled: signal,
                    share: progress, finished: nil, context: nil, memory: request.memory ?? 0, kind: kind, quality: request.quality, encoding: encoding, guides: guides?.state ?? .noisy,
                    input_scale: inputScale ?? 0)
                try unsafe RenderingError.settling { error in withUnsafePointer(to: record) { pointer in unsafe library.table.filter_execute(filter, pointer, error) } }
            }
        }
    }
}

extension Denoiser {
    private final class Library: Sendable {
        private static let found = AtomicLazyReference<Library>()

        let binary: NativeLibrary
        let table: denoising_interface

        private init(_ paths: [String?]) throws(RenderingError) {
            (binary, table) = try unsafe NativeLibrary.interface(
                "denoising", for: .denoiser, in: paths, verifier: denoising_interface_verifier.self, reader: denoising_interface_reader.self, verify: { $0(interfaceDigestForDenoising) },
                read: { unsafe $0().pointee })
        }

        static func loaded(from library: URL?) throws(RenderingError) -> Library {
            let explicit = try library.map { url throws(RenderingError) in try Library([url.path(percentEncoded: false)]) }
            switch explicit ?? found.load() {
            case let loaded?: return loaded
            case nil:
                let name = "lib\(libraryNameForDenoising).dylib"
                let folders = [Bundle.main.privateFrameworksURL, Bundle.main.executableURL?.deletingLastPathComponent()]
                let beside = folders.compactMap { $0?.appending(component: name).path(percentEncoded: false) }
                return try found.storeIfNil(Library([nil, "@rpath/\(name)", name] + beside))
            }
        }
    }
}
