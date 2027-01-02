internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Step: Equatable, Sendable {
    case opened
    case ran(prepared: Int?)
    case farewell(isLive: Bool)
    case closed
    case failed(DeviceError)
}

private let schedule = DeviceRefreshPolicy(delay: .milliseconds(250), retries: [.seconds(1), .seconds(2)])

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SessionTests: Sendable {
    private let fixture = DeviceFixture(elapsing: [.milliseconds(250), .seconds(1), .seconds(2)])
    private let steps = Recorded<Step>()
    private let failed = Deferred<Void, Never>()

    private func discovery(services: @escaping @Sendable (HIDDiscovery.Attachment) throws(DeviceError) -> Set<UInt64> = { _ in [7] }) -> HIDDiscovery {
        HIDDiscovery(registry: fixture.registry, clock: fixture.clock, services: services)
    }

    private func client(_ failure: DeviceError? = nil, closing: Hold? = nil) throws(DeviceError) -> HIDConnection.Client {
        steps.append(.opened)
        try failure?.raise()
        return .supplied(close: { () async throws(DeviceError) in
            steps.append(.closed)
            try await closing?.wait()
        })
    }

    private func run(
        _ devices: HIDDiscovery, observing selection: HIDConnection.Selection? = nil, options: HIDDiscovery.SessionOptions = .init(refresh: schedule),
        _ body: @escaping @Sendable (HIDDiscovery.Session<Int>) async throws(DeviceError) -> Void = { _ in }
    ) async throws(DeviceError) {
        try await devices.withConnections(
            access: { _ in selection.map { selection in .observing { _, _ in (selection, 5) } } }, options: options,
            onFailure: { _, error in
                steps.append(.failed(error))
                failed.resolve()
            }, beforeClosing: { session in steps.append(.farewell(isLive: DeviceError.failure(of: session.connection.confirm) == nil)) },
            { session async throws(DeviceError) in
                steps.append(.ran(prepared: session.prepared))
                try await body(session)
            })
    }

    private func wait(signalling entered: Deferred<Void, Never>) async throws(DeviceError) {
        entered.resolve()
        try await DeviceError.catching { try await Task.waitForCancellation() }
    }

    // --- [LIFETIME]

    @Test func leavingBidsFarewellOnALiveConnectionAndReturnsAfterItsClose() async throws {
        let (entered, closing) = (Deferred<Void, Never>(), Hold())
        defer { closing.release.resolve() }
        let devices = discovery()
        try devices.attach { _ throws(DeviceError) in try client(closing: closing) }
        let running = Task { try await run(devices) { _ async throws(DeviceError) in try await wait(signalling: entered) } }
        try await entered.value()
        running.cancel()
        try await closing.entered.value()
        expectNoDifference(steps.elements, [.opened, .ran(prepared: nil), .farewell(isLive: true), .closed])
        #expect(!fixture.registry.state.withLock(\.openings).isEmpty)
        closing.release.resolve()
        await #expect(throws: DeviceError.cancelled) { try await running.value }
        #expect(fixture.registry.state.withLock(\.openings).isEmpty)
    }

    @Test func aRemovedDeviceEndsItsBodyWithoutAFarewellOrAFailure() async throws {
        let entered = Deferred<Void, Never>()
        let devices = discovery()
        try devices.attach { _ throws(DeviceError) in try client() }
        let running = Task { try await run(devices) { _ async throws(DeviceError) in try await wait(signalling: entered) } }
        try await entered.value()
        devices.watch.remove(deviceID: 41)
        devices.watch.finish()
        try await running.value
        expectNoDifference(steps.elements, [.opened, .ran(prepared: nil), .closed])
    }

    @Test func aFailedWatchClosesEveryConnectionBeforeItThrows() async throws {
        let entered = Deferred<Void, Never>()
        let devices = discovery()
        try devices.attach { _ throws(DeviceError) in try client() }
        let running = Task { try await run(devices) { _ async throws(DeviceError) in try await wait(signalling: entered) } }
        try await entered.value()
        devices.watch.finish(.conflict)
        await #expect(throws: DeviceError.conflict) { try await running.value }
        expectNoDifference(steps.elements.filter { step in step == .closed }, [.closed])
    }

    // --- [OPENING]

    @Test(arguments: [0, 1, 3]) func aTransientFailureOpensAgainAlongTheSchedule(failures: Int) async throws {
        let finished = Deferred<Void, Never>()
        let attempts = Mutex(0)
        let devices = discovery()
        try devices.attach { _ throws(DeviceError) in
            let attempt = attempts.withLock { count in
                defer { count += 1 }
                return count
            }
            return try client(attempt < failures ? .openFailed : nil)
        }
        let running = Task { try await run(devices) { _ in finished.resolve() } }
        try await finished.value()
        devices.watch.finish()
        try await running.value
        expectNoDifference(Array(steps.elements.prefix(failures + 2)), Array(repeating: .opened, count: failures + 1) + [.ran(prepared: nil)])
    }

    @Test(arguments: [(DeviceError.openFailed, 4), (.unsupportedRoute, 1)]) func aFailureIsReportedOnceWhenNoAttemptIsLeft(error: DeviceError, attempts: Int) async throws {
        let devices = discovery()
        try devices.attach { _ throws(DeviceError) in try client(error) }
        let running = Task { try await run(devices) }
        try await failed.value()
        devices.watch.finish()
        try await running.value
        expectNoDifference(steps.elements, Array(repeating: .opened, count: attempts) + [.failed(error)])
    }

    @Test func anExcludedDeviceIsNeitherRetriedNorReported() async throws {
        let (devices, entered) = (discovery(), Deferred<Void, Never>())
        try devices.attach { _ throws(DeviceError) in
            defer { entered.resolve() }
            return try client(.excluded)
        }
        let running = Task { try await run(devices) }
        try await entered.value()
        devices.watch.finish()
        try await running.value
        expectNoDifference(steps.elements, [.opened])
    }

    @Test(arguments: [true, false]) func anUnsupportedSelectionFallsBackToMetadataInTheSameOpening(fallsBack: Bool) async throws {
        let (devices, finished) = (discovery(), Deferred<Void, Never>())
        try devices.attach { _ throws(DeviceError) in try client() }
        let options = HIDDiscovery.SessionOptions(refresh: schedule, fallsBackToMetadata: fallsBack)
        let running = Task { try await run(devices, observing: .init(capacity: 1), options: options) { _ in finished.resolve() } }
        try await (fallsBack ? finished : failed).value()
        devices.watch.finish()
        try await running.value
        expectNoDifference(steps.elements.filter { step in step != .farewell(isLive: false) }, [.opened] + (fallsBack ? [.ran(prepared: nil), .closed] : [.closed, .failed(.unsupportedReport)]))
    }

    // --- [PROTECTION]

    @Test func protectedDevicesStayUnopenedWhenTheCallerLeavesThemOut() async throws {
        let (devices, finished) = (discovery(), Deferred<Void, Never>())
        devices.watch.match(.reportCollection(.init(vendorID: 1, productID: 2)), deviceID: 42, isProtected: true) { _ throws(DeviceError) in try client(.conflict) }
        try devices.attach { _ throws(DeviceError) in try client() }
        let running = Task { try await run(devices, options: .init(refresh: schedule, includesProtected: false)) { _ in finished.resolve() } }
        try await finished.value()
        devices.watch.finish()
        try await running.value
        expectNoDifference(Array(steps.elements.prefix(2)), [.opened, .ran(prepared: nil)])
        #expect(!steps.elements.contains(.failed(.conflict)))
    }

    // --- [SERVICES]

    @Test func anInitialServiceFailureIsReportedBeforeTheSessionRuns() async throws {
        let devices = discovery { _ throws(DeviceError) in throw .conflict }
        try devices.attach { _ throws(DeviceError) in try client() }
        let running = Task { try await run(devices) }
        try await failed.value()
        devices.watch.finish()
        try await running.value
        expectNoDifference(steps.elements, [.opened, .closed, .failed(.conflict)])
    }

    @Test func servicesYieldEachChangedSetUntilTheScheduleEnds() async throws {
        let readings = Mutex<ArraySlice<Set<UInt64>>>([[7], [7], [7, 8], [7, 8]])
        let collected = Deferred<[Set<UInt64>], DeviceError>()
        let devices = discovery { _ in readings.withLock { sets in sets.popFirst() ?? [] } }
        try devices.attach { _ throws(DeviceError) in try client() }
        let running = Task {
            try await run(devices) { session async throws(DeviceError) in
                var sets = [session.serviceIDs]
                try await session.services.forEach { current in sets.append(current) }
                collected.resolve(sets)
            }
        }
        let observed = try await collected.value()
        expectNoDifference(observed, [[7], [7, 8]])
        devices.watch.finish()
        try await running.value
    }
}

