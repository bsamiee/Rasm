internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Processes
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import AccessibilityControl

// --- [FIXTURES] ------------------------------------------------------------------------

private func withApplication(_ native: RecordedObserver, exit: Deferred<Void, Errno> = .init(), _ body: (Element, ProcessRequests) async throws -> Void) async throws {
    let process = ProcessInstance(pid: 601, started: 100)
    var calls = HostCalls.synthetic(process, exit: exit)
    calls.observers = native.pool
    let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
    defer { await client.finish() }
    try await body(client.application(process), client.worker(for: process))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SharedObserverTests {

    // --- [REGISTRATION]

    @Test func sessionsShareOneRegistrationUntilTheLastOneLeaves() async throws {
        let native = RecordedObserver()
        let (notices, notice) = AsyncStream<[String]>.makeStream()
        var received = notices.makeAsyncIterator()
        try await withApplication(native) { application, worker in
            func session(_ name: String) async throws -> AXObserverSession {
                let session = try await worker.observe(on: application.rawValue) { event in notice.yield([name, event.name.rawValue]) }
                let replies = await session.changeNotifications(adding: [.created])
                expectNoDifference(replies, [.created: .success(.success)])
                return session
            }
            let (first, second) = try await (session("first"), session("second"))
            first.invalidate()
            await first.retirement()
            native.deliver(.created, through: 0)
            let kept = await received.next(isolation: #isolation)
            expectNoDifference(kept, ["second", NSAccessibility.Notification.created.rawValue])
            second.invalidate()
            await second.retirement()
            _ = await native.detached.outcome()
            let third = try await session("third")
            native.deliver(.titleChanged, through: 0)
            native.deliver(.created, through: 1)
            let renewed = await received.next(isolation: #isolation)
            expectNoDifference(renewed, ["third", NSAccessibility.Notification.created.rawValue])
            expectNoDifference(native.calls, [.attach, .add(.created), .remove(.created), .detach, .attach, .add(.created)])
            withExtendedLifetime(third) {}
        }
    }

    @Test func eachNameKeepsItsAnswerAndOnlyAConfirmedOneDelivers() async throws {
        let answers: [NSAccessibility.Notification: AXError] = [.titleChanged: .notificationAlreadyRegistered, .windowMoved: .cannotComplete, .created: .notificationUnsupported]
        let native = RecordedObserver { name, _ in answers[name] ?? .success }
        let names: [NSAccessibility.Notification] = [.focusedWindowChanged, .titleChanged, .windowMoved, .created]
        let (notices, notice) = AsyncStream<NSAccessibility.Notification>.makeStream()
        try await withApplication(native) { application, worker in
            let session = try await worker.observe(on: application.rawValue) { event in notice.yield(event.name) }
            let replies = await session.changeNotifications(adding: names)
            expectNoDifference(
                replies,
                [
                    .focusedWindowChanged: .success(.success), .titleChanged: .failure(.accessibility(AccessibilityStatus(.notificationAlreadyRegistered))), .windowMoved: .success(.cannotComplete),
                    .created: .success(.notificationUnsupported)
                ])
            expectNoDifference(names.filter(session.receives), [.focusedWindowChanged])
            names.indices.reversed().forEach { index in native.deliver(names[index], through: index) }
            let notice = await notices.first { _ in true }
            expectNoDifference(notice, .focusedWindowChanged)
            session.invalidate()
            let retired = await session.retirement().map(\.name)
            expectNoDifference(retired, [.focusedWindowChanged, .windowMoved])
        }
    }

    @Test func anUnansweredRegistrationIsNeitherRepeatedNorDelivered() async throws {
        let answers = Mutex([AXError.cannotComplete, .success])
        let native = RecordedObserver { _, _ in answers.withLock { $0.removeFirst() } }
        let (notices, notice) = AsyncStream<NSAccessibility.Notification>.makeStream()
        try await withApplication(native) { application, worker in
            let first = try await worker.observe(on: application.rawValue) { event in notice.yield(event.name) }
            let second = try await worker.observe(on: application.rawValue) { event in notice.yield(event.name) }
            let replies = await [first.changeNotifications(adding: [.created]), second.changeNotifications(adding: [.created])]
            expectNoDifference(replies, Array(repeating: [.created: .success(.cannotComplete)], count: 2))
            expectNoDifference(native.calls, [.attach, .add(.created)])
            native.deliver(.titleChanged, through: 0)
            first.invalidate()
            await first.retirement()
            let renewed = await second.changeNotifications(adding: [.created])
            expectNoDifference(renewed, [.created: .success(.success)])
            native.deliver(.created, through: 1)
            let notice = await notices.first { _ in true }
            expectNoDifference(notice, .created)
        }
    }

    @Test func aStrictSubscriptionWithdrawsWhatItAcquiredBeforeARefusal() async throws {
        let native = RecordedObserver { name, _ in name == .created ? .notificationUnsupported : .success }
        try await withApplication(native) { application, _ in
            let refusal = try await #require(throws: AccessibilityError.self) {
                try await application.withNotifications([.focusedWindowChanged, .created], requiringAll: true) { _ throws(AccessibilityError) in }
            }
            expectNoDifference(refusal.cause, .accessibility(AccessibilityStatus(.notificationUnsupported)))
            _ = await native.detached.outcome()
            expectNoDifference(native.calls, [.attach, .add(.focusedWindowChanged), .add(.created), .remove(.focusedWindowChanged), .detach])
        }
    }

    // --- [DELIVERY]

    @Test(arguments: [(AXError.success, [NSAccessibility.Notification.created, .titleChanged]), (.cannotComplete, [.titleChanged])]) func aNoticeInsideItsRegistrationWaitsForTheAnswer(
        answer: AXError, expected: [NSAccessibility.Notification]
    ) async throws {
        let native = RecordedObserver { name, native in
            switch name {
            case .created:
                native.deliver(name, through: 0)
                return answer
            default: return .success
            }
        }
        let (notices, notice) = AsyncStream<NSAccessibility.Notification>.makeStream()
        try await withApplication(native) { application, worker in
            let session = try await worker.observe(on: application.rawValue) { event in notice.yield(event.name) }
            _ = await session.changeNotifications(adding: [.created, .titleChanged])
            native.deliver(.titleChanged, through: 1)
            let delivered = await Array(notices.prefix(expected.count))
            expectNoDifference(delivered, expected)
        }
    }

    @Test func aNoticeQueuedBeforeItsNameWasRenewedReachesOnlyTheSessionThatKeptIt() async throws {
        let native = RecordedObserver()
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let (renewing, renewed) = AsyncStream<String>.makeStream()
        let (keeping, kept) = AsyncStream<String>.makeStream()
        try await withApplication(native) { application, worker in
            let first = try await worker.observe(on: application.rawValue) { event in
                entered.resolve()
                _ = release.wait()
                renewed.yield(event.name.rawValue)
            }
            let second = try await worker.observe(on: application.rawValue) { event in kept.yield(event.name.rawValue) }
            _ = await [first.changeNotifications(adding: [.created]), second.changeNotifications(adding: [.created])]
            ["1", "2"].forEach { number in native.deliver(.init(rawValue: number), through: 0) }
            _ = await entered.outcome()
            let replies = await [first.changeNotifications(removing: [.created]), first.changeNotifications(adding: [.created])]
            expectNoDifference(replies, Array(repeating: [.created: .success(.success)], count: 2))
            native.deliver(.init(rawValue: "3"), through: 0)
            release.resolve()
            let (renewals, all) = await (Array(renewing.prefix(2)), Array(keeping.prefix(3)))
            expectNoDifference(renewals, ["1", "3"])
            expectNoDifference(all, ["1", "2", "3"])
            expectNoDifference(native.calls, [.attach, .add(.created)])
            withExtendedLifetime((first, second)) {}
        }
    }

    @Test func aSlowReaderLearnsHowManyNoticesItMissed() async throws {
        let native = RecordedObserver()
        let names = (0..<4).map { index in NSAccessibility.Notification(rawValue: String(index)) }
        try await withApplication(native) { application, _ in
            try await application.withNotifications(names, bufferingPolicy: .bufferingNewest(1), mapping: { error -> any Error in error }) { observation in
                var prompt = observation.makeAsyncIterator()
                var slow = observation.makeAsyncIterator()
                func publish(_ index: Int) async throws -> Int? {
                    native.deliver(names[index], through: index)
                    return try await prompt.next(isolation: #isolation)?.missed
                }
                let missed = try await [publish(0), publish(1), publish(2), publish(3)]
                expectNoDifference(missed, [0, 0, 0, 0])
                let late = try #require(await slow.next())
                let index = try #require(names.firstIndex(of: late.name))
                #expect(index >= 2)
                #expect(late.missed == index)
            }
        }
    }

    // --- [RETIREMENT]

    @Test func retirementWaitsForTheHandlerAlreadyRunning() async throws {
        let native = RecordedObserver()
        let entered = Deferred<Void, Never>()
        let release = Deferred<Void, Never>()
        let order = Recorded<String>()
        try await withApplication(native) { application, worker in
            let session = try await worker.observe(on: application.rawValue) { _ in
                entered.resolve()
                _ = release.wait()
                order.append("handled")
            }
            _ = await session.changeNotifications(adding: [.created])
            native.deliver(.created, through: 0)
            _ = await entered.outcome()
            session.invalidate()
            let retired = Task {
                await session.retirement()
                order.append("retired")
            }
            _ = await native.detached.outcome()
            expectNoDifference(order.elements, [])
            release.resolve()
            await retired.value
            expectNoDifference(order.elements, ["handled", "retired"])
        }
    }

    @Test func aSessionEndedInsideItsRegistrationDeliversNothingAndRemovesIt() async throws {
        let registering = Mutex<AXObserverSession?>(nil)
        let native = RecordedObserver { name, native in
            native.deliver(name, through: 0)
            registering.withLock(\.self)?.invalidate()
            native.deliver(name, through: 0)
            return .success
        }
        let received = Recorded<String>()
        try await withApplication(native) { application, worker in
            let session = try await worker.observe(on: application.rawValue) { event in received.append(event.name.rawValue) }
            registering.withLock { held in held = session }
            let replies = await session.changeNotifications(adding: [.created])
            expectNoDifference(replies, [.created: .failure(.unansweredMayHaveRun)])
            let retired = await session.retirement().map(\.name)
            expectNoDifference(retired, [.created])
            _ = await native.detached.outcome()
            expectNoDifference(native.calls, [.attach, .add(.created), .remove(.created), .detach])
            expectNoDifference(received.elements, [])
        }
    }

    @Test func anExitEndsTheSessionWithoutAnotherNativeRegistration() async throws {
        let native = RecordedObserver()
        let exit = Deferred<Void, Errno>()
        try await withApplication(native, exit: exit) { application, worker in
            let session = try await worker.observe(on: application.rawValue) { _ in }
            exit.resolve()
            _ = await session.ended.outcome()
            let late = await session.changeNotifications(adding: [.created])
            expectNoDifference(late, [.created: .failure(.noSuchProcess)])
            #expect(!native.calls.contains(.add(.created)))
        }
    }
}
