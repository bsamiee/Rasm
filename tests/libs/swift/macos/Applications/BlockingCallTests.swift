import Dispatch
import Foundation
import Testing

@testable import Applications

// --- [TESTS] ---------------------------------------------------------------------------

struct BlockingCallTests {
    @Test func callsThatWaitLeaveThePoolFree() async throws {
        let (count, released) = (ProcessInfo.processInfo.activeProcessorCount, DispatchSemaphore(value: 0))
        let waits = try await withThrowingTaskGroup(of: DispatchTimeoutResult.self) { group in
            (0..<count).forEach { _ in group.addTask { try await blocking { released.wait(timeout: .now() + .seconds(10)) } } }
            await Task { (0..<count).forEach { _ in released.signal() } }.value
            return try await group.reduce(into: []) { waits, wait in waits.append(wait) }
        }
        #expect(waits.allSatisfy { wait in wait == .success }, "a call held the thread the release needed")
    }
}
