package import AppKit
internal import Keyboard

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor package final class EventMonitor {
    private var token: Any?

    private init(_ token: Any?) { self.token = token }

    package var isActive: Bool { token != nil }

    isolated deinit { cancel() }

    package static func local(matching mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> EventMonitor {
        EventMonitor(NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler))
    }

    package static func global(matching mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (NSEvent) -> Void) -> EventMonitor {
        EventMonitor(NSEvent.addGlobalMonitorForEvents(matching: mask) { event in MainActor.assumeIsolated { handler(event) } })
    }

    package func cancel() {
        switch token.take() {
        case let active?: NSEvent.removeMonitor(active)
        case nil: break
        }
    }

    static func escape(in window: NSWindow, since timestamp: TimeInterval, cancel: @escaping @MainActor () -> Bool) -> EventMonitor {
        local(matching: .keyDown) { [weak window] event in
            switch window {
            case let window? where (event.window ?? NSApp.keyWindow) === window && event.timestamp >= timestamp && event.keyCode == Key.Special.escape.codes.key: cancel() ? nil : event
            default: event
            }
        }
    }
}

@MainActor final class WindowObservation {
    private let cancel: @MainActor () -> Void

    init(for window: NSWindow, _ handle: @escaping @MainActor (WindowEvent, WindowState) -> Void) {
        let observer = WindowObserver.for(window)
        let token = observer.addHandler(handle)
        cancel = { observer.removeHandler(token) }
    }

    convenience init(for window: NSWindow, onInterruption handle: @escaping @MainActor (WindowInputInterruption) -> Void) {
        self.init(for: window) { [weak window] event, state in
            switch WindowInputInterruption.classify(event, state: state, window: window) {
            case let interruption?: handle(interruption)
            case nil: break
            }
        }
    }

    isolated deinit { cancel() }
}

@MainActor final class MouseMoveDelivery {
    private static let active = NSMapTable<NSWindow, MouseMoveDelivery>.weakToWeakObjects()
    private weak var window: NSWindow?
    private let originallyEnabled: Bool

    static func acquire(for window: NSWindow) -> MouseMoveDelivery {
        active.object(forKey: window)
            ?? {
                let delivery = MouseMoveDelivery(window: window)
                active.setObject(delivery, forKey: window)
                return delivery
            }()
    }

    private init(window: NSWindow) {
        self.window = window
        originallyEnabled = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
    }

    isolated deinit { window?.acceptsMouseMovedEvents = originallyEnabled }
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
