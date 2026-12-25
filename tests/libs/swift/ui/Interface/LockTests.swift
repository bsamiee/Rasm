internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Keyboard
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private final class RecordedCursor {
    enum Operation: Equatable {
        case associate(Bool)
        case hide
        case unhide
    }

    var operations: [Operation] = []
    var association: CGError = .success
    var available = true
    var delta: (x: Int32, y: Int32) = (0, 0)

    func driver(changes: AsyncStream<Bool>? = nil) -> PointerLockDriver {
        PointerLockDriver(
            events: .owner,
            associateCursor: { connected in
                self.operations.append(.associate(connected))
                return self.association
            }, hideCursor: { self.operations.append(.hide) }, unhideCursor: { self.operations.append(.unhide) }, readDelta: { exchange(&self.delta, with: (0, 0)) },
            isSessionAvailable: { self.available }, sessionAvailabilityChanges: changes.map { stream in { @Sendable in stream } })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct LockTests {
    @Test func lockDiscardsPreexistingMotionDeliversEachFrameOnceAndBalancesCursorOwnership() {
        let cursor = RecordedCursor()
        cursor.delta = (90, -30)
        var reasons: [PointerLockReleaseReason] = []
        var motion: [CGVector] = []
        do {
            let lock = PointerLock(driver: cursor.driver())
            let tick = FrameTick(timestamp: 1, targetTimestamp: 1.01, duration: 0.01, elapsed: 0.01, targetHz: 100)
            let acquired = lock.lock(onDelta: { delta, _ in motion.append(delta) }, onRelease: { reasons.append($0) })
            #expect(acquired)
            lock.stepFrame(tick)
            cursor.delta = (3, -2)
            lock.stepFrame(tick)
            lock.stepFrame(tick)
            expectNoDifference(motion, [CGVector(dx: 3, dy: -2)])
            lock.unlock()
            lock.unlock()
            expectNoDifference(reasons, [.userAction])
            let reacquired = lock.lock(onDelta: { _, _ in })
            #expect(reacquired)
        }
        let balanced: [RecordedCursor.Operation] = [.associate(false), .hide, .associate(true), .unhide]
        expectNoDifference(cursor.operations, balanced + balanced)
    }

    @Test func escapeAndRightClickAreConsumedWhileCommandIsForwarded() throws {
        let lock = PointerLock(driver: RecordedCursor().driver())
        func check(_ event: NSEvent?, consumed: Bool, reason: PointerLockReleaseReason) throws {
            let input = try #require(event)
            let acquired = lock.lock(onDelta: { _, _ in })
            #expect(acquired)
            expectNoDifference(lock.handleEvent(input), consumed)
            #expect(!lock.isLocked)
            expectNoDifference(lock.lastReleaseReason, reason)
        }
        try check(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: UInt16(Key.Special.escape.codes.key)), consumed: true, reason: .escapeKey)
        try check(
            NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: .command, timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: 0), consumed: false, reason: .commandModifier)
        try check(
            NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1), consumed: true,
            reason: .rightClick)
    }

    @Test func rejectedLocksNeverHideTheCursorAndPausingReleasesAnActiveLock() {
        let cursor = RecordedCursor()
        let lock = PointerLock(driver: cursor.driver())
        var reasons: [PointerLockReleaseReason] = []
        func acquire(_ activity: RenderActivity = .active) -> Bool { lock.lock(activity: activity, onDelta: { _, _ in }, onRelease: { reasons.append($0) }) }

        cursor.available = false
        expectNoDifference(acquire(), false)
        cursor.available = true
        cursor.association = .failure
        expectNoDifference(acquire(), false)
        cursor.association = .success
        expectNoDifference(acquire(.paused), false)
        expectNoDifference(cursor.operations, [.associate(false)])

        expectNoDifference(acquire(), true)
        lock.updateActivity(.paused)
        #expect(!lock.isLocked)
        expectNoDifference(reasons, [.sessionUnavailable, .associationFailed(.failure), .activityPaused, .activityPaused])
        expectNoDifference(cursor.operations, [.associate(false), .associate(false), .hide, .associate(true), .unhide])
    }

    @Test func sessionLossReassociatesAndUnhidesTheCursorBeforeRelease() async {
        let cursor = RecordedCursor()
        let (stream, continuation) = AsyncStream<Bool>.makeStream()
        let lock = PointerLock(driver: cursor.driver(changes: stream))
        let reason = await withCheckedContinuation { release in
            let acquired = lock.lock(onDelta: { _, _ in }, onRelease: { release.resume(returning: $0) })
            #expect(acquired)
            continuation.yield(false)
            continuation.finish()
        }
        #expect(!lock.isLocked)
        expectNoDifference(cursor.operations, [.associate(false), .hide, .associate(true), .unhide])
        expectNoDifference(reason, .sessionUnavailable)
    }
}
