public import AppKit
public import CoreGraphics
public import Desktop
internal import Foundation
internal import Keyboard
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum PointerLockReleaseReason: Equatable, Hashable, Sendable {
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

public struct PointerLockDriver: Sendable {
    public static let system: Self = {
        var driver = Self(associateCursor: { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) }, hideCursor: { NSCursor.hide() }, unhideCursor: { NSCursor.unhide() })
        driver.usesSystemCursor = true
        return driver
    }()

    fileprivate var usesSystemCursor = false

    public let events: PointerEventSource
    public let associateCursor: @MainActor @Sendable (Bool) -> CGError
    public let hideCursor: @MainActor @Sendable () -> Void
    public let unhideCursor: @MainActor @Sendable () -> Void
    public let readDelta: (@MainActor @Sendable () -> (x: Int32, y: Int32))?
    public let isSessionAvailable: @MainActor @Sendable () -> Bool
    public let sessionAvailabilityChanges: (@Sendable () throws(DesktopError) -> any AsyncSequence<Bool, Never> & Sendable)?

    public init(
        events: PointerEventSource = .appKit, associateCursor: @escaping @MainActor @Sendable (Bool) -> CGError, hideCursor: @escaping @MainActor @Sendable () -> Void,
        unhideCursor: @escaping @MainActor @Sendable () -> Void, readDelta: (@MainActor @Sendable () -> (x: Int32, y: Int32))? = nil, isSessionAvailable: (@MainActor @Sendable () -> Bool)? = nil,
        sessionAvailabilityChanges: (@Sendable () throws(DesktopError) -> any AsyncSequence<Bool, Never> & Sendable)? = nil
    ) {
        self.events = events
        self.associateCursor = associateCursor
        self.hideCursor = hideCursor
        self.unhideCursor = unhideCursor
        self.readDelta = readDelta
        self.isSessionAvailable = isSessionAvailable ?? { events == .owner || LoginSession.current().availability == .available }
        self.sessionAvailabilityChanges =
            switch (events, sessionAvailabilityChanges) {
            case (.appKit, nil): { () throws(DesktopError) in try LoginSession.changes().map { $0.availability == .available } }
            case (.appKit, let changes?), (.owner, let changes?): changes
            case (.owner, nil): nil
            }
    }
}

@MainActor public final class PointerCaptureCoordinator {
    public static let shared = PointerCaptureCoordinator()

    public private(set) weak var activeOwner: PointerLock?
    public private(set) weak var activeWindow: NSWindow?

    public init() {}

    func canAcquire(by owner: PointerLock) -> Bool { activeOwner == nil || activeOwner === owner }

    func claim(_ owner: PointerLock, window: NSWindow?) -> Bool {
        switch canAcquire(by: owner) ? Optional(owner) : nil {
        case let claimant?:
            activeOwner = claimant
            activeWindow = window
            return true
        case nil: return false
        }
    }

    func release(_ owner: PointerLock) {
        switch activeOwner {
        case let current? where current === owner:
            activeOwner = nil
            activeWindow = nil
        default: break
        }
    }
}

@MainActor @Observable public final class PointerLock {
    @MainActor private final class Session {
        private struct Attachment {
            weak var view: NSView?
            weak var window: NSWindow?
        }

        let onDelta: @MainActor (CGVector, FrameTick) -> Void
        let onRelease: (@MainActor (PointerLockReleaseReason) -> Void)?
        private let attachment: Attachment?

        var mouseMoves: MouseMoveDelivery?
        var pacer: FramePacer?
        var localMonitor: EventMonitor?
        var windowObservation: WindowObservation?
        var applicationObservation: NotificationCenter.ObservationToken?
        var availabilityTask: Task<Void, Never>?
        var accumulatedDelta = CGVector.zero

        init(view: NSView?, window: NSWindow?, onDelta: @escaping @MainActor (CGVector, FrameTick) -> Void, onRelease: (@MainActor (PointerLockReleaseReason) -> Void)?) {
            self.onDelta = onDelta
            self.onRelease = onRelease
            attachment = view.map { Attachment(view: $0, window: window) }
        }

        var detachment: PointerLockReleaseReason? {
            switch attachment {
            case nil: nil
            case let scope? where scope.window != nil && (unsafe scope.view?.window) === scope.window: nil
            case .some: .viewDetached
            }
        }

