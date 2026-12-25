internal import Concurrency
internal import CustomDump
internal import Files
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private final class HeldList: Sendable {
    private let serials: Mutex<Set<ProcessSerial>>
    private let permanent: Set<ProcessSerial>
    private let (emptied, emptying) = AsyncStream<Void>.makeStream()

    init(_ serials: Set<ProcessSerial> = [], permanent: Set<ProcessSerial> = []) {
        self.serials = Mutex(serials.union(permanent))
        self.permanent = permanent
    }

    var isEmpty: Bool { serials.withLock(\.isEmpty) }

    var list: PermittedFront {
        PermittedFront(
            listed: { self.serials.withLock { held in Array(held) } }, add: { serial in self.serials.withLock { held in _ = held.insert(serial) } },
            remove: { serial in
                let left = self.serials.withLock { held in
                    held = held.filter { entry in entry != serial || self.permanent.contains(entry) }
                    return held.count
                }
                switch left {
                case 0: self.emptying.yield()
                default: ()
                }
            })
    }

    func waitUntilEmptied() async { _ = await Task.withDeadline(in: .seconds(5)) { [emptied] in await emptied.first { _ in true } } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ForegroundGrantTests {
    private let left: Set<ProcessSerial> = [ProcessSerial(number: 0x11011), ProcessSerial(number: 0xE00E)]
    private let path: FilePath

    init() throws { path = try TemporaryFolder.current.url.appending(component: "lock").filePath }

    @Test func emptiesTheListAnEarlierHolderLeftBehind() throws {
        let held = HeldList(left)
        try ForegroundGrant(lockedAt: path, limit: .seconds(30), list: held.list).recover()
        #expect(held.isEmpty)
    }

    @Test func leavesTheListOfALivingHolderAlone() throws {
        let held = HeldList(left)
        let other = OwnedFileDescriptor(try FileDescriptor.open(path, .readWrite, options: .create, permissions: .ownerReadWrite))
        #expect(try other.descriptor.tryLock(.exclusive))
        try ForegroundGrant(lockedAt: path, limit: .seconds(30), list: held.list).recover()
        #expect(!held.isEmpty)
        try other.close()
    }

    @Test func refusesToHoldAListItCannotEmpty() async {
        let grant = ForegroundGrant(lockedAt: path, limit: .seconds(30), list: HeldList(left, permanent: [ProcessSerial(number: 0xE00E)]).list)
        await #expect(throws: AutomationError.frontListHeld(entries: 1)) { try await grant.holding(excluding: { _ in false }, {}) }
    }

    @Test func emptiesTheListOnceItsBodyEnds() async throws {
        let held = HeldList(left)
        let grant = ForegroundGrant(lockedAt: path, limit: .seconds(30), list: held.list)
        let hold = try await grant.holding(excluding: { _ in false }, { held.isEmpty })
        expectNoDifference(hold.value.get(), false)
        expectNoDifference(hold.released, nil)
        #expect(held.isEmpty)
    }

    @Test func emptiesTheListAtItsLimitWhileItsBodyRuns() async throws {
        let held = HeldList()
        let (started, starting) = AsyncStream<Void>.makeStream()
        let clock = HeldClock { limit in
            expectNoDifference(limit, .seconds(30))
            _ = await started.first { _ in true }
        }
        let grant = ForegroundGrant(lockedAt: path, limit: .seconds(30), clock: clock, list: held.list)
        let hold = try await grant.holding(
            excluding: { _ in false },
            {
                let wasEmpty = held.isEmpty
                starting.yield()
                await held.waitUntilEmptied()
                return (wasEmpty: wasEmpty, isEmpty: held.isEmpty)
            })
        let seen = hold.value.get()
        expectNoDifference(seen.wasEmpty, false)
        expectNoDifference(seen.isEmpty, true)
        expectNoDifference(hold.released, nil)
    }
}
