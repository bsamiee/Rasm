public import AppKit
public import SwiftUI
private import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public enum WindowEvent: Equatable, Sendable {
    case stateChanged(WindowState)
    case becameKey
    case resignedKey
    case becameMain
    case resignedMain
    case moved
    case resized
    case liveResizeBegan
    case liveResizeEnded
    case changedScreen
    case changedBackingProperties
    case changedOcclusion
    case miniaturized
    case deminiaturized
    case enteredFullScreen
    case exitedFullScreen
    case willClose
    case applicationActivated
    case applicationDeactivated
    case screenParametersChanged
}

public struct WindowObservationToken: Hashable, Sendable {
    fileprivate let id: UUID
}

// --- [SERVICES] ------------------------------------------------------------------------

internal final class EventBroadcast<Element: Sendable>: Sendable {
    private let storage = Mutex<[UUID: AsyncStream<Element>.Continuation]>([:])

    func stream() -> AsyncStream<Element> {
        AsyncStream { continuation in
            let id = UUID()
            storage.withLock { entries in entries[id] = continuation }
            continuation.onTermination = { @Sendable _ in
                self.storage.withLock { entries in _ = entries.removeValue(forKey: id) }
            }
        }
    }

    func yield(_ value: Element) {
        let active = storage.withLock { entries in Array(entries.values) }
        for continuation in active {
            continuation.yield(value)
        }
    }

    func finishAll() {
        let active = storage.withLock { entries in
            exchange(&entries, with: [:])
        }
        for continuation in active.values {
            continuation.finish()
        }
    }
}

@MainActor
@Observable
public final class WindowObserver {
    private static let registry = NSMapTable<NSWindow, WindowObserver>.weakToStrongObjects()

    public private(set) weak var window: NSWindow?
    public private(set) var state: WindowState

    private let center: NotificationCenter
    private var observationTokens: [NotificationCenter.ObservationToken] = []
    private var contentLayoutObservation: NSKeyValueObservation?
    private let broadcast = EventBroadcast<WindowEvent>()
    private var handlers: [UUID: @MainActor (WindowEvent, WindowState) -> Void] = [:]

    private init(window: NSWindow, center: NotificationCenter = .default) {
        self.window = window
        self.center = center
        self.state = WindowState(window: window)
        installObservers(on: window)
    }

    isolated deinit {
        tearDownObservers()
        broadcast.finishAll()
        handlers.removeAll()
    }

    public static func `for`(_ window: NSWindow) -> WindowObserver {
        if let existing = registry.object(forKey: window) {
            return existing
        }
        let created = WindowObserver(window: window)
        registry.setObject(created, forKey: window)
        return created
    }

    public static func existing(for window: NSWindow) -> WindowObserver? {
        registry.object(forKey: window)
    }

    public func events() -> AsyncStream<WindowEvent> {
        broadcast.stream()
    }

    @discardableResult
    public func addHandler(_ handler: @escaping @MainActor (WindowEvent, WindowState) -> Void) -> WindowObservationToken {
        let token = WindowObservationToken(id: UUID())
        handlers[token.id] = handler
        return token
    }

    public func removeHandler(_ token: WindowObservationToken) {
        handlers.removeValue(forKey: token.id)
    }

    public func synchronize() {
        refreshState(emitting: nil)
    }