        func stop() {
            pacer.take()?.stop()
            localMonitor.take()?.cancel()
            windowObservation = nil
            applicationObservation = nil
            availabilityTask.take()?.cancel()
            mouseMoves = nil
        }
    }

    public private(set) var lastReleaseReason: PointerLockReleaseReason?

    @ObservationIgnored private let driver: PointerLockDriver
    @ObservationIgnored private let coordinator: PointerCaptureCoordinator?
    private var session: Session?

    public init(driver: PointerLockDriver = .system, coordinator: PointerCaptureCoordinator? = nil) {
        self.driver = driver
        self.coordinator = coordinator ?? (driver.usesSystemCursor ? .shared : nil)
    }

    isolated deinit { teardown(reason: nil) }

    public var isLocked: Bool { session != nil }

    // --- [LOCKING]

    @discardableResult public func lock(
        on view: NSView? = nil, window: NSWindow? = nil, activity: RenderActivity = .active, onDelta: @escaping @MainActor (CGVector, FrameTick) -> Void,
        onRelease: (@MainActor (PointerLockReleaseReason) -> Void)? = nil
    ) -> Bool {
        func fail(_ reason: PointerLockReleaseReason) -> Bool {
            lastReleaseReason = reason
            onRelease?(reason)
            return false
        }

        unlock(reason: .userAction)
        let attachedWindow = unsafe view?.window
        let targetWindow = window ?? attachedWindow
        let rejection: PointerLockReleaseReason? =
            switch (activity.isPaused, view, targetWindow) {
            case (true, _, _): .activityPaused
            case (false, .some, _) where attachedWindow == nil || targetWindow !== attachedWindow: .viewDetached
            case (false, _, _) where !driver.isSessionAvailable(): .sessionUnavailable
            case (false, _, let target?) where !target.isVisible || !target.occlusionState.contains(.visible) || !target.isOnActiveSpace: .occluded
            case (false, _, _) where isLocked || coordinator?.canAcquire(by: self) == false: .cursorInUse
            default: nil
            }

        switch rejection {
        case let reason?: return fail(reason)
        case nil:
            let observed = Result { () throws(DesktopError) in try driver.sessionAvailabilityChanges?() }
            switch observed.map({ availability in (availability, driver.associateCursor(false)) }) {
            case .failure(let error): return fail(.sessionObservationFailed(error))
            case .success((let availability, .success)):
                _ = coordinator?.claim(self, window: targetWindow)
                driver.hideCursor()
                _ = driver.readDelta?()
                let active = Session(view: view, window: targetWindow, onDelta: onDelta, onRelease: onRelease)
                session = active
                switch driver.events {
                case .appKit:
                    let motionWindow = driver.readDelta == nil ? targetWindow ?? NSApp?.keyWindow : nil
                    active.mouseMoves = motionWindow.map(MouseMoveDelivery.acquire)
                    installMonitors(for: targetWindow, session: active)
                    active.pacer = makeFramePacer(view: view ?? targetWindow?.contentView, window: targetWindow, activity: activity, session: active)
                case .owner: break
                }
                active.availabilityTask = availability.map { changes in
                    Task { [weak self, weak active] in
                        let unavailable = await changes.first { @Sendable available in !available }
                        switch (unavailable, active) {
                        case (.some, let active?) where !Task.isCancelled && self?.session === active: self?.unlock(reason: .sessionUnavailable)
                        default: break
                        }
                    }
                }
                return true
            case .success((_, let error)): return fail(.associationFailed(error))
            }
        }
    }

    private func makeFramePacer(view: NSView?, window: NSWindow?, activity: RenderActivity, session: Session) -> FramePacer {
        let pacer = FramePacer(activity: activity) { [weak self, weak session] tick in
            switch session {
            case let running? where self?.session === running: self?.stepFrame(tick)
            default: break
            }
        }
        switch view {
        case let view?: pacer.attach(to: view)
        case nil:
            let pointer = NSEvent.mouseLocation
            let screen = window?.screen ?? NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
            screen.map { pacer.attach(to: $0) }
        }
        return pacer
    }

