internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Tagged
internal import Testing
internal import Trackpad
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct TapRouterStateTests {
    private static let sender = GestureSender(id: 42, registrationID: secondaryDisplay.uuid, generation: 1)
    private static let binding = (GestureBinding(.left, fingerCount: 3), GestureBinding.Action.execute(.tile(.balance)))

    private static func state(_ edit: (inout EventTapPolicy) -> Void = { _ in }) -> TapRouterState {
        var policy = EventTapPolicy(systemGestureHoldDuration: .milliseconds(40), drag: nil)
        edit(&policy)
        var context = TapContext(gestureSenders: [sender.id: sender])
        context.desktop.projection.bindings = [binding.0: binding.1]
        return TapRouterState(policy: policy, context: context)
    }

    private static func replayed(by state: inout TapRouterState) -> [UInt8] { state.replay.takeReady().flatMap(\.data) }

    // --- [KEYS]

    @Test(arguments: [Key.Special.f4, .f17, .f18, .f19, .f20, .missionControl, .spotlight, .dictation, .doNotDisturb]) func aKeyThatCarriesFnByItselfIsNoTrigger(_ key: Key.Special) {
        var state = TapRouterState(policy: EventTapPolicy(drag: nil))
        let events = [key, .globe].map { key in state.step(TapEventSample(kind: .flagsChanged, keyCode: key.codes.key, flags: .maskSecondaryFn), at: .zero).events }
        expectNoDifference(events.map { batch in batch.map { event in event[case: \.radial]?.action } }, [[], [.open(target: nil)]])
    }

    @Test func aHeldKeyIsSwallowedUntilItsReleaseAndEscapeEndsTheTrigger() throws {
        var state = TapRouterState(policy: EventTapPolicy(drag: nil))
        let (left, escape) = (Key.Special.left.codes.key, Key.Special.escape.codes.key)
        let samples = [
            TapEventSample(kind: .flagsChanged, keyCode: Key.Special.globe.codes.key, flags: .maskSecondaryFn), TapEventSample(kind: .keyDown, keyCode: left, flags: .maskSecondaryFn),
            TapEventSample(kind: .keyDown, keyCode: left, isAutoRepeat: true, flags: .maskSecondaryFn), TapEventSample(kind: .keyDown, keyCode: escape, flags: .maskSecondaryFn),
            TapEventSample(kind: .keyDown, keyCode: 0, flags: .maskSecondaryFn), TapEventSample(kind: .keyUp, keyCode: left)
        ]
        let steps = samples.map { sample in state.step(sample, at: .zero) }
        let invocation = try #require(steps.first?.events.first?[case: \.radial]?.invocation)
        let open = RadialInput(invocation: invocation, action: .open(target: nil), location: .zero, modifiers: [.function])
        let cancel = RadialInput(invocation: invocation, action: .cancel, location: .zero, modifiers: [.function])
        expectNoDifference(steps.map(\.events), [[.radial(open)], [.keyChord(SystemShortcut(keyCode: left, modifiers: [.function]), match: nil)], [], [.radial(cancel)], [], []])
        expectNoDifference(steps.map(\.routing), [.passThrough, .swallow, .swallow, .swallow, .passThrough, .swallow])
    }

    // --- [DOCK_SWIPES]

    @Test(arguments: [(139, 42, TapRouting.swallow), (140, 42, .passThrough), (139, 41, .passThrough)] as [(Int, UInt64, TapRouting)])
    func aDockSwipeThatFollowsAGestureIsKeptWhileTheGestureStillWaits(decided: Int, sender: UInt64, routing: TapRouting) {
        var state = Self.state()
        state.record(Self.gesture(.began, threshold: 100, receivedAt: 100), isClaimable: true, at: .milliseconds(100))
        expectNoDifference(Self.dock(.began, at: 120, decided: decided, from: sender, in: &state), routing)
        expectNoDifference(Self.replayed(by: &state), [])
    }

    @Test(arguments: [(139, []), (140, [100, 110, 115])] as [(Int, [UInt8])]) func aDockSwipeAheadOfItsGestureIsReplayedOnceUnlessTheGestureTakesIt(recognized: Int, copies: [UInt8]) {
        var state = Self.state()
        expectNoDifference(Self.dock(.began, at: 100, decided: 105, in: &state), .swallow)
        expectNoDifference(Self.dock(.changed, at: 110, decided: 111, in: &state), .swallow)
        expectNoDifference(Self.dock(.changed, at: 115, decided: 116, in: &state), .swallow)
        expectNoDifference(Self.replayed(by: &state), [])
        state.record(Self.gesture(.began, threshold: 120, receivedAt: recognized), isClaimable: true, at: .milliseconds(recognized))
        expectNoDifference([Self.replayed(by: &state), Self.replayed(by: &state)], [copies, []])
    }

    @Test(arguments: [(164, TouchRecognizer.Transition.ended(.lifted), TapRouting.swallow), (165, .ended(.lifted), .passThrough), (126, .cancelled(.interrupted), .passThrough)])
    func aLiftKeepsItsSwipeForOneHoldAndACancellationNone(decided: Int, transition: TouchRecognizer.Transition, routing: TapRouting) {
        var state = Self.state()
        state.record(Self.gesture(.began, threshold: 100, receivedAt: 100), isClaimable: true, at: .milliseconds(100))
        expectNoDifference(Self.dock(.began, at: 105, decided: 110, in: &state), .swallow)
        state.record(Self.gesture(transition, threshold: 100, receivedAt: 125), isClaimable: true, at: .milliseconds(125))
        expectNoDifference(Self.dock(.changed, at: decided, decided: decided, in: &state), routing)
    }

    @Test(arguments: [(true, []), (false, [100])] as [(Bool, [UInt8])]) func aWaitingSwipeReturnsToTheSystemUnlessInputIsSecured(isSecured: Bool, copies: [UInt8]) {
        var state = Self.state()
        _ = Self.dock(.began, at: 100, decided: 105, in: &state)
        var covered = state.context
        (covered.secureInputActive, covered.missionControlActive) = (isSecured, !isSecured)
        _ = state.adopt(covered)
        expectNoDifference(Self.replayed(by: &state), copies)
    }

    private static func gesture(_ transition: TouchRecognizer.Transition, threshold: Int, receivedAt: Int) -> TrackpadGestureEvent {
        let origin = TrackpadGestureEvent.Origin(location: .zero, modifiers: [], target: nil, display: nil, surface: nil, region: .anywhere)
        let session = TrackpadGestureEvent.Session(
            id: primaryDisplay.uuid, registrationID: sender.registrationID, sender: sender, onset: .milliseconds(90), threshold: .milliseconds(threshold),
            decision: .binding(binding.0, binding.1, origin))
        return TrackpadGestureEvent(transition, in: session, receivedAt: .milliseconds(receivedAt))
    }

    private static func dock(_ phase: GesturePhase, at stamp: Int, decided: Int, from sender: UInt64 = sender.id, in state: inout TapRouterState) -> TapRouting {
        let sample = TapEventSample(kind: DockSwipe.eventType, timestamp: .milliseconds(stamp), data: Data([UInt8(stamp)]), dockSwipe: DockSwipe(senderID: sender, motion: .horizontal, phase: phase))
        return state.step(sample, at: .milliseconds(decided), claim: { _ in GestureClaim(tracking: primaryDisplay.uuid, terminal: nil) }).routing
    }

    // --- [RAISES]

    @Test(arguments: [true, false]) func anImmediateObservationNeverHoldsOrPostsInput(click: Bool) throws(any Error) {
        var state = Self.raising { policy in
            policy.clickThrough = [.left]
            policy.scrollToRaise = true
        }
        var context = state.context
        context.desktop.focusVerificationTimeout = .zero
        context.desktop.projection.focused = Self.targets[1]
        _ = state.adopt(context)
        let down = TapEventSample(kind: .leftMouseDown, location: CGPoint(x: 150, y: 50), buttonChange: .button(.left, .down), data: Data([1]))
        let sample = click ? down : Self.scroll(.began, over: Self.targets[0], copy: 1)
        expectNoDifference(state.step(sample, at: sample.timestamp).routing, .passThrough)
        let pending = state.replay.takeBatch()
        let batch = try #require(pending)
        expectNoDifference(batch.raises.map(\.window.id), [1])
        let request = try #require(batch.raises.first)
        #expect(batch.packets.isEmpty)
        #expect(state.replay.deadline == nil)
        expectNoDifference(state.replay.focusAction(for: request, at: .seconds(5)), .readFocus)
        state.replay.decide(request.id)
        #expect(state.replay.focusAction(for: request, at: .seconds(6)) == nil)
        #expect(Self.replayed(by: &state).isEmpty)
    }

    @Test(arguments: [true, false]) func aChangeWithoutABeginningRaisesOnlyWhenRoutingAdmitsIt(admits: Bool) {
        var state = Self.raising { policy in
            policy.scrollToRaise = true
            policy.wheelRouting.admitsChangeWithoutBegan = admits
        }
        let sample = Self.scroll(.changed, over: Self.targets[0], copy: 1)
        expectNoDifference(state.step(sample, at: sample.timestamp).routing, admits ? .swallow : .passThrough)
        expectNoDifference(state.replay.raises.map(\.window.id), admits ? [1] : [])
    }

    @Test func anOldTapCannotDecideTheReplacementTapsScroll() throws(any Error) {
        var old = Self.raising { $0.scrollToRaise = true }
        var next = Self.raising { $0.scrollToRaise = true }
        let sample = Self.scroll(.began, over: Self.targets[0], copy: 1)
        _ = old.step(sample, at: sample.timestamp)
        _ = next.step(sample, at: sample.timestamp)
        let previous = try #require(old.replay.raises.first)
        let pending = try #require(next.replay.raises.first)
        #expect(previous.tapID != pending.tapID)
        _ = old.interrupt()
        next.replay.decide(previous.id)
        #expect(old.replay.focusAction(for: previous, at: sample.timestamp) == nil)
        #expect(next.replay.focusAction(for: pending, at: sample.timestamp) != nil)
        #expect(Self.replayed(by: &next).isEmpty)
        next.replay.decide(pending.id)
        expectNoDifference(Self.replayed(by: &next), [1])
    }

    @Test(arguments: [true, false]) func aScrollRaisesWhatItBeganOverAndReplaysInTheOrderItCame(raises: Bool) throws {
        var state = Self.raising { policy in policy.scrollToRaise = raises }
        let phases: [NSEvent.Phase] = [.began, [], .changed]
        let samples = zip(phases, Self.targets).enumerated().map { index, scrolled in Self.scroll(scrolled.0, over: scrolled.1, copy: UInt8(index + 1)) }
        let routed = samples.map { sample in state.step(sample, at: sample.timestamp).routing }
        expectNoDifference(routed, Array(repeating: raises ? .swallow : .passThrough, count: 3))
        let requests = state.replay.raises
        expectNoDifference(requests.map(\.window.id), raises ? [1, 2] : [])
        let released = requests.reversed().map { request in
            state.replay.decide(request.id)
            return Self.replayed(by: &state)
        }
        expectNoDifference(released, raises ? [[], [1, 2, 3]] : [])
    }

    @Test(arguments: [(1, [1, 2]), (nil, [])] as [(WindowSnapshot.ID?, [UInt8])]) func aClickOnABackWindowReachesItOnceItWasRaised(target: WindowSnapshot.ID?, copies: [UInt8]) throws {
        var state = Self.raising { policy in policy.clickThrough = [.left] }
        var context = state.context
        context.desktop.projection.focused = target == nil ? Self.targets[0] : Self.targets[1]
        _ = state.adopt(context)
        let routed = [MouseButton.Phase.down, .up].enumerated().map { index, phase in
            let sample = TapEventSample(kind: phase == .down ? .leftMouseDown : .leftMouseUp, location: CGPoint(x: 150, y: 50), buttonChange: .button(.left, phase), data: Data([UInt8(index + 1)]))
            return state.step(sample, at: .zero).routing
        }
        expectNoDifference(routed, Array(repeating: target == nil ? .passThrough : .swallow, count: 2))
        expectNoDifference(state.replay.raises.map(\.window.id), [target].compactMap(\.self))
        expectNoDifference(Self.replayed(by: &state), [])
        state.replay.raises.forEach { request in state.replay.decide(request.id) }
        expectNoDifference(Self.replayed(by: &state), copies)
    }

    private static let targets = ([1, 2, 3] as [CGWindowID]).map { id in WindowSnapshot(.init(rawValue: id), frame: CGRect(x: 100 * Int(id), y: 0, width: 100, height: 100)) }

    private static func raising(_ edit: (inout EventTapPolicy) -> Void) -> TapRouterState {
        var state = state(edit)
        var context = state.context
        context.desktop.projection.windows = Dictionary(uniqueKeysWithValues: targets.map { window in (window.id, window) })
        _ = state.adopt(context)
        return state
    }

    private static func scroll(_ phase: NSEvent.Phase, over window: WindowSnapshot, copy: UInt8) -> TapEventSample {
        TapEventSample(
            kind: .scrollWheel, location: CGPoint(x: window.frame.midX, y: window.frame.midY), timestamp: .milliseconds(Int(copy)), data: Data([copy]),
            wheel: WheelEvent.Timing(direct: phase, timestamp: .milliseconds(Int(copy))))
    }
}
