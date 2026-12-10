import AppKit
import AsyncAlgorithms
@unsafe @preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import KeyLayout
import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package struct LoginSession: Codable, Equatable, Sendable {
    package enum Availability: Equatable, Sendable {
        case available
        case notOnConsole
        case screenLocked
        case displayAsleep
    }

    package let onConsole: Bool
    package let locked: Bool
    package let asleep: Bool
    package let secureInput: Bool

    package init(onConsole: Bool, locked: Bool, asleep: Bool, secureInput: Bool) {
        (self.onConsole, self.locked, self.asleep, self.secureInput) = (onConsole, locked, asleep, secureInput)
    }

    package var availability: Availability {
        switch (onConsole, locked, asleep) {
            case (false, _, _): .notOnConsole
            case (true, true, _): .screenLocked
            case (true, false, true): .displayAsleep
            case (true, false, false): .available
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LoginSession {
    // --- [CONSTANTS]

    private static let screenIsLockedKey = "CGSSessionScreenIsLocked"
    private static let lockNotifications = [
        "com.apple.screenIsLocked" as CFString,
        "com.apple.screenIsUnlocked" as CFString,
    ]

    // --- [OBSERVERS]

    private final class DistributedWake: Sendable {
        private let continuation: AsyncStream<Void>.Continuation
        private let stopped = Atomic<Bool>(false)

        private static let callback: CFNotificationCallback = { _, observer, _, _, _ in
            guard let observer = unsafe observer else { return }
            let instance = unsafe Unmanaged<DistributedWake>.fromOpaque(observer).takeUnretainedValue()
            guard !instance.stopped.load(ordering: .acquiring) else { return }
            instance.continuation.yield()
        }

        init(_ names: [CFString], continuation: AsyncStream<Void>.Continuation) {
            self.continuation = continuation
            let center = CFNotificationCenterGetDistributedCenter()
            let refcon = unsafe Unmanaged.passUnretained(self).toOpaque()
            for name in names {
                unsafe CFNotificationCenterAddObserver(center, refcon, Self.callback, name, nil, .deliverImmediately)
            }
        }

        func stop() {
            guard !stopped.exchange(true, ordering: .acquiringAndReleasing) else { return }
            unsafe CFNotificationCenterRemoveEveryObserver(
                CFNotificationCenterGetDistributedCenter(),
                unsafe Unmanaged.passUnretained(self).toOpaque(),
            )
        }

        deinit {
            stop()
        }
    }

    // --- [QUERIES]

    package static func current() -> Self {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return Self(
            onConsole: session?[kCGSessionOnConsoleKey] as? Bool == true,
            locked: session?[Self.screenIsLockedKey] as? Bool == true,
            asleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
            secureInput: isSecureInputEnabled(),
        )
    }

    package static func changes() -> some AsyncSequence<Self, Never> & Sendable {
        changes(extraTriggers: [Void]().async)
    }

    package static func changes<S: AsyncSequence<Void, Never> & Sendable>(
        extraTriggers: S,
        read: @escaping @Sendable () -> Self = { Self.current() },
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let (activations, activation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let workspace: NotificationCenter = NSWorkspace.shared.notificationCenter
        let tokens: [NotificationCenter.ObservationToken] = [
            workspace.addObserver(for: NSWorkspace.SessionDidBecomeActiveMessage.self) { _ in activation.yield() },
            workspace.addObserver(for: NSWorkspace.SessionDidResignActiveMessage.self) { _ in activation.yield() },
        ]
        let wake = DistributedWake(Self.lockNotifications, continuation: activation)
        activation.onTermination = { _ in
            wake.stop()
            for token in tokens { workspace.removeObserver(token) }
        }
        let screens = merge(
            workspace.messages(for: NSWorkspace.ScreensDidSleepMessage.self).map { _ in () },
            workspace.messages(for: NSWorkspace.ScreensDidWakeMessage.self).map { _ in () },
            activations,
        )
        return chain([()].async, merge(screens, extraTriggers))
            .map { _ in read() }
            .removeDuplicates()
    }
}
