internal import Concurrency
internal import CustomDump
internal import Denoising
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension NativeImage {
    fileprivate static func filter(in folder: URL, accepting digest: UInt64 = interfaceDigestForDenoising) async throws -> Self {
        let statuses = ["-DDONE=\(scheduling_status.done.rawValue)", "-DUNSUPPORTED=\(scheduling_status.unsupported.rawValue)"]
        return try await Self(named: String(digest), in: folder).built(from: denoising, defining: statuses + ["-DACCEPTED=\(digest)ULL", "-DREADER"])
    }
}

private final class FilterWorker: Sendable {
    static let current = FilterWorker()

    let entered = Deferred<Void, Never>()
    let observing = Deferred<Double, Never>()
    let stopped = Deferred<Void, Never>()
    let resume = Deferred<Void, Never>()
    let readings = Deferred<(cancelled: UInt32?, progress: Double?), Never>()
    let destroyed = Deferred<Void, Never>()

    func progress(_ value: Double) async {
        observing.resolve(value)
        _ = await resume.outcome()
        stopped.resolve()
    }

    func makeFilter(in image: NativeImage, on queue: any MTLCommandQueue, limit: Duration) throws -> Denoiser {
        let observe: @convention(c) (UnsafePointer<denoising_request>?) -> Void = { request in
            let worker = FilterWorker.current
            switch unsafe request {
            case let record?:
                worker.entered.resolve()
                _ = worker.resume.wait()
                let flag = unsafe record.pointee.cancelled?.pointee
                let progress = unsafe record.pointee.share.map { cell in unsafe scheduling_read_progress(cell) }
                worker.readings.resolve((flag, progress))
            case nil: worker.destroyed.resolve()
            }
        }
        return try image.loaded(globally: false) { symbols in
            try unsafe symbols.bind("observe", to: observe)
            return try Denoiser(queue: queue, library: image.url, limit: limit)
        }
    }

    func hold(_ image: NativeImage, on device: any MTLDevice, deadline: Duration?) async throws {
        let limit = deadline ?? GPU.commandLimit
        weak var held: Denoiser?
        weak var borrowed: (any MTLTexture)?
        func start() throws -> Task<Void, any Error> {
            let denoiser = try makeFilter(in: image, on: #require(device.makeCommandQueue()), limit: limit)
            let texture = try device.texture(.rgba32Float, 4, 4)
            (held, borrowed) = (denoiser, texture)
            return Task { try await denoiser.denoise(.init(texture), progress: self.progress) }
        }
        let caller = try start()
        defer {
            caller.cancel()
            resume.resolve()
        }
        try await entered.value()
        let initial = try await observing.value()
        #expect(initial == 0)
        switch deadline {
        case let limit?: await #expect(throws: RenderingError.renderTimedOut(limit)) { try await caller.value }
        case nil:
            caller.cancel()
            await #expect(throws: RenderingError.cancelled) { try await caller.value }
        }
        #expect(stopped.isResolved)
        #expect(!destroyed.isResolved)
        #expect(held != nil)
        #expect(borrowed != nil)
        expectNoDifference(try image.calls, ["open", "verify", "read", "create", "execute"])
        resume.resolve()
        try await destroyed.value()
        let observed = try await readings.value()
        #expect(observed.cancelled == 1)
        #expect(observed.progress == 0)
        expectNoDifference(try image.calls, ["open", "verify", "read", "create", "execute", "return", "destroy"])
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .temporaryFolder) struct DenoiserTests {
    @Test func onlySuccessfulDefaultsAreCachedAndAnExplicitFailureLeavesThemAlone() async throws {
        let folder = try TemporaryFolder.current.url
        let image = try await NativeImage.filter(in: folder)
        let other = try await NativeImage.filter(in: folder, accepting: interfaceDigestForDenoising ^ 1)
        await #expect(processExitsWith: .success) { [image = image as NativeImage, other = other as NativeImage] in
            try await GPU.provide(.metal4) { gpu in
                let queue = try #require(gpu.device.makeCommandQueue())
                try image.loaded { _ in _ = try Denoiser(queue: queue) }
                #expect(throws: RenderingError.operationFailed(.unsupported, nil)) { try Denoiser(queue: queue, library: other.url) }
                _ = try Denoiser(queue: queue)
                expectNoDifference(try image.calls, ["open", "verify", "read", "create", "destroy", "create", "destroy"])
                expectNoDifference(try other.calls, ["open", "verify"])
            }
        }
        await #expect(processExitsWith: .success) { [image = image as NativeImage] in
            try await GPU.provide(.metal4) { gpu in
                let queue = try #require(gpu.device.makeCommandQueue())
                #expect(throws: RenderingError.unavailable(.denoiser)) { try Denoiser(queue: queue) }
                try image.loaded { _ in _ = try Denoiser(queue: queue) }
            }
        }
        let first = ["open", "verify", "read", "create", "destroy"]
        expectNoDifference(try image.calls, first + ["create", "destroy"] + first)
    }

    @Test(arguments: [nil, GPU.commandLimit / 3] as [Duration?]) func theWorkerOwnsTheRequestUntilNativeReturnEvenAfterTheObserverStops(deadline: Duration?) async throws {
        let image = try await NativeImage.filter(in: TemporaryFolder.current.url)
        await #expect(processExitsWith: .success) { [image = image as NativeImage, deadline] in
            try await GPU.provide(.metal4) { gpu in
                try await Watchdog(limit: GPU.commandLimit).run("The held filter") { try await FilterWorker.current.hold(image, on: gpu.device, deadline: deadline) }
            }
        }
    }
}
