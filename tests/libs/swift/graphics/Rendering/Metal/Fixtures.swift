internal import Concurrency
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension FrameRing {
    static func alone(on device: any MTLDevice, limit: Duration = .seconds(3), scratch: ScratchArena.Configuration = .standard) throws(RenderingError) -> FrameRing {
        try FrameRing(device: device, configuration: Configuration(commandLimit: limit, scratch: scratch), access: GPUAccess())
    }

    func faulted(after limit: Duration, _ refused: (GPUSubmission) async throws -> Void = { _ in }) async throws {
        try await commandQueue.held(by: #require(device.makeSharedEvent())) {
            let command = try await submit { _ in }
            await #expect(throws: RenderingError.renderTimedOut(limit)) { try await command.completion() }
            try await refused(command)
        }
        let retired: Void? = try await Task.withDeadline(in: .seconds(2), clock: ContinuousClock()) { () async throws(RenderingError) in try await self.waitForRetirement() }
        try #require(retired != nil, "The queue did not retire the command it was free to start")
        try await recoverFromFault()
    }
}

extension PipelineLibrary {
    static func compiled(from source: String, on device: any MTLDevice) async throws -> PipelineLibrary {
        try PipelineLibrary(device: device, library: await device.makeLibrary(source: source, options: nil))
    }
}
