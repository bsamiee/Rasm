internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Darwin
internal import Desktop
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowControl
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TapDouble: Sendable {
    struct Installed: Sendable {
        let mask: CGEventMask
        let options: CGEventTapOptions
        let handler: @Sendable (CGEventType, CGEvent) -> Bool
        var isEnabled = true
        var isStopped = false

        func receives(_ kind: CGEventType) -> Bool { [.tapDisabledByTimeout, .tapDisabledByUserInput].contains(kind) || mask & 1 << kind.rawValue != 0 }
    }

    let taps = Mutex<[Installed]>([])
    let switches = Mutex<[Bool]>([])
    let replays = Mutex<[CGEventType]>([])
    let secureReads = Mutex(0)
    let heldFlags = Mutex<CGEventFlags>([])
    let callbackDuration = Mutex(Duration.zero)
    let whileStarting = Mutex<(@Sendable () -> Void)?>(nil)
    let wakes = Deferred<Void, Never>()
    private let clock: HeldClock
    private let origin: ContinuousClock.Instant

    init() {
        let clock = HeldClock { [wakes] _ in try await wakes.value() }
        (self.clock, origin) = (clock, clock.now)
    }

    var now: Duration { origin.duration(to: clock.now) }

    func makeRouter(_ policy: EventTapPolicy = EventTapPolicy(drag: nil), broadcast: Broadcast<InputEvent> = Broadcast()) -> EventTapRouter {
        EventTapRouter(
            broadcast: broadcast, policy: policy, clock: clock,
            client: EventTapClient(
                start: { [self] _, mask, options, handler in
                    whileStarting.withLock { interruption in interruption }?()
                    let index = taps.withLock { taps in
                        taps.append(Installed(mask: mask, options: options, handler: handler))
                        return taps.count - 1
                    }
                    return EventTapClient.Tap(
                        stop: { [self] in taps.withLock { taps in taps[index].isStopped = true } },
                        setEnabled: { [self] isEnabled in
                            let isActive = taps.withLock { taps in
                                taps[index].isEnabled = isEnabled
                                return taps[index].options == .defaultTap
                            }
                            switches.withLock { switches in switches += isActive ? [isEnabled] : [] }
                        }, isEnabled: { [self] in taps.withLock { taps in taps[index].isEnabled } },
                        replay: { [self] packet in
                            let kind = CGEvent(withDataAllocator: nil, data: packet as CFData)?.type
                            replays.withLock { replays in replays += [kind].compactMap(\.self) }
                        })
                },
                isSecureInputActive: { [self] in
                    secureReads.withLock { count in count += 1 }
                    return false
                }, heldFlags: { [self] in heldFlags.withLock { flags in flags } },
                uptime: { [self] in
                    defer { clock.advance(by: callbackDuration.withLock { duration in duration }) }
                    return now
                }))
    }

    func installed(_ options: CGEventTapOptions) -> Installed? { taps.withLock { taps in taps.last { tap in tap.options == options } } }

    @discardableResult func deliver(_ event: CGEvent, as kind: CGEventType? = nil, after pause: Duration = .milliseconds(1), to options: CGEventTapOptions = .defaultTap) -> Bool {
        clock.advance(by: pause)
        event.timestamp = CGEventTimestamp(now / .nanoseconds(1))
        let kind = kind ?? event.type
        return installed(options).map { tap in tap.receives(kind) && tap.handler(kind, event) } == true
    }
}

private func keyboard(_ kind: CGEventType, code: CGKeyCode = Key.unmappedCode, flags: CGEventFlags = [], at location: CGPoint = .zero) throws -> CGEvent {
    let source = try #require(CGEventSource(stateID: .privateState))
    let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: kind != .keyUp))
    event.type = kind
    event.flags = flags
    event.location = location
    return event
}

private func mouse(_ kind: CGEventType, at location: CGPoint, button: CGMouseButton = .left, flags: CGEventFlags = []) throws -> CGEvent {
    let source = try #require(CGEventSource(stateID: .privateState))
    let event = try #require(CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: location, mouseButton: button))
    event.flags = flags
    return event
}

