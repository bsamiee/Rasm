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

    private struct ContentFrame {
        weak var view: NSView?
        let token: NotificationCenter.ObservationToken
    }

    private static let registry = WindowRegistry<WindowObserver>()

    public private(set) weak var window: NSWindow?
    @ObservationIgnored public private(set) var currentState: WindowState
    @ObservationIgnored private var reports: [PartialKeyPath<WindowState>: @MainActor (WindowObserver, WindowState, WindowState) -> Void] = [:]
    @ObservationIgnored private var observations: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var contentFrame: ContentFrame?
    @ObservationIgnored fileprivate var handlers: OrderedDictionary<UUID, @MainActor (WindowEvent, WindowState) -> Void> = [:]
    @ObservationIgnored private var phase = Phase.open
    @ObservationIgnored private var delivery: UInt64 = 0

    public init(state: WindowState) { currentState = state }

    public var state: WindowState { self[dynamicMember: \.self] }

    public subscript<Value: Equatable & SendableMetatype>(dynamicMember fact: KeyPath<WindowState, Value>) -> Value {
        switch reports[fact] {
        case .some: ()
        case nil:
            reports[fact] = { observer, previous, next in
                switch previous[keyPath: fact] {
                case next[keyPath: fact]: ()
                default: observer.withMutation(keyPath: \.[dynamicMember: fact]) {}
                }
            }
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
        func observe<Message: NotificationCenter.MainActorMessage>(_ messageType: Message.Type, on subject: Message.Subject? = nil, emitting event: WindowEvent) -> NotificationCenter.ObservationToken
        where Message.Subject: AnyObject { NotificationCenter.default.addObserver(of: subject, for: messageType) { [weak self] _ in self?.synchronize(emitting: event) } }

        observations = [
            observe(NSWindow.DidBecomeKeyMessage.self, on: window, emitting: .becameKey), observe(NSWindow.DidResignKeyMessage.self, on: window, emitting: .resignedKey),
            observe(NSWindow.DidBecomeMainMessage.self, on: window, emitting: .becameMain), observe(NSWindow.DidResignMainMessage.self, on: window, emitting: .resignedMain),
            observe(NSWindow.WillMoveMessage.self, on: window, emitting: .willMove), observe(NSWindow.DidMoveMessage.self, on: window, emitting: .moved),
            observe(NSWindow.DidResizeMessage.self, on: window, emitting: .resized), observe(NSWindow.WillStartLiveResizeMessage.self, on: window, emitting: .liveResizeBegan),
            observe(NSWindow.DidEndLiveResizeMessage.self, on: window, emitting: .liveResizeEnded), observe(NSWindow.DidChangeScreenMessage.self, on: window, emitting: .changedScreen),
            observe(NSWindow.DidChangeBackingPropertiesMessage.self, on: window, emitting: .changedBackingProperties),
            observe(NSWindow.DidChangeOcclusionStateMessage.self, on: window, emitting: .changedOcclusion), observe(NSWindow.WillMiniaturizeMessage.self, on: window, emitting: .willMiniaturize),
            observe(NSWindow.DidMiniaturizeMessage.self, on: window, emitting: .miniaturized), observe(NSWindow.DidDeminiaturizeMessage.self, on: window, emitting: .deminiaturized),
            observe(NSWindow.WillEnterFullScreenMessage.self, on: window, emitting: .willEnterFullScreen), observe(NSWindow.DidEnterFullScreenMessage.self, on: window, emitting: .enteredFullScreen),
            observe(NSWindow.DidExitFullScreenMessage.self, on: window, emitting: .exitedFullScreen), observe(NSWindow.WillBeginSheetMessage.self, on: window, emitting: .willBeginSheet),
            observe(NSWindow.DidEndSheetMessage.self, on: window, emitting: .didEndSheet), observe(NSWindow.WillCloseMessage.self, on: window, emitting: .willClose),
            observe(NSApplication.DidBecomeActiveMessage.self, emitting: .applicationActivated), observe(NSApplication.WillResignActiveMessage.self, emitting: .willResignActive),
            observe(NSApplication.DidResignActiveMessage.self, emitting: .applicationDeactivated), observe(NSApplication.DidChangeScreenParametersMessage.self, emitting: .screenParametersChanged),
            workspace.notificationCenter.addObserver(of: workspace, for: NSWorkspace.ActiveSpaceDidChangeMessage.self) { [weak self] _ in await self?.synchronize(emitting: .activeSpaceChanged) }
        ]
        trackContentView(of: window)
    }

    private func trackContentView(of window: NSWindow) {
        switch window.contentView {
        case nil: contentFrame = nil
        case let view? where contentFrame?.view !== view: contentFrame = ContentFrame(view: view, token: view.observeFrame { [weak self] in self?.synchronize() })
        case .some: ()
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
            reports.values.forEach { $0(self, previous, updated) }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSView {
    func observeFrame(_ changed: @escaping @MainActor () -> Void) -> NotificationCenter.ObservationToken {
        postsFrameChangedNotifications = true
        return NotificationCenter.default.addObserver(of: self, for: NSView.FrameDidChangeMessage.self) { _ in changed() }
    }
}
