public import AppKit
internal import Concurrency
public import SwiftUI
package import Tagged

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
    case willMiniaturize
    case miniaturized
    case deminiaturized
    case willEnterFullScreen
    case enteredFullScreen
    case exitedFullScreen
    case willBeginSheet
    case willClose
    case applicationActivated
    case willResignActive
    case applicationDeactivated
    case screenParametersChanged
    case activeSpaceChanged
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable package final class WindowObserver {
    private static let registry = NSMapTable<NSWindow, WindowObserver>.weakToStrongObjects()

    public private(set) weak var window: NSWindow?
    public private(set) var state: WindowState

    private let center: NotificationCenter
    private let workspaceCenter: NotificationCenter
    private var observationTokens: [NotificationCenter.ObservationToken] = []
    private var workspaceObservationToken: NotificationCenter.ObservationToken?
    private var contentFrameObservation: NotificationCenter.ObservationToken?
    private weak var observedContentView: NSView?
    @ObservationIgnored private let broadcast = Broadcast<WindowEvent>()
    private var handlers: [Tagged<WindowObserver, UUID>: @MainActor (WindowEvent, WindowState) -> Void] = [:]

    package init(window: NSWindow, center: NotificationCenter = .default, workspace: NSWorkspace = .shared, workspaceCenter: NotificationCenter? = nil) {
        self.window = window
        self.center = center
        self.workspaceCenter = workspaceCenter ?? workspace.notificationCenter
        self.state = WindowState(window: window)
        installObservers(on: window, workspace: workspace)
    }

    isolated deinit {
        tearDownObservers()
        handlers.removeAll()
    }

    public static func `for`(_ window: NSWindow) -> WindowObserver {
        registry.object(forKey: window)
            ?? {
                let observer = WindowObserver(window: window)
                registry.setObject(observer, forKey: window)
                return observer
            }()
    }

    public static func existing(for window: NSWindow) -> WindowObserver? { registry.object(forKey: window) }

    public func events() -> AsyncStream<WindowEvent> { broadcast.stream() }

    @discardableResult public func addHandler(_ handler: @escaping @MainActor (WindowEvent, WindowState) -> Void) -> Tagged<WindowObserver, UUID> {
        let token = Tagged<WindowObserver, UUID>(rawValue: UUID())
        handlers[token] = handler
        return token
    }

    public func removeHandler(_ token: Tagged<WindowObserver, UUID>) { handlers.removeValue(forKey: token) }

    public func synchronize() { refreshState(emitting: nil) }

    private func installObservers(on window: NSWindow, workspace: NSWorkspace) {
        func observeWindow<Message: NotificationCenter.MainActorMessage>(_ messageType: Message.Type, emitting event: WindowEvent) -> NotificationCenter.ObservationToken
        where Message.Subject == NSWindow { center.addObserver(of: window, for: messageType) { [weak self] _ in self?.handleNotification(event) } }

        func observeApplication<Message: NotificationCenter.MainActorMessage>(_ messageType: Message.Type, emitting event: WindowEvent) -> NotificationCenter.ObservationToken
        where Message.Subject == NSApplication { center.addObserver(of: NSApplication.shared, for: messageType) { [weak self] _ in self?.handleNotification(event) } }

        observationTokens = [
            observeWindow(NSWindow.DidBecomeKeyMessage.self, emitting: .becameKey), observeWindow(NSWindow.DidResignKeyMessage.self, emitting: .resignedKey),
            observeWindow(NSWindow.DidBecomeMainMessage.self, emitting: .becameMain), observeWindow(NSWindow.DidResignMainMessage.self, emitting: .resignedMain),
            observeWindow(NSWindow.DidMoveMessage.self, emitting: .moved), observeWindow(NSWindow.DidResizeMessage.self, emitting: .resized),
            observeWindow(NSWindow.WillStartLiveResizeMessage.self, emitting: .liveResizeBegan), observeWindow(NSWindow.DidEndLiveResizeMessage.self, emitting: .liveResizeEnded),
            observeWindow(NSWindow.DidChangeScreenMessage.self, emitting: .changedScreen), observeWindow(NSWindow.DidChangeBackingPropertiesMessage.self, emitting: .changedBackingProperties),
            observeWindow(NSWindow.DidChangeOcclusionStateMessage.self, emitting: .changedOcclusion), observeWindow(NSWindow.WillMiniaturizeMessage.self, emitting: .willMiniaturize),
            observeWindow(NSWindow.DidMiniaturizeMessage.self, emitting: .miniaturized), observeWindow(NSWindow.DidDeminiaturizeMessage.self, emitting: .deminiaturized),
            observeWindow(NSWindow.WillEnterFullScreenMessage.self, emitting: .willEnterFullScreen), observeWindow(NSWindow.DidEnterFullScreenMessage.self, emitting: .enteredFullScreen),
            observeWindow(NSWindow.DidExitFullScreenMessage.self, emitting: .exitedFullScreen), observeWindow(NSWindow.WillBeginSheetMessage.self, emitting: .willBeginSheet),
            observeWindow(NSWindow.WillCloseMessage.self, emitting: .willClose), observeApplication(NSApplication.DidBecomeActiveMessage.self, emitting: .applicationActivated),
            observeApplication(NSApplication.WillResignActiveMessage.self, emitting: .willResignActive),
            observeApplication(NSApplication.DidResignActiveMessage.self, emitting: .applicationDeactivated),
            observeApplication(NSApplication.DidChangeScreenParametersMessage.self, emitting: .screenParametersChanged)
        ]

        workspaceObservationToken = workspaceCenter.addObserver(of: workspace, for: NSWorkspace.ActiveSpaceDidChangeMessage.self) { [weak self] _ in await self?.handleNotification(.activeSpaceChanged)
        }

        trackContentView(of: window)
    }

    private func trackContentView(of window: NSWindow) {
        let content = window.contentView
        switch observedContentView {
        case let previous where previous === content: break
        default:
            switch contentFrameObservation.take() {
            case let observation?: center.removeObserver(observation)
            case nil: break
            }
            observedContentView = content
            contentFrameObservation = content.map { view in
                view.postsFrameChangedNotifications = true
                return center.addObserver(of: view, for: NSView.FrameDidChangeMessage.self) { [weak self] _ in self?.refreshState(emitting: nil) }
            }
        }
    }

    private func tearDownObservers() {
        switch contentFrameObservation.take() {
        case let observation?: center.removeObserver(observation)
        case nil: break
        }
        observedContentView = nil
        observationTokens.forEach(center.removeObserver)
        observationTokens.removeAll()
        switch workspaceObservationToken.take() {
        case let observation?: workspaceCenter.removeObserver(observation)
        case nil: break
        }
    }

    private func handleNotification(_ event: WindowEvent) {
        switch (window, event) {
        case (nil, _): break
        case (let closing?, .willClose):
            refreshState(emitting: event)
            Self.registry.removeObject(forKey: closing)
            window = nil
            state = .detached
            tearDownObservers()
            handlers.removeAll()
            broadcast.finish()
        case (.some, _): refreshState(emitting: event)
        }
    }

    private func refreshState(emitting event: WindowEvent?) {
        switch window {
        case let window?:
            trackContentView(of: window)
            let updated = WindowState(window: window)
            switch (state, event) {
            case (updated, let event?): emit(event, state: updated)
            case (updated, nil): break
            default:
                state = updated
                switch event {
                case let event?: emit(event, state: updated)
                case nil: break
                }
                switch state {
                case updated: emit(.stateChanged(updated), state: updated)
                default: break
                }
            }
        case nil: break
        }
    }

    private func emit(_ event: WindowEvent, state: WindowState) {
        handlers.values.forEach { $0(event, state) }
        broadcast.yield(event)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct WindowAttachmentProbeView: NSViewRepresentable {
    let relay: WindowObserverRelay
    let onWindowChange: (@MainActor (NSWindow?) -> Void)?
    let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    func makeNSView(context _: Context) -> ProbeNSView {
        relay.syncCallbacks(onWindowChange: onWindowChange, onEvent: onEvent)
        return ProbeNSView { [weak relay] newWindow in relay?.scheduleAttachment(to: newWindow) }
    }

    func updateNSView(_: ProbeNSView, context _: Context) { relay.syncCallbacks(onWindowChange: onWindowChange, onEvent: onEvent) }

    static func dismantleNSView(_ view: ProbeNSView, coordinator _: ()) { view.detach() }

    final class ProbeNSView: NSView {
        var onWindowChange: @MainActor (NSWindow?) -> Void
        private weak var reportedWindow: NSWindow?

        init(onWindowChange: @escaping @MainActor (NSWindow?) -> Void) {
            self.onWindowChange = onWindowChange
            super.init(frame: .zero)
            isHidden = true
        }

        @available(*, unavailable) required init?(coder _: NSCoder) { nil }

        override var intrinsicContentSize: NSSize { .zero }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let current = unsafe window
            switch current {
            case let window where window === reportedWindow: break
            default:
                reportedWindow = current
                onWindowChange(current)
            }
        }

        func detach() {
            switch reportedWindow {
            case .some:
                reportedWindow = nil
                onWindowChange(nil)
            case nil: break
            }
        }
    }
}

@MainActor @Observable private final class WindowObserverRelay {
    var observer: WindowObserver?
    @ObservationIgnored var onWindowChange: (@MainActor (NSWindow?) -> Void)?
    @ObservationIgnored var onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?
    @ObservationIgnored private var handlerToken: Tagged<WindowObserver, UUID>?
    @ObservationIgnored private var attachment: Task<Void, Never>?

    isolated deinit {
        attachment?.cancel()
        switch handlerToken {
        case let token?: observer?.removeHandler(token)
        case nil: break
        }
    }

    func scheduleAttachment(to window: NSWindow?) {
        attachment?.cancel()
        attachment = Task { @MainActor [weak self, weak window] in
            switch self {
            case let relay? where !Task.isCancelled: relay.attach(to: window)
            default: break
            }
        }
    }

    private func attach(to window: NSWindow?) {
        attachment = nil
        let nextObserver = window.map(WindowObserver.for)
        switch observer {
        case let current where current === nextObserver: break
        default:
            switch handlerToken.take() {
            case let token?: observer?.removeHandler(token)
            case nil: break
            }
            observer = nextObserver
            handlerToken = nextObserver?.addHandler { [weak self] event, state in
                self?.onEvent?(event, state)
                switch event {
                case .willClose: self?.scheduleAttachment(to: nil)
                default: break
                }
            }
            onWindowChange?(window)
        }
    }

    func syncCallbacks(onWindowChange: (@MainActor (NSWindow?) -> Void)?, onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?) {
        self.onWindowChange = onWindowChange
        self.onEvent = onEvent
    }
}

private struct WindowObserverModifier: ViewModifier {
    private let onWindowChange: (@MainActor (NSWindow?) -> Void)?
    private let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    @State private var relay = WindowObserverRelay()

    init(onWindowChange: (@MainActor (NSWindow?) -> Void)? = nil, onEvent: (@MainActor (WindowEvent, WindowState) -> Void)? = nil) {
        self.onWindowChange = onWindowChange
        self.onEvent = onEvent
    }

    func body(content: Content) -> some View {
        content.environment(\.windowState, relay.observer?.state ?? .detached).background {
            WindowAttachmentProbeView(relay: relay, onWindowChange: onWindowChange, onEvent: onEvent).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

extension View {
    public func observeWindow(onChange: (@MainActor (NSWindow?) -> Void)? = nil) -> some View { modifier(WindowObserverModifier(onWindowChange: onChange)) }

    public func onWindowEvent(onWindowChange: (@MainActor (NSWindow?) -> Void)? = nil, _ handler: @escaping @MainActor (WindowEvent, WindowState) -> Void) -> some View {
        modifier(WindowObserverModifier(onWindowChange: onWindowChange, onEvent: handler))
    }
}
