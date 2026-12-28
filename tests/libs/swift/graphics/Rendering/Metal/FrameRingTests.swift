internal import AsyncAlgorithms
internal import Concurrency
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct FrameRingTests {
    private func slabs(inRounds rounds: Int, on ring: FrameRing, whileInFlight act: @escaping @Sendable () -> Void = {}) async throws -> [[any MTLBuffer]] {
        let gate = try #require(ring.device.makeSharedEvent())
        let count = 512
        let outputs = try (0..<3).map { _ in try ring.device.output(of: UInt32.self, count: count) }
        return try await Array(
            (0..<rounds).async.map { round in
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
                            return (frame: frame, slab: try #require(slab))
                        })
                    #expect(ring.inFlightCount == outputs.count)
                    act()
                    return frames
                }
                try await frames.async.forEach { sent in _ = try await sent.frame.completion() }
                #expect(try outputs.map { output in try Set(output.values(UInt32.self, count: count)) } == numbers.map { [$0] })
                return frames.map(\.slab)
            })
    }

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
        let ring = try FrameRing.alone(on: GPU.current.device, scratch: ScratchArena.Configuration(initialCapacity: 256))
        let rounds = try await slabs(inRounds: 8, on: ring)
        let held = rounds.map { round in Set(round.map { slab in ObjectIdentifier(slab) }) }
        #expect(held[0].count == 3)
        #expect(Set(held).count == 1)
    }

    @Test func memoryGivenBackUnderPressureLeavesTheFramesInFlightWhole() async throws {
        let ring = try FrameRing.alone(on: GPU.current.device)
        _ = try await slabs(inRounds: 2, on: ring) { ring.releaseIdleMemory() }
    }

    @Test func aRingThatGivesBackItsMemoryKeepsNothingItLentToItsLastFrame() async throws {
        let ring = try FrameRing.alone(on: GPU.current.device)
        weak var lent: (any MTLBuffer)?
        _ = try await ring.submit { graph throws(RenderingError) in lent = try graph.buffer(of: UInt8.self, count: 64) }.completion()
        ring.releaseIdleMemory()
        let isGone = await AsyncTimerSequence(interval: .milliseconds(10), clock: .continuous).prefix(200).contains { _ in lent == nil }
        #expect(isGone)
    }

    @Test func aPictureKeptUnderANameIsFoundByLaterFramesUntilOneIsLost() async throws {
        let device = try GPU.current.device
        let (renderer, limit) = (try Renderer(device: device), Duration.milliseconds(50))
        let ring = try FrameRing.alone(on: device, limit: limit)
        let target = try device.output(.rgba16, 8, 4)
        func kept(_ name: String, at time: Double, _ size: MTLSize? = nil) throws -> any MTLTexture { try renderer.frame(for: target, at: time, on: ring).history(name, size: size) }
        let (trail, bloom) = (try kept("trail", at: 0), try kept("bloom", at: 0))
        let small = try kept("trail", at: 1, MTLSize(width: 4, height: 2, depth: 1))
        let later = try kept("bloom", at: 1)
        #expect(later === bloom)
        #expect(bloom !== trail)
        #expect([small.width, small.height] == [4, 2])
        try await ring.faulted(after: limit, behind: #require(device.makeSharedEvent()))
        let afterwards = try kept("bloom", at: 2)
        #expect(afterwards !== bloom)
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

    @Test func theSubmissionOfAnotherRingIsRefused() async throws {
        let device = try GPU.current.device
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let submission = try await ring.submit { _ in }
        await #expect(throws: RenderingError.unmet(.sameRing)) { try await other.awaitCompletion(submission) }
        _ = try await ring.awaitCompletion(submission)
    }

    // --- [TIMING]

    @Test func theTimeOfAProgramLeavesOutTheGapsBetweenItsCommands() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let bytes = try device.output(of: UInt8.self, count: 1 << 20)
        func send() async throws -> GPUSubmission { try await ring.submit { graph throws(RenderingError) in try graph.encode(.fill(bytes, range: 0..<(1 << 20), value: 0)) } }
        let first = try await send().completion()
        let second = try await send()
        let alone = try await second.completion()
        let program = try await second.following([first]).completion()
        try #require(alone.gpuStartTime - first.gpuEndTime > 1e-6, "The commands ran without a gap between them")
        #expect(abs(program.gpuTime - (first.gpuTime + alone.gpuTime)) < 1e-8)
    }
}
