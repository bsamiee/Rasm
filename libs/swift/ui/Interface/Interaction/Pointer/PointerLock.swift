public import AppKit
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Foundation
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
        private let followsWindow: Bool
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
            followsWindow = window != nil
        }

        var interruption: PointerLockReleaseReason? {
            switch window {
            case _ where followsView && (view == nil || window == nil || (unsafe view?.window) !== window): .viewDetached
            case nil where followsWindow: .windowResigned
            case let window? where !window.isVisible || !window.occlusionState.contains(.visible) || !window.isOnActiveSpace: .occluded
            case .some, nil: nil
            }
        }

        func receive(_ event: NSEvent) -> PointerLockReleaseReason? {
            switch event.type {
            case _ where followsWindow && (window == nil || (event.window ?? NSApp?.keyWindow) !== window): return .windowResigned
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                motion = CGVector(dx: motion.dx + event.deltaX, dy: motion.dy + event.deltaY).finiteOrZero
                return nil
            case .flagsChanged where event.modifierFlags.contains(.command), .keyDown where event.modifierFlags.contains(.command): return .commandModifier
            case .keyDown where event.isUnmodifiedEscape: return .escapeKey
            case .rightMouseDown: return .rightClick
            default: return nil
            }
        }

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
        let interruption = activity.isPaused ? .activityPaused : active.interruption
        let isClaimed = interruption == nil && session == nil && driver.coordinator?.claim(self) != false
        let refusal = interruption ?? (isClaimed ? observeSession(for: active) : .cursorInUse)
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
        installMonitors(for: active)
        end(pacer.isAttached ? nil : active, reason: .sessionUnavailable)
    }

    private func installMonitors(for active: Session) {
        let window = active.window
        let controls: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .rightMouseDown]
        let motion: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let receive: @MainActor (NSEvent) -> Bool = { [weak self, weak active] event in active != nil && self?.session === active && self?.handleEvent(event) == true }
        active.escape = window.map { EventMonitor.escape(in: $0, since: ProcessInfo.processInfo.systemUptime, for: .pointerLock, cancel: receive) }
        active.localMonitor = EventMonitor.local(matching: driver.readDelta == nil ? controls.union(motion) : controls) { [weak active] event in
            let isRouted = active?.escape?.isActive == true && event.isUnmodifiedEscape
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
        let reason = session?.receive(event)
        reason.map { unlock(reason: $0) }
        return reason == .escapeKey || reason == .rightClick
    }

    public func stepFrame(_ tick: FrameTick) { session.map { step($0, at: tick) } }

    private func step(_ active: Session, at tick: FrameTick) {
        switch active.interruption {
        case let reason?: end(active, reason: reason)
        case nil where session === active:
            let accumulated = active.takeMotion()
            let delta = (driver.readDelta?()).map { CGVector(dx: CGFloat($0.x), dy: CGFloat($0.y)) } ?? accumulated
            (delta == .zero || session !== active ? nil : active.onDelta)?(delta, tick)
        case nil: ()
        }
    }
}

struct PointerLockDriver: Sendable {
    @MainActor static let system = Self(
        events: .appKit, associateCursor: { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) }, hideCursor: { NSCursor.hide() }, unhideCursor: { NSCursor.unhide() },
        isSessionAvailable: { () throws(DesktopError) in try LoginSession.currentAvailability() == .available }, sessionInvalidations: { () throws(DesktopError) in try LoginSession.systemEvents() },
        coordinator: .shared)

    let events: PointerEventSource
    let associateCursor: @MainActor @Sendable (Bool) -> CGError
    let hideCursor: @MainActor @Sendable () -> Void
    let unhideCursor: @MainActor @Sendable () -> Void
    var readDelta: (@MainActor @Sendable () -> (x: Int32, y: Int32))?
    var isSessionAvailable: @MainActor @Sendable () throws(DesktopError) -> Bool = { true }
    var sessionInvalidations: (@Sendable () throws(DesktopError) -> any AsyncSequence<Void, Never> & Sendable)?
    var coordinator: PointerCaptureCoordinator?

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
        content.windowAnchor(followsLayout: false) { view, window in
            let arrives = host.view == nil && window != nil
            host.follow(view, in: window)
            (arrives ? sync : nil)?()
            (window == nil ? lock.unlock : nil)?((unsafe view.window) == nil ? .viewDetached : .occluded)
        }.background {
            wantsLock && !lock.isLocked
                ? Color.clear.observeWindow(onEvent: { event, state in (event.reveals(state) || event == .activeSpaceChanged || event == .didEndSheet ? sync : nil)?() }).allowsHitTesting(false)
                    .accessibilityHidden(true) : nil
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
                onRelease: { [locked = $isLocked, onRelease] reason in
                    locked.wrappedValue = false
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
