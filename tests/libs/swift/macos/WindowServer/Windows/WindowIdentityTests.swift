internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import CustomDump
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import AccessibilityControl
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Revocation {
    case window
    case process
}

private final class DestructionObserver: NativeObserver {
    let registered = Deferred<Void, Never>()
    let reply = Deferred<Void, Never>()
    let removed = Deferred<Void, Never>()
    let registrations = Recorded<NSAccessibility.Notification>()
    let removals = Recorded<NSAccessibility.Notification>()
    let deliveries = Recorded<@Sendable () -> Void>()

    func add(_ name: CFString, on element: AXUIElement, context: UnsafeMutableRawPointer?) -> AXError {
        registrations.append(.init(rawValue: name as String))
        let callback = unsafe SharedObserver.callbacks[context]
        let handle = AXElementHandle(element)
        deliveries.append { callback?(handle.element, NSAccessibility.Notification.uiElementDestroyed.rawValue as CFString, [:] as CFDictionary) }
        registered.resolve()
        _ = reply.wait()
        return .success
    }

    func remove(_ name: CFString, on _: AXUIElement) -> AXError {
        removals.append(.init(rawValue: name as String))
        removed.resolve()
        return .success
    }

    func detach() {}

    let listings = Recorded<AXElementHandle>()
    let identities = Recorded<pid_t>()
    private let (identified, identify) = AsyncStream<pid_t>.makeStream()

    func confirmed(afterLookups count: Int) async { _ = await identified.dropFirst(count).first { _ in true } }

    func withWindows(pid: pid_t, capacity: Int, _ exercise: (ProcessRequests, ProcessWindows) async throws -> Void) async throws {
        let process = ProcessInstance(pid: pid, started: 100)
        var calls = application(process) { [listings] element in
            listings.append(AXElementHandle(element))
            return [element]
        }
        calls.observers = SharedObserver.Pool { [self] _, _ in self }
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let worker = try client.worker(for: process)
        let windows = ProcessWindows(worker: worker, policy: .init(windowCacheCapacity: capacity, hiddenWindowSearch: .init(limit: 0))) { [identities, identify] _, pid in
            identities.append(pid)
            identify.yield(pid)
            return 7
        }
        defer {
            reply.resolve()
            windows.retire()
            _ = await windows.retired.wait()
        }
        try await exercise(worker, windows)
    }
}