private func notice() throws -> CGEvent { try #require(CGEvent(source: CGEventSource(stateID: .privateState))) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct EventTapHoldTests {
    private let policy = EventTapPolicy(holdLimit: .seconds(1), holdWindow: .seconds(10), recoveryDelay: .seconds(5), drag: nil)

    @Test func turnsItsTapOffOnceSlowCallbacksHeldInputForTheLimit() throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        double.callbackDuration.withLock { duration in duration = .milliseconds(300) }
        try (1...3).forEach { _ in try double.deliver(keyboard(.keyDown, code: 0), after: .seconds(2)) }
        expectNoDifference(double.switches.withLock { switches in switches }, [])
        try double.deliver(keyboard(.keyDown, code: 0), after: .seconds(2))
        expectNoDifference(double.switches.withLock { switches in switches }, [false])
        #expect(!router.admitsHeldInput)
    }

    @Test func countsNothingForTheNoticeOfItsOwnCutOff() async throws {
        let double = TapDouble()
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(policy, broadcast: events)
        try router.start()
        var received = events.stream().makeAsyncIterator()
        double.callbackDuration.withLock { duration in duration = .seconds(1) }
        try double.deliver(keyboard(.keyDown, code: 0))
        double.callbackDuration.withLock { duration in duration = .zero }
        try double.deliver(notice(), as: .tapDisabledByUserInput)
        double.wakes.resolve()
        _ = await received.next()
        let restored = await received.next()
        expectNoDifference(restored, .eventTapRestored)
        double.callbackDuration.withLock { duration in duration = .milliseconds(700) }
        try double.deliver(keyboard(.keyDown, code: 0))
        #expect(router.admitsHeldInput)
    }

    @Test func turnsItsTapOffWhenTheSystemKeepsDisablingItSecondsApart() throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        try (1...3).forEach { _ in try double.deliver(notice(), as: .tapDisabledByTimeout, after: .seconds(3)) }
        expectNoDifference(double.switches.withLock { switches in switches }, [true, true, false])
    }

    @Test func keepsItsTapWhenTheSystemDisablesItNowAndThen() throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        try (1...6).forEach { _ in try double.deliver(notice(), as: .tapDisabledByTimeout, after: .seconds(6)) }
        expectNoDifference(double.switches.withLock { switches in switches }, Array(repeating: true, count: 6))
    }

    @Test func returnsAfterAPauseThatDoublesWithEachCutOff() async throws {
        let double = TapDouble()
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(policy, broadcast: events)
        try router.start()
        let received = events.stream()
        double.wakes.resolve()
        var pauses: [Duration] = []
        try await (1...3).async.forEach { round in
            double.callbackDuration.withLock { duration in duration = .seconds(1) }
            let start = double.now
            try double.deliver(keyboard(.keyDown, code: 0))
            double.callbackDuration.withLock { duration in duration = .zero }
            try #require(double.switches.withLock { switches in switches.count { isEnabled in !isEnabled } } == round)
            let cutOff = await received.first { _ in true }
            pauses.append(try #require(cutOff?[case: \.eventTapCutOff]) - start)
            let restored = await received.first { _ in true }
            expectNoDifference(restored, .eventTapRestored)
        }
        expectNoDifference(pauses.map { pause in (pause / .seconds(1)).rounded() }, [5, 10, 20])
        #expect(router.admitsHeldInput)
    }

    @Test func passesInputOnWithoutAskingTheSystemAnything() throws {
        let double = TapDouble()
        let router = double.makeRouter(EventTapPolicy())
        try router.start()
        let reads = double.secureReads.withLock { count in count }
        try double.deliver(keyboard(.keyDown, code: 0))
        try double.deliver(mouse(.leftMouseDown, at: .zero))
        try double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 40, y: 40)))
        try double.deliver(mouse(.leftMouseUp, at: CGPoint(x: 40, y: 40)))
        try double.deliver(notice(), as: .tapDisabledByTimeout)
        expectNoDifference(double.secureReads.withLock { count in count }, reads)
    }

    @Test func passesInputOnWhileTheNextTapIsMade() throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        let passed = Mutex<Bool?>(nil)
        let inTime = Mutex(false)
        double.whileStarting.withLock { interruption in
            interruption = {
                let answered = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    let swallowed = Result { try double.deliver(keyboard(.keyDown, code: 0)) }[case: \.success]
                    passed.withLock { passed in passed = swallowed.map { swallowed in !swallowed } }
                    answered.signal()
                }
                inTime.withLock { inTime in inTime = answered.wait(timeout: .now() + .seconds(1)) == .success }
            }
        }
        var next = policy
        next.triggerModifier = nil
        try router.start(policy: next)
        #expect(inTime.withLock { inTime in inTime })
        expectNoDifference(passed.withLock { passed in passed }, true)
        expectNoDifference(double.taps.withLock { taps in taps.map(\.isStopped) }, [true, true, false, false])
    }

    @Test(arguments: [CGEventTapOptions.defaultTap, .listenOnly]) func turnsATapOnAgainThatWentOffUnannounced(options: CGEventTapOptions) throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        router.followPointer(true)
        double.taps.withLock { taps in taps.indices.forEach { index in taps[index].isEnabled = false } }
        router.refresh()
        #expect(double.installed(options)?.isEnabled == true)
    }

    @Test(arguments: TapCondition.allCases) func hasNoTapWhileAConditionIsUnmet(condition: TapCondition) throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        router.setCondition(condition, isMet: false)
        var next = policy
        next.triggerModifier = nil
        try router.start(policy: next)
        expectNoDifference(double.taps.withLock { taps in taps.map(\.isStopped) }, [true, true])
        router.setCondition(condition, isMet: true)
        try router.start()
        expectNoDifference(double.taps.withLock { taps in taps.map(\.isStopped) }, [true, true, false, false])
    }

    @Test func leavesATapOffUntilItsPauseEnds() throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        double.callbackDuration.withLock { duration in duration = .seconds(1) }
        try double.deliver(keyboard(.keyDown, code: 0))
        double.callbackDuration.withLock { duration in duration = .zero }
        router.refresh()
        #expect(double.installed(.defaultTap)?.isEnabled == false)
    }

    @Test(arguments: [(true, [.listenOnly]), (false, [])] as [(Bool, [CGEventTapOptions])]) func noTapThatCanHoldInputUpSeesThePointerMove(isTracked: Bool, taps: [CGEventTapOptions]) throws {
        let double = TapDouble()
        let router = double.makeRouter(EventTapPolicy(trackPointerMovement: isTracked, drag: nil))
        try router.start()
        expectNoDifference(double.taps.withLock { installed in installed.filter { tap in tap.receives(.mouseMoved) }.map(\.options) }, taps)
    }

    @Test func thePointerIsWatchedOnlyWhileItIsFollowed() throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        var next = policy
        next.triggerModifier = nil
        let steps: [() throws -> Void] = [{ try router.start() }, { router.followPointer(true) }, { [next] in try router.start(policy: next) }, { router.followPointer(false) }]
        let watched = try steps.map { step in
            try step()
            return double.installed(.listenOnly)?.isEnabled
        }
        expectNoDifference(watched, [false, true, true, false])
    }

    @Test func aNoticeOfTheSystemIsNoMoveOfThePointer() async throws {
        let double = TapDouble()
        let router = double.makeRouter(policy)
        try router.start()
        router.followPointer(true)
        let moves = router.pointerMoves.stream()
        try double.deliver(mouse(.mouseMoved, at: CGPoint(x: 3, y: 7)), to: .listenOnly)
        try double.deliver(notice(), as: .tapDisabledByUserInput, to: .listenOnly)
        router.pointerMoves.finish()
        let locations = await Array(moves).map { move in move[case: \.pointerMoved]?.location }
        expectNoDifference(locations, [CGPoint(x: 3, y: 7)])
    }
}

