internal import AppKit
internal import Clocks
package import Foundation
internal import Keyboard
package import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class EventMonitor {
    private var token: Any?

    private init(_ token: Any?) { self.token = token }

    isolated deinit { cancel() }

    var isActive: Bool { token != nil }

    static func local(matching mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> EventMonitor {
        EventMonitor(NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler))
    }

    static func global(matching mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (NSEvent) -> Void) -> EventMonitor {
        EventMonitor(NSEvent.addGlobalMonitorForEvents(matching: mask) { event in MainActor.assumeIsolated { handler(event) } })
    }

    static func isEscape(_ event: NSEvent, in window: NSWindow, since timestamp: TimeInterval) -> Bool {
        event.isUnmodifiedEscape && event.timestamp >= timestamp && (event.window ?? NSApp.keyWindow) === window && !window.isBlockedByModalInput
    }

    static func local(
        in window: NSWindow?, since timestamp: TimeInterval, matching mask: NSEvent.EventTypeMask, escape owner: SurfacePanelWindow.EscapeOwner? = nil,
        consuming consume: @escaping @MainActor (NSEvent) -> Bool
    ) -> EventMonitor? {
        let events = owner == nil ? mask : mask.union(.keyDown)
        let global = window == nil
        weak var installed: EventMonitor?
        let panel = window as? SurfacePanelWindow
        let accepts = { @MainActor [weak window] (event: NSEvent) in window.map { isEscape(event, in: $0, since: timestamp) } ?? (global && event.isUnmodifiedEscape && event.timestamp >= timestamp) }
        let monitor =
            events.isEmpty
            ? nil
            : local(matching: events) { [weak panel] event in
                let offered =
                    event.isUnmodifiedEscape
                    ? accepts(event) && (owner == nil || installed.flatMap { panel?.acceptsEscape(event, for: $0) } != false) : event.type != .keyDown || mask.contains(.keyDown)
                return offered && consume(event) ? nil : event
            }
        installed = monitor
        panel?.registerEscapeMonitor(monitor, for: owner, accepting: accepts)
        return monitor
    }

    func cancel() {
        switch token.take() {
        case let token?: NSEvent.removeMonitor(token)
        case nil: return
        }
    }
}

@MainActor struct SharedInstance<Value: AnyObject> {
    private weak var active: Value?

    mutating func value(creating create: () -> Value) -> Value {
        let value = active ?? create()
        active = value
        return value
    }
}

@MainActor final class ViewReference {
    weak var view: NSView?

    func follow(_ view: NSView, in window: NSWindow?) { self.view = window != nil ? view : self.view === view ? nil : self.view }
}

@MainActor struct WindowRegistry<Value: AnyObject> {
    private let values = NSMapTable<NSWindow, Value>.weakToWeakObjects()

    subscript(window: NSWindow) -> Value? { values.object(forKey: window) }

    func value(for window: NSWindow, creating create: @MainActor (NSWindow) -> Value) -> Value {
        switch self[window] {
        case let existing?: return existing
        case nil:
            let value = create(window)
            values.setObject(value, forKey: window)
            return value
        }
    }
}

@MainActor final class MouseMoveDelivery {
    private static let active = WindowRegistry<MouseMoveDelivery>()
    private weak var window: NSWindow?
    private let originallyEnabled: Bool

    private init(window: NSWindow) {
        self.window = window
        originallyEnabled = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
    }

    isolated deinit { window?.acceptsMouseMovedEvents = originallyEnabled }

    static func acquire(for window: NSWindow) -> MouseMoveDelivery { active.value(for: window, creating: Self.init(window:)) }
}

@MainActor final class UncoalescedMovement {
    private static var shared = SharedInstance<UncoalescedMovement>()
    private let wasCoalescing = NSEvent.isMouseCoalescingEnabled

    private init() { NSEvent.isMouseCoalescingEnabled = false }

    isolated deinit { NSEvent.isMouseCoalescingEnabled = wasCoalescing }

    static func acquire() -> UncoalescedMovement { shared.value(creating: Self.init) }
}

enum WindowInputInterruption {
    case window
    case visibility
    case application
    case display

    @MainActor static func classify(_ event: WindowEvent, state: WindowState, window: NSWindow?) -> Self? { event.effects(in: state, window: window).interruptions.first }
}

private struct DelayedTask<ID: Equatable>: ViewModifier {
    @Environment(\.continuousClock) private var clock

    let id: ID
    let delay: Duration?
    let action: @MainActor () -> Void

    func body(content: Content) -> some View {
        content.task(id: id) { @MainActor [clock, delay, action] in
            switch delay {
            case let delay?:
                do {
                    try await clock.sleep(for: delay)
                    try Task.checkCancellation()
                    action()
                } catch { return }
            case nil: return
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { package func task(id: some Equatable, after delay: Duration?, _ action: @escaping @MainActor () -> Void) -> some View { modifier(DelayedTask(id: id, delay: delay, action: action)) } }

extension Task where Success == Never, Failure == Never {
    @MainActor package static func queued(at deadline: SuspendingClock.Instant? = nil, _ perform: @escaping @MainActor () -> Void) -> Task<Void, any Error> {
        Task<Void, any Error> { @MainActor in
            let wait = deadline.map { instant in { try await SuspendingClock().sleep(until: instant) } }
            try await wait?()
            try checkCancellation()
            perform()
        }
    }
}

extension Clock where Duration == Swift.Duration { var timeline: AnyClock<Duration> { self as? AnyClock<Duration> ?? AnyClock(self) } }

extension SuspendingClock { package func instant(atUptime seconds: TimeInterval) -> Instant? { 0..<Double(Int64.max) ~= seconds ? systemEpoch.advanced(by: .seconds(seconds)) : nil } }

extension NSEvent {
    @MainActor var hitView: NSView? { window?.contentView?.hitTest(windowPoint: locationInWindow) }
    @MainActor var isUnmodifiedEscape: Bool { type == .keyDown && keyCode == Key.Special.escape.codes.key && isUnmodified }
}

extension NSView {
    var ancestry: some Sequence<NSView> { sequence(first: self) { view in unsafe view.superview } }

    func hitTest(windowPoint point: NSPoint) -> NSView? { hitTest((unsafe superview)?.convert(point, from: nil) ?? point) }
}

extension NSWindow { var isBlockedByModalInput: Bool { attachedSheet != nil || NSApp?.modalWindow.map { $0 !== self && $0 !== sheetParent && !worksWhenModal } == true } }

extension WindowObservation {
    convenience init(for window: NSWindow, onInterruption handle: @escaping @MainActor (WindowInputInterruption) -> Void) {
        self.init(for: window) { [weak window] event, state in event.effects(in: state, window: window).interruptions.forEach(handle) }
    }
}