private func application(_ process: ProcessInstance, listing windows: @escaping @Sendable (AXUIElement) -> [AXUIElement]) -> HostCalls {
    HostCalls(
        localPID: -1, instance: { _ in process }, presence: { _ in .running }, exit: { _ async throws(Errno) in try await (Deferred<Void, Errno>().outcome() ?? .failure(.canceled)).get() },
        processes: { _ in (process.pid, process.pid) }, setTimeout: { _, _ in .success },
        copyAttributes: { application, names, _, output in
            let absent: AnyObject? = AXValue.encode(AXError.noValue)
            output =
                (names as? [String] ?? []).map { name -> AnyObject in
                    switch NSAccessibility.Attribute(rawValue: name) {
                    case .windows: windows(application) as NSArray
                    default: absent ?? NSNull()
                    }
                } as CFArray
            return .success
        })
}

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowIdentityTests {
    private let now = ContinuousClock().systemEpoch
    private var retry: ContinuousClock.Instant { now.advanced(by: .seconds(5)) }
    private static let tabKeys: [(shown: [Set<CGWindowID>], separate: Set<CGWindowID>, prior: [CGWindowID: UInt64], expected: [CGWindowID: UInt64])] = [
        ([[1]], [], [1: 101, 2: 101], [1: 101, 2: 101]), ([[1], [2]], [], [1: 101, 2: 101], [1: 101, 2: 2]), ([[1], [2]], [], [1: 101, 2: 101, 3: 101], [1: 101, 2: 2, 3: 3]),
        ([], [1], [1: 101, 2: 101, 3: 101], [2: 101, 3: 101]), ([[1, 3]], [], [1: 101, 2: 102, 3: 102], [1: 102, 2: 102, 3: 102]),
        ([[1, 3], [2]], [], [1: 101, 2: 102, 3: 102], [1: 101, 2: 102, 3: 101]), ([[1, 9]], [], [:], [1: 1])
    ]

    private static let elements: [UInt64: HiddenWindows.Answer] = [2: .window(70), 5: .window(71), 6: .part, 9: .window(72)]

    // --- [LOOKUPS]

    @Test(arguments: [(true, AccessibilityError.cancelled), (false, .noSuchProcess)]) func endingTheTableOrProcessRevokesItsLookups(endingTable: Bool, failure: AccessibilityError) async throws {
        let process = ProcessInstance(pid: .max, started: 1)
        let worker = ProcessRequests(pid: process.pid, policy: .init(), stall: { nil }, clock: HeldClock.stopped, identity: process, calls: application(process) { _ in [] })
        let table = WindowProcesses(policy: .init())
        defer { await table.finish() }
        let windows = try table.windows(through: worker)
        let again = try table.windows(through: worker)
        #expect(again === windows)
        let end: () async -> Void = endingTable ? { await table.finish() } : { worker.shutdown(.noSuchProcess) }
        await end()
        #expect(throws: AccessibilityError.cancelled) { try windows.read(7) { _ in true } }
        #expect(throws: failure) { try table.windows(through: worker) }
    }

    @Test(arguments: [(nil, .success(nil)), (.window, .failure(.notOpen)), (.process, .failure(.cancelled))] as [(Revocation?, Result<Bool?, AccessibilityError>)])
    private func aLookupRevokedWhileItsAppAnswersFindsNothing(revocation: Revocation?, expected: Result<Bool?, AccessibilityError>) async throws {
        let process = ProcessInstance(pid: 701, started: 100)
        let revoke = Mutex<@Sendable () -> Void>({})
        let calls = application(process) { _ in
            revoke.withLock(\.self)()
            return []
        }
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let worker = try client.worker(for: process)
        let windows = ProcessWindows(worker: worker, policy: .init(hiddenWindowSearch: .init(limit: 0)))
        defer {
            revoke.withLock { revoke in revoke = {} }
            windows.retire()
            _ = await windows.retired.wait()
        }
        revoke.withLock { revoke in
            revoke = {
                switch revocation {
                case nil: ()
                case .window?: windows.invalidate(7)
                case .process?: windows.retire()
                }
            }
        }
        let found = await Result { () async throws(AccessibilityError) in try await worker.access(worker.application) { _ throws(AccessibilityError) in try windows.read(7) { _ in true } } }
        expectNoDifference(found, expected)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(CGWindowID(8), true), (7, false)]) func repeatedLookupsShareOnePendingWatchAtCapacity(forgotten: CGWindowID, isWatched: Bool) async throws {
        let observer = DestructionObserver()
        try await observer.withWindows(pid: 702, capacity: 1) { worker, windows in
            let reads = try await worker.access(worker.application) { target throws(AccessibilityError) in
                try [7, 7].map { (id: CGWindowID) throws(AccessibilityError) in try windows.read(id) { element in element == target } }
            }
            expectNoDifference(reads, [true, true])
            try await observer.registered.value()
            #expect(windows.observation(for: 7) == nil)
            expectNoDifference(observer.listings.elements.count, 2)
            expectNoDifference(observer.identities.elements, [702, 702])
            windows.invalidate(forgotten)
            observer.reply.resolve()
            try await isWatched ? observer.confirmed(afterLookups: 2) : observer.removed.value()
            let cached = try await worker.access(worker.application) { target throws(AccessibilityError) in
                try windows.observation(for: 7).flatMap { watch throws(AccessibilityError) in try windows.read(7) { element in element == target && element == watch.handle.element } }
            }
            expectNoDifference(cached, isWatched ? true : nil)
            expectNoDifference(observer.listings.elements.count, 2)
        }
        expectNoDifference(observer.identities.elements, Array(repeating: 702, count: isWatched ? 4 : 2))
        expectNoDifference(observer.registrations.elements, [.uiElementDestroyed])
        expectNoDifference(observer.removals.elements, [.uiElementDestroyed])
    }

    @Test(.timeLimit(.minutes(1))) func aRevokedCallbackAndAnOldLookupFailureLeaveTheReplacementWatchAlone() async throws {
        let observer = DestructionObserver()
        try await observer.withWindows(pid: 703, capacity: 3) { worker, windows in
            let first = try await worker.access(worker.application) { _ throws(AccessibilityError) in try windows.read(7) { _ in true } }
            expectNoDifference(first, true)
            try await observer.registered.value()
            let late = try #require(observer.deliveries.elements.first)
            windows.invalidate(7)
            observer.reply.resolve()
            try await observer.removed.value()
            let old = await Result { () async throws(AccessibilityError) -> Bool? in
                try await worker.access(worker.application) { _ throws(AccessibilityError) in
                    try windows.read(7) { element throws(AccessibilityError) -> Bool in
                        windows.invalidate(7)
                        let rebound = try windows.read(7) { replacement in replacement == element }
                        expectNoDifference(rebound, true)
                        throw .notOpen
                    }
                }
            }
            expectNoDifference(old, .failure(.notOpen))
            await observer.confirmed(afterLookups: 3)
            let published = try await worker.perform { windows.observation(for: 7)?.key }
            let replacement = try #require(published)
            late()
            let cached = try await worker.access(worker.application) { target throws(AccessibilityError) in try windows.read(7) { element in element == target } }
            expectNoDifference(cached, true)
            expectNoDifference(windows.observation(for: 7)?.key, replacement)
            expectNoDifference(observer.listings.elements.count, 3)
            expectNoDifference(observer.identities.elements, [703, 703, 703, 703, 703])
        }
        expectNoDifference(observer.registrations.elements, [.uiElementDestroyed, .uiElementDestroyed])
        expectNoDifference(observer.removals.elements, [.uiElementDestroyed, .uiElementDestroyed])
    }

    // --- [TABS]

    @Test func aForgottenWindowDoesNotReturnWithAnOldBar() {
        var tabs = TabGroups<String>(capacity: 1)
        _ = tabs.settle([1: .shown("first")], of: [1])
        expectNoDifference(tabs.settle([2: .shown("first")], of: [2]), [[1, 2]])
        tabs.forget(1)
        expectNoDifference(tabs.settle([3: .shown("first")], of: [3]), [[2, 3]])
        expectNoDifference(tabs.settle([4: .shown("second")], of: [4]), [[4]])
        expectNoDifference(tabs.settle([5: .shown("first")], of: [5]), [[5]])
    }

    @Test func tabsShownInTurnUnderOneBarAreOneGroupUntilOneIsTornOff() {
        var tabs = TabGroups<String>(capacity: 8)
        let shown = [1, 2, 3].map { (id: CGWindowID) in tabs.settle([id: .shown("first")], of: [id]) }
        expectNoDifference(shown, [[[1]], [[1, 2]], [[1, 2, 3]]])
        expectNoDifference(tabs.settle([1: .shown("first"), 3: .absent], of: [1, 3]), [[1, 2]])
        expectNoDifference(Set(tabs.settle([1: .shown("first"), 2: .shown("second")], of: [1, 2])), [[1], [2]])
    }

    @Test func windowsOfAnAppAreAskedForTheirTabsAgainOnlyOnceItListsOthers() {
        var tabs = TabGroups<String>(capacity: 8)
        _ = tabs.settle([1: .shown("first")], of: [1, 2])
        expectNoDifference(tabs.bars(of: [1, 2]), [1: .shown("first")])
        expectNoDifference(tabs.bars(of: [1, 3]), [:])
    }

    @Test(arguments: Self.tabKeys) func aBarAWindowShowsWinsOverTheGroupItWasLastSeenIn(
        shown: [Set<CGWindowID>], separate: Set<CGWindowID>, prior: [CGWindowID: UInt64], expected: [CGWindowID: UInt64]
    ) {
        let keys = TabGroups<String>.keys(of: shown, apart: separate, in: [1, 2, 3], retaining: prior.mapValues(WindowIdentity.TabGroupID.init(rawValue:)))
        expectNoDifference(keys.mapValues(\.rawValue), expected)
    }

    // --- [HIDDEN_WINDOWS]

    @Test func forgettingAWindowReopensItsNumberWithoutDisturbingItsNeighbors() {
        var hidden = HiddenWindows(capacity: 3)
        let walk = HiddenWindows.walk(for: 72, from: 0, limit: 10) { number, _ in Self.elements[number] ?? .nothing }
        hidden.record(walk, for: 72, retryingAt: retry)
        hidden.forget(71)
        expectNoDifference([70, 71, 72, 73].map { id in hidden.lookup(id, at: now) }, [.known(2), .unknown(from: 5), .known(9), .unknown(from: 5)])
    }

    @Test func aSearchForAWindowTheAppDoesNotListGoesOnWhereItLastAnswered() {
        var asked: [UInt64] = []
        var hidden = HiddenWindows(capacity: 8)
        let search = { (id: CGWindowID, first: UInt64, limit: Int) in
            HiddenWindows.walk(for: id, from: first, limit: limit) { number, _ in
                asked.append(number)
                return Self.elements[number] ?? .nothing
            }
        }
        expectNoDifference(hidden.lookup(71, at: now), .unknown(from: 0))
        hidden.record(search(71, 0, 100), for: 71, retryingAt: retry)
        expectNoDifference([70, 71, 72].map { id in hidden.lookup(id, at: now) }, [.known(2), .known(5), .unknown(from: 6)])
        hidden.record(search(72, 6, 2), for: 72, retryingAt: retry)
        expectNoDifference([now, retry].map { instant in hidden.lookup(72, at: instant) }, [.deferred, .unknown(from: 7)])
        hidden.record(search(72, 7, 100), for: 72, retryingAt: retry)
        expectNoDifference(hidden.lookup(72, at: now), .known(9))
        expectNoDifference(asked, [0, 1, 2, 3, 4, 5, 6, 7, 7, 8, 9])
    }

    @Test func aNumberWithoutRoomIsSearchedForAgainFromWhereItWas() {
        var hidden = HiddenWindows(capacity: 1)
        let elements: [UInt64: HiddenWindows.Answer] = [2: .window(70), 5: .window(70), 9: .window(71)]
        let walks: [(id: CGWindowID, first: UInt64)] = [(70, 0), (70, 3), (71, 6)]
        let uncached = walks.map { id, first in
            let walked = HiddenWindows.walk(for: id, from: first, limit: 100) { number, _ in elements[number] ?? .nothing }
            hidden.record(walked, for: id, retryingAt: retry)
            return hidden.firstUncached
        }
        expectNoDifference(uncached, [3, 6, 5])
        expectNoDifference([70, 71].map { id in hidden.lookup(id, at: now) }, [.unknown(from: 5), .known(9)])
    }

    @Test func aSearchFromTheLastNumberAsksOnceAndStays() {
        var asked: [UInt64] = []
        let walked = HiddenWindows.walk(for: 70, from: .max, limit: 2) { number, _ in
            asked.append(number)
            return .nothing
        }
        expectNoDifference(asked, [.max])
        expectNoDifference([walked.next, walked.scanned], [.max, .max])
    }

    @Test func anAppThatStopsAnsweringEndsTheSearch() {
        let walked = HiddenWindows.walk(for: 71, from: 0, limit: .max) { number, _ throws(AccessibilityError) in
            switch number {
            case 3: throw .unanswered
            default: Self.elements[number] ?? .nothing
            }
        }
        expectNoDifference(walked.found, [70: 2])
        expectNoDifference(walked.next, 3)
        expectNoDifference(walked.scanned, 3)
        expectNoDifference(walked.match, .failure(.unanswered))
    }
}
