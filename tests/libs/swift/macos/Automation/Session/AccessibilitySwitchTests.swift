internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Interface
internal import SwiftUI
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import AccessibilityControl
@testable internal import Automation
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let area = ElementSnapshot<ElementID>(id: ElementID(rawValue: 1), values: [.role: .text(value: NSAccessibility.Role.webAreaRole.rawValue)])

private final class Assistance: Sendable {
    struct State: Sendable {
        var enhanced: Bool
        var manual = false
        var refusesEnabling = false
        var attempts: [Bool] = []
    }

    let state: Mutex<State>

    init(enhanced: Bool) { state = Mutex(State(enhanced: enhanced)) }

    func set(_ enabled: Bool) throws(WindowServerError) {
        let isRefused = state.withLock { held in
            held.attempts.append(enabled)
            let isRefused = enabled && held.refusesEnabling
            held.enhanced = isRefused ? held.enhanced : enabled
            return isRefused
        }
        try WindowServerError.require(!isRefused, .refused)
    }

    func writer(for worker: ProcessRequests) -> FrameWriter {
        let frame = Mutex(CGRect(x: 0, y: 0, width: 100, height: 100))
        let access = WindowAccess(
            frame: { _, _ in frame.withLock(\.self) }, isSettable: { _, _, _ in true },
            send: { action, _, _ in
                frame.withLock { held in
                    held =
                        switch action {
                        case .position(let origin): CGRect(origin: origin, size: held.size)
                        case .size(let size): CGRect(origin: held.origin, size: size)
                        case .raise, .system: held
                        }
                }
            }, enhancedUserInterface: { [self] _ in state.withLock(\.enhanced) }, setEnhancedUserInterface: { [self] enabled, _ throws(WindowServerError) in try set(enabled) },
            workers: { _ in worker })
        return FrameWriter(accessor: access, isAssistiveTechnologyActive: { false })
    }
}