@Suite(.timeLimit(.minutes(1))) struct DeviceWatchTests {
    private let devices = HIDDiscovery(registry: HIDDiscovery.Registry())

    @Test func aWatchIsCurrentOnceEachPublishedChangeIsApplied() async throws {
        let (watch, applying, release) = (DeviceWatch(devices), Deferred<Void, Never>(), Deferred<Void, Never>())
        #expect(watch.isCurrent)
        try devices.attach()
        #expect(!watch.isCurrent)
        let evidence = watch.evidence()
        let following = Task {
            try await watch.follow(
                clock: HeldClock(), policy: { schedule },
                applying: { _ in
                    applying.resolve()
                    _ = await release.outcome()
                }, refreshing: { true })
        }
        try await applying.value()
        #expect(!watch.isCurrent)
        release.resolve()
        await watch.caughtUp()
        #expect(watch.isCurrent)
        #expect(!evidence())
        devices.watch.finish()
        try await following.value
        #expect(!watch.isCurrent)
    }

    @Test func aRefreshRepeatsAlongItsPolicyUntilItHolds() async throws {
        let (watch, attempts, settled) = (DeviceWatch(devices), Recorded<Int>(), Deferred<Void, Never>())
        try devices.attach()
        let following = Task {
            try await watch.follow(
                clock: HeldClock(), policy: { schedule }, applying: { _ in },
                refreshing: {
                    attempts.append(attempts.elements.count)
                    let isHeld = attempts.elements.count == 2
                    _ = isHeld ? settled.resolve() : false
                    return isHeld
                })
        }
        try await settled.value()
        devices.watch.finish()
        try await following.value
        expectNoDifference(attempts.elements, [0, 1])
    }

    @Test func aFailedWatchThrowsItsFailureAndFreesItsWaiters() async throws {
        let watch = DeviceWatch(devices)
        try devices.attach()
        devices.watch.finish(.conflict)
        await #expect(throws: DeviceError.conflict) { try await watch.follow(clock: HeldClock.stopped, policy: { schedule }, applying: { _ in }, refreshing: { true }) }
        await watch.caughtUp()
    }
}
