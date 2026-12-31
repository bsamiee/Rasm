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

private func window(_ name: String) -> Locator { Locator(steps: [.init(role: .element(.window), key: .identifier(value: name))]) }

private func snapshot(_ locator: Locator, opened: TimeInterval = 0, at: TimeInterval, build: String = "1") throws -> ApplicationSession.SessionSnapshot {
    let container = Container(
        ref: 0, locator: locator, kind: .window, title: nil, help: nil, document: nil, edited: nil, fullScreen: nil, minimized: nil, loaded: nil, loadingProgress: nil, window: nil, frame: nil,
        layer: nil, closed: false, modal: false, prompting: false, focused: nil, parent: nil, default: nil, cancel: nil, close: nil, windowButtons: nil, text: [], textSources: [], runs: nil,
        truncated: false, opaque: false, controls: [])
    let observation = try InterfaceSnapshot(container, in: [0: container], build: build, opener: nil, opened: Date.testEpoch + opened, at: Date.testEpoch + at, locator: { _ in locator })
    return .init(instance: process, identifier: nil, language: "en", observation: observation, user: .init(username: "alice", fullName: "Alice Doe", homedir: "/Users/alice"))
}

private func row(_ number: CGWindowID, of owner: pid_t) -> InstanceState.Window { .init(owner: owner, number: number, frame: .zero, layer: 0, onScreen: true, presented: true) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct SessionRegistryTests {

    // --- [HELD_SESSIONS]

    @Test func aSessionIsAnnouncedOnceAndStopsWithItsLastOwner() async throws {
        var held: OrderedDictionary<ProcessInstance, SessionRegistry.HeldSession<Session>>? = [:]
        let borrower = SessionRegistry.Owner.borrower(UUID())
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
        let sessions = try await [attach(.retained), attach(.retained), attach(borrower)]
        expectNoDifference(Set(sessions.map(ObjectIdentifier.init)).count, 1)
        expectNoDifference(announcements, [true, false, false])

        await SessionRegistry.HeldSession.detach(borrower, for: process, matching: sessions[0], from: &held)?.retireIfUnused()
        expectNoDifference(held?[process]?.owners, [.retained])
        let last = try #require(SessionRegistry.HeldSession.detach(.retained, for: process, matching: sessions[0], from: &held))
        async let retired: Void = last.retireIfUnused()
        _ = await last.stop.stream.first { _ in true }
        last.finish(for: process, in: &held)
        await retired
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
        @Sendable func element(_ number: pid_t, process: ProcessInstance, owner: ProcessInstance? = nil) -> Element {
            Element(element: ProcessRequests(pid: number).application, client: client, process: process, owner: owner)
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
        let (changes, change) = AsyncStream<SessionRegistry.Change>.makeStream()
        answers.dropFirst().forEach { _ in change.yield(.relist) }
        change.finish()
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

    @Test func aStreamThatEndsIsToldFromOneThatStaysSilent() async throws {
        func event(_ sequence: Int) -> ApplicationSession.Message { .event(InstanceEvent(instance: process, sequence: sequence, at: .testEpoch, change: .hidden(hidden: true))) }
        func third(in messages: [ApplicationSession.Message], ending: Bool = true, clock: HeldClock = .stopped) async throws(AutomationError) -> Int?? {
            let (stream, feed) = AsyncStream<ApplicationSession.Message>.makeStream()
            messages.forEach { message in feed.yield(message) }
            [feed].filter { _ in ending }.forEach { feed in feed.finish() }
            return try await SessionPolicy().next({ message in message.event?.sequence == 3 ? 3 : nil }, in: stream, clock: clock)
        }
        let replies = try await [third(in: [event(1), event(3)], ending: false), third(in: [event(5), event(3)]), third(in: [event(1)], ending: false, clock: HeldClock())]
        expectNoDifference(replies, [.some(.some(3)), .some(nil), nil])
        await #expect(throws: AutomationError.refused) { try await third(in: [.failure(.refused), event(3)]) }
        await #expect(throws: AutomationError.system(.noSuchProcess)) { try await third(in: [.state(.exited(termination: .init(exit: .unobserved(nil), report: .pending))), event(3)]) }
    }

    // --- [REPORTS]

    @Test func readingsOfOneOpeningAreJoinedOnlyWithinTheirConnectionAndBuild() throws {
        let (scope, next, main) = (UUID(), UUID(), window("main"))
        let readings: [(snapshot: ApplicationSession.SessionSnapshot, scope: UUID)] = try [
            (snapshot(main, at: 0), scope), (snapshot(main, opened: 1, at: 1), scope), (snapshot(main, at: 2), scope), (snapshot(window("inspector"), at: 3), scope), (snapshot(main, at: 4), scope),
            (snapshot(main, at: 5), next), (snapshot(main, at: 6, build: "2"), next)
        ]
        var reports = SessionRegistry.Reports()
        readings.forEach { reading in _ = reports.append(.observation(reading.snapshot), referenceScope: reading.scope) }
        let kept = reports.observations.sorted { first, second in first.key < second.key }.map(\.value)
        expectNoDifference(kept.map { report in report.snapshot.observation.at.timeIntervalSince(.testEpoch) }, [0, 1, 3, 4, 5, 6])
        expectNoDifference(kept.map(\.referenceScope), [scope, scope, scope, scope, next, next])
    }
}
