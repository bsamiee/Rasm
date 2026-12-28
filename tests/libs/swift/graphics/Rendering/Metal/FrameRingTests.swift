internal import AsyncAlgorithms
internal import Concurrency
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct FrameRingTests {
    @Test func aCommandTheQueueNeverStartsEndsItsWaitAndTheRingWorksOnceItIsAnswered() async throws {
        let device = try GPU.current.device
        let limit = Duration.milliseconds(50)
        let late = RenderingError.renderTimedOut(limit)
        let (ring, other) = (try FrameRing.alone(on: device, limit: limit), try FrameRing.alone(on: device))
        try await ring.faulted(after: limit, behind: #require(device.makeSharedEvent())) { command in
            await #expect(throws: late) { try await ring.submit { _ in } }
            await #expect(throws: late, "A frame reads what the lost one never wrote") { try await other.submit(after: [command]) { _ in } }
            #expect(ring.inFlightCount == 1, "The ring gave up memory the GPU can still read")
        }
        #expect(ring.inFlightCount == 0)
        _ = try await ring.submit { _ in }.completion()
    }

    // --- [MEMORY]

    @Test func threeFramesInFlightKeepTheirOwnMemoryAndTheNextThreeTakeItOver() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing.alone(on: device, scratch: ScratchArena.Configuration(initialCapacity: 256))
        let gate = try #require(device.makeSharedEvent())
        let count = 512
        let outputs = try (0..<3).map { _ in try device.output(of: UInt32.self, count: count) }
        let held = try await Array(
            (0..<8).async.map { round in
                let numbers = outputs.indices.map { UInt32(round * outputs.count + $0) }
                let frames = try await ring.held(by: gate) {
                    let frames = try await Array(
                        zip(numbers, outputs).async.map { number, output in
                            var slab: (any MTLBuffer)?
                            let frame = try await ring.submit { graph throws(RenderingError) in
                                let words = [UInt32](repeating: number, count: count)
                                let slice = try graph.scratch.allocate(words.span)
                                slab = slice.buffer
                                try graph.computePass { scope in scope.copy(from: slice.buffer, sourceOffset: slice.offset, to: output, destinationOffset: 0, size: slice.byteCount) }
                            }
                            return (frame: frame, slab: ObjectIdentifier(try #require(slab)))
                        })
                    #expect(ring.inFlightCount == outputs.count)
                    return frames
                }
                try await frames.async.forEach { sent in _ = try await sent.frame.completion() }
                #expect(try outputs.map { output in try Set(output.values(UInt32.self, count: count)) } == numbers.map { [$0] })
                return Set(frames.map(\.slab))
            })
        #expect(held[0].count == 3)
        #expect(Set(held).count == 1)
    }

    @Test func aRingThatGivesBackItsMemoryKeepsNothingItLentToItsLastFrame() async throws {
        let ring = try FrameRing.alone(on: GPU.current.device)
        weak var lent: (any MTLBuffer)?
        _ = try await ring.submit { graph throws(RenderingError) in lent = try graph.buffer(of: UInt8.self, count: 64) }.completion()
        ring.releaseIdleMemory()
        let isGone = await AsyncTimerSequence(interval: .milliseconds(10), clock: .continuous).prefix(200).contains { _ in lent == nil }
        #expect(isGone)
    }

    // --- [ORDER]

    @Test func aFrameIsSentAfterTheEventItWaitsForAndSignalsTheNext() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let event = try #require(device.makeSharedEvent())
        let source = try device.buffer([UInt32(0)])
        let target = try device.buffer([UInt32(0)])
        let executor = ManualExecutor()
        let frame = Task(executorPreference: executor) {
            try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1)], signaling: [QueueEventSignal(event: event, value: 2)]) { graph throws(RenderingError) in
                try graph.computePass { pass in pass.copy(from: source, sourceOffset: 0, to: target, destinationOffset: 0, size: 4) }
            }.completion()
        }
        executor.runUntilIdle()
        #expect(ring.inFlightCount == 0)
        unsafe source.contents().storeBytes(of: 0xA7A7_A7A7, as: UInt32.self)
        event.signaledValue = 1
        executor.release()
        _ = try await frame.value
        _ = try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 2)]) { _ in }.completion()
        let copied = try target.values(UInt32.self, count: 1)
        #expect(copied == [0xA7A7_A7A7])
    }

    @Test func aFrameGivesUpOnAnEventNobodySignals() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let event = try #require(device.makeSharedEvent())
        await #expect(throws: RenderingError.dependencyTimedOut(1)) { try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1, timeout: .milliseconds(1))]) { _ in } }
    }
}
