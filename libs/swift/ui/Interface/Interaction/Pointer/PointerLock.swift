public import AppKit
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Foundation
internal import Keyboard
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum PointerLockReleaseReason: Hashable, Sendable {
    case userAction
    case escapeKey
    case commandModifier
    case rightClick
    case windowResigned
    case applicationResigned
    case occluded
    case activityPaused
    case sessionUnavailable
    case cursorInUse
    case viewDetached
    case associationFailed(CGError)
    case sessionObservationFailed(DesktopError)
}

@MainActor @Observable public final class PointerLock {
    @MainActor private final class Session {
        weak var view: NSView?
        weak var window: NSWindow?
        private let followsView: Bool
        let onDelta: @MainActor (CGVector, FrameTick) -> Void
        let onRelease: (@MainActor (PointerLockReleaseReason) -> Void)?

        var mouseMoves: MouseMoveDelivery?
        var pacer: FramePacer?
        var localMonitor: EventMonitor?
        var escape: EventMonitor?
        var windowObservation: WindowObservation?
        var applicationObservation: NotificationCenter.ObservationToken?
        var availabilityTask: Task<Void, Never>?
        private var motion = CGVector.zero

        init(view: NSView?, window: NSWindow?, onDelta: @escaping @MainActor (CGVector, FrameTick) -> Void, onRelease: (@MainActor (PointerLockReleaseReason) -> Void)?) {
            (self.onDelta, self.onRelease, self.view, self.window, followsView) = (onDelta, onRelease, view, window, view != nil)
        }

        var interruption: PointerLockReleaseReason? {
            switch window {
            case _ where followsView && (view == nil || window == nil || (unsafe view?.window) !== window): .viewDetached
            case let window? where !window.isVisible || !window.occlusionState.contains(.visible) || !window.isOnActiveSpace: .occluded
            case .some, nil: nil
            }
        }

        func response(to event: NSEvent) -> (release: PointerLockReleaseReason?, isConsumed: Bool, motion: CGVector) {
            switch event.type {
            case _ where window != nil && (event.window ?? NSApp?.keyWindow) !== window: (.windowResigned, false, .zero)
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: (nil, false, CGVector(dx: event.deltaX, dy: event.deltaY))
            case .flagsChanged where event.modifierFlags.contains(.command), .keyDown where event.modifierFlags.contains(.command): (.commandModifier, false, .zero)
            case .keyDown where event.keyCode == Key.Special.escape.codes.key && event.isUnmodified: (.escapeKey, true, .zero)
            case .rightMouseDown: (.rightClick, true, .zero)
            default: (nil, false, .zero)
            }
        }

        func accumulate(_ delta: CGVector) { motion = CGVector(dx: motion.dx + delta.dx, dy: motion.dy + delta.dy).finiteOrZero }
        func takeMotion() -> CGVector { exchange(&motion, with: .zero) }

        func stop() {
            pacer.take()?.stop()
            localMonitor.take()?.cancel()
            escape.take()?.cancel()
            windowObservation = nil
            applicationObservation = nil
            availabilityTask.take()?.cancel()
            mouseMoves = nil
        }
    }

    public private(set) var lastReleaseReason: PointerLockReleaseReason?

    @ObservationIgnored private let driver: PointerLockDriver

    private var session: Session?

    public convenience init() { self.init(driver: .system) }
    init(driver: PointerLockDriver) { self.driver = driver }

    isolated deinit { end(session, reason: nil) }

    public var isLocked: Bool { session != nil }

    // --- [LOCKING]

    @discardableResult public func lock(
        on view: NSView? = nil, window: NSWindow? = nil, activity: RenderActivity = .active, onDelta: @escaping @MainActor (CGVector, FrameTick) -> Void,
        onRelease: (@MainActor (PointerLockReleaseReason) -> Void)? = nil
    ) -> Bool {
        unlock(reason: .userAction)
        let active = Session(view: view, window: window ?? (unsafe view?.window), onDelta: onDelta, onRelease: onRelease)
        let isClaimed = !activity.isPaused && active.interruption == nil && session == nil && driver.coordinator?.claim(self) != false
        let refusal = activity.isPaused ? .activityPaused : active.interruption ?? (isClaimed ? observeSession(for: active) : .cursorInUse)
        let association = refusal == nil ? driver.associateCursor(false) : .success
        switch refusal ?? (association == .success ? nil : .associationFailed(association)) {
        case let reason?:
            active.stop()
            (isClaimed ? driver.coordinator : nil)?.release(self)
            lastReleaseReason = reason
            onRelease?(reason)
            return false
        case nil:
            driver.hideCursor()
            session = active
            _ = driver.readDelta?()
            (driver.events == .appKit ? attachInput : nil)?(active, activity)
            return session === active
        }
    }

    public func updateActivity(_ activity: RenderActivity) {
        switch activity {
        case .paused: unlock(reason: .activityPaused)
        case .active, .throttled: session?.pacer?.activity = activity
        }
    }

    public func unlock(reason: PointerLockReleaseReason = .userAction) { end(session, reason: reason) }

