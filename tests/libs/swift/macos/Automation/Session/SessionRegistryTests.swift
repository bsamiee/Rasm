internal import AccessibilityControl
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import System
internal import TestSupport
internal import Testing

@testable internal import Automation
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let process = ProcessInstance(pid: 42, started: 100)

private let ages: [(serial: UInt64?, age: Result<Duration?, WindowServerError>, isPending: Result<Bool, AutomationError>, probes: Int)] = [
    (nil, .success(nil), .failure(.absent), 0), (9, .success(.zero), .success(true), 1), (9, .success(nil), .success(false), 1),
    (9, .failure(.refused), .failure(AutomationError(WindowServerError.refused)), 1)
]

private actor Session {}

private func snapshot(
    _ name: String, opened: TimeInterval = 0, at: TimeInterval, build: String = "1", language: String = "en", kind: Container.Kind = .window, page: [String]? = nil
) throws -> ApplicationSession.SessionSnapshot {
    let locator = try Locator().appending(.window, matching: .identifier(name))
    let controls = (page ?? []).enumerated().map { index, button in
        observedControl(ref: index + 1, named: button, in: locator, kind: .action, role: .button)
    }
    let container = observedContainer(ref: 0, locator: locator, kind: kind, truncated: page != nil, controls: controls)
    let observation = try InterfaceSnapshot(container, in: [0: container], build: build, opener: nil, opened: Date.testEpoch + opened, at: Date.testEpoch + at, locator: { _ in locator })
    return .init(instance: process, identifier: nil, language: language, observation: observation, user: .init(username: "alice", fullName: "Alice Doe", homedir: "/Users/alice"))
}

