internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import IOBluetooth
internal import IOKit
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Pairing: NSObject, Sendable {}

private final class FakeBluetooth: Sendable {
    private struct State: Sendable {
        var links: [String: (device: Pairing, connected: Bool)]
        var observer: BluetoothLinks.Observer?
        var tokens = 0
    }

    let requests = Recorded<(id: String, device: ObjectIdentifier, connected: Bool, timeout: UInt16)>()
    let reservations = Recorded<[ObjectIdentifier: String]>()
    let retired: AsyncStream<Int>
    private let retirement: AsyncStream<Int>.Continuation
    private let refusesObserver: Bool
    private let state: Mutex<State>

    init(_ links: [String: Bool], refusingObservers refusesObserver: Bool = false) {
        state = Mutex(State(links: links.mapValues { connected in (Pairing(), connected) }))
        self.refusesObserver = refusesObserver
        (retired, retirement) = AsyncStream<Int>.makeStream()
    }

    var registrations: Int { state.withLock(\.tokens) }

    func restartRadio() { state.withLock(\.observer)?.invalidate() }

    func pairing(_ id: String) -> ObjectIdentifier? { state.withLock { held in held.links[id].map { link in ObjectIdentifier(link.device) } } }

    func pair(_ id: String, connected: Bool?) {
        state.withLock { held in
            held.links[id] = connected.map { connected in (Pairing(), connected) }
            return held.observer
        }?.invalidate(id)
    }

    func set(_ isConnected: Bool, _ id: String) {
        state.withLock { held in
            held.links[id]?.connected = isConnected
            return held.observer
        }?.invalidate(id)
    }

    func links(answering answer: @escaping @Sendable (String, Bool) -> IOReturn = { _, _ in kIOReturnSuccess }) -> BluetoothLinks {
        BluetoothLinks(
            BluetoothLinks.Calls(
                paired: { reserved in
                    self.reservations.append(reserved)
                    return self.state.withLock(\.links).map { id, link in (id, link.device) }
                }, read: { id in BluetoothDevice(id: id, name: "Headphones", isConnected: self.isConnected(id)) },
                connections: { observer in
                    self.state.withLock { held in held.observer = observer }
                    return self.refusesObserver ? nil : self.token()
                }, disconnection: { id, _ in self.isConnected(id) ? self.token() : nil },
                link: { id, pinned, isConnected, admit throws(HostError) in
                    try admit().map { timeout in
                        self.requests.append((id, pinned, isConnected, timeout))
                        return answer(id, isConnected)
                    }
                }))
    }

    private func isConnected(_ id: String) -> Bool { state.withLock { held in held.links[id]?.connected == true } }

