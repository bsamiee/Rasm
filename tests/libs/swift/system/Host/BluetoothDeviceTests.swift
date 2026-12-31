internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import IOKit
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class FakeBluetooth: Sendable {
    private struct State: Sendable {
        var links: [String: Bool]
        var observer: BluetoothLinks.Observer?
        var tokens = 0
    }

    let requests = Recorded<String>()
    let retired: AsyncStream<Int>
    private let retirement: AsyncStream<Int>.Continuation
    private let refusesObserver: Bool
    private let state: Mutex<State>

    init(_ links: [String: Bool], refusingObservers refusesObserver: Bool = false) {
        state = Mutex(State(links: links))
        self.refusesObserver = refusesObserver
        (retired, retirement) = AsyncStream<Int>.makeStream()
    }

    func set(_ isConnected: Bool, _ id: String) {
        state.withLock { held in
            held.links[id] = isConnected
            return held.observer
        }?.changes.yield(())
    }

    func links(answering answer: @escaping @Sendable (String, Bool) -> IOReturn = { _, _ in kIOReturnSuccess }) -> BluetoothLinks {
        BluetoothLinks(
            BluetoothLinks.Calls(
                paired: { self.state.withLock { held in Array(held.links.keys) } }, read: { id in BluetoothDevice(id: id, name: "Headphones", isConnected: self.isConnected(id)) },
                connections: { observer in
                    self.state.withLock { held in held.observer = observer }
                    return self.refusesObserver ? nil : self.token()
                }, disconnection: { id, _ in self.isConnected(id) ? self.token() : nil },
                link: { id, isConnected, _ in
                    self.requests.append("\(isConnected ? "open" : "close") \(id)")
                    return answer(id, isConnected)
                }))
    }

    private func isConnected(_ id: String) -> Bool { state.withLock { held in held.links[id] == true } }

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
    private let clock = HeldClock.stopped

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

    @Test func aRefusedRegistrationIsAFailureOfTheReading() async {
        var changes = FakeBluetooth(["a": true], refusingObservers: true).links().linkChanges().makeAsyncIterator()
        let refused = await changes.next(isolation: #isolation)
        expectNoDifference(refused, .failure(.absent(.bluetooth)))
    }

    // --- [REQUESTS]

    @Test func asksNothingOfALinkAlreadyAsWantedOrWithoutTimeForIt() async throws {
        let bluetooth = FakeBluetooth(["a": true])
        let links = bluetooth.links()
        let device = try await links.setConnected(true, "a", until: clock.now.advanced(by: .seconds(1)), clock: clock)
        expectNoDifference(device.isConnected, true)
        await #expect(throws: HostError.timedOut(.bluetoothDevice("a"))) { try await links.setConnected(false, "a", until: clock.now, clock: clock) }
        await #expect(throws: HostError.absent(.bluetoothDevice("z"))) { try await links.setConnected(true, "z", until: clock.now.advanced(by: .seconds(1)), clock: clock) }
        expectNoDifference(bluetooth.requests.elements, [])
    }

    @Test(arguments: [true, false]) func asksNothingOnceTheLinkOpensOrItsCallerLeaves(opens: Bool) async {
        let reads = Atomic(0)
        let leave: [Int: @Sendable () -> Void] = opens ? [:] : [2: { Task.cancelCurrent() }]
        let links = BluetoothLinks(
            BluetoothLinks.Calls(
                paired: { ["a"] },
                read: { id in
                    let turn = reads.add(1, ordering: .relaxed).newValue
                    leave[turn]?()
                    return BluetoothDevice(id: id, name: nil, isConnected: opens && turn > 1)
                }, connections: { _ in BluetoothLinks.Subscription {} }, disconnection: { _, _ in BluetoothLinks.Subscription {} },
                link: { _, _, _ in
                    Issue.record("Asked for a link nobody waits for")
                    return kIOReturnSuccess
                }))
        let settled = await Result { () async throws(HostError) in try await links.setConnected(true, "a", until: clock.now.advanced(by: .seconds(1)), clock: clock).isConnected }
        expectNoDifference(settled, opens ? .success(true) : .failure(.cancelled))
    }

    @Test func confirmsALinkThatOpensAfterItsRequestReturned() async throws {
        let bluetooth = FakeBluetooth(["a": false, "b": false])
        let submitted = Deferred<Void, Never>()
        let links = bluetooth.links { _, _ in
            submitted.resolve()
            return kIOReturnSuccess
        }
        async let connected = links.setConnected(true, "a", until: clock.now.advanced(by: .seconds(1)), clock: clock)
        _ = await submitted.outcome()
        bluetooth.set(true, "b")
        bluetooth.set(true, "a")
        let device = try await connected
        expectNoDifference(device, BluetoothDevice(id: "a", name: "Headphones", isConnected: true))
        expectNoDifference(bluetooth.requests.elements, ["open a"])
    }

    @Test func aRefusalKeepsItsStatusThoughTheLinkOpened() async throws {
        let bluetooth = FakeBluetooth(["a": false])
        let links = bluetooth.links { id, _ in
            bluetooth.set(true, id)
            return kIOReturnBusy
        }
        let failure = await #expect(throws: HostError.self) { try await links.setConnected(true, "a", until: clock.now.advanced(by: .seconds(1)), clock: clock) }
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

    @Test(arguments: [(Duration.nanoseconds(1), 1), (.microseconds(625), 1), (.microseconds(625) + .nanoseconds(1), 2), (.milliseconds(1_250), 2_000), (.seconds(60), 65_535)] as [(Duration, UInt16)])
    func pagesForTheWholeOfTheTimeLeft(remaining: Duration, slots: UInt16) { expectNoDifference(BluetoothLinks.pageTimeout(for: remaining), slots) }
}
