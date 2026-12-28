internal import AsyncAlgorithms
internal import Dispatch
@unsafe @preconcurrency internal import Metal
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension FrameRing {
    static func alone(on device: any MTLDevice, limit: Duration = .seconds(3), scratch: ScratchArena.Configuration = .standard) throws(RenderingError) -> FrameRing {
        try FrameRing(device: device, configuration: Configuration(commandLimit: limit, scratch: scratch), access: GPUAccess())
    }

    func held<Value>(by gate: any MTLSharedEvent, _ body: () async throws -> Value) async throws -> Value {
        let opened = gate.signaledValue + 1
        commandQueue.waitForEvent(gate, value: opened)
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .seconds(1)) { gate.signaledValue = max(gate.signaledValue, opened) }
        defer { gate.signaledValue = opened }
        return try await body()
    }

    func faulted(after limit: Duration, behind gate: any MTLSharedEvent, _ refused: (GPUSubmission) async throws -> Void = { _ in }) async throws {
        try await held(by: gate) {
            let command = try await submit { _ in }
            await #expect(throws: RenderingError.renderTimedOut(limit)) { try await command.completion() }
            try await refused(command)
        }
        let answered = await AsyncTimerSequence(interval: .milliseconds(10), clock: .continuous).prefix(200).contains { _ in inFlightCount == 0 }
        try #require(answered, "The queue never answered a command it was free to start")
        try await recoverFromFault()
    }
}

extension PipelineLibrary {
    static func compiled(from source: String, on device: any MTLDevice) async throws -> PipelineLibrary {
        try PipelineLibrary(device: device, library: await device.makeLibrary(source: source, options: nil))
    }
}
