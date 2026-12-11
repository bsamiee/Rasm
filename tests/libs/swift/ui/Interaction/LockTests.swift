internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import KeyLayout
internal import Motion
internal import Interaction
internal import Synchronization
internal import Testing

// --- [SERVICES] ------------------------------------------------------------------------

private final class RecordedLockState: Sendable {
    let associations = Mutex<[Bool]>([])
    let hideCount = Mutex(0)
    let unhideCount = Mutex(0)
    let associationResult = Mutex<CGError>(.success)
    let sessionAvailable = Mutex(true)
    let delta = Mutex<(x: Int32, y: Int32)>((0, 0))

    var driver: LockDriver {
        LockDriver(
            associateCursor: { connected in
                self.associations.withLock { values in values.append(connected) }
                return self.associationResult.withLock { status in status }
            },
            hideCursor: {
                self.hideCount.withLock { count in count += 1 }
            },
            unhideCursor: {
                self.unhideCount.withLock { count in count += 1 }
            },
            readDelta: {
                self.delta.withLock { value in value }
            },
            isSessionAvailable: {
                self.sessionAvailable.withLock { available in available }
            },
            sessionAvailabilityChanges: {
                AsyncStream { continuation in continuation.finish() }
            },
        )
    }
}

private func makeKeyDownEvent(keyCode: UInt16) -> NSEvent? {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 1.0,
        windowNumber: 0,
        context: nil,
        characters: "",
        charactersIgnoringModifiers: "",
        isARepeat: false,
        keyCode: keyCode,
    )
}

private func makeFlagsChangedEvent(modifiers: NSEvent.ModifierFlags) -> NSEvent? {
    NSEvent.keyEvent(
        with: .flagsChanged,
        location: .zero,
        modifierFlags: modifiers,
        timestamp: 1.0,
        windowNumber: 0,
        context: nil,
        characters: "",
        charactersIgnoringModifiers: "",
        isARepeat: false,
        keyCode: 0,
    )
}

