internal import CoreFoundation
internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Concurrency

// --- [TESTS] ---------------------------------------------------------------------------

struct CallbackRegistryTests {
    @Test func aRetiredContextCannotResolveItsHandlerOrANeighbor() {
        let registry = CallbackRegistry<String>()
        var first: CallbackRegistry<String>.Registration? = registry.register("first")
        let late = unsafe first?.context
        let second = registry.register("second")
        #expect(unsafe registry[late] == "first")
        first = nil
        #expect(unsafe registry[late] == nil)
        #expect(unsafe registry[second.context] == "second")
        #expect(unsafe registry[nil] == nil)
    }

    @Test func retirementDoesNotRevokeAnAcquiredHandlerOrAnEqualReplacement() throws {
        let delivery = DedicatedRunLoopThread(name: #function)
        let registry = CallbackRegistry<@Sendable () -> Void>()
        let events = Recorded<Bool>()
        let handler = { @Sendable in events.append(CFRunLoopGetCurrent() === delivery.runLoop) }
        let first = registry.register(handler)
        let acquired = try #require(unsafe registry[first.context])
        first.cancel()
        first.cancel()
        let second = registry.register(handler)
        #expect(unsafe registry[first.context] == nil)
        #expect(unsafe registry[second.context] != nil)
        delivery.runLoop.run(acquired)
        expectNoDifference(events.elements, [true])
        second.cancel()
        #expect(unsafe registry[second.context] == nil)
    }

    @Test func releasingARetiredHandlerCanReenterTheRegistry() {
        let registry = CallbackRegistry<Snapshot>()
        let retired = Deferred<Int, Never>()
        let neighbor = registry.register(Snapshot(value: 2) {})
        let first = registry.register(Snapshot(value: 1) {
            retired.resolve(unsafe registry[neighbor.context]?.value ?? 0)
        })
        first.cancel()
        #expect(retired.result == .success(2))
    }
}
