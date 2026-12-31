internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Keyboard
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let failure = DesktopError.graphics(.activeDisplays, GraphicsStatus(.failure))
private let tick = FrameTick(timestamp: 1, targetTimestamp: 1.01, duration: 0.01, elapsed: 0.01, targetHz: 100)

@MainActor private final class RecordedCursor {
    enum Operation: Equatable {
        case associate(Bool)
        case hide
        case unhide
    }

    var operations: [Operation] = []
    var association: CGError = .success
    var available: Result<Bool, DesktopError> = .success(true)
    var registrationFailure: DesktopError?
    var delta: (x: Int32, y: Int32) = (0, 0)

    func driver(changes: AsyncStream<Void>? = nil) -> PointerLockDriver {
        let invalidations: Result<AsyncStream<Void>, DesktopError>? = registrationFailure.map(Result.failure) ?? changes.map(Result.success)
        @Sendable func invalidated() throws(DesktopError) -> any AsyncSequence<Void, Never> & Sendable {
            switch invalidations {
            case .success(let stream)?: return stream
            case .failure(let error)?: throw error
            case nil: return AsyncStream<Void> { stream in stream.finish() }
            }
        }
        return PointerLockDriver(
            events: .owner,
            associateCursor: { connected in
                self.operations.append(.associate(connected))
                return self.association
            }, hideCursor: { self.operations.append(.hide) }, unhideCursor: { self.operations.append(.unhide) }, readDelta: { exchange(&self.delta, with: (0, 0)) },
            isSessionAvailable: { () throws(DesktopError) in try self.available.get() }, sessionInvalidations: invalidations == nil ? nil : invalidated)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct LockTests {

    // --- [MOTION]

    @Test func aFrameHearsTheMotionSinceTheOneBeforeItAndNoneFromBeforeTheLock() {
        let cursor = RecordedCursor()
        cursor.delta = (90, -30)
        var heard: [CGVector] = []
        let lock = PointerLock(driver: cursor.driver())
        lock.lock(onDelta: { delta, _ in heard.append(delta) })
        lock.stepFrame(tick)
        ([(3, -2), (0, 0), (1, 4)] as [(Int32, Int32)]).forEach { x, y in
            cursor.delta = (x, y)
            lock.stepFrame(tick)
        }
        expectNoDifference(heard, [CGVector(dx: 3, dy: -2), CGVector(dx: 1, dy: 4)])
    }

    @Test func movesBetweenTwoFramesArriveAsOne() throws {
        var heard: [CGVector] = []
        let lock = PointerLock(driver: PointerLockDriver(events: .owner, associateCursor: { _ in .success }, hideCursor: {}, unhideCursor: {}))
        lock.lock(onDelta: { delta, _ in heard.append(delta) })
        try ([(3, -2), (1, 4)] as [(Int64, Int64)]).forEach { x, y in
            let move = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
            move.setIntegerValueField(.mouseEventDeltaX, value: x)
            move.setIntegerValueField(.mouseEventDeltaY, value: y)
            try lock.handleEvent(#require(NSEvent(cgEvent: move)))
        }
        lock.stepFrame(tick)
        lock.stepFrame(tick)
        expectNoDifference(heard, [CGVector(dx: 4, dy: 2)])
    }

    // --- [ENDS]

    @Test(
        arguments: [
            (.userAction, { @MainActor (lock: inout PointerLock?) in lock?.unlock() }), (.activityPaused, { @MainActor (lock: inout PointerLock?) in lock?.updateActivity(.paused) }),
            (nil, { @MainActor (lock: inout PointerLock?) in lock = nil })
        ] as [(PointerLockReleaseReason?, @MainActor @Sendable (inout PointerLock?) -> Void)]) func theCursorReturnsOnceHoweverALockEnds(
            reason: PointerLockReleaseReason?, end: @MainActor @Sendable (inout PointerLock?) -> Void
        )
    {
        let cursor = RecordedCursor()
        var reasons: [PointerLockReleaseReason] = []
        var lock: PointerLock? = PointerLock(driver: cursor.driver())
        lock?.lock(onDelta: { _, _ in }, onRelease: { reasons.append($0) })
        end(&lock)
        lock?.unlock()
        expectNoDifference(cursor.operations, [.associate(false), .hide, .associate(true), .unhide])
        expectNoDifference(reasons, [reason].compactMap(\.self))
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [(.success(false), .sessionUnavailable), (.failure(failure), .sessionObservationFailed(failure))] as [(Result<Bool, DesktopError>, PointerLockReleaseReason)])
    func aLoginSessionThatLeavesOrCannotBeReadEndsTheLock(available: Result<Bool, DesktopError>, reason: PointerLockReleaseReason) async {
        let cursor = RecordedCursor()
        let (invalidations, feed) = AsyncStream<Void>.makeStream()
        let (reasons, report) = AsyncStream<PointerLockReleaseReason>.makeStream()
        let lock = PointerLock(driver: cursor.driver(changes: invalidations))
        lock.lock(onDelta: { _, _ in }, onRelease: { reason in report.yield(reason) })
        feed.yield()
        cursor.available = available
        feed.yield()
        let released = await reasons.first { @Sendable _ in true }
        expectNoDifference(released, reason)
        #expect(!lock.isLocked)
        expectNoDifference(cursor.operations, [.associate(false), .hide, .associate(true), .unhide])
    }

    @Test(
        arguments: [
            (.keyDown, Key.Special.escape.codes.key, [], true, .escapeKey), (.keyDown, 0, [], false, nil), (.flagsChanged, 0, .command, false, .commandModifier), (.flagsChanged, 0, .shift, false, nil)
        ] as [(NSEvent.EventType, CGKeyCode, NSEvent.ModifierFlags, Bool, PointerLockReleaseReason?)]) func onlyEscapeAndCommandEndALockByKeyAndCommandGoesOnToTheApp(
            type: NSEvent.EventType, key: CGKeyCode, modifiers: NSEvent.ModifierFlags, isConsumed: Bool, reason: PointerLockReleaseReason?
        ) throws
    {
        let press = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: key)
        try expect(#require(press), isConsumed: isConsumed, endsFor: reason)
    }

    @Test(arguments: [(.rightMouseDown, true, .rightClick), (.leftMouseDown, false, nil)] as [(NSEvent.EventType, Bool, PointerLockReleaseReason?)]) func aRightClickEndsALockAndReachesNothingElse(
        type: NSEvent.EventType, isConsumed: Bool, reason: PointerLockReleaseReason?
    ) throws {
        let click = NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        try expect(#require(click), isConsumed: isConsumed, endsFor: reason)
    }

    private func expect(_ event: NSEvent, isConsumed: Bool, endsFor reason: PointerLockReleaseReason?, sourceLocation: SourceLocation = #Testing::sourceLocation) {
        let lock = PointerLock(driver: RecordedCursor().driver())
        lock.lock(onDelta: { _, _ in })
        #expect(lock.handleEvent(event) == isConsumed, sourceLocation: sourceLocation)
        #expect(lock.lastReleaseReason == reason, sourceLocation: sourceLocation)
        #expect(lock.isLocked == (reason == nil), sourceLocation: sourceLocation)
    }

    // --- [REFUSALS]

    @Test(
        arguments: [
            (.success(false), nil, .success, .active, .sessionUnavailable), (.failure(failure), nil, .success, .active, .sessionObservationFailed(failure)),
            (.success(true), failure, .success, .active, .sessionObservationFailed(failure)), (.success(true), nil, .failure, .active, .associationFailed(.failure)),
            (.success(true), nil, .success, .paused, .activityPaused)
        ] as [(Result<Bool, DesktopError>, DesktopError?, CGError, RenderActivity, PointerLockReleaseReason)]) func aRefusedLockLeavesTheCursorInViewAndSaysWhy(
            available: Result<Bool, DesktopError>, registrationFailure: DesktopError?, association: CGError, activity: RenderActivity, reason: PointerLockReleaseReason
        )
    {
        let cursor = RecordedCursor()
        (cursor.available, cursor.registrationFailure, cursor.association) = (available, registrationFailure, association)
        var reasons: [PointerLockReleaseReason] = []
        let isLocked = PointerLock(driver: cursor.driver()).lock(activity: activity, onDelta: { _, _ in }, onRelease: { reasons.append($0) })
        #expect(!isLocked)
        expectNoDifference(reasons, [reason])
        #expect(!cursor.operations.contains(.hide))
    }

    @Test func onlyTheLockThatHoldsTheCursorCanGiveItToAnother() {
        let coordinator = PointerCaptureCoordinator()
        let locks = (0..<2).map { _ in PointerLock(driver: RecordedCursor().driver()) }
        let claimed = locks.map { lock in coordinator.claim(lock) }
        let claimedAfterRelease = [1, 0].map { index in
            coordinator.release(locks[index])
            return coordinator.claim(locks[1])
        }
        expectNoDifference(claimed + claimedAfterRelease, [true, false, false, true])
    }
}