private func makeRightMouseDownEvent() -> NSEvent? {
    NSEvent.mouseEvent(
        with: .rightMouseDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 1.0,
        windowNumber: 0,
        context: nil,
        eventNumber: 1,
        clickCount: 1,
        pressure: 1,
    )
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
@MainActor
struct LockTests {
    @Test
    func lockBalancesCursorHideAndAssociationAcrossUnlockAndDeinit() {
        let recorded = RecordedLockState()
        var reasons: [LockReleaseReason] = []

        do {
            let lock = Lock(driver: recorded.driver)
            let acquired = lock.lock(
                onDelta: { _ in },
                onRelease: { reason in reasons.append(reason) },
            )
            #expect(acquired)
            #expect(lock.isLocked)
            expectNoDifference(recorded.associations.withLock { values in values }, [false])
            expectNoDifference(recorded.hideCount.withLock { count in count }, 1)
            expectNoDifference(recorded.unhideCount.withLock { count in count }, 0)

            lock.unlock(reason: .userAction)
            lock.unlock(reason: .userAction)
            #expect(!lock.isLocked)
            expectNoDifference(lock.lastReleaseReason, .userAction)
            expectNoDifference(reasons, [.userAction])
            expectNoDifference(recorded.associations.withLock { values in values }, [false, true])
            expectNoDifference(recorded.unhideCount.withLock { count in count }, 1)

            let reacquired = lock.lock(
                onDelta: { _ in },
                onRelease: { reason in reasons.append(reason) },
            )
            #expect(reacquired)
        }

        expectNoDifference(recorded.associations.withLock { values in values }, [false, true, false, true])
        expectNoDifference(recorded.hideCount.withLock { count in count }, 2)
        expectNoDifference(recorded.unhideCount.withLock { count in count }, 2)
    }

    @Test
    func lockReleasesOnEscapeCommandModifierAndRightClick() throws {
        let recorded = RecordedLockState()
        let lock = Lock(driver: recorded.driver)

        let escapeEvent = try #require(makeKeyDownEvent(keyCode: UInt16(Key.Special.escape.codes.key)))
        let lockedForEscape = lock.lock(onDelta: { _ in })
        #expect(lockedForEscape)
        #expect(lock.handleEvent(escapeEvent))
        #expect(!lock.isLocked)
        expectNoDifference(lock.lastReleaseReason, .escapeKey)

        let commandEvent = try #require(makeFlagsChangedEvent(modifiers: .command))
        let lockedForCommand = lock.lock(onDelta: { _ in })
        #expect(lockedForCommand)
        #expect(!lock.handleEvent(commandEvent))
        #expect(!lock.isLocked)
        expectNoDifference(lock.lastReleaseReason, .commandModifier)

        let rightClickEvent = try #require(makeRightMouseDownEvent())
        let lockedForRightClick = lock.lock(onDelta: { _ in })
        #expect(lockedForRightClick)
        #expect(lock.handleEvent(rightClickEvent))
        expectNoDifference(lock.lastReleaseReason, .rightClick)
    }

    @Test
    func lockRejectsUnavailableSessionAssociationFailureAndPausedActivity() {
        let recorded = RecordedLockState()
        recorded.sessionAvailable.withLock { available in available = false }
        let lock = Lock(driver: recorded.driver)

        var released: LockReleaseReason?
        let blockedBySession = lock.lock(
            onDelta: { _ in },
            onRelease: { reason in released = reason },
        )
        #expect(!blockedBySession)
        expectNoDifference(recorded.hideCount.withLock { count in count }, 0)
        expectNoDifference(recorded.associations.withLock { values in values }, [])
        expectNoDifference(released, .sessionUnavailable)

        recorded.sessionAvailable.withLock { available in available = true }
        recorded.associationResult.withLock { status in status = .failure }
        let blockedByCG = lock.lock(
            onDelta: { _ in },
            onRelease: { reason in released = reason },
        )
        #expect(!blockedByCG)
        expectNoDifference(recorded.hideCount.withLock { count in count }, 0)
        expectNoDifference(released, .associationFailed(.failure))

        recorded.associationResult.withLock { status in status = .success }
        let blockedByActivity = lock.lock(activity: .paused, onDelta: { _ in }, onRelease: { released = $0 })
        #expect(!blockedByActivity)
        expectNoDifference(recorded.associations.withLock { $0 }, [false])
        expectNoDifference(recorded.hideCount.withLock { $0 }, 0)
        expectNoDifference(released, .activityPaused)

        let acquired = lock.lock(onDelta: { _ in }, onRelease: { released = $0 })
        #expect(acquired)
        lock.updateActivity(.paused)
        #expect(!lock.isLocked)
        expectNoDifference(recorded.associations.withLock { $0 }, [false, false, true])
        expectNoDifference(recorded.hideCount.withLock { $0 }, 1)
        expectNoDifference(recorded.unhideCount.withLock { $0 }, 1)
        expectNoDifference(released, .activityPaused)
    }

    @Test
    func lockReleasesAutomaticallyWhenSessionStreamDrops() async {
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let unhideCount = Mutex(0)
        let lock = Lock(
            driver: LockDriver(
                associateCursor: { _ in .success },
                hideCursor: {},
                unhideCursor: { unhideCount.withLock { count in count += 1 } },
                readDelta: { (0, 0) },
                isSessionAvailable: { true },
                sessionAvailabilityChanges: { stream },
            )
        )

        let releaseReason = await withCheckedContinuation { releasedContinuation in
            let locked = lock.lock(
                onDelta: { _ in },
                onRelease: { reason in releasedContinuation.resume(returning: reason) },
            )
            #expect(locked)
            continuation.yield(false)
            continuation.finish()
        }

        #expect(!lock.isLocked)
        expectNoDifference(unhideCount.withLock { count in count }, 1)
        expectNoDifference(releaseReason, .sessionUnavailable)
    }
}
