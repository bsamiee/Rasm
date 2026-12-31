internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Automation
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let owner = ProcessInstance(pid: 501, started: 7)
private let shown = WindowRecord(id: 41, ownerPID: owner.pid, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), ownerConnection: 77)

private final class Desktop: Sendable {
    struct State: Sendable {
        var connection = shown.ownerConnection
        var movesAfter: Int?
        var held: CGMouseButton?
        var posted: [Post] = []
    }

    struct Post: Equatable, Sendable {
        let type: CGEventType
        let pid: pid_t
        let window: Int64
        let version: UInt32?
    }

    let state = Mutex(State())

    private var window: WindowRecord {
        state.withLock { held in
            let connection = held.movesAfter.map { count in held.posted.count >= count } == true ? held.connection + 1 : held.connection
            return WindowRecord(id: shown.id, ownerPID: owner.pid, bounds: shown.bounds, ownerConnection: connection)
        }
    }

    func host() throws -> InputRoute.Host {
        let versions = Mutex<UInt32?>(nil)
        var host = InputRoute.Host(
            try ServerConnection(
                transport: ServerTransport(
                    connectionIdentity: { connection in connection == shown.ownerConnection ? (owner.pid, 99) : nil },
                    authenticateEvent: { _, _, version in
                        versions.withLock { $0 = version }
                        return true
                    },
                    postEvent: { [self] event, pid in
                        let version = versions.withLock { $0.take() }
                        let window = CGEventField.windowNumber.map(event.getIntegerValueField) ?? 0
                        state.withLock { $0.posted.append(Post(type: event.type, pid: pid, window: window, version: version)) }
                    }, hardwareButtonHeld: { [self] button in state.withLock { $0.held == button } }, windows: { [self] _, _, _, _ in [window] })))
        host.front = { nil }
        host.owner = { _ in nil }
        host.hasExited = { _ in false }
        host.activate = { _, _ in }
        host.requireAwake = {}
        return host
    }
}

private func timeline(_ contact: InputContact, along path: [SIMD2<Double>] = [], pacing: ActionStep.Pacing = .init(hold: .milliseconds(30))) throws -> sending InputTimeline {
    let source = try #require(CGEventSource(stateID: .privateState))
    let input = Input(contact, along: path.map { point in ActionStep.Sample(at: point) }, pacing: pacing)
    var generator = SeededGenerator(seed: 1)
    let plan = try input.timeline(doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: { _, _ in nil }, clickState: 1, using: &generator, source: source)
    return InputTimeline(owed: PendingReleases(source: source), events: plan.events, partials: plan.partial.map { [$0] } ?? [], dwellAfterLastEvent: .zero)
}

private func posts(_ types: [CGEventType]) -> [Desktop.Post] { types.map { type in .init(type: type, pid: owner.pid, window: Int64(shown.id), version: 99) } }

// --- [TESTS] ---------------------------------------------------------------------------

struct InputRouteTests {
    private let desktop = Desktop()
    private let environment = ActionStep.InputEnvironment(policy: ActionPolicy(), clock: HeldClock())

    // --- [POSTING]

    @Test(arguments: [(.button(.left), [SIMD2(120, 220)], [.mouseMoved, .leftMouseDown, .leftMouseUp]), (.key(.code(0)), [], [.keyDown, .keyUp])] as [(InputContact, [SIMD2<Double>], [CGEventType])])
    func eachEventGoesToTheProcessThatOwnsTheWindowUnderItsConnection(contact: InputContact, path: [SIMD2<Double>], types: [CGEventType]) async throws {
        let result = try await post(timeline(contact, along: path))
        expectNoDifference(result.posted, types.count)
        expectNoDifference(result.proof, .success(true))
        expectNoDifference(desktop.state.withLock(\.posted), posts(types))
    }

    @Test(arguments: [(SIMD2(300, 300), nil, .outsideWindow), (SIMD2(120, 210), .left, .hardwareButtonHeld)] as [(SIMD2<Double>, CGMouseButton?, AutomationError)])
    func refusesAPressBeforeSendingAnything(at point: SIMD2<Double>, held: CGMouseButton?, refusal: AutomationError) async throws {
        desktop.state.withLock { $0.held = held }
        await #expect(throws: refusal) { try await post(timeline(.button(.left), along: [point])) }
        expectNoDifference(desktop.state.withLock(\.posted), [])
    }

    @Test func aPressCancelledWhileItIsHeldIsReleasedOnce() async throws {
        let result = try await post(timeline(.button(.left), along: [SIMD2(120, 220)]), clock: HeldClock { _ in throw CancellationError() })
        expectNoDifference(result.proof, .failure(.cancelled))
        expectNoDifference(result.posted, 2)
        expectNoDifference(desktop.state.withLock(\.posted), posts([.mouseMoved, .leftMouseDown, .leftMouseUp]))
    }