@Suite(.timeLimit(.minutes(1))) struct EventTapRoutingTests {
    @Test(
        arguments: [
            (.center, [.otherMouseDown, .otherMouseDragged, .otherMouseUp], 9, [.began, .cancelled], [.otherMouseDown, .otherMouseUp]),
            (.center, [.otherMouseDown, .otherMouseDragged, .otherMouseUp], 11, [.began, .changed, .ended], []),
            (.right, [.rightMouseDown, .rightMouseDragged, .rightMouseUp], 11, [.began, .changed, .ended], [])
        ] as [(CGMouseButton, [CGEventType], Double, [GesturePhase], [CGEventType])]) func theAppGetsAClickOfTheTriggerButtonAndNoDrag(
            button: CGMouseButton, kinds: [CGEventType], distance: Double, phases: [GesturePhase], kept: [CGEventType]
        ) async throws
    {
        let double = TapDouble()
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil, triggerButton: MouseButton(button), dragThreshold: 10, drag: nil), broadcast: events)
        try router.start()
        let stream = events.stream()
        let passed = try zip(kinds, [0, distance, distance]).filter { kind, x in try !double.deliver(mouse(kind, at: CGPoint(x: x, y: 0), button: button)) }
        events.finish()
        expectNoDifference(passed.map(\.0) + double.replays.withLock { replays in replays }, kept)
        let triggered = await Array(stream).map { event in event[case: \.mouseTrigger]?.phase }
        expectNoDifference(triggered, phases)
    }

    @Test func holdsKeysWhileTheModifierIsDownAndEndsWithSecureInput() async throws {
        let double = TapDouble()
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(broadcast: events)
        try router.start()
        let stream = events.stream()
        let (anchor, fn) = (CGPoint(x: 100, y: 100), CGEventFlags.maskSecondaryFn)
        let held = try [
            double.deliver(keyboard(.flagsChanged, flags: fn, at: anchor)), double.deliver(keyboard(.keyDown, code: 123, flags: fn)), double.deliver(keyboard(.flagsChanged, at: anchor)),
            double.deliver(keyboard(.flagsChanged, flags: fn, at: anchor))
        ]
        router.update { context in context.secureInputActive = true }
        let secured = try double.deliver(keyboard(.keyDown, code: 0))
        events.finish()
        expectNoDifference(held + [secured], [false, true, false, false, false])
        let delivered = await Array(stream)
        expectNoDifference(
            delivered,
            [
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, cursorLocation: anchor, activeModifiers: [.function])),
                .keyChord(SystemShortcut(keyCode: 123, modifiers: [.function])), .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .ended, cursorLocation: anchor)),
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, isDoubleTap: true, cursorLocation: anchor, activeModifiers: [.function])),
                .modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .cancelled, cursorLocation: anchor))
            ])
    }

    @Test func escapeEndsTheTriggerAndIsKept() throws {
        let double = TapDouble()
        let router = double.makeRouter()
        try router.start()
        try double.deliver(keyboard(.flagsChanged, code: Key.Special.globe.codes.key, flags: .maskSecondaryFn))
        #expect(try double.deliver(keyboard(.keyDown, code: Key.Special.escape.codes.key, flags: .maskSecondaryFn)))
    }

    @Test func aCommandKeyActsByItsLetterOnThePresentLayout() async throws {
        let double = TapDouble()
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil, triggerButton: nil, drag: nil), broadcast: events)
        try router.start()
        let open = BindingLink(trigger: SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.command]), command: .switcher(.open(slot: 1)))
        let letterOnFrenchLayout: CGKeyCode = 6
        router.update { context in
            context.desktop.bindings = BindingStore(bindings: [open])
            context.switcherShortcuts = [SystemShortcut(keyCode: letterOnFrenchLayout, modifiers: [.command]): .close]
        }
        let stream = events.stream()
        let (mainThread, routed) = try await Task.detached {
            (pthread_main_np(), try [Key.Special.tab.codes.key, letterOnFrenchLayout].map { code in try double.deliver(keyboard(.keyDown, code: code, flags: .maskCommand)) })
        }.value
        events.finish()
        #expect(mainThread == 0)
        expectNoDifference(routed, [true, true])
        let actions = await Array(stream).compactMap { event in event[case: \.switcher] }
        #expect(
            actions.contains { action in
                switch action {
                case .acted(.perform(.close, _), _): true
                default: false
                }
            })
    }

    @Test func theSwitcherAnswersAReleaseInAPasswordField() async throws {
        let double = TapDouble()
        let events = Broadcast<InputEvent>()
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil, triggerButton: nil, drag: nil), broadcast: events)
        try router.start()
        let open = BindingLink(trigger: SystemShortcut(keyCode: Key.Special.tab.codes.key, modifiers: [.command]), command: .switcher(.open(slot: 1)))
        #expect(!router.pressSecured(open.trigger))
        router.update { context in
            context.desktop.bindings = BindingStore(bindings: [open])
            context.secureInputActive = true
        }
        var received = events.stream().makeAsyncIterator()
        let hold = SwitcherHold(bindingID: open.id, shortcut: open.trigger, beganAt: double.now)
        #expect(router.pressSecured(open.trigger))
        try double.deliver(keyboard(.flagsChanged, flags: [.maskCommand, .maskShift]))
        #expect(router.pressSecured(open.trigger))
        double.heldFlags.withLock { flags in flags = [] }
        double.wakes.resolve()
        let (begun, cycled, released) = await (received.next(), received.next(), received.next())
        expectNoDifference(begun, .switcher(.began(hold, slot: 1, .next)))
        expectNoDifference(cycled, .switcher(.acted(.cycle(slot: 1, .next), from: .keys(hold))))
        expectNoDifference(released, .switcher(.acted(.commit, from: .keys(hold))))
    }

    @Test(arguments: [Key.Special.f4, .f17, .f18, .f19, .f20, .missionControl, .spotlight, .dictation, .doNotDisturb]) func aKeyThatCarriesFnByItselfIsNoTrigger(_ key: Key.Special) {
        var state = TapRouterState(policy: EventTapPolicy(drag: nil))
        #expect(state.step(TapEventSample(kind: .flagsChanged, keyCode: key.codes.key, flags: .maskSecondaryFn)).events.isEmpty)
        expectNoDifference(state.step(TapEventSample(kind: .flagsChanged, keyCode: Key.Special.globe.codes.key, flags: .maskSecondaryFn)).events.count, 1)
    }

    @Test func aHeldKeyIsSwallowedUntilItsRelease() {
        var state = TapRouterState(policy: EventTapPolicy(drag: nil))
        let left = Key.Special.left.codes.key
        _ = state.step(TapEventSample(kind: .flagsChanged, keyCode: Key.Special.globe.codes.key, flags: .maskSecondaryFn))
        expectNoDifference(state.step(TapEventSample(kind: .keyDown, keyCode: left, flags: .maskSecondaryFn)).events.count, 1)
        let repeated = state.step(TapEventSample(kind: .keyDown, keyCode: left, isAutoRepeat: true, flags: .maskSecondaryFn))
        #expect(repeated.events.isEmpty)
        expectNoDifference([repeated.routing, state.step(TapEventSample(kind: .keyUp, keyCode: left)).routing], [.swallow, .swallow])
    }
}

