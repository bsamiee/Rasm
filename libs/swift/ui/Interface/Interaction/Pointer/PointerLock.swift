public import AppKit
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
    private final class Attachment: NSView {
        var changed: (@MainActor () -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            changed?()
        }

        override func viewDidHide() {
            super.viewDidHide()
            changed?()
        }
    }

    @MainActor private final class Session {
        weak var view: NSView?
        weak var window: NSWindow?
        private let followsView: Bool
        private let followsWindow: Bool
        let onDelta: @MainActor (CGVector, FrameTick) -> Void
        let onRelease: (@MainActor (PointerLockReleaseReason) -> Void)?

        var mouseMoves: MouseMoveDelivery?
        var attachment: Attachment?
        var pacer: FramePacer?
        var localMonitor: EventMonitor?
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
            case _ where view?.isHiddenOrHasHiddenAncestor == true: .occluded
            case nil where followsWindow: .windowResigned
            case let window? where window.isBlockedByModalInput: .windowResigned
            case let window? where !window.isVisible || !window.occlusionState.contains(.visible) || !window.isOnActiveSpace: .occluded
            case .some, nil: nil
            }
        }

        func receive(_ event: NSEvent, from source: PointerEventSource) -> PointerLockReleaseReason? {
            switch event.type {
            case _ where source == .appKit && followsWindow && (window == nil || (event.window ?? NSApp?.keyWindow) !== window): return .windowResigned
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
            attachment?.changed = nil
            attachment.take()?.removeFromSuperview()
            pacer.take()?.stop()
            localMonitor.take()?.cancel()
            windowObservation = nil
            applicationObservation = nil
            availabilityTask.take()?.cancel()
            mouseMoves = nil
        }
    }

    public private(set) var lastReleaseReason: PointerLockReleaseReason?

    private let driver: PointerLockDriver

    private var session: Session?

    public convenience init(events: PointerEventSource = .appKit) { self.init(driver: .system(events: events)) }
    init(driver: PointerLockDriver) { self.driver = driver }

    isolated deinit { end(session, reason: nil) }

    public var isLocked: Bool { session != nil }

    // --- [LOCKING]

    @discardableResult public func lock(
        on view: NSView? = nil, window: NSWindow? = nil, activity: RenderActivity = .active, onDelta: @escaping @MainActor (CGVector, FrameTick) -> Void,
        onRelease: (@MainActor (PointerLockReleaseReason) -> Void)? = nil
    ) -> Bool {
        unlock()
        let active = Session(view: view, window: window ?? (unsafe view?.window), onDelta: onDelta, onRelease: onRelease)
        let interruption: PointerLockReleaseReason? =
            switch (session, activity) {
            case (.some, _): .cursorInUse
            case (nil, .paused): .activityPaused
            case (nil, .active), (nil, .throttled): active.interruption
            }
        let isClaimed = interruption == nil && driver.coordinator?.claim(self) != false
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
            _ = driver.readDelta?()
            observeWindow(for: active)
            session = active
            switch (driver.events, view) {
            case (.appKit, _):
                installMonitors(for: active)
                attachPacer(to: active, activity: activity)
            case (.owner, let view?):
                let attachment = Attachment(frame: .zero)
                active.attachment = attachment
                attachment.changed = { [weak self, weak active] in self?.step(active, at: nil) }
                view.addSubview(attachment)
            case (.owner, nil): ()
            }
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
        Task { [weak self, weak active, driver] in
            var losses = changes.compactMap { @Sendable _ in await driver.unavailability }.makeAsyncIterator()
            let interruption = await losses.next(isolation: #isolation)
            self?.end(active, reason: interruption ?? .sessionUnavailable)
        }
    }

    private func attachPacer(to active: Session, activity: RenderActivity) {
        let pacer = FramePacer(activity: activity) { [weak self, weak active] tick in self?.step(active, at: tick) }
        switch active.window?.contentView {
        case let view?: pacer.attach(to: view)
        case nil:
            let pointer = NSEvent.mouseLocation
            let screen = active.window?.screen ?? NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
            switch screen {
            case let screen?: pacer.attach(to: screen)
            case nil:
                end(active, reason: .sessionUnavailable)
                return
            }
        }
        active.pacer = pacer
    }

    private func installMonitors(for active: Session) {
        let window = active.window
        active.mouseMoves = driver.readDelta == nil ? (window ?? NSApp?.keyWindow).map(MouseMoveDelivery.acquire) : nil
        let controls: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .rightMouseDown]
        let motion: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        active.localMonitor = EventMonitor.local(in: window, since: ProcessInfo.processInfo.systemUptime, matching: driver.readDelta == nil ? controls.union(motion) : controls, escape: .pointerLock) {
            [weak self, weak active] event in active != nil && self?.session === active && self?.handleEvent(event) == true
        }
    }

    private func observeWindow(for active: Session) {
        let release: @MainActor (PointerLockReleaseReason) -> Void = { [weak self, weak active] reason in self?.end(active, reason: reason) }
        switch active.window {
        case let window?:
            active.windowObservation = WindowObservation(
                for: window,
                onInterruption: { interruption in
                    switch interruption {
                    case .window: release(.windowResigned)
                    case .visibility, .display: release(.occluded)
                    case .application: release(.applicationResigned)
                    }
                })
        case nil where driver.events == .appKit:
            active.applicationObservation = NotificationCenter.default.addObserver(for: NSApplication.WillResignActiveMessage.self) { _ in release(.applicationResigned) }
        case nil: ()
        }
    }

    private func end(_ ending: Session?, reason: PointerLockReleaseReason?) {
        let retired = session === ending ? session.take() : nil
        retired?.stop()
        let restoration = retired.map { _ in driver.restore(for: self) }
        switch (restoration, reason) {
        case (let status?, let reason?):
            let resolved = status == .success ? reason : .associationFailed(status)
            lastReleaseReason = resolved
            retired?.onRelease?(resolved)
        case (nil, _), (_, nil): ()
        }
    }

    // --- [INPUT]

    @discardableResult public func handleEvent(_ event: NSEvent) -> Bool {
        let active = session
        let reason = active?.interruption ?? active?.receive(event, from: driver.events)
        return reason.map { reason in
            end(active, reason: reason)
            return reason == .escapeKey || reason == .rightClick
        } ?? false
    }

    public func stepFrame(_ tick: FrameTick) { step(session, at: tick) }

    private func step(_ active: Session?, at tick: FrameTick?) {
        switch (active, active?.interruption, tick) {
        case (_, let reason?, _): end(active, reason: reason)
        case (let active?, nil, let tick?) where session === active:
            let accumulated = active.takeMotion()
            let delta = (driver.readDelta?()).map { CGVector(dx: CGFloat($0.x), dy: CGFloat($0.y)) } ?? accumulated
            (delta == .zero || session !== active ? nil : active.onDelta)?(delta, tick)
        default: ()
        }
    }
}