    private func installMonitors(for window: NSWindow?, session active: Session) {
        let controls: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .rightMouseDown]
        let motion: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        active.localMonitor = EventMonitor.local(matching: driver.readDelta == nil ? controls.union(motion) : controls) { [weak self, weak window, weak active] event in
            switch (self, window, active) {
            case (let lock?, let window?, let active?) where lock.session === active && (event.window ?? NSApp.keyWindow) !== window:
                lock.unlock(reason: .windowResigned)
                return event
            case (let lock?, _, let active?) where lock.session === active: return lock.handleEvent(event) ? nil : event
            default: return event
            }
        }
        let release: @MainActor (PointerLockReleaseReason) -> Void = { [weak self, weak active] reason in
            switch active {
            case let active? where self?.session === active: self?.unlock(reason: reason)
            default: break
            }
        }
        active.applicationObservation = NotificationCenter.default.addObserver(for: NSApplication.WillResignActiveMessage.self) { _ in release(.applicationResigned) }
        active.windowObservation = window.map { window in
            WindowObservation(
                for: window,
                onInterruption: { interruption in
                    switch interruption {
                    case .window: release(.windowResigned)
                    case .visibility, .display: release(.occluded)
                    case .application: break
                    }
                })
        }
    }

    public func updateActivity(_ activity: RenderActivity) {
        switch activity {
        case .paused: unlock(reason: .activityPaused)
        case .active, .throttled: session?.pacer?.updateActivity(activity)
        }
    }

    public func unlock(reason: PointerLockReleaseReason = .userAction) { teardown(reason: reason) }

    private func teardown(reason: PointerLockReleaseReason?) {
        switch session {
        case nil: break
        case let active?:
            session = nil
            active.stop()
            let association = driver.associateCursor(true)
            driver.unhideCursor()
            coordinator?.release(self)
            switch reason {
            case let reason?:
                let resolved = association == .success ? reason : .associationFailed(association)
                lastReleaseReason = resolved
                active.onRelease?(resolved)
            case nil: break
            }
        }
    }

    // --- [INPUT]

    @discardableResult public func handleEvent(_ event: NSEvent) -> Bool {
        switch (session, event.type) {
        case (let active?, .mouseMoved), (let active?, .leftMouseDragged), (let active?, .rightMouseDragged), (let active?, .otherMouseDragged):
            let delta = active.accumulatedDelta
            active.accumulatedDelta = CGVector(dx: delta.dx + event.deltaX, dy: delta.dy + event.deltaY).finiteOrZero
            return false
        case (.some, .keyDown) where event.keyCode == Key.Special.escape.codes.key:
            unlock(reason: .escapeKey)
            return true
        case (.some, .flagsChanged) where event.modifierFlags.contains(.command):
            unlock(reason: .commandModifier)
            return false
        case (.some, .rightMouseDown):
            unlock(reason: .rightClick)
            return true
        default: return false
        }
    }

    public func stepFrame(_ tick: FrameTick) {
        switch (session, session?.detachment) {
        case (_, let reason?): unlock(reason: reason)
        case (nil, nil): break
        case (let active?, nil):
            let accumulated = exchange(&active.accumulatedDelta, with: .zero)
            let delta =
                driver.readDelta.map { read in
                    let motion = read()
                    return CGVector(dx: CGFloat(motion.x), dy: CGFloat(motion.y))
                } ?? accumulated
            switch session {
            case let current? where current === active && delta != .zero: active.onDelta(delta, tick)
            default: break
            }
        }
    }
}

private struct PointerLockModifier: ViewModifier {
    @Binding var isLocked: Bool
    let hint: Text?
    let onDelta: @MainActor (CGVector, FrameTick) -> Void
    let onRelease: (@MainActor (PointerLockReleaseReason) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.theme) private var theme
    @Environment(\.pointerCaptureCoordinator) private var coordinator
    @State private var lockBox = PointerLockBox()
    @State private var host = LockHostBox()

    private var wantsLock: Bool { isLocked && isEnabled && !isSuppressed }

