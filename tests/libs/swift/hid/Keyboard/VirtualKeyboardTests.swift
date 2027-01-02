internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import HIDDevices
@testable internal import Keyboard

// --- [FIXTURES] ------------------------------------------------------------------------

private let (firstID, secondID) = (HIDReportID(rawValue: 1), HIDReportID(rawValue: 2))
private let refusals: [(packets: Set<Data>, closing: DeviceError?)] = [([bytes("02 01")], nil), ([bytes("02 01"), bytes("02 00")], .coreHID(.ioError))]
private let stamp = SuspendingClock().systemEpoch

private actor Host: HIDConnection.VirtualDevice {
    enum Operation: Equatable, Sendable {
        case exclude, activate, release
        case dispatch(Data)

        static func lifetime(_ packets: String...) -> [Self] { [.exclude, .activate] + packets.map { .dispatch(bytes($0)) } + [.release] }
    }

    nonisolated let deviceID: UInt64 = 1
    nonisolated let log = Recorded<Operation>()

    private let activated: @Sendable () -> Void
    private let answer: @Sendable (Data) async throws -> Void

    private var delegate: VirtualKeyboard.Delegate?

    init(activating activated: @escaping @Sendable () -> Void = {}, answering answer: @escaping @Sendable (Data) async throws -> Void = { _ in }) {
        (self.activated, self.answer) = (activated, answer)
    }

    nonisolated func exclude() -> @Sendable () -> Void {
        log.append(.exclude)
        return { [log] in log.append(.release) }
    }

    func activate(delegate: any HIDVirtualDeviceDelegate) {
        log.append(.activate)
        self.delegate = delegate as? VirtualKeyboard.Delegate
        activated()
    }

    func dispatchInputReport(data: Data, timestamp _: SuspendingClock.Instant) async throws(any Error) {
        log.append(.dispatch(data))
        try await answer(data)
    }

    func attach(_ usages: Set<HIDUsage> = [keyA]) async throws -> (keyboard: VirtualKeyboard, delegate: VirtualKeyboard.Delegate) {
        let keyboard = try #require(try await VirtualKeyboard(vendorID: 0x1234, standardType: .ansi, usages: usages, create: { _ in self }))
        return (keyboard, try #require(delegate))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct VirtualKeyboardTests {
    @Test func aRefusedDeviceLeavesNoKeyboard() async throws {
        let keyboard = try await VirtualKeyboard(vendorID: 0x1234, standardType: .ansi, usages: [keyA], create: { _ in nil })
        #expect(keyboard == nil)
    }

    @Test func aCancelledActivationReleasesItsExclusionOnce() async throws {
        let host = Host(activating: { Task.cancelCurrent() })
        let opening = Task { try await host.attach().keyboard }
        await #expect(throws: DeviceError.cancelled) { try await opening.value }
        expectNoDifference(host.log.elements, Host.Operation.lifetime())
    }

    @Test func aDeviceIsExcludedBeforeItsActivationUntilItsNeutralEnd() async throws {
        let host = Host()
        let (keyboard, _) = try await host.attach([keyA, .consumer(.volumeIncrement), acBack])
        let results = try await keyboard.send([.pressed(acBack), .released(acBack)], at: stamp)
        #expect(results.map(\.id.rawValue) == [2, 2])
        await #expect(throws: DeviceError.unsupportedReport) { try await keyboard.send([.pressed(keyA), .pressed(keyB)], at: stamp) }
        try await keyboard.finish()
        expectNoDifference(host.log.elements, Host.Operation.lifetime("02 02", "02 00"))
    }

    @Test(arguments: refusals) func aRefusedReportEndsItsBatchAndIsNeutralizedFirst(packets: Set<Data>, closing: DeviceError?) async throws {
        let host = Host(answering: { data in try HIDDeviceError.require(!packets.contains(data), .ioError) })
        let (keyboard, delegate) = try await host.attach([keyA, keyB, acBack])
        let results = try await keyboard.send([.pressed(keyA), .pressed(acBack), .pressed(keyB)], at: stamp)
        #expect(results.map(\.id.rawValue) == [1, 2])
        #expect(results.map(\.result.failure) == [nil, .coreHID(.ioError)])
        await #expect(throws: HIDDeviceError.notReady) { try await delegate.get(.input, id: secondID, maxSize: 2) }
        await #expect(throws: DeviceError.cancelled) { try await keyboard.send([.released(keyA)], at: stamp) }
        let ending = await Result { () async throws(DeviceError) in try await keyboard.finish() }
        #expect(ending.failure == closing)
        expectNoDifference(host.log.elements, Host.Operation.lifetime("01 01", "02 01", "02 00", "01 00"))
    }

    @Test func aHostReadsTheLastAcceptedReportWithinItsLimit() async throws {
        let (dispatches, dispatch) = Call<Data, Void>.held()
        let host = Host(answering: { data in try await (data == bytes("01 01") ? dispatch : nil)?(data) })
        let (keyboard, delegate) = try await host.attach()
        async let down = keyboard.send([.pressed(keyA)], at: stamp)
        let call = try await dispatches.requireFirst()
        #expect(try await delegate.get(.input, id: firstID, maxSize: 2) == bytes("01 00"))
        call.answer()
        _ = try await down
        #expect(try await delegate.get(.input, id: firstID, maxSize: 2) == bytes("01 01"))
        await #expect(throws: HIDDeviceError.messageTooLarge) { try await delegate.get(.input, id: firstID, maxSize: 1) }
        try await keyboard.finish()
        expectNoDifference(host.log.elements, Host.Operation.lifetime("01 01", "01 00"))
    }

    @Test func cancellationAfterTheFirstDispatchLeavesOnlyThatKeyToRelease() async throws {
        let host = Host(answering: { data in (data == bytes("01 01") ? Task.cancelCurrent : nil)?() })
        let (keyboard, _) = try await host.attach([keyA, keyB])
        let empty = try await keyboard.send([], at: stamp)
        #expect(empty.isEmpty)
        let sending = Task { try await keyboard.send([.pressed(keyA), .pressed(keyB)], at: stamp) }
        let sent = try await sending.value
        expectNoDifference(sent.map(\.id.rawValue), [1])
        expectNoDifference(sent.map(\.result.failure), [nil])
        await #expect(throws: DeviceError.cancelled) { try await keyboard.send([.pressed(keyB)], at: stamp) }
        try await keyboard.finish()
        expectNoDifference(host.log.elements, Host.Operation.lifetime("01 01", "01 00"))
    }

    @Test func everyCloserWaitsForTheDispatchUnderWayAndSharesItsNeutralFailure() async throws {
        let (dispatches, dispatch) = Call<Data, Void>.held()
        let host = Host(answering: dispatch)
        let (keyboard, _) = try await host.attach([keyA, keyB])
        var calls = dispatches.makeAsyncIterator()
        let head = Task { try await keyboard.send([.pressed(keyA), .pressed(keyB)], at: stamp) }
        let down = try await calls.requireNext()
        let (first, second) = (Task.immediate { try await keyboard.finish() }, Task.immediate { try await keyboard.finish() })
        first.cancel()
        let queued = Task { try await keyboard.send([.pressed(keyB)], at: stamp) }
        down.answer()
        #expect(try await head.value.map(\.id.rawValue) == [1])
        await #expect(throws: DeviceError.cancelled) { try await queued.value }
        let neutral = try await calls.requireNext()
        expectNoDifference(host.log.elements, [.exclude, .activate, .dispatch(bytes("01 01")), .dispatch(bytes("01 00"))])
        neutral.refuse(HIDDeviceError.ioError)
        await #expect(throws: DeviceError.coreHID(.ioError)) { try await first.value }
        await #expect(throws: DeviceError.coreHID(.ioError)) { try await second.value }
        expectNoDifference(host.log.elements, Host.Operation.lifetime("01 01", "01 00"))
    }

    @Test func theHostsCapsLockReachesEachSubscriberUntilTheEnd() async throws {
        let (keyboard, delegate) = try await Host().attach()
        try await delegate.set(.output, id: secondID, data: bytes("02"))
        var states = await keyboard.capsLockChanges().makeAsyncIterator()
        var slow = await keyboard.capsLockChanges().makeAsyncIterator()
        let locked = await states.next()
        try await delegate.set(.output, id: secondID, data: bytes("02 01"))
        let unlocked = await states.next()
        let latest = await slow.next()
        expectNoDifference([locked, unlocked, latest], [true, false, false])
        #expect(try await delegate.get(.output, id: secondID, maxSize: 2) == bytes("02 01"))
        await #expect(throws: HIDDeviceError.badArgument) { try await delegate.set(.output, id: secondID, data: bytes("03 02")) }
        try await keyboard.finish()
        var late = await keyboard.capsLockChanges().makeAsyncIterator()
        let endings = [await states.next(), await slow.next(), await late.next()]
        expectNoDifference(endings, [nil, nil, nil])
        await #expect(throws: HIDDeviceError.notReady) { try await delegate.set(.output, id: secondID, data: bytes("02")) }
    }
}