private actor Borrower: AccessibilityAssistance {
    let assistanceClock = HeldClock()
    let webContentDelay = Duration.milliseconds(500)
    let launched = true
    let webContentProbes = SessionPolicy().webContentProbes
    let closed = false
    let assisting: EnhancedUserInterfaceSession
    var webContentCompletes: ContinuousClock.Instant?
    private(set) var tracking = ApplicationSession.ObservationMode.active
    var switches: [AccessibilitySwitch.Kind: AccessibilitySwitch] = [.manualAccessibility: .init(), .enhancedUserInterface: .init()]
    private(set) var batches: [[AccessibilitySwitch.Kind]] = []
    private(set) var bypasses: [Bool] = []
    private let assistance: Assistance

    init(_ assisting: EnhancedUserInterfaceSession, _ assistance: Assistance) { (self.assisting, self.assistance) = (assisting, assistance) }

    func observe(_ mode: ApplicationSession.ObservationMode) { tracking = mode }

    func webAreaReadings(_ ids: [ElementID]) -> [Result<AXUIElement.Attributes, AccessibilityError>] {
        let fields: [ElementSnapshot<AXElementHandle>.Field] = [.init(name: .chromeAXNodeId, observation: .value(.integer(value: 7))), .init(name: .languageAttribute, observation: .refused(.noValue))]
        return ids.map { _ in .success(.init(answer: .success, fields: fields)) }
    }

    func readAssistance(_ kinds: [AccessibilitySwitch.Kind]) throws(AutomationError) -> [Result<Bool, AccessibilityError>] {
        batches.append(kinds)
        return kinds.map { kind in .success(isOn(kind)) }
    }

    func readAssistance(_ kind: AccessibilitySwitch.Kind, ignoringCircuit: Bool) throws(AccessibilityError) -> Bool {
        bypasses.append(ignoringCircuit)
        return isOn(kind)
    }

    private func isOn(_ kind: AccessibilitySwitch.Kind) -> Bool { assistance.state.withLock { held in kind == .manualAccessibility ? held.manual : held.enhanced } }

    func setAssistance(_: AccessibilitySwitch.Kind, enabled: Bool, ignoringCircuit: Bool) throws(AccessibilityError) {
        bypasses.append(ignoringCircuit)
        do throws(WindowServerError) { try assistance.set(enabled) } catch { throw .accessibility(AccessibilityStatus(.failure)) }
    }

    func send(_: ApplicationSession.Message?...) {}
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct AccessibilitySwitchTests {

    // --- [TRANSITIONS]

    @Test func onlyAnUnansweredActionMayHaveRun() {
        let read = AutomationError(AccessibilityError(.cannotComplete))
        let write = AutomationError(AccessibilityError(.cannotComplete, call: .action))
        expectNoDifference([read, write], [.unanswered, .unansweredMayHaveRun])
    }

    @Test(
        arguments: [
            (.success(true), [.enabled, .enabled], true), (.success(false), [.available, .refused], false), (.failure(.refused), [.available, .refused], false),
            (.failure(.unanswered), [.available, .available], false), (.failure(.unansweredMayHaveRun), [.unconfirmed, .unconfirmed], true),
            (.failure(.circuitOpen(retryAfter: .seconds(1))), [.available, .available], false)
        ] as [(Result<Bool, AutomationError>, [AccessibilitySwitch], Bool)]) func enablingDistinguishesRetryFromRestoration(
            acknowledged: Result<Bool, AutomationError>, beforeAndAfterLaunch: [AccessibilitySwitch], owed: Bool
        )
    {
        let states = [false, true].map { launched in
            var held = AccessibilitySwitch()
            held.wrote(true, acknowledged: acknowledged, launched: launched)
            return held
        }
        expectNoDifference(states, beforeAndAfterLaunch)
        expectNoDifference(states.map(\.isOwed), [owed, owed])
    }

    @Test(
        arguments: [(.success(false), false), (.failure(.unanswered), true), (.failure(.unansweredMayHaveRun), true), (.failure(.refused), true), (.failure(.system(.noSuchProcess)), false)]
            as [(Result<Bool, AutomationError>, Bool)]) func aRestoreRemainsDueUntilItSucceedsOrTheProcessExits(restored: Result<Bool, AutomationError>, owed: Bool)
    {
        var held = AccessibilitySwitch()
        held.wrote(true, acknowledged: .success(true), launched: true)
        held.wrote(false, acknowledged: restored, launched: true)
        expectNoDifference(held.isOwed, owed)
    }

    @Test func reportsEachChangeOfServiceOnce() {
        var held = AccessibilitySwitch()
        held.wrote(true, acknowledged: .success(true), launched: true)
        expectNoDifference([true, false, false, true, true].map { held.read(served: $0) }, [false, true, false, true, false])
    }

    // --- [SHARED_SWITCH]

    @Test(arguments: [ApplicationSession.ObservationMode.active, .passive]) func aBorrowerRepairsWhatAPlacementCouldNotRestoreAndOwesNothingForIt(mode: ApplicationSession.ObservationMode) async throws
    {
        let (worker, assistance) = (ProcessRequests(pid: .max), Assistance(enhanced: true))
        assistance.state.withLock { $0.refusesEnabling = true }
        let assisting = EnhancedUserInterfaceSession(worker)
        let (pauses, pause) = Call<Duration, Void>.held()
        let request = FrameWriteRequest(windowID: 1, pid: .max, targetFrame: CGRect(x: 200, y: 40, width: 300, height: 100))
        async let placing = assistance.writer(for: worker).write(
            [request], from: [1: CGRect(x: 0, y: 0, width: 100, height: 100)], motion: .eased(.linear, over: .milliseconds(20), every: .milliseconds(10)), policy: .init(mode: .positionThenSize),
            displays: [], clock: HeldClock(pause: pause))
        let paused = try await pauses.requireFirst()
        async let _ = pauses.forEach { call in call.answer() }

        let borrower = Borrower(assisting, assistance)
        await borrower.completeWebContent(of: [area])
        _ = await borrower.shifted()
        let suspended = await (state: borrower.switches[.enhancedUserInterface], bypasses: borrower.bypasses)
        expectNoDifference(suspended.state, .alreadyEnabled)
        expectNoDifference(suspended.bypasses, [])

        paused.answer()
        let placed = await placing
        expectNoDifference(placed.restorationFailures, [.max: .refused])
        expectNoDifference([assisting.isSuspended, assisting.restorationPending], [false, true])
        _ = await borrower.shifted()
        let batches = await borrower.batches
        expectNoDifference(batches, [[.manualAccessibility], [.manualAccessibility]])

        assistance.state.withLock { $0.refusesEnabling = false }
        await borrower.observe(mode)
        switch mode {
        case .passive: await borrower.relinquish()
        case .active: await borrower.completeWebContent(of: [area])
        }
        let bypasses = await borrower.bypasses
        expectNoDifference(bypasses, [true, true, true])
        expectNoDifference(assisting.restorationPending, false)
        let clock = borrower.assistanceClock
        let started = clock.now
        let completed = await [borrower.webContentCompleted(), borrower.webContentCompleted()]
        expectNoDifference(completed, [mode == .active, false])
        expectNoDifference(started.duration(to: clock.now), mode == .active ? .milliseconds(500) : .zero)

        await borrower.observe(.passive)
        await borrower.relinquish()
        expectNoDifference(assistance.state.withLock(\.attempts), [false, true, true])
    }

    @Test(arguments: [(true, [], .alreadyEnabled), (false, [true, false], .enabled)] as [(Bool, [Bool], AccessibilitySwitch)]) func onlyASettingTheBorrowerTurnedOnIsTurnedOffAgain(
        wasOn: Bool, attempts: [Bool], held: AccessibilitySwitch
    ) async {
        let assistance = Assistance(enhanced: wasOn)
        let borrower = Borrower(EnhancedUserInterfaceSession(ProcessRequests(pid: .max)), assistance)
        await borrower.observe(.passive)
        await borrower.completeWebContent(of: [area])
        expectNoDifference(assistance.state.withLock(\.attempts), [])
        await borrower.observe(.active)
        await borrower.completeWebContent(of: [area])
        let during = await borrower.switches[.enhancedUserInterface]
        expectNoDifference(during, held)
        await borrower.observe(.passive)
        await borrower.relinquish()
        expectNoDifference(assistance.state.withLock(\.attempts), attempts)
    }
}
