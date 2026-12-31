internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Presence: Equatable, Sendable {
    case matched(HIDDiscovery.Attachment.ID)
    case removed(HIDDiscovery.Attachment.ID)

    init(_ change: HIDDiscovery.Change) {
        self =
            switch change {
            case .matched(let attachment): .matched(attachment.id)
            case .removed(let attachment): .removed(attachment.id)
            }
    }
}

private struct MonitorFailure: Error, Equatable {}

private func history(of devices: HIDDiscovery) async -> (changes: [Presence], failure: (any Error)?) {
    var (reader, changes) = (devices.map(Presence.init).makeAsyncIterator(), [Presence]())
    do {
        while let change = try await reader.next() { changes.append(change) }
        return (changes, nil)
    } catch { return (changes, error) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DiscoveryTests {

    // --- [PRESENCE]

    @Test func aFailedOpenLeavesOnePresenceUntilRemovalAndRematch() async throws {
        let devices = DeviceFixture().discovery()
        let original = try devices.attach { _ throws(DeviceError) in throw .openFailed }
        devices.watch.match(original.reference, deviceID: 41) { _ in .supplied() }
        #expect(devices.revision == 1)
        await #expect(throws: DeviceError.openFailed) { try await devices.open(original) { connection in connection.id } }
        #expect(devices.revision == 1)
        devices.watch.remove(deviceID: 41)
        devices.watch.remove(deviceID: 41)
        #expect(devices.revision == 2)
        let replacement = try devices.attach()
        #expect(devices.revision == 3)
        await #expect(throws: DeviceError.closed) { try await devices.open(original) { connection in connection.id } }
        #expect(try await devices.open(replacement) { connection in connection.attachment.id } == replacement.id)
        devices.watch.finish()
        #expect(devices.revision == nil)
        #expect(original.id != replacement.id)
        #expect(await history(of: devices).changes == [.matched(original.id), .removed(original.id), .matched(replacement.id)])
    }

    @Test func theSameIdentityAndRevisionOnAnotherWatchConferNoOpeningRights() async throws {
        let fixture = DeviceFixture()
        let (first, second) = (fixture.discovery(), fixture.discovery())
        let (foreign, own) = (try first.attach(), try second.attach())
        #expect(first.revision == second.revision)
        await #expect(throws: DeviceError.closed) { try await second.open(foreign) { connection in connection.id } }
        #expect(try await second.open(own) { connection in connection.attachment.id } == own.id)
    }

    @Test(arguments: [true, false]) func managerAndClientLossRetireOnlyTheOriginalPresence(clientFirst: Bool) async throws {
        let devices = DeviceFixture().discovery()
        let original = try devices.attach()
        let opened = Mutex<HIDConnection?>(nil)
        await #expect(throws: DeviceError.closed) {
            try await devices.open(original) { connection in
                opened.withLock { held in held = connection }
                let losses: [@Sendable () -> Void] = [connection.removed, { devices.watch.remove(deviceID: 41) }]
                (clientFirst ? losses : losses.reversed()).forEach { lose in lose() }
            }
        }
        let replacement = try devices.attach()
        opened.withLock(\.self)?.removed()
        #expect(devices.revision == 3)
        #expect(try await devices.open(replacement) { connection in connection.attachment.id } == replacement.id)
        devices.watch.finish()
        #expect(await history(of: devices).changes == [.matched(original.id), .removed(original.id), .matched(replacement.id)])
    }

    @Test func anotherMatchBeforeTheManagerConfirmsAClientLossEndsTheWatch() async throws {
        let devices = DeviceFixture().discovery()
        let original = try devices.attach()
        await #expect(throws: DeviceError.closed) {
            try await devices.open(original) { connection in
                connection.removed()
                devices.watch.match(original.reference, deviceID: 41) { _ in .supplied() }
            }
        }
        #expect(devices.revision == nil)
        let (changes, failure) = await history(of: devices)
        expectNoDifference(changes, [.matched(original.id), .removed(original.id)])
        #expect(failure as? DeviceError == .inputLost)
    }

    @Test func callbackObjectsSharingAServiceStayDistinctAndUnopenableUntilOneLeaves() async throws {
        let devices = DeviceFixture().discovery()
        let departing = try devices.attach(object: 101) { _ throws(DeviceError) in throw .openFailed }
        let remaining = try devices.attach(object: 102)
        await #expect(throws: DeviceError.busy) { try await devices.open(remaining) { connection in connection.id } }
        devices.watch.remove(deviceID: 41, object: 101)
        #expect(devices.revision == 3)
        #expect(try await devices.open(remaining) { connection in connection.attachment.id } == remaining.id)
        devices.watch.finish()
        #expect(await history(of: devices).changes == [.matched(departing.id), .matched(remaining.id), .removed(departing.id)])
    }

    // --- [ENDING]

    @Test func aMonitorFailureFollowsPublishedChangesWithoutOpeningAClient() async throws {
        let devices = DeviceFixture().discovery()
        let unopened: @Sendable (HIDConnection) -> HIDConnection.Client = { _ in
            Issue.record("Observing a watch opened a client")
            return .supplied()
        }
        let first = try devices.attach(open: unopened)
        devices.watch.remove(deviceID: 41)
        let second = try devices.attach(open: unopened)
        devices.watch.finish(MonitorFailure())
        #expect(devices.revision == nil)
        let (changes, failure) = await history(of: devices)
        expectNoDifference(changes, [.matched(first.id), .removed(first.id), .matched(second.id)])
        #expect(failure as? MonitorFailure == MonitorFailure())
    }

    @Test func cancellationDiscardsUnreadChangesAndKeepsAnEarlierFailure() async throws {
        let (cancelled, failed) = (DeviceFixture().discovery(), DeviceFixture().discovery())
        try [cancelled, failed].forEach { devices in try devices.attach() }
        failed.watch.finish(MonitorFailure())
        [cancelled, failed].forEach { devices in devices.cancel() }
        let (ended, lost) = (await history(of: cancelled), await history(of: failed))
        expectNoDifference(ended.changes + lost.changes, [])
        #expect(ended.failure == nil)
        #expect(lost.failure as? MonitorFailure == MonitorFailure())
    }

    @Test func anUnreadWatchAndAnEarlyExitEachReleaseTheRegistrationOnce() async throws {
        let fixture = DeviceFixture()
        let stops = Atomic(0)
        var unread: HIDDiscovery? = fixture.discovery { stops.add(1, ordering: .relaxed) }
        let producer = try #require(unread?.watch)
        let saved = try #require(try unread?.attach())
        unread = nil
        #expect(stops.load(ordering: .relaxed) == 1)
        #expect(throws: DeviceError.closed) { try producer.presence(of: saved) }
        producer.finish()
        let devices = fixture.discovery { stops.add(1, ordering: .relaxed) }
        let attachment = try devices.attach()
        #expect(try await devices.map(Presence.init).first { _ in true } == .matched(attachment.id))
        #expect(devices.revision == nil)
        devices.cancel()
        #expect(stops.load(ordering: .relaxed) == 2)
    }

    @Test func aReaderOwnsTheWatchUntilItDrainsTheLastChange() async throws {
        let stops = Atomic(0)
        var devices: HIDDiscovery? = DeviceFixture().discovery { stops.add(1, ordering: .relaxed) }
        let producer = try #require(devices?.watch)
        let original = try #require(try devices?.attach())
        var reader = try #require(devices?.makeAsyncIterator())
        var rival = try #require(devices?.makeAsyncIterator())
        devices = nil
        do {
            _ = try await rival.next()
            Issue.record("A second iterator acquired the same watch")
        } catch { expectNoDifference(error as? DeviceError, .busy) }
        let refused = try await rival.next()
        #expect(refused == nil)
        let first = try await reader.next().map(Presence.init)
        expectNoDifference(first, .matched(original.id))
        producer.remove(deviceID: 41)
        #expect(stops.load(ordering: .relaxed) == 0)
        producer.finish()
        let last = try await reader.next().map(Presence.init)
        expectNoDifference(last, .removed(original.id))
        let ended = try await reader.next()
        #expect(ended == nil)
        #expect(stops.load(ordering: .relaxed) == 1)
    }

    @Test func cancellingASuspendedPullThrowsAndReleasesTheRegistration() async {
        let stops = Atomic(0)
        let executor = ManualExecutor()
        let devices = DeviceFixture().discovery { stops.add(1, ordering: .relaxed) }
        let pull = Task(executorPreference: executor) { try await devices.map(Presence.init).first { _ in true } }
        executor.runUntilIdle()
        pull.cancel()
        executor.release()
        await #expect(throws: CancellationError.self) { try await pull.value }
        #expect(devices.revision == nil)
        #expect(stops.load(ordering: .relaxed) == 1)
    }
}
