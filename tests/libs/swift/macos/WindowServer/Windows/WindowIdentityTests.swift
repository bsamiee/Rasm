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

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowIdentityTests {

    // --- [LOOKUPS]

    private let table = WindowProcesses(policy: .init())
    private let worker = ProcessRequests(pid: .max, identity: ProcessInstance(pid: .max, started: 1))

    @Test func aFinishedTableRefusesTheLookupsAndProcessesThatComeLater() async throws {
        let windows = try table.windows(through: worker)
        let again = try table.windows(through: worker)
        #expect(again === windows)
        await table.finish()
        #expect(throws: AccessibilityError.cancelled) { try windows.read(7) { _ in true } }
        #expect(throws: AccessibilityError.cancelled) { try table.windows(through: worker) }
    }

    @Test func aProcessWhoseRequestsEndTakesItsLookupsWithIt() async throws {
        let windows = try table.windows(through: worker)
        worker.shutdown(.noSuchProcess)
        #expect(throws: AccessibilityError.cancelled) { try windows.read(7) { _ in true } }
        #expect(throws: AccessibilityError.noSuchProcess) { try table.windows(through: worker) }
        await table.finish()
    }

    @Test(arguments: [(nil, .success(nil)), (.window, .failure(.notOpen)), (.process, .failure(.cancelled))] as [(Revocation?, Result<Bool?, AccessibilityError>)])
    private func aLookupRevokedWhileItsAppAnswersFindsNothing(revocation: Revocation?, expected: Result<Bool?, AccessibilityError>) async throws {
        let process = ProcessInstance(pid: 701, started: 100)
        let revoke = Mutex<@Sendable () -> Void>({})
        let calls = HostCalls(
            localPID: -1, instance: { _ in process }, presence: { _ in .living }, exit: { _ async throws(Errno) in try await (Deferred<Void, Errno>().outcome() ?? .failure(.canceled)).get() },
            processes: { _ in (process.pid, process.pid) }, setTimeout: { _, _ in .success },
            copyAttributes: { _, names, output in
                let run = revoke.withLock { revoke in revoke }
                run()
                let absent: AnyObject? = AXValue.encode(AXError.noValue)
                output =
                    (names as? [String] ?? []).map { name -> AnyObject in
                        switch NSAccessibility.Attribute(rawValue: name) {
                        case .windows: [] as NSArray
                        default: absent ?? NSNull()
                        }
                    } as CFArray
                return .success
            })
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let worker = try client.worker(for: process)
        let windows = ProcessWindows(process: process, worker: worker, policy: .init(hiddenWindowSearch: .init(limit: 0)))
        defer {
            revoke.withLock { revoke in revoke = {} }
            windows.retire()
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
        expectNoDifference(found.mapError(\.cause), expected)
    }

    // --- [TABS]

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

    private static let tabKeys: [(shown: [Set<CGWindowID>], separate: Set<CGWindowID>, prior: [CGWindowID: String], expected: [CGWindowID: String])] = [
        ([[1]], [], [1: "a", 2: "a"], [1: "a", 2: "a"]), ([[1], [2]], [], [1: "a", 2: "a"], [1: "a", 2: "2"]), ([[1], [2]], [], [1: "a", 2: "a", 3: "a"], [1: "a", 2: "2", 3: "3"]),
        ([], [1], [1: "a", 2: "a", 3: "a"], [2: "a", 3: "a"]), ([[1, 3]], [], [1: "a", 2: "b", 3: "b"], [1: "b", 2: "b", 3: "b"]),
        ([[1, 3], [2]], [], [1: "a", 2: "b", 3: "b"], [1: "a", 2: "b", 3: "a"]), ([[1, 9]], [], [:], [1: "1"])
    ]

    @Test(arguments: Self.tabKeys) func aBarAWindowShowsWinsOverTheGroupItWasLastSeenIn(
        shown: [Set<CGWindowID>], separate: Set<CGWindowID>, prior: [CGWindowID: String], expected: [CGWindowID: String]
    ) { expectNoDifference(TabGroups<String>.keys(of: shown, apart: separate, in: [1, 2, 3], retaining: prior), expected) }

    // --- [HIDDEN_WINDOWS]

    private static let elements: [UInt64: HiddenWindows.Answer] = [2: .window(70), 5: .window(71), 6: .part, 9: .window(72)]

    @Test func aSearchForAWindowTheAppDoesNotListGoesOnWhereItLastAnswered() {
        var asked: [UInt64] = []
        var hidden = HiddenWindows(capacity: 8)
        let now = ContinuousClock().systemEpoch
        let retry = now.advanced(by: .seconds(5))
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
        expectNoDifference([now, retry].map { instant in hidden.lookup(72, at: instant) }, [.resting, .unknown(from: 7)])
        hidden.record(search(72, 7, 100), for: 72, retryingAt: retry)
        expectNoDifference(hidden.lookup(72, at: now), .known(9))
        expectNoDifference(asked, [0, 1, 2, 3, 4, 5, 6, 7, 7, 8, 9])
    }

    @Test func aNumberWithoutRoomIsSearchedForAgainFromWhereItWas() {
        var hidden = HiddenWindows(capacity: 1)
        let now = ContinuousClock().systemEpoch
        let elements: [UInt64: HiddenWindows.Answer] = [2: .window(70), 5: .window(70), 9: .window(71)]
        let walks: [(id: CGWindowID, first: UInt64)] = [(70, 0), (70, 3), (71, 6)]
        let uncached = walks.map { id, first in
            let walked = HiddenWindows.walk(for: id, from: first, limit: 100) { number, _ in elements[number] ?? .nothing }
            hidden.record(walked, for: id, retryingAt: now.advanced(by: .seconds(5)))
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