private func row(_ number: CGWindowID, of owner: pid_t) -> InstanceState.Window { .init(owner: owner, number: number, frame: .zero, layer: 0, onScreen: true, presented: true) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SessionRegistryTests {

    // --- [HELD_SESSIONS]

    @Test func aSessionIsAnnouncedOnceAndStopsWithItsLastOwner() async throws {
        var held: OrderedDictionary<ProcessInstance, SessionRegistry.HeldSession<Session>>? = [:]
        let borrowers = [SessionRegistry.Owner.borrower(UUID()), .borrower(UUID())]
        var announcements: [Bool] = []
        func attach(_ owner: SessionRegistry.Owner) async throws(AutomationError) -> Session {
            try await SessionRegistry.HeldSession<Session>.attach(held?[process]) { () async throws(AutomationError) in
                let entry = SessionRegistry.HeldSession(session: Session())
                held?[process] = entry
                entry.ready.resolve()
                return entry
            } admitting: { entry throws(AutomationError) in
                announcements.append(try entry.claim([owner], for: process, in: &held))
            }
        }
        let session = try await attach(.retained)
        let joined = try await [attach(.retained), attach(borrowers[0]), attach(borrowers[1])]
        #expect(joined.allSatisfy { $0 === session })
        expectNoDifference(announcements, [true, false, false, false])
        expectNoDifference(held?[process]?.owners, Set(borrowers + [.retained]))

        await SessionRegistry.HeldSession.detach(borrowers[0], for: process, matching: session, from: &held)?.retireIfUnused()
        expectNoDifference(held?[process]?.owners, [.retained, borrowers[1]])
        await SessionRegistry.HeldSession.detach(borrowers[1], for: process, matching: session, from: &held)?.retireIfUnused()
        expectNoDifference(held?[process]?.owners, [.retained])
        let last = try #require(SessionRegistry.HeldSession.detach(.retained, for: process, matching: session, from: &held))
        async let retired: Void = last.retireIfUnused()
        _ = await last.stop.stream.first { _ in true }
        last.finish(for: process, in: &held)
        await retired
        #expect(held?[process] == nil)
    }

    @Test func aRefusedFirstOwnerWaitsForReadinessAndJoinsRetirement() async {
        let entry = SessionRegistry.HeldSession(session: Session())
        let admitted = Deferred<Void, Never>()
        let executor = ManualExecutor()
        let attaching = Task(executorPreference: executor) {
            try await SessionRegistry.HeldSession.attach(nil, starting: { entry }) { _ async throws(AutomationError) in
                admitted.resolve()
                throw .refused
            }
        }
        executor.runUntilIdle()
        #expect(!admitted.isResolved)
        entry.ready.resolve()
        executor.runUntilIdle()
        #expect(admitted.isResolved)
        executor.release()
        _ = await entry.stop.stream.first { _ in true }
        var held: OrderedDictionary<ProcessInstance, SessionRegistry.HeldSession<Session>>? = [process: entry]
        entry.finish(for: process, in: &held)
        await #expect(throws: AutomationError.refused) { try await attaching.value }
        #expect(held?[process] == nil)
    }

    @Test func anEntryReplacedDuringItsStartKeepsNothingOfItsSuccessor() async throws {
        let (earlier, later) = (SessionRegistry.HeldSession(session: Session()), SessionRegistry.HeldSession(session: Session()))
        var held: OrderedDictionary<ProcessInstance, SessionRegistry.HeldSession<Session>>? = [process: later]
        #expect(throws: AutomationError.system(.noSuchProcess)) { try earlier.claim([.retained], for: process, in: &held) }
        #expect(SessionRegistry.HeldSession.detach(.retained, for: process, matching: earlier.session, from: &held) == nil)
        earlier.finish(for: process, in: &held)
        let ready = await earlier.ready.outcome()
        #expect(ready?.failure == .system(.noSuchProcess))
        #expect(held?[process]?.session === later.session)
        #expect(later.ended.isResolved == false)
    }

    // --- [PERMISSION]

    @Test func anAttachedScopeAsksOnlyForTheApplicationItNames() {
        let scopes: [SessionPolicy.AccessibilityScope] = [.allApplications, .attachedApplications]
        expectNoDifference(scopes.map { scope in scope.startupPermission?.id }, [Permission.accessibility.id, nil])
        let asked = scopes.map { scope in ["com.example.app", "", nil].map { identifier in scope.permission(for: identifier)?.id } }
        expectNoDifference(asked, [[nil, nil, nil], [Permission.accessibility(of: ["com.example.app"]).id, nil, nil]])
    }

    // --- [INVENTORY]

    @Test(arguments: ages) func anUnreadInputQueueIsNoAnswer(serial: UInt64?, age: Result<Duration?, WindowServerError>, isPending: Result<Bool, AutomationError>, probes: Int) {
        var probed = 0
        let input = SessionRegistry.Inventory().input(of: process, serial: serial.map(ProcessSerial.init(number:))) { _ throws(WindowServerError) in
            probed += 1
            return try age.get()
        }
        expectNoDifference(input.isPending, isPending)
        expectNoDifference(probed, probes)
    }

    @Test func aFailedCatalogKeepsTheWindowsOfOnlyTheSameProcess() {
        let other = ProcessInstance(pid: 50, started: 200)
        var inventory = SessionRegistry.Inventory()
        inventory.updateWindows([row(1, of: process.pid), row(2, of: other.pid)], for: [process, other])
        inventory.updateWindows(nil, for: [ProcessInstance(pid: process.pid, started: 300), other])
        expectNoDifference(inventory.windows, [other: [row(2, of: other.pid)]])
        inventory.updateWindows([], for: [other])
        expectNoDifference(inventory.windows, [:])
    }

    @Test func mirroredMenuBarsCountEachItemOnceForTheApplicationThatDrawsIt() async {
        let (client, host) = (AccessibilityClient(), ProcessInstance(pid: 60, started: 1))
        defer { await client.finish() }
        @Sendable func element(_ number: pid_t, process: ProcessInstance, owner: ProcessInstance? = nil) -> Element {
            Element(element: ProcessRequests(pid: .max - number).application, client: client, process: process, owner: owner)
        }
        func items(_ numbers: ClosedRange<pid_t>) -> ServerConnection.StatusItems { .init(host: host, elements: numbers.map { number in element(number, process: host) }, failure: nil) }
        let (missing, own) = (element(5, process: host), element(6, process: host))
        let mirrored = await InstanceState.Activity.statusItemCounts([60: items(1...2), 61: items(1...6)]) { item throws(AccessibilityError) in
            switch item {
            case missing: throw .missing
            case own: nil
            default: element(100, process: ProcessInstance(pid: 43, started: 1), owner: process)
            }
        }
        expectNoDifference(mirrored.observed, [process: 4, host: 1])
        expectNoDifference(mirrored.failure, AutomationError(AccessibilityError.missing))
    }

    @Test func onlyAChangedInventoryIsDeliveredAndARefusalDoesNotEndIt() async {
        let answers: [Result<OrderedDictionary<RunningApplication, SessionRegistry.TrackedState>, AutomationError>] = [.success([:]), .success([:]), .failure(.refused), .success([:])]
        let (states, output) = AsyncStream<Result<OrderedDictionary<RunningApplication, SessionRegistry.TrackedState>, AutomationError>>.makeStream()
        let changes = [SessionRegistry.Change.relist, .relist, .relist].async
        var inventory = SessionRegistry.Inventory()
        var applied: [Bool] = []
        await inventory.produce(changes, to: output) { _, change in
            switch change {
            case .recount: applied.append(true)
            case .relist, .responded, .refused, .watched, .released: applied.append(false)
            }
            return answers[applied.count - 1]
        }
        output.finish()
        let delivered = await Array(states)
        expectNoDifference(delivered, [.success([:]), .failure(.refused), .success([:])])
        expectNoDifference(applied, [true, false, false, false])
    }

    // --- [MESSAGES]

    @Test func aSequenceMayReportSeveralPromptsButCannotReplayOne() async throws {
        func prompt(_ ref: Int, at sequence: Int) -> ApplicationSession.Message {
            let change = InstanceEvent.Change.prompting(container: ref, kind: .prompt, title: nil, text: [], answers: [], default: nil, cancel: nil, close: nil, secure: nil, activation: nil)
            return .event(InstanceEvent(instance: process, sequence: sequence, at: .testEpoch, change: change))
        }
        let started = InstanceEvent(instance: process, sequence: 3, at: .testEpoch, change: .started(identifier: nil, name: "Canvas", url: nil))
        let messages = [ApplicationSession.Message.event(started), prompt(7, at: 3), prompt(7, at: 3), prompt(8, at: 2), prompt(9, at: 3)]
        let seen = Recorded<Int?>()
        let match = try await SessionPolicy().next(
            { message -> Int? in
                let ref = message.event?.change.prompting?.container
                seen.append(ref)
                return ref == 9 ? ref : nil
            }, in: messages.async, clock: HeldClock.stopped)
        expectNoDifference(match, .some(.some(9)))
        expectNoDifference(seen.elements, [nil, 7, 9])
    }

    @Test func aStreamThatEndsIsToldFromOneThatStaysSilent() async throws {
        func event(_ sequence: Int) -> ApplicationSession.Message { .event(InstanceEvent(instance: process, sequence: sequence, at: .testEpoch, change: .hidden(hidden: true))) }
        func third(in messages: [ApplicationSession.Message]) async throws(AutomationError) -> Int?? {
            try await SessionPolicy().next({ message in message.event?.sequence == 3 ? 3 : nil }, in: messages.async, clock: HeldClock.stopped)
        }
        let silent = AsyncStream<ApplicationSession.Message>.makeStream().stream
        let expired = try await SessionPolicy().next({ $0.event?.sequence }, in: silent, clock: HeldClock())
        let replies = try await [third(in: [event(1), event(3)]), third(in: [event(5), event(3)]), third(in: [])]
        expectNoDifference(replies, [.some(.some(3)), .some(nil), .some(nil)])
        #expect(expired == nil)
        await #expect(throws: AutomationError.refused) { try await third(in: [.failure(.refused), event(3)]) }
        await #expect(throws: AutomationError.unanswered) { try await third(in: [.state(.failed(failure: .unanswered)), event(3)]) }
        await #expect(throws: AutomationError.system(.noSuchProcess)) { try await third(in: [.state(.exited(termination: .init(exit: .unobserved(nil), report: .pending))), event(3)]) }
    }

    // --- [REPORTS]

    @Test func aCloseAlreadyQueuedKeepsTheScopeOfThePreviousSession() throws {
        let (previous, current) = (UUID(), UUID())
        var reports = SessionRegistry.Reports()
        let close = InstanceEvent(instance: process, sequence: 5, at: .testEpoch, change: .closed(container: 1, kind: .window, title: nil, front: nil))
        let open = InstanceEvent(instance: process, sequence: 1, at: .testEpoch, change: .opened(container: 1, kind: .window, title: nil, text: [], buttons: []))
        _ = reports.append(.event(close), referenceScope: previous)
        _ = reports.append(.event(open), referenceScope: current)
        let queued = try reports.notifications.map { try JSONValue(encoding: $0) }
        expectNoDifference(queued.map { $0["referenceScope"]?.string }, [previous.uuidString, current.uuidString])
        expectNoDifference(queued.map { $0["read"]?["sequence"] }, [.integer(5), .integer(1)])
    }

    @Test func onlyTheLatestReadingSurvivesForEachOpeningBuildLanguageAndPage() throws {
        let (scope, next) = (UUID(), UUID())
        let readings: [(snapshot: ApplicationSession.SessionSnapshot, scope: UUID)] = try [
            (snapshot("main", at: 0), scope), (snapshot("main", opened: 1, at: 1), scope), (snapshot("main", at: 2), scope), (snapshot("inspector", at: 3), scope), (snapshot("main", at: 4), scope),
            (snapshot("main", at: 5), next), (snapshot("main", at: 6, build: "2"), next), (snapshot("main", at: 7, build: "2", language: "fr"), next),
            (snapshot("main", at: 8, build: "2", language: "fr", kind: .sheet), next), (snapshot("main", at: 9, build: "2", language: "fr", kind: .sheet, page: []), next),
            (snapshot("main", at: 10, page: ["save", "print"]), next), (snapshot("main", at: 11, page: ["print", "save"]), next), (snapshot("main", at: 12, page: ["save", "close"]), next)
        ]
        var reports = SessionRegistry.Reports()
        readings.forEach { reading in _ = reports.append(.observation(reading.snapshot), referenceScope: reading.scope) }
        let kept = reports.observations.sorted { first, second in first.key < second.key }.map(\.value)
        expectNoDifference(kept.map { report in report.snapshot.observation.at.timeIntervalSince(.testEpoch) }, [0, 1, 3, 4, 5, 6, 7, 8, 9, 11, 12])
        expectNoDifference(kept.map(\.referenceScope), Array(repeating: scope, count: 4) + Array(repeating: next, count: 7))
    }
}
