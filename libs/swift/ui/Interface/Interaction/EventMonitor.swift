package import AppKit
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor package final class EventMonitor {
    private var token: Any?

    private init(_ token: Any?) { self.token = token }

    isolated deinit { cancel() }

    package var isActive: Bool { token != nil }

    package static func local(matching mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> EventMonitor {
        EventMonitor(NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler))
    }

    package static func global(matching mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (NSEvent) -> Void) -> EventMonitor {
        EventMonitor(NSEvent.addGlobalMonitorForEvents(matching: mask) { event in MainActor.assumeIsolated { handler(event) } })
    }

    static func escape(in window: NSWindow, since timestamp: TimeInterval, cancel: @escaping @MainActor () -> Bool) -> EventMonitor {
        local(matching: .keyDown) { [weak window] event in
            switch window {
            case let window? where (event.window ?? NSApp.keyWindow) === window && event.timestamp >= timestamp && event.keyCode == Key.Special.escape.codes.key: cancel() ? nil : event
            default: event
            }
        }
    }

    package func cancel() {
        switch token.take() {
        case let active?: NSEvent.removeMonitor(active)
        case nil: break
        }
    }
}

@MainActor final class MouseMoveDelivery {
    private static let active = NSMapTable<NSWindow, MouseMoveDelivery>.weakToWeakObjects()
    private weak var window: NSWindow?
    private let originallyEnabled: Bool

    private init(window: NSWindow) {
        self.window = window
        originallyEnabled = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
    }

    isolated deinit { window?.acceptsMouseMovedEvents = originallyEnabled }

    static func acquire(for window: NSWindow) -> MouseMoveDelivery { window.registered(in: active, creating: Self.init(window:)) }
}

@MainActor final class UncoalescedMovement {
    private static weak var active: UncoalescedMovement?
    private let wasCoalescing = NSEvent.isMouseCoalescingEnabled

    private init() { NSEvent.isMouseCoalescingEnabled = false }

    isolated deinit { NSEvent.isMouseCoalescingEnabled = wasCoalescing }

    static func acquire() -> UncoalescedMovement {
        active
            ?? {
                let movement = UncoalescedMovement()
                active = movement
                return movement
            }()
    }
}

enum WindowInputInterruption {
    case window
    case visibility
    case application
    case display

    @MainActor static func classify(_ event: WindowEvent, state: WindowState, window: NSWindow?) -> Self? {
        switch event {
        case .willClose, .resignedKey, .willEnterFullScreen, .liveResizeBegan, .willBeginSheet: .window
        case .willMiniaturize: .visibility
        case .activeSpaceChanged where window?.isOnActiveSpace != true: .visibility
        case .changedOcclusion where state.isOccluded: .visibility
        case .willResignActive where window?.styleMask.contains(.nonactivatingPanel) != true || window?.hidesOnDeactivate == true: .application
        case .screenParametersChanged: .display
        default: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSWindow {
    func registered<Value: AnyObject>(in registry: NSMapTable<NSWindow, Value>, creating create: @MainActor (NSWindow) -> Value) -> Value {
        registry.object(forKey: self)
            ?? {
                let value = create(self)
                registry.setObject(value, forKey: self)
                return value
            }()
    }
}

extension WindowObservation {
    convenience init(for window: NSWindow, onInterruption handle: @escaping @MainActor (WindowInputInterruption) -> Void) {
        self.init(for: window) { [weak window] event, state in
            switch WindowInputInterruption.classify(event, state: state, window: window) {
            case let interruption?: handle(interruption)
            case nil: break
            }
        }
    }
}
