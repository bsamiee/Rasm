public import AppKit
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

@MainActor @Observable public final class WindowObserver {
    private static let registry = NSMapTable<NSWindow, WindowObserver>.weakToWeakObjects()

    public private(set) weak var window: NSWindow?
    public private(set) var windowNumber: Int
    public private(set) var frame: CGRect
    public private(set) var contentLayoutRect: CGRect
    public private(set) var screenFrame: CGRect
    public private(set) var screenVisibleFrame: CGRect
    public private(set) var backingScaleFactor: CGFloat
    public private(set) var isKey: Bool
    public private(set) var isMain: Bool
    public private(set) var isVisible: Bool
    public private(set) var isMiniaturized: Bool
    public private(set) var isFullScreen: Bool
    public private(set) var isLiveResizing: Bool
    public private(set) var isOccluded: Bool
    public private(set) var isActiveApplication: Bool

    @ObservationIgnored public private(set) var currentState: WindowState
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var observations: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var contentFrameObservation: NotificationCenter.ObservationToken?
    @ObservationIgnored private weak var observedContentView: NSView?
    @ObservationIgnored fileprivate var handlers: [UUID: @MainActor (WindowEvent, WindowState) -> Void] = [:]

    public var state: WindowState {
        WindowState(
            windowNumber: windowNumber, frame: frame, contentLayoutRect: contentLayoutRect, screenFrame: screenFrame, screenVisibleFrame: screenVisibleFrame, backingScaleFactor: backingScaleFactor,
            isKey: isKey, isMain: isMain, isVisible: isVisible, isMiniaturized: isMiniaturized, isFullScreen: isFullScreen, isLiveResizing: isLiveResizing, isOccluded: isOccluded,
            isActiveApplication: isActiveApplication)
    }

    public var visibility: WindowVisibility { WindowVisibility(windowNumber: windowNumber, isVisible: isVisible, isOccluded: isOccluded, isMiniaturized: isMiniaturized) }

    public init(state: WindowState) {
        self.windowNumber = state.windowNumber
        self.frame = state.frame
        self.contentLayoutRect = state.contentLayoutRect
        self.screenFrame = state.screenFrame
        self.screenVisibleFrame = state.screenVisibleFrame
        self.backingScaleFactor = state.backingScaleFactor
        self.isKey = state.isKey
        self.isMain = state.isMain
        self.isVisible = state.isVisible
        self.isMiniaturized = state.isMiniaturized
        self.isFullScreen = state.isFullScreen
        self.isLiveResizing = state.isLiveResizing
        self.isOccluded = state.isOccluded
        self.isActiveApplication = state.isActiveApplication
        self.currentState = state
    }

    public static func observing(_ window: NSWindow) -> WindowObserver {
        switch registry.object(forKey: window) {
        case let existing? where !existing.isClosed: existing
        default:
            {
                let observer = WindowObserver(state: WindowState(window: window))
                registry.setObject(observer, forKey: window)
                observer.window = window
                observer.installObservers(on: window, workspace: .shared)
                return observer
            }()
        }
    }

    public static func existing(for window: NSWindow) -> WindowObserver? {
        switch registry.object(forKey: window) {
        case let existing? where !existing.isClosed: existing
        default: nil
        }
    }

    public func synchronize(emitting event: WindowEvent? = nil) {
        switch isClosed ? nil : window {
        case let window?:
            trackContentView(of: window)
            let updated = WindowState(window: window)
            switch isParkedRedundant(event: event, updated: updated) ? nil as WindowState? : updated {
            case let next?: receive(event, state: next)
            case nil: break
            }
        case nil: break
        }
    }

