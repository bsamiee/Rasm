internal import AsyncAlgorithms
internal import Concurrency
internal import Dispatch
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import TestSupport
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

    func faulted(after limit: Duration, behind gate: any MTLSharedEvent, _ refused: () async throws -> Void = {}) async throws {
        try await held(by: gate) {
            let command = try await submit { _ in }
            await #expect(throws: RenderingError.renderTimedOut(limit)) { try await command.completion() }
            try await refused()
        }
        let answered = await AsyncTimerSequence(interval: .milliseconds(10), clock: .continuous).prefix(200).contains { _ in inFlightCount == 0 }
        try #require(answered, "The queue never answered a command it was free to start")
        try await recoverFromFault()
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct FrameRingTests {
    @Test func aCommandTheQueueNeverStartsEndsItsWaitAndTheRingWorksOnceItIsAnswered() async throws {
        let device = try GPU.current.device
        let limit = Duration.milliseconds(50)
        let ring = try FrameRing.alone(on: device, limit: limit)
        try await ring.faulted(after: limit, behind: #require(device.makeSharedEvent())) {
            await #expect(throws: RenderingError.renderTimedOut(limit)) { try await ring.submit { _ in } }
            #expect(ring.inFlightCount == 1, "The ring gave up memory the GPU can still read")
        }
        #expect(ring.inFlightCount == 0)
        _ = try await ring.submit { _ in }.completion()
    }

    @Test func threeFramesInFlightKeepTheirOwnMemoryAndLeaveNoneBehind() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing.alone(on: device, scratch: ScratchArena.Configuration(initialCapacity: 256))
        let gate = try #require(device.makeSharedEvent())
        let count = 512
        let outputs = try (0..<3).map { _ in try device.output(of: UInt32.self, count: count) }
        let allocated = try await (0..<100).async.reduce(into: [Int]()) { allocated, round in
            let numbers = outputs.indices.map { UInt32(round * outputs.count + $0) }
            let frames = try await ring.held(by: gate) {
                let frames = try await zip(numbers, outputs).async.reduce(into: [GPUSubmission]()) { frames, pair in
                    let (number, output) = pair
                    frames.append(
                        try await ring.submit { graph throws(RenderingError) in
                            let words = [UInt32](repeating: number, count: count)
                            let slice = try graph.scratch.allocate(words.span)
                            try graph.computePass { scope in scope.copy(from: slice.buffer, sourceOffset: slice.offset, to: output, destinationOffset: 0, size: slice.byteCount) }
                        })
                }
                #expect(ring.inFlightCount == outputs.count)
                return frames
            }
            try await frames.async.forEach { frame in _ = try await frame.completion() }
            #expect(try outputs.map { output in try Set(output.values(UInt32.self, count: count)) } == numbers.map { [$0] })
            allocated.append(device.currentAllocatedSize)
        }
        #expect(allocated[99] <= allocated[2])
    }
}