    private func installObservers(on window: NSWindow) {
        func observeWindow<Message: NotificationCenter.MainActorMessage>(
            _ messageType: Message.Type,
            emitting event: WindowEvent,
        ) -> NotificationCenter.ObservationToken where Message.Subject == NSWindow {
            center.addObserver(of: window, for: messageType) { [weak self] _ in
                self?.handleNotification(event)
            }
        }

        func observeApplication<Message: NotificationCenter.MainActorMessage>(
            _ messageType: Message.Type,
            emitting event: WindowEvent,
        ) -> NotificationCenter.ObservationToken where Message.Subject == NSApplication {
            center.addObserver(of: NSApplication.shared, for: messageType) { [weak self] _ in
                self?.handleNotification(event)
            }
        }

        observationTokens = [
            observeWindow(NSWindow.DidBecomeKeyMessage.self, emitting: .becameKey),
            observeWindow(NSWindow.DidResignKeyMessage.self, emitting: .resignedKey),
            observeWindow(NSWindow.DidBecomeMainMessage.self, emitting: .becameMain),
            observeWindow(NSWindow.DidResignMainMessage.self, emitting: .resignedMain),
            observeWindow(NSWindow.DidMoveMessage.self, emitting: .moved),
            observeWindow(NSWindow.DidResizeMessage.self, emitting: .resized),
            observeWindow(NSWindow.WillStartLiveResizeMessage.self, emitting: .liveResizeBegan),
            observeWindow(NSWindow.DidEndLiveResizeMessage.self, emitting: .liveResizeEnded),
            observeWindow(NSWindow.DidChangeScreenMessage.self, emitting: .changedScreen),
            observeWindow(NSWindow.DidChangeBackingPropertiesMessage.self, emitting: .changedBackingProperties),
            observeWindow(NSWindow.DidChangeOcclusionStateMessage.self, emitting: .changedOcclusion),
            observeWindow(NSWindow.DidMiniaturizeMessage.self, emitting: .miniaturized),
            observeWindow(NSWindow.DidDeminiaturizeMessage.self, emitting: .deminiaturized),
            observeWindow(NSWindow.DidEnterFullScreenMessage.self, emitting: .enteredFullScreen),
            observeWindow(NSWindow.DidExitFullScreenMessage.self, emitting: .exitedFullScreen),
            observeWindow(NSWindow.WillCloseMessage.self, emitting: .willClose),
            observeApplication(NSApplication.DidBecomeActiveMessage.self, emitting: .applicationActivated),
            observeApplication(NSApplication.DidResignActiveMessage.self, emitting: .applicationDeactivated),
            observeApplication(NSApplication.DidChangeScreenParametersMessage.self, emitting: .screenParametersChanged),
        ]

        contentLayoutObservation = window.observe(\.contentLayoutRect, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshState(emitting: nil)
            }
        }
    }

    private func tearDownObservers() {
        for token in observationTokens {
            center.removeObserver(token)
        }
        observationTokens.removeAll()
        contentLayoutObservation?.invalidate()
        contentLayoutObservation = nil
    }

    private func handleNotification(_ event: WindowEvent) {
        refreshState(emitting: event)
        guard event == .willClose else { return }
        if let window {
            Self.registry.removeObject(forKey: window)
        }
        tearDownObservers()
        broadcast.finishAll()
    }

    private func refreshState(emitting event: WindowEvent?) {
        guard let window else { return }
        let updated = WindowState(window: window)
        let changed = updated != state
        if changed {
            state = updated
        }
        if let event {
            emit(event, state: updated)
        }
        if changed {
            emit(.stateChanged(updated), state: updated)
        }
    }

    private func emit(_ event: WindowEvent, state: WindowState) {
        for handler in handlers.values {
            handler(event, state)
        }
        broadcast.yield(event)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct WindowAttachmentProbeView: NSViewRepresentable {
    let onWindowChange: @MainActor (NSWindow?) -> Void

    func makeNSView(context _: Context) -> ProbeNSView {
        ProbeNSView(onWindowChange: onWindowChange)
    }

    func updateNSView(_ view: ProbeNSView, context _: Context) {
        view.onWindowChange = onWindowChange
    }

    static func dismantleNSView(_ view: ProbeNSView, coordinator _: ()) {
        view.detach()
    }

    final class ProbeNSView: NSView {
        var onWindowChange: @MainActor (NSWindow?) -> Void
        private weak var reportedWindow: NSWindow?

        init(onWindowChange: @escaping @MainActor (NSWindow?) -> Void) {
            self.onWindowChange = onWindowChange
            super.init(frame: .zero)
            isHidden = true
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        override var intrinsicContentSize: NSSize {
            .zero
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let current = unsafe window
            guard current !== reportedWindow else { return }
            reportedWindow = current
            onWindowChange(current)
        }

        func detach() {
            guard reportedWindow != nil else { return }
            reportedWindow = nil
            onWindowChange(nil)
        }
    }
}

@MainActor
private final class WindowObserverRelay {
    var onWindowChange: (@MainActor (NSWindow?) -> Void)?
    var onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?
    var observer: WindowObserver?
    var handlerToken: WindowObservationToken?

    func attach(to window: NSWindow?) {
        if let observer, let handlerToken {
            observer.removeHandler(handlerToken)
            self.handlerToken = nil
        }
        let nextObserver = window.map(WindowObserver.for)
        observer = nextObserver
        if let nextObserver, onEvent != nil {
            handlerToken = nextObserver.addHandler { [weak self] event, state in
                self?.onEvent?(event, state)
            }
        }
        onWindowChange?(window)
    }

    func syncCallbacks(
        onWindowChange: (@MainActor (NSWindow?) -> Void)?,
        onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?,
    ) {
        self.onWindowChange = onWindowChange
        self.onEvent = onEvent
        switch (observer, onEvent != nil, handlerToken) {
            case (let observer?, true, nil):
                handlerToken = observer.addHandler { [weak self] event, state in
                    self?.onEvent?(event, state)
                }
            case (let observer?, false, let token?):
                observer.removeHandler(token)
                handlerToken = nil
            default:
                break
        }
    }
}

public struct WindowObserverModifier: ViewModifier {
    private let onWindowChange: (@MainActor (NSWindow?) -> Void)?
    private let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    @State private var relay = WindowObserverRelay()

    public init(
        onWindowChange: (@MainActor (NSWindow?) -> Void)? = nil,
        onEvent: (@MainActor (WindowEvent, WindowState) -> Void)? = nil,
    ) {
        self.onWindowChange = onWindowChange
        self.onEvent = onEvent
    }

    public func body(content: Content) -> some View {
        relay.syncCallbacks(onWindowChange: onWindowChange, onEvent: onEvent)
        return
            content
            .environment(\.windowState, relay.observer?.state ?? .detached)
            .background {
                WindowAttachmentProbeView { newWindow in
                    relay.attach(to: newWindow)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

extension View {
    public func observeWindow(onChange: (@MainActor (NSWindow?) -> Void)? = nil) -> some View {
        modifier(WindowObserverModifier(onWindowChange: onChange))
    }

    public func onWindowEvent(
        onWindowChange: (@MainActor (NSWindow?) -> Void)? = nil,
        _ handler: @escaping @MainActor (WindowEvent, WindowState) -> Void,
    ) -> some View {
        modifier(WindowObserverModifier(onWindowChange: onWindowChange, onEvent: handler))
    }
}