    private func isParkedRedundant(event: WindowEvent?, updated: WindowState) -> Bool {
        let staysParked = !currentState.isVisible && !currentState.isMiniaturized && !updated.isVisible && !updated.isMiniaturized
        return switch (staysParked, event) {
        case (true, .applicationActivated), (true, .willResignActive), (true, .applicationDeactivated), (true, .screenParametersChanged), (true, .activeSpaceChanged): true
        default: false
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
        switch isClosed ? nil as WindowState? : updated {
        case nil: break
        case let next?:
            let changed = currentState != next
            apply(next)
            event.map { emit($0, state: next) }
            switch event {
            case .willClose:
                isClosed = true
                window.map { Self.registry.removeObject(forKey: $0) }
                window = nil
                apply(.detached)
                observations = []
                contentFrameObservation = nil
                observedContentView = nil
                handlers.removeAll()
            case _ where changed && currentState == next: emit(.stateChanged(next), state: next)
            default: break
            }
        }
    }

    private func apply(_ updated: WindowState) {
        currentState = updated
        assign(\.windowNumber, to: updated.windowNumber)
        assign(\.frame, to: updated.frame)
        assign(\.contentLayoutRect, to: updated.contentLayoutRect)
        assign(\.screenFrame, to: updated.screenFrame)
        assign(\.screenVisibleFrame, to: updated.screenVisibleFrame)
        assign(\.backingScaleFactor, to: updated.backingScaleFactor)
        assign(\.isKey, to: updated.isKey)
        assign(\.isMain, to: updated.isMain)
        assign(\.isVisible, to: updated.isVisible)
        assign(\.isMiniaturized, to: updated.isMiniaturized)
        assign(\.isFullScreen, to: updated.isFullScreen)
        assign(\.isLiveResizing, to: updated.isLiveResizing)
        assign(\.isOccluded, to: updated.isOccluded)
        assign(\.isActiveApplication, to: updated.isActiveApplication)
    }

    private func assign<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<WindowObserver, Value>, to value: Value) {
        switch self[keyPath: keyPath] == value ? nil as Value? : value {
        case let updated?: self[keyPath: keyPath] = updated
        case nil: break
        }
    }

    private func emit(_ event: WindowEvent, state: WindowState) { Array(handlers.values).forEach { handler in handler(event, state) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@MainActor @Observable private final class WindowAttachment {
    private(set) var observation: WindowObservation?
    @ObservationIgnored var onChange: (@MainActor (NSWindow?) -> Void)?
    @ObservationIgnored var onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?
    @ObservationIgnored private var attachment: Task<Void, Never>?
    @ObservationIgnored private weak var pendingWindow: NSWindow?
    @ObservationIgnored private var hasPendingWindow = false

    isolated deinit { attachment?.cancel() }

    func schedule(_ window: NSWindow?) {
        pendingWindow = window
        hasPendingWindow = true
        switch attachment {
        case .some: break
        case nil:
            attachment = Task { @MainActor [weak self] in
                switch self {
                case let owner? where !Task.isCancelled: owner.flushPending()
                default: break
                }
            }
        }
    }

    private func flushPending() {
        attachment = nil
        switch hasPendingWindow ? Optional(pendingWindow) : nil {
        case let target?:
            hasPendingWindow = false
            pendingWindow = nil
            attach(to: target)
        case nil: break
        }
    }

    private func attach(to window: NSWindow?) {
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
    let onUpdate: (@MainActor () -> Void)?

    func makeNSView(context _: Context) -> Host {
        let host = Host()
        host.isHidden = true
        host.attachment = attachment
        return host
    }

    func updateNSView(_: Host, context _: Context) {
        attachment.onChange = onChange
        attachment.onEvent = onEvent
        onUpdate?()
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

struct WindowStateBridge: ViewModifier {
    let observer: WindowObserver?

    func body(content: Content) -> some View { content.environment(\.windowState, observer?.state ?? .detached) }
}

private struct WindowObserverModifier: ViewModifier {
    let chrome: WindowChromeConfiguration?
    let onChange: (@MainActor (NSWindow?) -> Void)?
    let onEvent: (@MainActor (WindowEvent, WindowState) -> Void)?
    var onUpdate: (@MainActor () -> Void)?

    @State private var attachment = WindowAttachment()

    func body(content: Content) -> some View {
        let observer = attachment.observation?.observer
        return content.environment(\.windowObserver, observer).modifier(WindowStateBridge(observer: observer)).background {
            WindowAttachmentView(attachment: attachment, onChange: onChange, onEvent: onEvent, onUpdate: onUpdate).allowsHitTesting(false).accessibilityHidden(true)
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

    func observeWindow(onUpdate: @escaping @MainActor () -> Void, onEvent: @escaping @MainActor (WindowEvent, WindowState) -> Void, onChange: @escaping @MainActor (NSWindow?) -> Void) -> some View {
        modifier(WindowObserverModifier(chrome: nil, onChange: onChange, onEvent: onEvent, onUpdate: onUpdate))
    }

    public func windowChrome(_ configuration: WindowChromeConfiguration) -> some View {
        modifier(WindowObserverModifier(chrome: configuration, onChange: { $0.map { configuration.apply(to: $0) } }, onEvent: nil))
    }
}