    private func observeSession(for active: Session) -> PointerLockReleaseReason? {
        do throws(DesktopError) {
            let changes = try driver.sessionInvalidations?()
            active.availabilityTask = changes.map { changes in end(active, on: changes) }
            return driver.unavailability
        } catch { return .sessionObservationFailed(error) }
    }

    private func end(_ active: Session, on changes: some AsyncSequence<Void, Never> & Sendable) -> Task<Void, Never> {
        Task { [weak self, weak active] in await changes.forEach { _ in self?.driver.unavailability.map { self?.end(active, reason: $0) } } }
    }

    private func attachInput(to active: Session, activity: RenderActivity) {
        let pacer = FramePacer(activity: activity) { [weak self, weak active] tick in active.map { self?.step($0, at: tick) } }
        let pointer = NSEvent.mouseLocation
        let view = active.view ?? active.window?.contentView
        let screen = view == nil ? NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main : nil
        view.map { pacer.attach(to: $0) }
        screen.map { pacer.attach(to: $0) }
        active.pacer = pacer
        active.mouseMoves = driver.readDelta == nil ? (active.window ?? NSApp?.keyWindow).map(MouseMoveDelivery.acquire) : nil
        installMonitors(for: active.window, session: active)
        end(pacer.isAttached ? nil : active, reason: .sessionUnavailable)
    }

    private func installMonitors(for window: NSWindow?, session active: Session) {
        let controls: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .rightMouseDown]
        let motion: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let receive: @MainActor (NSEvent) -> Bool = { [weak self, weak active] event in active != nil && self?.session === active && self?.handleEvent(event) == true }
        active.escape = window.map { EventMonitor.escape(in: $0, since: ProcessInfo.processInfo.systemUptime, for: .pointerLock, cancel: receive) }
        active.localMonitor = EventMonitor.local(matching: driver.readDelta == nil ? controls.union(motion) : controls) { [weak active] event in
            let isRouted = active?.escape != nil && event.type == .keyDown && event.keyCode == Key.Special.escape.codes.key && event.isUnmodified
            return !isRouted && receive(event) ? nil : event
        }
        let release: @MainActor (PointerLockReleaseReason) -> Void = { [weak self, weak active] reason in self?.end(active, reason: reason) }
        active.applicationObservation = NotificationCenter.default.addObserver(for: NSApplication.WillResignActiveMessage.self) { _ in release(.applicationResigned) }
        active.windowObservation = window.map { window in
            WindowObservation(
                for: window,
                onInterruption: { interruption in
                    switch interruption {
                    case .window: release(.windowResigned)
                    case .visibility, .display: release(.occluded)
                    case .application: release(.applicationResigned)
                    }
                })
        }
    }

    private func end(_ ending: Session?, reason: PointerLockReleaseReason?) {
        let active = ending === session ? session.take() : nil
        active.map { active in
            active.stop()
            let association = driver.associateCursor(true)
            driver.unhideCursor()
            driver.coordinator?.release(self)
            let resolved = reason.map { association == .success ? $0 : .associationFailed(association) }
            lastReleaseReason = resolved ?? lastReleaseReason
            resolved.map { active.onRelease?($0) }
        }
    }

    // --- [INPUT]

    @discardableResult public func handleEvent(_ event: NSEvent) -> Bool {
        let response = session?.response(to: event)
        session?.accumulate(response?.motion ?? .zero)
        response?.release.map { unlock(reason: $0) }
        return response?.isConsumed == true
    }

    public func stepFrame(_ tick: FrameTick) { session.map { step($0, at: tick) } }

    private func step(_ active: Session, at tick: FrameTick) {
        active.interruption.map { end(active, reason: $0) }
        let accumulated = active.takeMotion()
        let measured = (session === active ? driver.readDelta : nil).map { read in read() }.map { CGVector(dx: CGFloat($0.x), dy: CGFloat($0.y)) }
        let delta = session === active ? measured ?? accumulated : .zero
        (delta == .zero ? nil : active.onDelta)?(delta, tick)
    }
}

