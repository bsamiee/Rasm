internal import AsyncAlgorithms
internal import CustomDump
internal import Files
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private final class HeldList: Sendable {
    private let state: Mutex<[ProcessSerial]>
    private let permanent: Set<ProcessSerial>
    let removals = AsyncStream<(number: UInt64, remaining: Int)>.makeStream()

    init(_ serials: [UInt64] = [], permanent: Set<UInt64> = []) {
        state = Mutex(serials.map(ProcessSerial.init(number:)))
        self.permanent = Set(permanent.map(ProcessSerial.init(number:)))
    }

    var listed: Set<UInt64> { Set(state.withLock(\.self).map(\.number)) }

    var list: PermittedFrontList {
        PermittedFrontList(
            front: { ProcessSerial(number: 17) }, keyFocus: { ProcessSerial(number: 23) }, application: { _ in nil }, listed: { [self] in state.withLock(\.self) },
            add: { [self] serial in state.withLock { $0.append(serial) } },
            remove: { [self] serial in
                let remaining = state.withLock { held in
                    held.removeAll { listed in listed == serial && !permanent.contains(serial) }
                    return held.count
                }
                removals.continuation.yield((serial.number, remaining))
            }, running: { [] }, observe: { launches in { launches.finish() } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ForegroundPermitTests {
    private let path: FilePath
    private let limit = Duration.seconds(30)

    init() throws { path = try TemporaryFolder.current.path.appending("lock") }

    private func permit(_ held: HeldList, _ clock: HeldClock = .stopped) -> ForegroundPermit { ForegroundPermit(lockedAt: path, limit: limit, clock: clock, list: held.list) }

    // --- [RECOVERY]

    @Test(arguments: [false, true]) func onlyTheListOfAHolderThatIsGoneIsEmptied(isHeld: Bool) throws {
        let held = HeldList([1, 2])
        let other = OwnedFileDescriptor(try FileDescriptor.open(path, .readWrite, options: .create, permissions: .ownerReadWrite))
        #expect(try !isHeld || other.descriptor.tryLock(.exclusive))
        try permit(held).recover()
        expectNoDifference(held.listed, isHeld ? [1, 2] : [])
        try other.close()
    }

    @Test func aListItCannotEmptyIsNotHeld() async {
        await #expect(throws: AutomationError.frontListHeld(entries: 1)) { try await permit(HeldList([1, 2], permanent: [2])).holding(excluding: { _ in false }, {}) }
    }

    // --- [HOLDS]

    @Test func onlyWhatIsInFrontMayComeForwardUntilTheBodyEnds() async throws {
        let held = HeldList([1])
        let hold = try await permit(held).holding(excluding: { _ in false }, { held.listed })
        expectNoDifference(hold.value.get(), [17, 23])
        expectNoDifference(hold.released, nil)
        held.removals.continuation.finish()
        let removed = await Array(held.removals.stream)
        expectNoDifference(removed.map(\.number), [1, 23, 17])
        expectNoDifference(held.listed, [])
    }

    @Test func aHoldAtItsLimitLeavesTheOtherStanding() async throws {
        let held = HeldList()
        let (limits, pause) = Call<Duration, Void>.held()
        let (bodies, body) = Call<Void, Void>.held()
        let permit = permit(held, HeldClock(pause: pause))
        async let first = permit.holding(excluding: { _ in false }, { try await body(()) })
        let (firstLimit, firstBody) = try await (limits.requireFirst(), bodies.requireFirst())
        async let second = permit.holding(excluding: { _ in false }, { try await body(()) })
        let (secondLimit, secondBody) = try await (limits.requireFirst(), bodies.requireFirst())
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
        expectNoDifference([firstLimit.input, secondLimit.input], [limit, limit])
    }

    @Test func aBodyThatRunsPastItsLimitLosesTheList() async throws {
        let (held, limits) = (HeldList(), Call<Duration, Void>.held())
        let (bodies, body) = Call<Void, Void>.held()
        let permit = permit(held, HeldClock(pause: limits.dependency))
        async let hold = permit.holding(excluding: { _ in false }, { try await body(()) })
        let running = try await bodies.requireFirst()
        try await limits.calls.requireFirst().answer()
        try #require(await held.removals.stream.contains { $0.remaining == 0 })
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
