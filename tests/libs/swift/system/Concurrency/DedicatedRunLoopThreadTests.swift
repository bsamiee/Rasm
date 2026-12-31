@unsafe @preconcurrency internal import CoreFoundation
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Concurrency

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DedicatedRunLoopThreadTests {
    @Test @MainActor func configuresRequestedThreadAndRunsOperationsInOrder() async {
        let stack = 2 * 1_024 * 1_024
        let thread = DedicatedRunLoopThread(name: #function, qualityOfService: .utility, stackSize: stack)
        let configured = Deferred<(Int, QualityOfService, Bool), Never>()
        let second = Deferred<Bool, Never>()
        thread.runLoop.perform { configured.resolve((Thread.current.stackSize, Thread.current.qualityOfService, Thread.isMainThread)) }
        thread.runLoop.perform { second.resolve(configured.isResolved) }
        let settings = await configured.outcome()?.get()
        #expect(settings?.0 == stack)
        #expect(settings?.1 == .utility)
        #expect(settings?.2 == false)
        #expect(await second.outcome() == .success(true))
    }

    @Test func aReleasedThreadFirstRunsWhatItWasHandedInOrder() async {
        let (ran, finished) = (Recorded<Int>(), Deferred<Void, Never>())
        do {
            let thread = DedicatedRunLoopThread(name: #function)
            (0..<3).forEach { index in thread.perform { ran.append(index) } }
            thread.perform { finished.resolve() }
        }
        #expect(await finished.outcome() != nil)
        #expect(ran.elements == [0, 1, 2])
    }

    @Test func aReadyThreadRunsInlineAndRemotelyWithTypedFailures() throws {
        let thread = DedicatedRunLoopThread(name: #function)
        let answer = try thread.runLoop.run { () throws(Refusal) in
            try thread.runLoop.run { () throws(Refusal) in
                #expect(CFRunLoopGetCurrent() === thread.runLoop)
                return 7
            }
        }
        #expect(answer == 7)
        let failure = Refusal("work")
        #expect(throws: failure) { try thread.runLoop.run { () throws(Refusal) in throw failure } }
    }

    @Test func detachingOneSourceKeepsItsNeighborDelivering() async {
        let thread = DedicatedRunLoopThread(name: #function)
        let delivered = Deferred<Bool, Never>()
        var context = unsafe CFRunLoopSourceContext()
        unsafe context.perform = { _ in }
        let first: CFRunLoopSource = unsafe CFRunLoopSourceCreate(nil, 0, &context)
        unsafe context.info = Unmanaged.passUnretained(delivered).toOpaque()
        unsafe context.perform = { info in
            let answer = unsafe info.map { address in unsafe Unmanaged<Deferred<Bool, Never>>.fromOpaque(address).takeUnretainedValue() }
            answer?.resolve(!Thread.isMainThread)
        }
        let second: CFRunLoopSource = unsafe CFRunLoopSourceCreate(nil, 0, &context)
        defer {
            CFRunLoopSourceInvalidate(first)
            CFRunLoopSourceInvalidate(second)
            extendLifetime((thread, delivered))
        }
        let held = RunLoopSource(source: second, runLoop: thread.runLoop)
        let removed = RunLoopSource(source: first, runLoop: thread.runLoop)
        #expect(CFRunLoopContainsSource(thread.runLoop, first, .commonModes))
        _ = consume removed
        #expect(!CFRunLoopContainsSource(thread.runLoop, first, .commonModes))
        CFRunLoopSourceSignal(second)
        CFRunLoopWakeUp(thread.runLoop)
        #expect(await delivered.outcome() == .success(true))
        _ = consume held
        #expect(!CFRunLoopContainsSource(thread.runLoop, second, .commonModes))
    }
}
