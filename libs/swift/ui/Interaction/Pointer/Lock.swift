public import AppKit
internal import Appearance
public import CoreGraphics
internal import Desktop
public import Foundation
internal import KeyLayout
public import Motion
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum LockReleaseReason: Equatable, Hashable, Sendable {
    case userAction
    case escapeKey
    case commandModifier
    case rightClick
    case windowResigned
    case applicationResigned
    case occluded
    case activityPaused
    case sessionUnavailable
    case viewDetached
    case associationFailed(CGError)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct LockDelta: Equatable, Sendable {
    public let delta: CGVector
    public let timestamp: TimeInterval
    public let frameDuration: TimeInterval

    public init(delta: CGVector, timestamp: TimeInterval, frameDuration: TimeInterval) {
        self.delta = delta
        self.timestamp = timestamp
        self.frameDuration = frameDuration
    }
}

public struct LockDriver: Sendable {
    public static let system = Self(
        associateCursor: { connected in CGAssociateMouseAndMouseCursorPosition(connected ? 1 : 0) },
        hideCursor: { MainActor.assumeIsolated { NSCursor.hide() } },
        unhideCursor: { MainActor.assumeIsolated { NSCursor.unhide() } },
        readDelta: {
            let delta = CGGetLastMouseDelta()
            return (delta.x, delta.y)
        },
        isSessionAvailable: defaultSessionAvailable,
        sessionAvailabilityChanges: systemSessionChanges,
    )

    public let associateCursor: @MainActor @Sendable (Bool) -> CGError
    public let hideCursor: @MainActor @Sendable () -> Void
    public let unhideCursor: @MainActor @Sendable () -> Void
    public let readDelta: @MainActor @Sendable () -> (x: Int32, y: Int32)
    public let isSessionAvailable: @MainActor @Sendable () -> Bool
    public let sessionAvailabilityChanges: @Sendable () -> AsyncStream<Bool>

    public init(
        associateCursor: @escaping @MainActor @Sendable (Bool) -> CGError,
        hideCursor: @escaping @MainActor @Sendable () -> Void,
        unhideCursor: @escaping @MainActor @Sendable () -> Void,
        readDelta: @escaping @MainActor @Sendable () -> (x: Int32, y: Int32),
        isSessionAvailable: (@MainActor @Sendable () -> Bool)? = nil,
        sessionAvailabilityChanges: (@Sendable () -> AsyncStream<Bool>)? = nil,
    ) {
        self.associateCursor = associateCursor
        self.hideCursor = hideCursor
        self.unhideCursor = unhideCursor
        self.readDelta = readDelta
        self.isSessionAvailable = isSessionAvailable ?? Self.defaultSessionAvailable
        self.sessionAvailabilityChanges = sessionAvailabilityChanges ?? Self.systemSessionChanges
    }

    @MainActor
    private static func defaultSessionAvailable() -> Bool {
        LoginSession.current().availability == .available
    }

    private static func systemSessionChanges() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            for await session in LoginSession.changes() {
                continuation.yield(session.availability == .available)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            task.cancel()
        }
        return stream
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class Lock {
    // --- [STATE]

    public private(set) var isLocked = false
    public private(set) var lastReleaseReason: LockReleaseReason?

    @ObservationIgnored private let driver: LockDriver
    @ObservationIgnored private var isCursorHidden = false
    @ObservationIgnored private var isCursorDisassociated = false
    @ObservationIgnored private var pacer: FramePacer?
    @ObservationIgnored private var localMonitor: Any?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var sessionTask: Task<Void, Never>?
    @ObservationIgnored private var onDelta: (@MainActor (LockDelta) -> Void)?
    @ObservationIgnored private var onRelease: (@MainActor (LockReleaseReason) -> Void)?

    public init(driver: LockDriver = .system) {
        self.driver = driver
    }

    isolated deinit {
        teardown(reason: nil)
    }

    // --- [CONTROL]

    @discardableResult
    public func lock(
        on view: NSView? = nil,
        window: NSWindow? = nil,
        activity: RenderActivity = .active,
        onDelta: @escaping @MainActor (LockDelta) -> Void,
        onRelease: (@MainActor (LockReleaseReason) -> Void)? = nil,
    ) -> Bool {
        func fail(_ reason: LockReleaseReason) -> Bool {
            lastReleaseReason = reason
            onRelease?(reason)
            return false
        }

        if isLocked { unlock(reason: .userAction) }

        guard !activity.isPaused else { return fail(.activityPaused) }
        let targetWindow = window ?? (unsafe view?.window)
        guard driver.isSessionAvailable() else { return fail(.sessionUnavailable) }
        if let targetWindow, !targetWindow.isVisible || !targetWindow.occlusionState.contains(.visible) {
            return fail(.occluded)
        }
        let associationStatus = driver.associateCursor(false)
        guard associationStatus == .success else { return fail(.associationFailed(associationStatus)) }

        isCursorDisassociated = true
        driver.hideCursor()
        isCursorHidden = true
        _ = driver.readDelta()
        isLocked = true
        self.onDelta = onDelta
        self.onRelease = onRelease

        installMonitors(for: targetWindow)
        startSessionMonitor()
        startFramePacer(view: view, screen: targetWindow?.screen ?? NSScreen.main, activity: activity)
        return true
    }

    public func updateActivity(_ activity: RenderActivity) {
        switch activity {
            case .paused: unlock(reason: .activityPaused)
            case .active, .throttled: pacer?.updateActivity(activity)
        }
    }

    public func unlock(reason: LockReleaseReason = .userAction) {
        guard isLocked else { return }
        teardown(reason: reason)
    }

    @discardableResult
    public func handleEvent(_ event: NSEvent) -> Bool {
        guard isLocked else { return false }
        let escapeCode = UInt16(Key.Special.escape.codes.key)
        switch event.type {
            case .keyDown where event.keyCode == escapeCode:
                unlock(reason: .escapeKey)
                return true
            case .flagsChanged where event.modifierFlags.contains(.command):
                unlock(reason: .commandModifier)
                return false
            case .rightMouseDown:
                unlock(reason: .rightClick)
                return true
            default:
                return false
        }
    }

    // --- [LIFECYCLE]

    private func startFramePacer(view: NSView?, screen: NSScreen?, activity: RenderActivity) {
        let pacer = FramePacer(activity: activity) { [weak self] tick in
            self?.stepFrame(timestamp: tick.timestamp, duration: tick.duration)
        }
        switch (view, screen) {
            case (let view?, _): pacer.attach(to: view)
            case (nil, let screen?): pacer.attach(to: screen)
            case (nil, nil): break
        }
        self.pacer = pacer
    }

    private func stepFrame(timestamp: TimeInterval, duration: TimeInterval) {
        guard isLocked else { return }
        let delta = driver.readDelta()
        guard delta.x != 0 || delta.y != 0 else { return }
        let sample = LockDelta(
            delta: CGVector(dx: CGFloat(delta.x), dy: CGFloat(delta.y)),
            timestamp: timestamp,
            frameDuration: duration,
        )
        onDelta?(sample)
    }

    private func installMonitors(for window: NSWindow?) {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            return handleEvent(event) ? nil : event
        }
        let center = NotificationCenter.default
        let app = NSApplication.shared
        let appObserver = center.addObserver(of: app, for: .willResignActive) { [weak self] _ in
            self?.unlock(reason: .applicationResigned)
        }
        let windowObservers: [NotificationCenter.ObservationToken] =
            window.map { window in
                [
                    center.addObserver(of: window, for: .didResignKey) { [weak self] _ in self?.unlock(reason: .windowResigned) },
                    center.addObserver(of: window, for: .willClose) { [weak self] _ in self?.unlock(reason: .windowResigned) },
                    center.addObserver(of: window, for: .willMiniaturize) { [weak self] _ in self?.unlock(reason: .occluded) },
                    center.addObserver(of: window, for: .didChangeOcclusionState) { [weak self, weak window] _ in
                        if window?.isVisible != true || window?.occlusionState.contains(.visible) != true {
                            self?.unlock(reason: .occluded)
                        }
                    },
                ]
            } ?? []
        observers = [appObserver] + windowObservers
    }

    private func startSessionMonitor() {
        sessionTask?.cancel()
        let changes = driver.sessionAvailabilityChanges
        sessionTask = Task { [weak self] in
            for await isAvailable in changes() {
                guard !Task.isCancelled, !isAvailable else { continue }
                self?.unlock(reason: .sessionUnavailable)
                break
            }
        }
    }

    private func teardown(reason: LockReleaseReason?) {
        let releaseCallback = reason.flatMap { _ in onRelease }
        isLocked = false
        pacer?.stop()
        pacer = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        observers.removeAll()
        sessionTask?.cancel()
        sessionTask = nil
        onDelta = nil
        onRelease = nil
        if isCursorDisassociated {
            isCursorDisassociated = false
            _ = driver.associateCursor(true)
        }
        if isCursorHidden {
            isCursorHidden = false
            driver.unhideCursor()
        }
        if let reason {
            lastReleaseReason = reason
            releaseCallback?(reason)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func pointerLock(
        isLocked: Binding<Bool>,
        hint: Text? = nil,
        onDelta: @escaping @MainActor (LockDelta) -> Void,
        onRelease: (@MainActor (LockReleaseReason) -> Void)? = nil,
    ) -> some View {
        modifier(PointerLockModifier(isLocked: isLocked, hint: hint, onDelta: onDelta, onRelease: onRelease))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct PointerLockModifier: ViewModifier {
    @Binding var isLocked: Bool
    let hint: Text?
    let onDelta: @MainActor (LockDelta) -> Void
    let onRelease: (@MainActor (LockReleaseReason) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.theme) private var theme
    @State private var lock = Lock()
    @State private var host = LockHostBox()

    func body(content: Content) -> some View {
        content
            .background {
                LockHostRepresentable(lock: lock, host: host) {
                    syncLock(isLocked && isEnabled)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay(alignment: .top) {
                if let hint, lock.isLocked {
                    hint
                        .font(theme.typography.caption)
                        .foregroundStyle(theme.colors.primary)
                        .padding(.horizontal, theme.spacing.sm)
                        .padding(.vertical, theme.spacing.xs)
                        .surface(.panel, in: Capsule())
                        .padding(theme.spacing.sm)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.scaleFade(scale: 0.96).respectingPolicy(motionPolicy))
                }
            }
            .animation(theme.motion.animation(for: .micro, policy: motionPolicy), value: lock.isLocked)
            .onChange(of: isLocked && isEnabled, initial: true) { _, shouldLock in
                syncLock(shouldLock)
            }
            .onChange(of: renderActivity) { _, activity in
                lock.updateActivity(activity)
            }
            .onDisappear {
                lock.unlock(reason: .viewDetached)
                if isLocked { isLocked = false }
            }
    }

    private func syncLock(_ shouldLock: Bool) {
        switch (shouldLock, lock.isLocked) {
            case (true, false):
                guard let view = host.view, unsafe view.window != nil else { return }
                let started = lock.lock(
                    on: view,
                    activity: renderActivity,
                    onDelta: onDelta,
                    onRelease: { reason in
                        if isLocked { isLocked = false }
                        onRelease?(reason)
                    },
                )
                if !started, isLocked { isLocked = false }
            case (false, true):
                lock.unlock(reason: .userAction)
            case (true, true), (false, false):
                break
        }
    }
}

@MainActor
private final class LockHostBox {
    weak var view: LockHostView?
}

@MainActor
private final class LockHostView: NSView {
    weak var lock: Lock?
    var onAttachWindow: (@MainActor () -> Void)?

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== (unsafe window) { lock?.unlock(reason: .viewDetached) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if unsafe window != nil { onAttachWindow?() }
    }

    override func viewDidHide() {
        lock?.unlock(reason: .occluded)
        super.viewDidHide()
    }
}

private struct LockHostRepresentable: NSViewRepresentable {
    let lock: Lock
    let host: LockHostBox
    let onAttachWindow: @MainActor () -> Void

    func makeNSView(context _: Context) -> LockHostView {
        let view = LockHostView()
        view.lock = lock
        view.onAttachWindow = onAttachWindow
        host.view = view
        return view
    }

    func updateNSView(_ view: LockHostView, context _: Context) {
        view.lock = lock
        view.onAttachWindow = onAttachWindow
        host.view = view
    }

    static func dismantleNSView(_ view: LockHostView, coordinator _: Void) {
        view.onAttachWindow = nil
        view.lock?.unlock(reason: .viewDetached)
        view.lock = nil
    }
}