    func body(content: Content) -> some View {
        let lock = lockBox.resolved(coordinator: coordinator)
        return content.background { LockHostRepresentable(lock: lock, host: host) { syncLock(wantsLock, on: lock) }.allowsHitTesting(false).accessibilityHidden(true) }.overlay(alignment: .top) {
            switch (hint, lock.isLocked) {
            case (let hint?, true):
                hint.font(theme.typography.caption).foregroundStyle(theme.colors.primary).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(.panel, in: Capsule())
                    .padding(theme.spacing.sm).allowsHitTesting(false).accessibilityHidden(true).transition(.scaleFade(scale: theme.motion.scaleFadeFactor).respectingPolicy(motionPolicy))
            default: EmptyView()
            }
        }.animation(theme.motion.animation(for: .micro, policy: motionPolicy), value: lock.isLocked).onChange(of: wantsLock, initial: true) { _, shouldLock in syncLock(shouldLock, on: lock) }
            .onChange(of: renderActivity) { _, activity in lock.updateActivity(activity) }.onDisappear {
                lock.unlock(reason: .viewDetached)
                isLocked = false
            }
    }

    private func syncLock(_ shouldLock: Bool, on lock: PointerLock) {
        enum Transition {
            case acquire(LockHostView)
            case release
        }
        let action: Transition? =
            switch (shouldLock, lock.isLocked, host.view) {
            case (true, false, let view?)
            where !view.isHiddenOrHasHiddenAncestor && (unsafe view.window).map({ window in window.isVisible && window.isOnActiveSpace && window.occlusionState.contains(.visible) }) == true:
                .acquire(view)
            case (false, true, _): .release
            default: nil
            }
        switch action {
        case .acquire(let view)?:
            lock.lock(
                on: view, activity: renderActivity, onDelta: onDelta,
                onRelease: { reason in
                    isLocked = false
                    onRelease?(reason)
                })
        case .release?: lock.unlock(reason: .userAction)
        case nil: ()
        }
    }
}

@MainActor private final class PointerLockBox {
    private weak var lastCoordinator: PointerCaptureCoordinator?
    private var lock: PointerLock?

    func resolved(coordinator: PointerCaptureCoordinator?) -> PointerLock {
        let effective = coordinator ?? .shared
        return switch (lock, lastCoordinator) {
        case (let existing?, let previous?) where previous === effective: existing
        default:
            {
                lock?.unlock(reason: .viewDetached)
                let created = PointerLock(driver: .system, coordinator: effective)
                lastCoordinator = effective
                lock = created
                return created
            }()
        }
    }
}

@MainActor private final class LockHostBox { weak var view: LockHostView? }

@MainActor private final class LockHostView: NSView {
    weak var lock: PointerLock?
    var onWindowAvailable: (@MainActor () -> Void)?
    private var observation: WindowObservation?

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch observation {
        case .some where newWindow !== (unsafe window):
            observation = nil
            lock?.unlock(reason: .viewDetached)
        default: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observation = (unsafe window).map { window in
            WindowObservation(for: window) { [weak self] event, _ in
                switch event {
                case .becameKey, .changedOcclusion, .deminiaturized, .activeSpaceChanged: self?.onWindowAvailable?()
                default: break
                }
            }
        }
        onWindowAvailable?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onWindowAvailable?()
    }

    override func viewDidHide() {
        lock?.unlock(reason: .occluded)
        super.viewDidHide()
    }
}

private struct LockHostRepresentable: NSViewRepresentable {
    let lock: PointerLock
    let host: LockHostBox
    let onWindowAvailable: @MainActor () -> Void

    func makeNSView(context _: Context) -> LockHostView {
        let view = LockHostView()
        view.lock = lock
        view.onWindowAvailable = onWindowAvailable
        host.view = view
        return view
    }

    func updateNSView(_ view: LockHostView, context _: Context) {
        view.lock = lock
        view.onWindowAvailable = onWindowAvailable
        host.view = view
    }

    static func dismantleNSView(_ view: LockHostView, coordinator _: Void) {
        view.onWindowAvailable = nil
        view.lock?.unlock(reason: .viewDetached)
        view.lock = nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var pointerCaptureCoordinator: PointerCaptureCoordinator? }

extension View {
    public func pointerCaptureCoordinator(_ coordinator: PointerCaptureCoordinator?) -> some View { environment(\.pointerCaptureCoordinator, coordinator) }

    public func pointerLock(
        isLocked: Binding<Bool>, hint: Text? = nil, onDelta: @escaping @MainActor (CGVector, FrameTick) -> Void, onRelease: (@MainActor (PointerLockReleaseReason) -> Void)? = nil
    ) -> some View { modifier(PointerLockModifier(isLocked: isLocked, hint: hint, onDelta: onDelta, onRelease: onRelease)) }
}