struct PointerLockDriver: Sendable {
    @MainActor static let system = Self(
        associateCursor: { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) }, hideCursor: { NSCursor.hide() }, unhideCursor: { NSCursor.unhide() }, coordinator: .shared)

    let coordinator: PointerCaptureCoordinator?
    let events: PointerEventSource
    let associateCursor: @MainActor @Sendable (Bool) -> CGError
    let hideCursor: @MainActor @Sendable () -> Void
    let unhideCursor: @MainActor @Sendable () -> Void
    let readDelta: (@MainActor @Sendable () -> (x: Int32, y: Int32))?
    let isSessionAvailable: @MainActor @Sendable () throws(DesktopError) -> Bool
    let sessionInvalidations: (@Sendable () throws(DesktopError) -> any AsyncSequence<Void, Never> & Sendable)?

    init(
        events: PointerEventSource = .appKit, associateCursor: @escaping @MainActor @Sendable (Bool) -> CGError, hideCursor: @escaping @MainActor @Sendable () -> Void,
        unhideCursor: @escaping @MainActor @Sendable () -> Void, readDelta: (@MainActor @Sendable () -> (x: Int32, y: Int32))? = nil,
        isSessionAvailable: (@MainActor @Sendable () throws(DesktopError) -> Bool)? = nil,
        sessionInvalidations: (@Sendable () throws(DesktopError) -> any AsyncSequence<Void, Never> & Sendable)? = nil, coordinator: PointerCaptureCoordinator? = nil
    ) {
        self.coordinator = coordinator
        self.events = events
        self.associateCursor = associateCursor
        self.hideCursor = hideCursor
        self.unhideCursor = unhideCursor
        self.readDelta = readDelta
        let read: @MainActor @Sendable () throws(DesktopError) -> Bool = { () throws(DesktopError) -> Bool in
            switch events {
            case .owner: true
            case .appKit: try LoginSession.currentAvailability() == .available
            }
        }
        let observe: @Sendable () throws(DesktopError) -> any AsyncSequence<Void, Never> & Sendable = { () throws(DesktopError) -> any AsyncSequence<Void, Never> & Sendable in
            try LoginSession.systemEvents()
        }
        self.isSessionAvailable = isSessionAvailable ?? read
        self.sessionInvalidations = sessionInvalidations ?? (events == .owner ? nil : observe)
    }

    @MainActor var unavailability: PointerLockReleaseReason? {
        do throws(DesktopError) { return try isSessionAvailable() ? nil : .sessionUnavailable } catch { return .sessionObservationFailed(error) }
    }
}

@MainActor final class PointerCaptureCoordinator {
    static let shared = PointerCaptureCoordinator()

    private weak var activeOwner: PointerLock?

    func claim(_ owner: PointerLock) -> Bool {
        activeOwner = activeOwner ?? owner
        return activeOwner === owner
    }

    func release(_ owner: PointerLock) { activeOwner = activeOwner === owner ? nil : activeOwner }
}

private struct PointerLockModifier<Outline: Shape>: ViewModifier {
    @Binding var isLocked: Bool

    let hint: Text?
    let alignment: Alignment
    let surface: SurfaceStyle.Tier?
    let outline: Outline
    let onDelta: @MainActor (CGVector, FrameTick) -> Void
    let onRelease: (@MainActor (PointerLockReleaseReason) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.theme) private var theme

    @State private var lock = PointerLock()
    @State private var host = ViewReference()

    private var wantsLock: Bool { isLocked && isEnabled }

    func body(content: Content) -> some View {
        content.windowAnchor { view, window in
            let arrives = host.view == nil && window != nil
            host.view = window == nil ? nil : view
            (arrives ? sync : nil)?()
            (window == nil ? lock.unlock : nil)?((unsafe view.window) == nil ? .viewDetached : .occluded)
        }.background {
            Color.clear.observeWindow(onEvent: { event, _ in ([.becameKey, .changedOcclusion, .deminiaturized, .activeSpaceChanged, .didEndSheet].contains(event) ? sync : nil)?() }).allowsHitTesting(
                false
            ).accessibilityHidden(true)
        }.suppressesPointerHover(lock.isLocked).overlay(alignment: alignment) {
            (lock.isLocked ? hint : nil).map { hint in
                hint.font(theme.typography.caption).foregroundStyle(theme.colors.primary).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(surface, in: outline)
                    .padding(theme.spacing.sm).allowsHitTesting(false).accessibilityHidden(true).transition(.scale(theme.motion.scaleFadeFactor).combined(with: .opacity).respectingPolicy())
            }
        }.motionAnimation(.micro, value: lock.isLocked).onChange(of: wantsLock, initial: true) { sync() }.onChange(of: renderActivity) { _, activity in lock.updateActivity(activity) }.onDisappear {
            lock.unlock(reason: .viewDetached)
            isLocked = false
        }
    }

    private func sync() {
        let isShown = (unsafe host.view?.window).map { window in window.isVisible && window.isOnActiveSpace && window.occlusionState.contains(.visible) && !window.isBlockedByModalInput } == true
        let target = wantsLock && isShown && !lock.isLocked ? host.view : nil
        (wantsLock || !lock.isLocked ? nil : lock.unlock)?(.userAction)
        target.map { view in
            _ = lock.lock(
                on: view, activity: renderActivity, onDelta: onDelta,
                onRelease: { reason in
                    isLocked = false
                    onRelease?(reason)
                })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func pointerLock(
        isLocked: Binding<Bool>, hint: Text? = nil, alignment: Alignment = .top, surface: SurfaceStyle.Tier? = .panel, in outline: some Shape = Capsule(),
        onDelta: @escaping @MainActor (CGVector, FrameTick) -> Void, onRelease: (@MainActor (PointerLockReleaseReason) -> Void)? = nil
    ) -> some View { modifier(PointerLockModifier(isLocked: isLocked, hint: hint, alignment: alignment, surface: surface, outline: outline, onDelta: onDelta, onRelease: onRelease)) }
}