@Suite(.timeLimit(.minutes(1))) struct WindowDragTests {
    private static let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876))
    private static let window = WindowRecord(id: 77, ownerPID: 1, bounds: CGRect(x: 100, y: 100, width: 500, height: 400))

    private func drag(_ double: TapDouble, from start: CGPoint, through points: CGPoint..., flags: CGEventFlags = []) throws -> [Bool] {
        try [double.deliver(mouse(.leftMouseDown, at: start, flags: flags))] + points.map { point in try double.deliver(mouse(.leftMouseDragged, at: point, flags: flags)) }
    }

    private func start(_ policy: DragMonitorPolicy = DragMonitorPolicy()) throws -> (double: TapDouble, router: EventTapRouter, events: Broadcast<InputEvent>, stream: AsyncStream<InputEvent>) {
        let (double, events) = (TapDouble(), Broadcast<InputEvent>())
        let router = double.makeRouter(EventTapPolicy(triggerModifier: nil, drag: policy), broadcast: events)
        try router.start()
        router.update { context in
            context.windows = [Self.window]
            context.desktop.displays = [Self.display]
        }
        return (double, router, events, events.stream())
    }

    @Test func aModifierDragIsKeptFromTheAppFromPressToRelease() async throws {
        let (double, router, events, stream) = try start()
        let routed = try drag(double, from: CGPoint(x: 300, y: 300), through: CGPoint(x: 330, y: 340), flags: .maskAlternate)
        let released = try double.deliver(mouse(.leftMouseUp, at: CGPoint(x: 330, y: 340)))
        expectNoDifference(routed + [released], [true, true, true])
        events.finish()
        let hovers = await Array(stream).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.map(\.phase), [.began, .changed, .ended])
        expectNoDifference(Set(hovers.map(\.grip.kind)), [.move])
        expectNoDifference(double.replays.withLock { replays in replays }, [])
        #expect(router.isRunning)
    }

    @Test(arguments: [CGEventFlags.maskAlternate, .maskCommand]) func aClickWithTheKeysOfADragReachesTheApp(flags: CGEventFlags) async throws {
        let (double, router, events, stream) = try start()
        _ = try drag(double, from: CGPoint(x: 300, y: 300), through: CGPoint(x: 302, y: 301), flags: flags)
        try double.deliver(mouse(.leftMouseUp, at: CGPoint(x: 302, y: 301), flags: flags))
        expectNoDifference(double.replays.withLock { replays in replays }, [.leftMouseDown, .leftMouseUp])
        events.finish()
        let hovers = await Array(stream).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers, [])
        #expect(router.isRunning)
    }

    @Test(arguments: [true, false]) func aPressReturnsToTheAppWhenItsDragIsInterrupted(bySecureInput isSecured: Bool) throws {
        let (double, router, _, _) = try start()
        _ = try drag(double, from: CGPoint(x: 300, y: 300), flags: .maskAlternate)
        router.update { context in (context.secureInputActive, context.desktop.modalLayerActive) = (isSecured, !isSecured) }
        let releasedToTheApp = try !double.deliver(mouse(.leftMouseUp, at: CGPoint(x: 300, y: 300), flags: .maskAlternate))
        expectNoDifference(double.replays.withLock { replays in replays }, [.leftMouseDown])
        #expect(releasedToTheApp)
    }

    @Test func aPressWithMoreKeysThanADragAsksForIsLeftToTheApp() throws {
        let (double, router, _, _) = try start()
        let routed = try drag(double, from: CGPoint(x: 300, y: 300), through: CGPoint(x: 330, y: 340), flags: [.maskAlternate, .maskShift])
        expectNoDifference(routed, [false, false])
        #expect(router.isRunning)
    }

    @Test func aDragFollowsTheDesktopItIsToldAboutAndEndsWithMissionControl() async throws {
        let (double, router, events, stream) = try start()
        _ = try drag(double, from: CGPoint(x: 101, y: 101), through: CGPoint(x: 130, y: 140))
        router.update { context in context.windows = [] }
        router.update { context in context.missionControlActive = true }
        events.finish()
        let hovers = await Array(stream).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.map(\.phase), [.began, .changed, .changed, .cancelled])
        expectNoDifference(Set(hovers.map(\.grip.kind)), [.resize(edges: [.left, .up])])
    }

    @Test func speedIsThatOfTheHandAndEndsWithItsMovement() async throws {
        let (double, router, _, stream) = try start()
        try double.deliver(mouse(.leftMouseDown, at: CGPoint(x: 300, y: 110)))
        try double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 310, y: 110)))
        try double.deliver(mouse(.leftMouseDragged, at: CGPoint(x: 420, y: 110)), after: .milliseconds(30))
        double.wakes.resolve()
        let hovers = await Array(stream.compactMap { event in event[case: \.dragHover] }.prefix(4))
        expectNoDifference(hovers.map { hover in hover.velocity.dx > 0 }, [false, false, true, false])
        expectNoDifference(hovers.last?.cursor, CGPoint(x: 420, y: 110))
        #expect(router.isRunning)
    }

    @Test func aPressUnderMissionControlStartsNoDrag() async throws {
        let (double, router, events, stream) = try start()
        router.update { context in context.missionControlActive = true }
        _ = try drag(double, from: CGPoint(x: 300, y: 300), through: CGPoint(x: 330, y: 340), flags: .maskAlternate)
        router.update { context in context.missionControlActive = false }
        _ = try drag(double, from: CGPoint(x: 300, y: 300), through: CGPoint(x: 360, y: 340), flags: .maskAlternate)
        events.finish()
        let hovers = await Array(stream).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.map(\.cursor), [CGPoint(x: 300, y: 300), CGPoint(x: 360, y: 340)])
    }

    @Test(arguments: [
        (WindowRecord?.some(WindowRecord(id: 77, ownerPID: 1, bounds: CGRect(x: 140, y: 120, width: 500, height: 400))), GesturePhase.ended),
        (WindowRecord(id: 77, ownerPID: 1, bounds: CGRect(x: 100, y: 100, width: 500, height: 400)), .cancelled),
        (WindowRecord(id: 77, ownerPID: 1, bounds: CGRect(x: 60, y: 90, width: 500, height: 400)), .cancelled),
        (WindowRecord(id: 77, ownerPID: 2, bounds: CGRect(x: 140, y: 120, width: 500, height: 400)), .cancelled), (nil, .cancelled)
    ]) func aDragOfTheSystemEndsWhereItsWindowFollowed(window: WindowRecord?, phase: GesturePhase) {
        let ended = DragHoverEvent(grip: DragGrip(window: Self.window, origin: CGPoint(x: 300, y: 110)), cursor: CGPoint(x: 340, y: 130), phase: .ended)
        expectNoDifference(ended.settled(by: window).phase, phase)
    }

    @Test(arguments: [true, false]) func aDragNearTheTopOfAWindowCountsOnceTheWindowFollows(follows: Bool) {
        var (confirmation, reads) = (DragConfirmation(), 0)
        let (start, moved) = (ContinuousClock.now, WindowRecord(id: 77, ownerPID: 1, bounds: Self.window.bounds.offsetBy(dx: 200, dy: 0)))
        let steps: [(phase: GesturePhase, milliseconds: Int)] = [(.began, 0), (.changed, 1), (.changed, 10), (.changed, 40), (.changed, 50), (.ended, 60)]
        let admitted = steps.flatMap { phase, milliseconds in
            let hover = DragHoverEvent(grip: DragGrip(window: Self.window, origin: CGPoint(x: 300, y: 110)), cursor: CGPoint(x: 500, y: 110), phase: phase)
            return confirmation.admit(hover, at: start.advanced(by: .milliseconds(milliseconds)), askingEvery: .milliseconds(33)) {
                reads += 1
                return follows && milliseconds >= 30 ? moved : Self.window
            }
        }
        expectNoDifference(admitted.map(\.phase), follows ? [.began, .changed, .changed, .ended] : [])
        expectNoDifference(reads, 3)
    }

    @Test(arguments: [(true, [[0], [0, 1]], CGRect(x: 0, y: 24, width: 1440, height: 876)), (false, [[0], [1]], CGRect(x: 720, y: 24, width: 720, height: 876))] as [(Bool, [[Int]], CGRect)])
    func aDragIntoTheNextZoneKeepsTheFirstWhereItMaySpan(spans: Bool, zones: [[Int]], frame: CGRect) async throws {
        let (double, router, events, stream) = try start(DragMonitorPolicy(snapMode: .zones, enableMultiZoneSpanning: spans))
        router.update { context in context.desktop.zones = [1: ZoneLayout(name: "Columns", kind: .columns(count: 2), showSpacing: false, spacing: 0)] }
        _ = try drag(double, from: CGPoint(x: 300, y: 110), through: CGPoint(x: 1200, y: 400))
        events.finish()
        let previews = await Array(stream).compactMap { event in event[case: \.dragHover]?.zonePreview }
        expectNoDifference(previews.map(\.zoneIndices), zones)
        expectNoDifference(previews.last?.frame, frame)
    }

    @Test(arguments: [(200, false, .split(edge: .left)), (800, false, .split(edge: .right)), (500, false, .centerSwap), (500, true, .centerStack)] as [(Double, Bool, DropZone)])
    func aDropOntoAWindowSplitsItAtASideAndTakesItsCentre(x: Double, stacks: Bool, zone: DropZone) async throws {
        let (double, router, events, stream) = try start(DragMonitorPolicy(stackAtCenter: stacks))
        router.update { context in
            context.windows += [WindowRecord(id: 50, ownerPID: 2, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))]
            context.desktop.dropZones = [1: .alongside]
        }
        _ = try drag(double, from: CGPoint(x: 300, y: 110), through: CGPoint(x: x, y: 400))
        events.finish()
        let hovers = await Array(stream).compactMap { event in event[case: \.dragHover] }
        expectNoDifference(hovers.last?.dropTarget?.zone, zone)
    }
}
