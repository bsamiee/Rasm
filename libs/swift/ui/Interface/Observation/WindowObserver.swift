public import AppKit
internal import Concurrency
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum WindowEvent: Equatable, Sendable {
    case stateChanged(WindowState)
    case becameKey
    case resignedKey
    case becameMain
    case resignedMain
    case willMove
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
    case didEndSheet
    case willClose
    case applicationActivated
    case willResignActive
    case applicationDeactivated
    case screenParametersChanged
    case activeSpaceChanged
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor package final class WindowObservation {
    let observer: WindowObserver
    private let id = UUID()

    init(_ observer: WindowObserver, _ handle: @escaping @MainActor (WindowEvent, WindowState) -> Void) {
        self.observer = observer
        observer.handlers[id] = handle
    }

    package convenience init(for window: NSWindow, _ handle: @escaping @MainActor (WindowEvent, WindowState) -> Void) { self.init(WindowObserver.observing(window), handle) }

    isolated deinit { observer.handlers[id] = nil }
}

@MainActor @Observable final class WindowObserver {
    private static let registry = NSMapTable<NSWindow, WindowObserver>.weakToWeakObjects()

    private(set) weak var window: NSWindow?
    private(set) var state: WindowState

    @ObservationIgnored private var observations: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var contentFrameObservation: NotificationCenter.ObservationToken?
    @ObservationIgnored private weak var observedContentView: NSView?
    @ObservationIgnored private let broadcast = Broadcast<WindowEvent>()
    @ObservationIgnored fileprivate var handlers: [UUID: @MainActor (WindowEvent, WindowState) -> Void] = [:]

    init(state: WindowState) { self.state = state }

    static func observing(_ window: NSWindow) -> WindowObserver {
        registry.object(forKey: window)
            ?? {
                let observer = WindowObserver(state: WindowState(window: window))
                registry.setObject(observer, forKey: window)
                observer.window = window
                observer.installObservers(on: window, workspace: .shared)
                return observer
            }()
    }

    static func existing(for window: NSWindow) -> WindowObserver? { registry.object(forKey: window) }

    func events() -> AsyncStream<WindowEvent> { broadcast.stream() }

    func synchronize(emitting event: WindowEvent? = nil) {
        window.map { window in
            trackContentView(of: window)
            receive(event, state: WindowState(window: window))
        }
    }

    private func installObservers(on window: NSWindow, workspace: NSWorkspace) {
        func observeWindow<Message: NotificationCenter.MainActorMessage>(_ messageType: Message.Type, emitting event: WindowEvent) -> NotificationCenter.ObservationToken
        where Message.Subject == NSWindow { NotificationCenter.default.addObserver(of: window, for: messageType) { [weak self] _ in self?.synchronize(emitting: event) } }

        func observeApplication<Message: NotificationCenter.MainActorMessage>(_ messageType: Message.Type, emitting event: WindowEvent) -> NotificationCenter.ObservationToken
        where Message.Subject == NSApplication { NotificationCenter.default.addObserver(for: messageType) { [weak self] _ in self?.synchronize(emitting: event) } }

        observations = [
            observeWindow(NSWindow.DidBecomeKeyMessage.self, emitting: .becameKey), observeWindow(NSWindow.DidResignKeyMessage.self, emitting: .resignedKey),
            observeWindow(NSWindow.DidBecomeMainMessage.self, emitting: .becameMain), observeWindow(NSWindow.DidResignMainMessage.self, emitting: .resignedMain),
            observeWindow(NSWindow.WillMoveMessage.self, emitting: .willMove), observeWindow(NSWindow.DidMoveMessage.self, emitting: .moved),
            observeWindow(NSWindow.DidResizeMessage.self, emitting: .resized), observeWindow(NSWindow.WillStartLiveResizeMessage.self, emitting: .liveResizeBegan),
            observeWindow(NSWindow.DidEndLiveResizeMessage.self, emitting: .liveResizeEnded), observeWindow(NSWindow.DidChangeScreenMessage.self, emitting: .changedScreen),
            observeWindow(NSWindow.DidChangeBackingPropertiesMessage.self, emitting: .changedBackingProperties),
            observeWindow(NSWindow.DidChangeOcclusionStateMessage.self, emitting: .changedOcclusion), observeWindow(NSWindow.WillMiniaturizeMessage.self, emitting: .willMiniaturize),
            observeWindow(NSWindow.DidMiniaturizeMessage.self, emitting: .miniaturized), observeWindow(NSWindow.DidDeminiaturizeMessage.self, emitting: .deminiaturized),
            observeWindow(NSWindow.WillEnterFullScreenMessage.self, emitting: .willEnterFullScreen), observeWindow(NSWindow.DidEnterFullScreenMessage.self, emitting: .enteredFullScreen),
            observeWindow(NSWindow.DidExitFullScreenMessage.self, emitting: .exitedFullScreen), observeWindow(NSWindow.WillBeginSheetMessage.self, emitting: .willBeginSheet),
            observeWindow(NSWindow.DidEndSheetMessage.self, emitting: .didEndSheet), observeWindow(NSWindow.WillCloseMessage.self, emitting: .willClose),
            observeApplication(NSApplication.DidBecomeActiveMessage.self, emitting: .applicationActivated), observeApplication(NSApplication.WillResignActiveMessage.self, emitting: .willResignActive),
            observeApplication(NSApplication.DidResignActiveMessage.self, emitting: .applicationDeactivated),
            observeApplication(NSApplication.DidChangeScreenParametersMessage.self, emitting: .screenParametersChanged),
            workspace.notificationCenter.addObserver(of: workspace, for: NSWorkspace.ActiveSpaceDidChangeMessage.self) { [weak self] _ in await self?.synchronize(emitting: .activeSpaceChanged) }
        ]
        trackContentView(of: window)
    }

    private func trackContentView(of window: NSWindow) {
        let content = window.contentView
        switch observedContentView {
        case let previous where previous === content: break
        default:
            observedContentView = content
            contentFrameObservation = content.map { view in
                view.postsFrameChangedNotifications = true
                return NotificationCenter.default.addObserver(of: view, for: NSView.FrameDidChangeMessage.self) { [weak self] _ in self?.synchronize() }
            }
        }
    }

    func receive(_ event: WindowEvent?, state updated: WindowState) {
        let changed = state != updated
        state = updated
        event.map { emit($0, state: updated) }
        switch event {
        case .willClose:
            window.map { Self.registry.removeObject(forKey: $0) }
            window = nil
            state = .detached
            observations = []
            contentFrameObservation = nil
            handlers.removeAll()
            broadcast.finish()
        case _ where changed && state == updated: emit(.stateChanged(updated), state: updated)
        default: break
        }
    }

    private func emit(_ event: WindowEvent, state: WindowState) {
        handlers.values.forEach { $0(event, state) }
        broadcast.yield(event)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor @Observable private final class WindowAttachment {
    private(set) var observation: WindowObservation?
    @ObservationIgnored var onChange: (@MainActor (NSWindow?) -> Void)?
    @ObservationIgnored var onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?
    @ObservationIgnored private var attachment: Task<Void, Never>?

    isolated deinit { attachment?.cancel() }

    func schedule(_ window: NSWindow?) {
        attachment?.cancel()
        attachment = Task { @MainActor [weak self, weak window] in
            switch self {
            case let owner? where !Task.isCancelled: owner.attach(to: window)
            default: break
            }
        }
    }

    private func attach(to window: NSWindow?) {
        attachment = nil
        let next = window.map(WindowObserver.observing)
        switch observation?.observer {
        case let current where current === next: break
        default:
            observation = next.map { observer in
                WindowObservation(observer) { [weak self] event, state in
                    self?.onEvent?(event, state)
                    switch event {
                    case .willClose: self?.schedule(nil)
                    default: break
                    }
                }
            }
            onChange?(window)
        }
    }
}

private struct WindowAttachmentView: NSViewRepresentable {
    let attachment: WindowAttachment
    let onChange: (@MainActor (NSWindow?) -> Void)?
    let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    func makeNSView(context _: Context) -> Host {
        let host = Host()
        host.isHidden = true
        host.attachment = attachment
        return host
    }

    func updateNSView(_: Host, context _: Context) {
        attachment.onChange = onChange
        attachment.onEvent = onEvent
    }

    static func dismantleNSView(_ view: Host, coordinator _: ()) {
        view.attachment?.schedule(nil)
        view.attachment = nil
    }

    final class Host: NSView {
        weak var attachment: WindowAttachment?

        override var intrinsicContentSize: NSSize { .zero }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            unsafe attachment?.schedule(window)
        }
    }
}

private struct WindowObserverModifier: ViewModifier {
    let chrome: WindowChromeConfiguration?
    let onChange: (@MainActor (NSWindow?) -> Void)?
    let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?

    @State private var attachment = WindowAttachment()

    func body(content: Content) -> some View {
        let observer = attachment.observation?.observer
        return content.environment(\.windowState, observer?.state ?? .detached).background {
            WindowAttachmentView(attachment: attachment, onChange: onChange, onEvent: onEvent).allowsHitTesting(false).accessibilityHidden(true)
        }.onChange(of: chrome) { _, next in
            switch (next, observer?.window) {
            case (let configuration?, let window?): configuration.apply(to: window)
            default: break
            }
        }
    }
}

extension View {
    public func observeWindow(onEvent: (@MainActor (WindowEvent, WindowState) -> Void)? = nil, onChange: (@MainActor (NSWindow?) -> Void)? = nil) -> some View {
        modifier(WindowObserverModifier(chrome: nil, onChange: onChange, onEvent: onEvent))
    }

    public func windowChrome(_ configuration: WindowChromeConfiguration) -> some View {
        modifier(WindowObserverModifier(chrome: configuration, onChange: { $0.map { configuration.apply(to: $0) } }, onEvent: nil))
    }
}