struct PointerLockDriver: Sendable {
    @MainActor static func system(events: PointerEventSource) -> Self {
        Self(
            events: events, associateCursor: { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) }, hideCursor: { NSCursor.hide() }, unhideCursor: { NSCursor.unhide() },
            isSessionAvailable: { () throws(DesktopError) in try LoginSession.currentAvailability() == .available },
            sessionInvalidations: { () throws(DesktopError) in try LoginSession.systemEvents() }, coordinator: .shared)
    }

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

    @MainActor func restore(for owner: PointerLock) -> CGError {
        let association = associateCursor(true)
        unhideCursor()
        coordinator?.release(owner)
        return association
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
            let previous = host.view
            host.follow(view, in: window)
            switch (previous, host.view) {
            case (nil, .some): sync()
            case (.some, nil): lock.unlock(reason: (unsafe view.window) == nil ? .viewDetached : .occluded)
            case (let prior?, let next?) where prior !== next: lock.unlock(reason: .viewDetached)
            default: ()
            }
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
            isLocked = false
            lock.unlock(reason: .viewDetached)
        }
    }

    private func sync() {
        switch (wantsLock, lock.isLocked, host.view, (unsafe host.view?.window)) {
        case (false, true, _, _): lock.unlock()
        case (true, false, let view?, let window?) where window.isVisible && window.isOnActiveSpace && window.occlusionState.contains(.visible) && !window.isBlockedByModalInput:
            lock.lock(
                on: view, activity: renderActivity, onDelta: onDelta,
                onRelease: { [locked = $isLocked, onRelease] reason in
                    locked.wrappedValue = false
                    onRelease?(reason)
                })
        default: ()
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
