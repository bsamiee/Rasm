internal import CustomDump
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Memory: NSObject, MTLAllocation, Sendable {
    let allocatedSize = 1

    var read: PassResourceUsage { PassResourceUsage(resource: self, access: .read(stages: .dispatch)) }
    var write: PassResourceUsage { PassResourceUsage(resource: self, access: .write(stages: .dispatch)) }
}

private final class RecordingEncoder: NSObject {
    enum Call: Equatable {
        case dispatch
        case barrier(after: MTLStages, before: MTLStages, MTL4VisibilityOptions)
        case queueBarrier(after: MTLStages, before: MTLStages, MTL4VisibilityOptions)
        case fence(before: MTLStages)
    }

    private(set) var calls: [Call] = []

    var encoder: any MTL4ComputeCommandEncoder { unsafe unsafeBitCast(self, to: (any MTL4ComputeCommandEncoder).self) }

    @objc var commandBuffer: (any MTL4CommandBuffer)? { nil }

    @objc(dispatchThreads:threadsPerThreadgroup:) func dispatchThreads(_: MTLSize, threadsPerThreadgroup _: MTLSize) { calls.append(.dispatch) }

    @objc(barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:) func recordBarrier(after: MTLStages, before: MTLStages, visibility: MTL4VisibilityOptions) {
        calls.append(.barrier(after: after, before: before, visibility))
    }

    @objc(barrierAfterQueueStages:beforeStages:visibilityOptions:) func recordQueueBarrier(after: MTLStages, before: MTLStages, visibility: MTL4VisibilityOptions) {
        calls.append(.queueBarrier(after: after, before: before, visibility))
    }

    @objc(waitForFence:beforeEncoderStages:) func recordFence(_: AnyObject, before: MTLStages) { calls.append(.fence(before: before)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct BarrierTests {
    private static func calls(_ commands: [[PassResourceUsage]], following queue: BarrierTracker = BarrierTracker()) throws -> [RecordingEncoder.Call] {
        let recorder = RecordingEncoder()
        let one = MTLSize(width: 1, height: 1, depth: 1)
        let fence = unsafe unsafeBitCast(NSObject(), to: (any MTLFence).self)
        var scope = ComputePassScope(encoder: recorder.encoder, recording: PassRecording(residency: RecordingResidency(), queue: queue, fence: fence, accesses: BarrierTracker.Accesses()))
        commands.forEach { usages in scope.encode(accessing: usages) { scope in scope.encoder.dispatchThreads(threadsPerGrid: one, threadsPerThreadgroup: one) } }
        let failure = scope.recording.failure
        try #require(failure == nil)
        return recorder.calls
    }

    @Test func aCommandWaitsForTheOneBeforeItOnlyOverMemoryOneOfThemWrites() throws {
        let (a, b) = (Memory(), Memory())
        let written = RecordingEncoder.Call.barrier(after: .dispatch, before: .dispatch, .device)
        let overwritten = RecordingEncoder.Call.barrier(after: .dispatch, before: .dispatch, [])
        expectNoDifference(try Self.calls([[a.write], [a.read]]), [.dispatch, written, .dispatch])
        expectNoDifference(try Self.calls([[a.read], [a.write]]), [.dispatch, overwritten, .dispatch])
        expectNoDifference(try Self.calls([[a.read], [a.read]]), [.dispatch, .dispatch])
        expectNoDifference(try Self.calls([[a.write], [b.read]]), [.dispatch, .dispatch])
        expectNoDifference(try Self.calls([[a.write], [b.write], [a.read, b.read]]), [.dispatch, .dispatch, written, .dispatch])
    }

    @Test(arguments: [UInt64(0), 1], [0, 1_000]) func aPassWaitsOnceForAnEarlierSubmissionUntilThatHasEnded(_ completed: UInt64, _ unrelatedCount: Int) throws {
        let memory = Memory()
        let unrelated = (0..<unrelatedCount).map { _ in Memory() }
        var queue = BarrierTracker()
        queue.beginSubmission(completedThrough: 0)
        queue.record(BarrierTracker.Accesses([memory.write] + unrelated.map(\.write)))
        queue.beginSubmission(completedThrough: completed)
        let expected: [RecordingEncoder.Call] = [.queueBarrier(after: .dispatch, before: .dispatch, .device), .dispatch, .dispatch]
        try withExtendedLifetime(unrelated) { expectNoDifference(try Self.calls([[memory.read], [memory.read]], following: queue), completed == 0 ? expected : Array(expected.dropFirst())) }
    }

    @Test func aPassThatReadsWhatMetalFXWroteWaitsForItsFenceAndNamesNoStageOfIt() throws {
        let (scaled, drawn, unrelated) = (Memory(), Memory(), Memory())
        var queue = BarrierTracker()
        queue.beginSubmission(completedThrough: 0)
        queue.record(BarrierTracker.Accesses([scaled.write.staged(in: .framework)]))
        queue.record(BarrierTracker.Accesses([drawn.write]))
        expectNoDifference(try Self.calls([[unrelated.read]], following: queue), [.dispatch])
        expectNoDifference(try Self.calls([[scaled.read]], following: queue), [.fence(before: .dispatch), .dispatch])
        expectNoDifference(try Self.calls([[scaled.read, drawn.read]], following: queue), [.queueBarrier(after: .dispatch, before: .dispatch, .device), .fence(before: .dispatch), .dispatch])
    }
}
