internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Dispatch
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct EventTapRouterTests {
    private static let policy = EventTapPolicy(holdLimit: .seconds(1), holdWindow: .seconds(10), recoveryDelay: .seconds(5), drag: nil)
    private static let untriggered = EventTapPolicy(triggerModifiers: [], triggerButtons: [], drag: nil)
    private static let switching = BindingLink(trigger: SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.command]), command: WindowCommand.switcher(.open(slot: 1)))

    // --- [HOLDS]

    @Test func theTapGoesOffOnceSlowCallbacksHeldInputForTheLimit() throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        let admitted = try (1...4).map { _ in
            try double.deliver(.keyboard(.keyDown, code: 0), after: .seconds(2), holding: .milliseconds(300))
            return router.acceptsHeldInput
        }
        expectNoDifference(admitted, [true, true, true, false])
        expectNoDifference(double.switches.elements, [true, false])
    }

    @Test func theNoticeOfItsOwnCutOffCountsForNothing() async throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        let received = double.events.stream()
        try double.deliver(.keyboard(.keyDown, code: 0), holding: .seconds(1))
        try double.deliver(.notice(), as: .tapDisabledByUserInput)
        double.wakes.resolve()
        #expect(await received.contains(.eventTapRestored))
        try double.deliver(.keyboard(.keyDown, code: 0), holding: .milliseconds(700))
        #expect(router.acceptsHeldInput)
    }

    @Test(arguments: [(3, 3, [true, true, false]), (6, 6, Array(repeating: true, count: 6))]) func aTapTheSystemKeepsDisablingStaysOffOnlyWhenItIsOften(
        seconds: Int, count: Int, switches: [Bool]
    ) throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        try (1...count).forEach { _ in try double.deliver(.notice(), as: .tapDisabledByTimeout, after: .seconds(seconds)) }
        expectNoDifference(double.switches.elements, [true] + switches)
        expectNoDifference(router.acceptsHeldInput, switches.last)
    }

    @Test func theTapReturnsAfterAPauseThatDoublesWithEachCutOff() async throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        let received = double.events.stream()
        double.wakes.resolve()
        var pauses: [Duration] = []
        try await (1...3).async.forEach { _ in
            let start = double.now
            try double.deliver(.keyboard(.keyDown, code: 0), after: .zero, holding: .seconds(1))
            let (cutOff, restored) = await (received.first { _ in true }, received.first { _ in true })
            pauses.append(try #require(cutOff?[case: \.eventTapCutOff]) - start)
            expectNoDifference(restored, .eventTapRestored)
        }
        expectNoDifference(pauses, [.seconds(5), .seconds(10), .seconds(20)])
        #expect(router.acceptsHeldInput)
    }

    // --- [INSTALLATION]

    @Test func unrelatedKeysPassWithoutReadingFlagsOrReplayingInput() async throws {
        let (double, router) = try InMemoryEventTap.started(Self.untriggered)
        let delivered = try await double.events.delivered {
            let swallowed = try [CGEventType.keyDown, .keyUp].map { kind in try double.deliver(.keyboard(kind, code: 0)) }
            expectNoDifference(swallowed, [false, false])
        }
        expectNoDifference(delivered, [])
        expectNoDifference(double.flagReads.elements, [])
        expectNoDifference(double.replays.elements, [])
        extendLifetime(router)
    }

    @Test func inputPassesWhileTheNextTapIsMade() async throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        let key = try CGEvent.keyboard(.keyDown, code: 0)
        let (entered, release, installed) = (Deferred<Void, Never>(), Deferred<Void, Never>(), Deferred<Void, WindowControlError>())
        double.whileStarting.withLock { interruption in
            interruption = {
                entered.resolve()
                _ = release.wait()
            }
        }
        DispatchQueue.global().async { installed.resolve(with: Result { () throws(WindowControlError) in try router.start(policy: Self.untriggered, secureInputActive: false) }) }
        try await withTaskCancellationHandler {
            try await entered.value()
            #expect(!double.deliver(key))
            release.resolve()
            try await installed.wait().get()
        } onCancel: {
            release.resolve()
        }
        expectNoDifference(double.stopped, [true, true, false, false])
    }

    @Test(arguments: [CGEventTapOptions.defaultTap, .listenOnly]) func aTapThatWentOffUnannouncedIsTurnedOnAgain(options: CGEventTapOptions) throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        router.followPointer(true)
        double.disable()
        try router.start(secureInputActive: false)
        #expect(double.installed(options)?.isEnabled == true)
    }

    @Test(arguments: TapCondition.allCases) func noTapStandsWhileAConditionIsUnmet(condition: TapCondition) throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        router.setCondition(condition, isMet: false)
        try router.start(policy: Self.untriggered, secureInputActive: false)
        expectNoDifference(double.stopped, [true, true])
        router.setCondition(condition, isMet: true)
        try router.start(secureInputActive: false)
        expectNoDifference(double.stopped, [true, true, false, false])
    }

    @Test func startingAgainLeavesATapOffUntilItsPauseEnds() throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        try double.deliver(.keyboard(.keyDown, code: 0), holding: .seconds(1))
        try router.start(secureInputActive: false)
        #expect(double.installed(.defaultTap)?.isEnabled == false)
    }

    // --- [POINTER]

    @Test func aLiftDuringABlockedObservationIsNeverReposted() async throws(any Error) {
        let entered = Deferred<EventTapRouter.Raise, Never>()
        let (release, done) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        var policy = Self.untriggered
        policy.clickThrough = [.left]
        let (double, router) = try InMemoryEventTap.started(policy) { request in
            entered.resolve(request)
            _ = await release.wait()
            done.resolve()
            return false
        }
        defer { await router.finish() }
        let window = WindowSnapshot(1, frame: CGRect(x: 100, y: 0, width: 100, height: 100))
        router.update { context in
            context.desktop.projection.windows = [1: window]
            context.desktop.projection.focused = WindowSnapshot(2)
            context.desktop.focusVerificationTimeout = .zero
        }
        let point = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let down = try CGEvent.mouse(.leftMouseDown, at: point)
        let up = try CGEvent.mouse(.leftMouseUp, at: point)
        #expect(!double.deliver(down))
        let request = try await entered.value()
        #expect(!double.deliver(up, after: .seconds(1)))
        expectNoDifference(router.focusAction(for: request), .readFocus)
        release.resolve()
        _ = await done.wait()
        expectNoDifference(double.replays.elements, [])
    }

    @Test(arguments: [(true, [.listenOnly]), (false, [])] as [(Bool, [CGEventTapOptions])]) func noTapThatCanHoldInputUpSeesThePointerMove(isTracked: Bool, options: [CGEventTapOptions]) throws {
        let (double, router) = try InMemoryEventTap.started(EventTapPolicy(trackPointerMovement: isTracked, drag: nil))
        expectNoDifference(double.taps.withLock { taps in taps.filter { tap in tap.receives(.mouseMoved) }.map(\.options) }, options)
        #expect(router.isRunning)
    }

    @Test(arguments: [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput]) func thePointerIsWatchedOnlyWhileItIsFollowed(notice: CGEventType) async throws {
        let (double, router) = try InMemoryEventTap.started(Self.policy)
        let moves = try await router.pointerMoves.delivered {
            let steps: [() throws -> Void] = [{}, { router.followPointer(true) }, { try router.start(policy: Self.untriggered, secureInputActive: false) }, { router.followPointer(false) }]
            let watched = try steps.enumerated().map { index, step in
                try step()
                try double.deliver(.mouse(.mouseMoved, at: CGPoint(x: index, y: 7)), to: .listenOnly)
                double.disable(.listenOnly)
                try double.deliver(.notice(), as: notice, to: .listenOnly)
                return double.installed(.listenOnly)?.isEnabled
            }
            expectNoDifference(watched, [false, true, true, false])
        }
        let locations = moves.map { move in move[case: \.pointerMoved]?.location }
        expectNoDifference(locations, [CGPoint(x: 1, y: 7), CGPoint(x: 2, y: 7)])
    }

    // --- [TRIGGER]

    @Test(
        arguments: [
            (.center, [.otherMouseDown, .otherMouseDragged, .otherMouseUp], 9, [.open(target: nil), .cancel], [.otherMouseDown, .otherMouseUp]),
            (.center, [.otherMouseDown, .otherMouseDragged, .otherMouseUp], 11, [.open(target: nil), .move(by: CGVector(dx: 11, dy: 0)), .release], []),
            (.right, [.rightMouseDown, .rightMouseDragged, .rightMouseUp], 11, [.open(target: nil), .move(by: CGVector(dx: 11, dy: 0)), .release], [])
        ] as [(CGMouseButton, [CGEventType], Double, [RadialInput.Action], [CGEventType])]) func theAppGetsAClickOfTheTriggerButtonAndNoDrag(
            button: CGMouseButton, kinds: [CGEventType], distance: Double, actions: [RadialInput.Action], kept: [CGEventType]
        ) async throws
    {
        let (double, router) = try InMemoryEventTap.started(EventTapPolicy(triggerModifiers: [], triggerButtons: [#require(MouseButton(button))], dragThreshold: 10, drag: nil))
        let delivered = try await double.events.delivered {
            let swallowed = try zip(kinds, [0, distance, distance]).map { kind, x in try double.deliver(.mouse(kind, at: CGPoint(x: x, y: 0), button: button)) }
            expectNoDifference(swallowed, [true, true, true])
        }
        expectNoDifference(double.replays.elements, kept)
        let triggered = delivered.map { event in event[case: \.radial]?.action }
        expectNoDifference(triggered, actions.map(Optional.some))
        #expect(router.isRunning)
    }

    @Test func keysAreHeldWhileTheModifierIsDownUntilSecureInput() async throws {
        let (double, router) = try InMemoryEventTap.started()
        let (anchor, fn) = (CGPoint(x: 100, y: 100), Modifier.function.key)
        let delivered = try await double.events.delivered {
            let held = try [
                double.deliver(.keyboard(.flagsChanged, code: fn.code, flags: fn.flag, at: anchor)), double.deliver(.keyboard(.keyDown, code: 123, flags: fn.flag)),
                double.deliver(.keyboard(.flagsChanged, code: fn.code, at: anchor)), double.deliver(.keyboard(.flagsChanged, code: fn.code, flags: fn.flag, at: anchor))
            ]
            router.update { context in context.secureInputActive = true }
            let secured = try double.deliver(.keyboard(.keyDown, code: 0))
            expectNoDifference(held + [secured], [false, true, false, false, false])
        }
        let invocations = delivered.compactMap { event in event[case: \.radial]?.invocation }
        try #require(invocations.count == 4)
        #expect(Set(invocations).count == 2)
        let radial = { (invocation: UUID, action: RadialInput.Action, modifiers: Set<Modifier>) in
            InputEvent.radial(RadialInput(invocation: invocation, action: action, location: anchor, modifiers: modifiers))
        }
        expectNoDifference(
            delivered,
            [
                radial(invocations[0], .open(target: nil), [.function]), .keyChord(SystemShortcut(keyCode: 123, modifiers: [.function]), match: nil), radial(invocations[0], .release, []),
                radial(invocations[2], .open(target: nil, isDoubleTap: true), [.function]), radial(invocations[2], .cancel, [.function])
            ])
    }

    // --- [SWITCHER]

    @Test func aCommandKeyActsByItsLetterOnThePresentLayout() async throws {
        let (double, router) = try InMemoryEventTap.started(Self.untriggered)
        let closing: CGKeyCode = 6
        router.update { context in
            context.desktop.bindings = BindingStore(bindings: [Self.switching])
            context.switcherShortcuts = [SystemShortcut(keyCode: closing, modifiers: [.command]): .close]
        }
        let start = double.now
        let delivered = try await double.events.delivered {
            let swallowed = try [Self.switching.trigger.keyCode, closing].map { code in try double.deliver(.keyboard(.keyDown, code: code, flags: .maskCommand)) }
            expectNoDifference(swallowed, [true, true])
        }
        let hold = SwitcherHold(shortcut: Self.switching.trigger, link: Self.switching, beganAt: start + .milliseconds(1))
        expectNoDifference(delivered, [.switcher(.began(hold, .next)), .switcher(.acted(.perform(.close), from: .keys(hold)))])
    }

    @Test func theSwitcherAnswersAReleaseInAPasswordField() async throws {
        let (double, router) = try InMemoryEventTap.started(Self.untriggered)
        #expect(!router.pressSecured(Self.switching.trigger))
        router.update { context in
            context.desktop.bindings = BindingStore(bindings: [Self.switching])
            context.secureInputActive = true
        }
        let received = double.events.stream()
        let hold = SwitcherHold(shortcut: Self.switching.trigger, link: Self.switching, beganAt: double.now)
        #expect(router.pressSecured(Self.switching.trigger))
        try double.deliver(.keyboard(.flagsChanged, flags: [.maskCommand, .maskShift]))
        #expect(router.pressSecured(Self.switching.trigger))
        double.heldFlags.withLock { flags in flags = [] }
        double.wakes.resolve()
        let delivered = await Array(received.prefix(3))
        expectNoDifference(delivered, [.switcher(.began(hold, .next)), .switcher(.acted(.cycle(slot: 1, .next), from: .keys(hold))), .switcher(.acted(.commit, from: .keys(hold)))])
    }
}