    private func token() -> BluetoothLinks.Subscription {
        state.withLock { held in held.tokens += 1 }
        return BluetoothLinks.Subscription {
            self.retirement.yield(
                self.state.withLock { held in
                    held.tokens -= 1
                    return held.tokens
                })
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct BluetoothDeviceTests {
    @Test func classNumbersAreScopedToTheirMajorClassAndServiceFlags() {
        let gamepad = BluetoothDevice.Classification(classOfDevice: 0x20_05_C8)
        #expect(gamepad.matches(major: kBluetoothDeviceClassMajorPeripheral, minor: kBluetoothDeviceClassMinorPeripheral2Gamepad, services: .audio))
        #expect(!gamepad.matches(major: kBluetoothDeviceClassMajorComputer, minor: kBluetoothDeviceClassMinorComputerServer))
        #expect(!gamepad.matches(major: kBluetoothDeviceClassMajorPeripheral, services: [.audio, .telephony]))
        expectNoDifference(gamepad.peripheral, [.keyboard, .pointing])
        expectNoDifference(gamepad.kind, .controller)
        let speaker = BluetoothDevice.Classification(classOfDevice: 0x04_14)
        expectNoDifference(speaker.kind, .speaker)
        #expect(BluetoothDevice.Classification(classOfDevice: 0x04_15).major == nil)
    }

    @Test func assignedNumbersOutsideTheKnownListStayQueryable() {
        let future = BluetoothDevice.Classification(classOfDevice: 0x1E_FC)
        #expect(future.matches(major: 30, minor: 63))
        #expect(future.kind == nil)
        #expect(!BluetoothDevice.Classification().matches(major: 0))
    }

    private let clock = HeldClock.stopped
    private var deadline: HeldClock.Instant { clock.now.advanced(by: .seconds(1)) }

    // --- [READINGS]

    @Test func tellsDevicesOfOneNameApartByAddress() async throws {
        let devices = try await FakeBluetooth(["b": true, "a": false]).links().inventory()
        expectNoDifference(devices.map(\.id), ["a", "b"])
        expectNoDifference(devices.map(\.isConnected), [false, true])
        expectNoDifference(Set(devices.map(\.name)), ["Headphones"])
    }

    @Test func followsEachLinkAndRetiresEveryTokenWithTheLastReader() async throws {
        let bluetooth = FakeBluetooth(["a": false, "b": true])
        do {
            let links = bluetooth.links()
            var (first, second) = (links.linkChanges().makeAsyncIterator(), links.linkChanges().makeAsyncIterator())
            func linked() async throws -> [[Bool]?] { [try await first.next(isolation: #isolation)?.get().map(\.isConnected), try await second.next(isolation: #isolation)?.get().map(\.isConnected)] }
            let opening = try await linked()
            bluetooth.set(true, "a")
            let changed = try await linked()
            expectNoDifference([opening, changed], [[[false, true], [false, true]], [[true, true], [true, true]]])
        }
        #expect(await bluetooth.retired.contains(0))
    }

    @Test func aReplacedPairingIsReadByEveryReaderAndRetiresItsRegistration() async throws {
        let bluetooth = FakeBluetooth(["a": true])
        let links = bluetooth.links()
        var (first, second) = (links.linkChanges().makeAsyncIterator(), links.linkChanges().makeAsyncIterator())
        _ = (try await first.requireNext(), try await second.requireNext())
        bluetooth.pair("a", connected: false)
        let replaced = [try await first.requireNext().get(), try await second.requireNext().get()]
        expectNoDifference(replaced.map { devices in devices.map(\.isConnected) }, [[false], [false]])
        #expect(await bluetooth.retired.contains(1))
    }

    @Test func aRadioRestartRegistersEveryOpenLinkAgain() async throws {
        let bluetooth = FakeBluetooth(["a": true, "b": false])
        var changes = bluetooth.links().linkChanges().makeAsyncIterator()
        _ = try await changes.requireNext()
        bluetooth.restartRadio()
        bluetooth.set(true, "b")
        let reopened = try await changes.requireNext().get()
        expectNoDifference(reopened.map(\.isConnected), [true, true])
        #expect(await bluetooth.retired.contains(1))
        expectNoDifference(bluetooth.registrations, 3)
    }

    @Test func aLateCallbackOfARetiredRegistrationWithdrawsNoRequest() throws {
        let observer = BluetoothLinks.Observer()
        let retired = Pairing()
        observer.prepare("a", wakes: Broadcast())
        observer.invalidate("a", from: ObjectIdentifier(retired))
        let admitted = try observer.admit("a", remaining: .seconds(1))
        observer.prepare("a", wakes: Broadcast())
        observer.invalidate("a")
        let refused = try observer.admit("a", remaining: .seconds(1))
        expectNoDifference([admitted, refused], [true, false])
        expectNoDifference(observer.takeInvalidations(), ["a"])
        extendLifetime(retired)
    }

    @Test func aRefusedRegistrationIsAFailureOfTheReading() async {
        var changes = FakeBluetooth(["a": true], refusingObservers: true).links().linkChanges().makeAsyncIterator()
        let refused = await changes.next(isolation: #isolation)
        expectNoDifference(refused, .failure(.absent(.bluetooth)))
    }

    @Test func aFailedSecondDisconnectRegistrationReleasesTheFirst() async {
        let (releases, released) = AsyncStream<String>.makeStream()
        var tokens = releases.makeAsyncIterator()
        let (first, second) = (Pairing(), Pairing())
        do {
            let links = BluetoothLinks(
                BluetoothLinks.Calls(
                    paired: { _ in [("a", first), ("b", second)] }, read: { id in BluetoothDevice(id: id, name: "Headphones", isConnected: true) },
                    connections: { _ in BluetoothLinks.Subscription { released.yield("connections") } },
                    disconnection: { id, _ in id == "a" ? BluetoothLinks.Subscription { released.yield(id) } : nil }, link: { _, _, _, _ in kIOReturnUnsupported }))
            var changes = links.linkChanges().makeAsyncIterator()
            let failure = await changes.next(isolation: #isolation)
            expectNoDifference(failure, .failure(.absent(.bluetoothDevice("b"))))
            #expect(await tokens.next() == "a")
            extendLifetime(links)
        }
        #expect(await tokens.next() == "connections")
    }

    @Test(arguments: [[""], ["a", "a"]]) func invalidPairedAddressesNeverReachTheDevice(addresses: [String]) async {
        let reads = Recorded<String>()
        let links = BluetoothLinks(
            BluetoothLinks.Calls(
                paired: { _ in addresses.map { id in (id, Pairing()) } },
                read: { id in
                    reads.append(id)
                    return BluetoothDevice(id: id, name: nil, isConnected: false)
                }, connections: { _ in nil }, disconnection: { _, _ in nil }, link: { _, _, _, _ in kIOReturnUnsupported }))
        await #expect(throws: HostError.unsupported(.bluetooth)) { try await links.inventory(observing: true) }
        #expect(reads.elements.isEmpty)
    }

    // --- [REQUESTS]

    @Test func asksNothingOfALinkAlreadyAsWantedOrWithoutTimeForIt() async throws {
        let bluetooth = FakeBluetooth(["a": true])
        let links = bluetooth.links()
        let device = try await links.setConnected(true, "a", until: deadline, clock: clock)
        expectNoDifference(device.isConnected, true)
        await #expect(throws: HostError.timedOut(.bluetoothDevice("a"))) { try await links.setConnected(false, "a", until: clock.now, clock: clock) }
        await #expect(throws: HostError.absent(.bluetoothDevice("z"))) { try await links.setConnected(true, "z", until: deadline, clock: clock) }
        #expect(bluetooth.requests.elements.isEmpty)
    }

    @Test(arguments: [true, false]) func asksNothingOnceTheLinkOpensOrItsCallerLeaves(opens: Bool) async {
        let pairing = Pairing()
        let leave: (@Sendable () -> Void)? = opens ? nil : Task.cancelCurrent
        let replies = Mutex<ArraySlice<(connected: Bool, action: (@Sendable () -> Void)?)>>([(false, nil), (opens, leave)])
        let links = BluetoothLinks(
            BluetoothLinks.Calls(
                paired: { _ in [("a", pairing)] },
                read: { id in
                    let reply = replies.withLock { $0.popFirst() }
                    reply?.action?()
                    return BluetoothDevice(id: id, name: nil, isConnected: reply?.connected ?? opens)
                }, connections: { _ in BluetoothLinks.Subscription {} }, disconnection: { _, _ in BluetoothLinks.Subscription {} },
                link: { _, _, _, _ in
                    Issue.record("Asked for a link nobody waits for")
                    return kIOReturnSuccess
                }))
        let settled = await Result { () async throws(HostError) in try await links.setConnected(true, "a", until: deadline, clock: clock).isConnected }
        expectNoDifference(settled, opens ? .success(true) : .failure(.cancelled))
    }

    @Test func anAddressReassignedBeforeAdmissionCannotReceiveTheEarlierRequest() async throws {
        let (original, replacement) = (Pairing(), Pairing())
        let opening = Atomic(true)
        let attempts = Recorded<ObjectIdentifier>()
        let links = BluetoothLinks(
            BluetoothLinks.Calls(
                paired: { _ in [("a", opening.exchange(false, ordering: .relaxed) ? original : replacement)] }, read: { id in BluetoothDevice(id: id, name: nil, isConnected: false) },
                connections: { _ in BluetoothLinks.Subscription {} }, disconnection: { _, _ in nil },
                link: { _, pinned, _, _ in
                    attempts.append(pinned)
                    return kIOReturnUnsupported
                }))
        await #expect(throws: HostError.absent(.bluetoothDevice("a"))) { try await links.setConnected(true, "a", until: deadline, clock: clock) }
        #expect(attempts.elements.isEmpty)
        let devices = try await links.inventory()
        expectNoDifference(devices, [BluetoothDevice(id: "a", name: nil, isConnected: false)])
    }

    @Test func anInvalidationBeforeAdmissionRequiresAFreshReadingInsteadOfAWrite() async throws {
        let device = Pairing()
        let observer = BluetoothLinks.Observer()
        let opened = Atomic(false)
        let attempts = Recorded<ObjectIdentifier>()
        let calls = BluetoothLinks.Calls(
            paired: { _ in [("a", device)] }, read: { id in BluetoothDevice(id: id, name: nil, isConnected: opened.load(ordering: .acquiring)) }, connections: { _ in BluetoothLinks.Subscription {} },
            disconnection: { _, _ in BluetoothLinks.Subscription {} },
            link: { id, pinned, _, admit throws(HostError) in
                attempts.append(pinned)
                opened.store(true, ordering: .releasing)
                observer.invalidate(id)
                return try admit().map { _ in kIOReturnUnsupported }
            })
        let links = BluetoothLinks(calls, observer: observer)
        let result = try await links.setConnected(true, "a", until: deadline, clock: clock)
        #expect(result.isConnected)
        expectNoDifference(attempts.elements, [ObjectIdentifier(device)])
    }

    @Test(arguments: [nil, true] as [Bool?]) func successCannotBeConfirmedByANamesakeOrAReplacement(replacement: Bool?) async throws {
        let bluetooth = FakeBluetooth(["a": false, "b": true])
        let original = try #require(bluetooth.pairing("a"))
        let links = bluetooth.links { id, _ in
            bluetooth.pair(id, connected: replacement)
            return kIOReturnSuccess
        }
        let expected = HostError.bluetoothLink(address: "a", requested: true, status: MachStatus(kIOReturnSuccess), readBack: .failure(.absent(.bluetoothDevice("a"))))
        await #expect(throws: expected) { try await links.setConnected(true, "a", until: deadline, clock: clock) }
        expectNoDifference(bluetooth.requests.elements.map(\.device), [original])
        let ids = try await links.inventory().map(\.id)
        expectNoDifference(ids, replacement == nil ? ["b"] : ["a", "b"])
        expectNoDifference(bluetooth.reservations.elements.last, [:])
    }

    @Test func anOutstandingCloseReservesOnlyItsPairingAndReleasesItAfterTheCall() async throws {
        let bluetooth = FakeBluetooth(["a": true, "b": false])
        let original = try #require(bluetooth.pairing("a"))
        let submitted = Deferred<Void, Never>()
        let release = Deferred<Void, Never>()
        let holds = ["a": release]
        let links = bluetooth.links { id, connected in
            submitted.resolve()
            _ = holds[id]?.wait()
            bluetooth.set(connected, id)
            return kIOReturnSuccess
        }
        async let closing = links.setConnected(false, "a", until: deadline, clock: clock)
        defer { release.resolve() }
        try await submitted.value()
        let sibling = try await links.setConnected(true, "b", until: deadline, clock: clock)
        expectNoDifference(sibling, BluetoothDevice(id: "b", name: "Headphones", isConnected: true))
        expectNoDifference(bluetooth.reservations.elements.last, [original: "a"])
        release.resolve()
        let closed = try await closing
        #expect(!closed.isConnected)
        expectNoDifference(bluetooth.requests.elements.map(\.id), ["a", "b"])
        expectNoDifference(bluetooth.requests.elements.map(\.connected), [false, true])
        expectNoDifference(bluetooth.reservations.elements.last, [:])
    }

    @Test func confirmsALinkThatOpensAfterItsRequestReturned() async throws {
        let bluetooth = FakeBluetooth(["a": false, "b": false])
        let submitted = Deferred<Void, Never>()
        let links = bluetooth.links { _, _ in
            submitted.resolve()
            return kIOReturnSuccess
        }
        let pairing = try #require(bluetooth.pairing("a"))
        async let connected = links.setConnected(true, "a", until: clock.now.advanced(by: .milliseconds(1_250)), clock: clock)
        try await submitted.value()
        bluetooth.set(true, "b")
        bluetooth.set(true, "a")
        let device = try await connected
        expectNoDifference(device, BluetoothDevice(id: "a", name: "Headphones", isConnected: true))
        let requests = bluetooth.requests.elements
        try #require(requests.count == 1)
        #expect(requests[0].id == "a")
        #expect(requests[0].device == pairing)
        #expect(requests[0].connected)
        #expect(requests[0].timeout == 2_000)
    }

    @Test func aRefusalKeepsItsStatusThoughTheLinkOpened() async throws {
        let bluetooth = FakeBluetooth(["a": false])
        let links = bluetooth.links { id, _ in
            bluetooth.set(true, id)
            return kIOReturnBusy
        }
        let failure = await #expect(throws: HostError.self) { try await links.setConnected(true, "a", until: deadline, clock: clock) }
        let refused = try #require(failure?[case: \.bluetoothLink])
        expectNoDifference(refused.status, MachStatus(kIOReturnBusy))
        expectNoDifference(refused.readBack[case: \.success]?.isConnected, true)
    }

    @Test func aLinkThatNeverClosesTimesOutBesideItsStatus() async throws {
        let submitted = Deferred<Void, Never>()
        let links = FakeBluetooth(["a": true]).links { _, _ in
            submitted.resolve()
            return kIOReturnSuccess
        }
        let expiring = HeldClock { _ in _ = await submitted.outcome() }
        let failure = await #expect(throws: HostError.self) { try await links.setConnected(false, "a", until: expiring.now.advanced(by: .seconds(1)), clock: expiring) }
        expectNoDifference(failure?.errors.last, .timedOut(.bluetoothDevice("a")))
        let unconfirmed = try #require(failure?.errors.first?[case: \.bluetoothLink])
        expectNoDifference(unconfirmed.status, MachStatus(kIOReturnSuccess))
        expectNoDifference(unconfirmed.readBack[case: \.success]?.isConnected, true)
    }

    @Test(
        arguments: [
            (Duration.seconds(-1), 0), (.zero, 0), (.nanoseconds(1), 1), (.microseconds(625), 1), (.microseconds(625) + .nanoseconds(1), 2), (.milliseconds(1_250), 2_000), (.seconds(60), 65_535)
        ] as [(Duration, UInt16)]) func pagesForTheWholeOfTheTimeLeft(remaining: Duration, slots: UInt16)
    { expectNoDifference(BluetoothLinks.pageTimeout(for: remaining), slots) }
}
