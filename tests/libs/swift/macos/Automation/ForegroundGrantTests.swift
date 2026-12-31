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
    private let state: Mutex<(listed: [ProcessSerial], removed: [ProcessSerial])>
    private let permanent: Set<ProcessSerial>

    init(_ serials: [UInt64] = [], permanent: Set<UInt64> = []) {
        state = Mutex((serials.map(ProcessSerial.init(number:)), []))
        self.permanent = Set(permanent.map(ProcessSerial.init(number:)))
    }

    var listed: Set<UInt64> { Set(state.withLock(\.listed).map(\.number)) }
    var removed: [UInt64] { state.withLock(\.removed).map(\.number) }

    var list: PermittedFront {
        PermittedFront(
            front: { ProcessSerial(number: 17) }, keyFocus: { ProcessSerial(number: 23) }, application: { _ in nil }, listed: { [self] in state.withLock(\.listed) },
            add: { [self] serial in state.withLock { $0.listed.append(serial) } },
            remove: { [self] serial in
                state.withLock { held in
                    held.removed.append(serial)
                    held.listed.removeAll { listed in listed == serial && !permanent.contains(serial) }
                }
            }, running: { [] }, observe: { launches in { launches.finish() } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ForegroundGrantTests {
    private let path: FilePath

    init() throws { path = try TemporaryFolder.current.url.appending(component: "lock").localPath }

    private func grant(_ held: HeldList, _ clock: HeldClock = .stopped) -> ForegroundGrant { ForegroundGrant(lockedAt: path, limit: .seconds(30), clock: clock, list: held.list) }

    // --- [RECOVERY]

    @Test(arguments: [false, true]) func onlyTheListOfAHolderThatIsGoneIsEmptied(isHeld: Bool) throws {
        let held = HeldList([1, 2])
        let other = OwnedFileDescriptor(try FileDescriptor.open(path, .readWrite, options: .create, permissions: .ownerReadWrite))
        #expect(try !isHeld || other.descriptor.tryLock(.exclusive))
        try grant(held).recover()
        expectNoDifference(held.listed, isHeld ? [1, 2] : [])
        try other.close()
    }

    @Test func aListItCannotEmptyIsNotHeld() async {
        await #expect(throws: AutomationError.frontListHeld(entries: 1)) { try await grant(HeldList([1, 2], permanent: [2])).holding(excluding: { _ in false }, {}) }
    }

    // --- [HOLDS]

    @Test func onlyWhatIsInFrontMayComeForwardUntilTheBodyEnds() async throws {
        let held = HeldList([1])
        let hold = try await grant(held).holding(excluding: { _ in false }, { held.listed })
        expectNoDifference(hold.value.get(), [17, 23])
        expectNoDifference(hold.released, nil)
        expectNoDifference(held.removed, [1, 23, 17])
        expectNoDifference(held.listed, [])
    }

    @Test func aHoldAtItsLimitLeavesTheOtherStanding() async throws {
        let held = HeldList()
        let (limits, limit) = Call<Duration, Void>.held()
        let (bodies, body) = Call<Int, Void>.held()
        let grant = grant(held, HeldClock(pause: limit))
        async let first = grant.holding(excluding: { _ in false }, { try await body(1) })
        let (firstLimit, firstBody) = try (#require(await limits.first { _ in true }), #require(await bodies.first { _ in true }))
        async let second = grant.holding(excluding: { _ in false }, { try await body(2) })
        let (secondLimit, secondBody) = try (#require(await limits.first { _ in true }), #require(await bodies.first { _ in true }))
        firstLimit.answer()
        firstBody.answer()
        let expired = try await first
        expectNoDifference(expired.released, nil)
        expectNoDifference(held.listed, [17, 23])
        secondLimit.answer()
        secondBody.answer()
        let last = try await second
        expectNoDifference(last.released, nil)
        expectNoDifference(held.listed, [])
        expectNoDifference([firstLimit.input, secondLimit.input], [.seconds(30), .seconds(30)])
    }

    @Test func aBodyThatRunsPastItsLimitLosesTheList() async throws {
        let (held, limits) = (HeldList(), Call<Duration, Void>.held())
        let (bodies, body) = Call<Int, Void>.held()
        let (emptied, empty) = AsyncStream<Void>.makeStream()
        let list = held.list
        let observed = PermittedFront(
            front: list.front, keyFocus: list.keyFocus, application: list.application, listed: list.listed, add: list.add,
            remove: { serial throws(WindowServerError) in
                try list.remove(serial)
                [empty].filter { _ in held.listed.isEmpty }.forEach { empty in empty.finish() }
            }, running: list.running, observe: list.observe)
        let grant = ForegroundGrant(lockedAt: path, limit: .seconds(30), clock: HeldClock(pause: limits.dependency), list: observed)
        async let hold = grant.holding(excluding: { _ in false }, { try await body(1) })
        let running = try #require(await bodies.first { _ in true })
        try #require(await limits.calls.first { _ in true }).answer()
        _ = await emptied.first { _ in true }
        expectNoDifference(held.listed, [])
        running.answer()
        let ended = try await hold
        expectNoDifference(ended.released, nil)
    }

    @Test(arguments: [(1, 2, 4_294_967_298), (1, nil, nil), (nil, 2, nil)] as [(UInt32?, UInt32?, UInt64?)]) func aLaunchNamesItsProcessByBothHalvesOfItsSerial(
        high: UInt32?, low: UInt32?, serial: UInt64?
    ) {
        let fields: [AnyHashable: Any?] = ["NSApplicationProcessSerialNumberHigh": high, "NSApplicationProcessSerialNumberLow": low]
        expectNoDifference(ProcessSerial.fromLaunchNotification(fields.compactMapValues(\.self))?.number, serial)
    }
}
