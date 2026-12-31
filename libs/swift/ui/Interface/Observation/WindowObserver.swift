internal import Algorithms
public import AppKit
internal import Foundation
public import Observation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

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

    fileprivate var reachesEveryWindow: Bool {
        switch self {
        case .applicationActivated, .willResignActive, .applicationDeactivated, .screenParametersChanged, .activeSpaceChanged: true
        default: false
        }
    }

    func reveals(_ state: WindowState) -> Bool {
        switch self {
        case .becameKey, .becameMain: true
        case .changedOcclusion, .deminiaturized, .stateChanged: state.visibility.isEffectivelyVisible
        default: false
        }
    }
}

@MainActor @Observable @dynamicMemberLookup public final class WindowObserver {
    private enum Phase {
        case open
        case closed

        func admitting(_ event: WindowEvent?, from current: WindowState, to updated: WindowState) -> Self? {
            switch (self, event) {
            case (_, nil) where current == updated: nil
            case (_, let event?) where event.reachesEveryWindow && current.isParked && updated.isParked: nil
            case (.open, .willClose?): .closed
            case (.open, _): .open
            case (.closed, let event?) where event.reveals(updated): .open
            case (.closed, nil) where updated.isVisible: .open
            case (.closed, _): nil
            }
        }
    }

    private struct Report {
        let differs: (WindowState, WindowState) -> Bool
        let notify: @MainActor (WindowObserver) -> Void
    }

    private struct ContentFrame {
        weak var view: NSView?
        let token: NotificationCenter.ObservationToken
    }

    private static let registry = WindowRegistry<WindowObserver>()

    public private(set) weak var window: NSWindow?
    @ObservationIgnored public private(set) var currentState: WindowState
    @ObservationIgnored private var reports: [PartialKeyPath<WindowState>: Report] = [:]
    @ObservationIgnored private var observations: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var contentFrame: ContentFrame?
    @ObservationIgnored fileprivate var handlers: OrderedDictionary<UUID, @MainActor (WindowEvent, WindowState) -> Void> = [:]
    @ObservationIgnored private var phase = Phase.open
    @ObservationIgnored private var delivery: UInt64 = 0

    public init(state: WindowState) { currentState = state }

    public var state: WindowState { self[dynamicMember: \.self] }

    public subscript<Value: Equatable & SendableMetatype>(dynamicMember fact: KeyPath<WindowState, Value>) -> Value {
        switch reports[fact] {
        case nil:
            reports[fact] = Report(differs: { previous, next in previous[keyPath: fact] != next[keyPath: fact] }, notify: { observer in observer.withMutation(keyPath: \.[dynamicMember: fact]) {} })
        case .some: ()
        }
        access(keyPath: \.[dynamicMember: fact])
        return currentState[keyPath: fact]
    }

    public static func observing(_ window: NSWindow) -> WindowObserver {
        registry.value(for: window) { window in
            let observer = WindowObserver(state: WindowState(window: window))
            observer.window = window
            observer.installObservers(on: window, workspace: .shared)
            return observer
        }
    }

    public static func existing(for window: NSWindow) -> WindowObserver? { registry[window] }

    public func synchronize(emitting event: WindowEvent? = nil) {
        let updated = window.map { window in
            trackContentView(of: window)
            return WindowState(window: window)
        }
        receive(event, state: updated ?? currentState)
    }

    func receive(_ event: WindowEvent?, state updated: WindowState) {
        switch phase.admitting(event, from: currentState, to: updated) {
        case let next?:
            phase = next
            deliver(event, updated)
        case nil: ()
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
        contentFrame =
            contentFrame?.view === content
            ? contentFrame
            : content.map { view in
                view.postsFrameChangedNotifications = true
                return ContentFrame(view: view, token: NotificationCenter.default.addObserver(of: view, for: NSView.FrameDidChangeMessage.self) { [weak self] _ in self?.synchronize() })
            }
    }

    private func deliver(_ event: WindowEvent?, _ updated: WindowState) {
        delivery &+= 1
        let turn = delivery
        let change: WindowEvent? = currentState == updated || event == .willClose ? nil : .stateChanged(updated)
        let listeners = handlers.keys
        apply(updated)
        product([event, change].compacted(), listeners).lazy.prefix { _ in self.delivery == turn }.forEach { event, id in handlers[id]?(event, updated) }
        switch phase {
        case .closed where delivery == turn: apply(.detached)
        case .open, .closed: ()
        }
    }

    private func apply(_ updated: WindowState) {
        switch updated {
        case currentState: ()
        default:
            let previous = exchange(&currentState, with: updated)
            reports.values.filter { $0.differs(previous, updated) }.forEach { $0.notify(self) }
        }
    }
}

@MainActor package final class WindowObservation {
    let observer: WindowObserver
    private let id = UUID()
    private let handle: @MainActor (WindowEvent, WindowState) -> Void

    init(_ observer: WindowObserver, _ handle: @escaping @MainActor (WindowEvent, WindowState) -> Void) {
        self.observer = observer
        self.handle = handle
        observer.handlers[id] = { [weak self] event, state in self?.handle(event, state) }
    }

    package convenience init(for window: NSWindow, _ handle: @escaping @MainActor (WindowEvent, WindowState) -> Void) { self.init(WindowObserver.observing(window), handle) }

    isolated deinit { observer.handlers[id] = nil }
}