    @Test func aWindowThatPassesToAnotherConnectionGetsNothingMore() async throws {
        desktop.state.withLock { $0.movesAfter = 2 }
        let result = try await post(timeline(.button(.left), along: [SIMD2(120, 220)]))
        #expect(result.proof.failure?.is(\.notOpen) == true)
        #expect(result.restored?.is(\.notOpen) == true)
        expectNoDifference(result.posted, 2)
        expectNoDifference(desktop.state.withLock(\.posted), posts([.mouseMoved, .leftMouseDown]))
    }

    private func post(_ input: consuming sending InputTimeline, clock: HeldClock = HeldClock()) async throws -> (proof: Result<Bool, AutomationError>, posted: Int, restored: AutomationError?) {
        try await InputRoute.window(number: shown.id).post(input, for: owner.pid, on: desktop.host(), clock: clock, expected: (shown, owner), matching: { _ in true })
    }

    // --- [HOLDS]

    @Test(
        arguments: [(.button(.left), .button(.left), [.leftMouseDown, .leftMouseUp]), (.wheel(by: SIMD2(3, -8), unit: .pixel), .wheel(by: .zero, unit: .pixel), [.scrollWheel, .scrollWheel])]
            as [(InputContact, InputContact, [CGEventType])]) func aLiftInALaterStepEndsThePressOnceFromItsOwnSource(press: InputContact, release: InputContact, types: [CGEventType]) async throws
    {
        let held = try await hold(press)
        let posted = try await lift(release, ending: held)
        expectNoDifference(posted, 1)
        expectNoDifference(held.release.post(), [])
        expectNoDifference(desktop.state.withLock(\.posted), posts([.mouseMoved] + types))
    }

    @Test func aScrollLiftThatCouldEndEitherOfTwoHoldsEndsNeither() async throws {
        _ = try await hold(.wheel(by: SIMD2(3, -8), unit: .pixel))
        _ = try await hold(.wheel(by: SIMD2(0, 5), unit: .pixel))
        let lifting = Input<ActionStep.PointerTarget>(.wheel(by: .zero, unit: .pixel), pacing: .init(edge: .up))
        #expect(throws: AutomationError.refused) { try environment.contact(endedBy: lifting, on: nil, in: [], through: InputRoute.Kind.allowed(from: nil, through: nil)) }
        expectNoDifference(environment.drain(), [])
        expectNoDifference(desktop.state.withLock(\.posted), posts([.mouseMoved, .scrollWheel, .mouseMoved, .scrollWheel, .scrollWheel, .scrollWheel]))
    }

    @Test func aPenLiftAfterAPlainPressIsRefusedAndLeavesThePressOwed() async throws {
        let held = try await hold(.button(.left))
        await #expect(throws: AutomationError.refused) { try await lift(.button(.left), pressure: 0.5, ending: held) }
        expectNoDifference(held.release.post(), [])
        expectNoDifference(desktop.state.withLock(\.posted), posts([.mouseMoved, .leftMouseDown, .leftMouseUp]))
    }

    private func hold(_ contact: InputContact) async throws -> ActionStep.HeldContact {
        let route = InputRoute.window(number: shown.id)
        var held: ActionStep.HeldContact?
        _ = try await route.post(
            timeline(contact, along: [SIMD2(120, 220)], pacing: .init(edge: .down)), for: owner.pid, on: desktop.host(), clock: HeldClock(), expected: (shown, owner), matching: { _ in true },
            onPosted: { release, window, receiver in
                held = release.map { release in
                    ActionStep.HeldContact(
                        contact: contact, stroke: nil, modifiers: [], target: nil, host: window.id, clickState: 1, route: route, window: window, receiver: receiver, release: release)
                }
            })
        let pressed = try #require(held)
        environment.held.withLock { contacts in contacts[contact] = pressed }
        return pressed
    }

    private func lift(_ contact: InputContact, pressure: Double? = nil, ending held: ActionStep.HeldContact) async throws -> Int {
        let input = Input(contact, along: [ActionStep.Sample(at: SIMD2(120, 220), pressure: pressure)], pacing: .init(edge: .up))
        let host = ActionStep.InputEnvironment<HeldClock>.Host(displays: [], doubleClick: .milliseconds(500), keyRepeat: nil, keyboard: nil)
        var generator = SeededGenerator(seed: 1)
        let raised = try environment.assemble([input], clickState: held.clickState, releasing: held, on: host, using: &generator) { () throws(AutomationError) in throw .refused }
        let ended = try await held.route.post(raised, for: owner.pid, on: desktop.host(), clock: HeldClock(), expected: (held.window, held.receiver), ending: held.release, matching: { _ in true })
        return ended.posted
    }
}
