public import AppKit
internal import Concurrency
public import Desktop
internal import Foundation
internal import Host
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public protocol SnapPreview: AnyObject, Sendable {
    func show(_ snap: EdgeSnap, at frame: CGRect, for window: NSWindow?, cursor: CGPoint, displays: [Display])
    func dismiss(animated: Bool)
}

public final class WindowSnapHandle: NSView {
    @MemberwiseInit(.public) public struct Configuration: Sendable {
        public var drag: Drag.Configuration = .init()
        public var modifiers: EventModifiers = []
        public var policy: EdgeSnap.Policy = .init()
        public var mode: EdgeSnap.Mode = .edgeAndCorner
        public var padding: PaddingPolicy = .init()
        public var animatesSnap = false
        public var preview: (any SnapPreview)? = nil
        public var previewOrigin: (@MainActor @Sendable () -> CGPoint)? = nil
        public var acceptSnap: (@MainActor @Sendable (CGRect, EdgeSnap) -> Void)? = nil
    }

    @MainActor private final class Move {
        weak var window: NSWindow?
        let session: Drag.Session
        let initialOrigin: CGPoint
        let dragOrigin: CGPoint
        var sample: Drag.Sample?
        var snap: EdgeSnap?
        private(set) var displays: [Display] = []
        private var observation: Display.Observation?
        private var source: Display?
        private var destination: Display?
        private var changes: Task<Void, Never>?

        init(_ window: NSWindow, from dragOrigin: CGPoint?, configuration: Drag.Configuration, onDisplayChange changed: @escaping @MainActor () -> Void) {
            (self.window, initialOrigin, self.dragOrigin) = (window, window.frame.origin, dragOrigin ?? window.frame.origin)
            session = Drag.Session(configuration: configuration)
            refresh()
            source = (window.screen?.displayID).flatMap { id in displays[id: id] }
            let reconfigurations = try? Desktop.Display.reconfigurations()
            changes = Task { [weak self] in
                let reread = {
                    self?.refresh()
                    changed()
                }
                switch reconfigurations {
                case let signals?: await signals.forEach { _ in reread() }
                case nil: await NotificationCenter.default.signals(of: NSApplication.self, for: .didChangeScreenParameters).forEach { _ in reread() }
                }
            }
        }

        var isCurrent: Bool {
            func holds(_ display: Display) -> Bool {
                displays[id: display.id]?.uuid == display.uuid && (observation == nil || !display.configuration.hasAttachment || display.configuration.isCurrentAttachment)
            }
            return source.map(holds) == true && destination.map(holds) != false && observation?.isCurrent != false
        }

        func origin(of sample: Drag.Sample) -> CGPoint {
            CGPoint(x: dragOrigin.x + sample.translation.width, y: dragOrigin.y - sample.translation.height).pixelAligned(scale: window?.backingScaleFactor ?? 1)
        }

        func refresh() {
            let reading = Desktop.Display.observedScreens()
            (displays, observation) = ((reading?.displays ?? Desktop.Display.screens()).filter(\.isUsable), reading?.observation)
        }

        func resolve(_ sample: Drag.Sample, under configuration: Configuration) -> (EdgeSnap, CGRect)? {
            let selected = displays.display(at: sample.location, leaving: destination?.id, moving: sample.velocity)
            let previous = selected == destination ? snap : nil
            destination = selected ?? destination
            snap = selected.flatMap { display in
                EdgeSnap(
                    at: sample.location, on: display, among: displays, velocity: sample.velocity, previous: previous, mode: configuration.mode, policy: configuration.policy,
                    padding: configuration.padding)
            }
            return snap.flatMap { snap in selected?.placement(of: snap.frame).map { placement in (snap, placement.appKit) } }
        }

        func retire() {
            changes.take()?.cancel()
            session.cancel()
        }
    }

    public var configuration: Configuration {
        didSet {
            let keepsSnap = (oldValue.policy, oldValue.mode, oldValue.padding) == (configuration.policy, configuration.mode, configuration.padding)
            move?.snap = keepsSnap ? move?.snap : nil
            let replaced = presented.flatMap { shown in shown === preview ? nil : shown }
            replaced?.dismiss(animated: false)
            showPreview()
        }
    }

    private var move: Move?
    private weak var releasing: Move?
    private var presented: (any SnapPreview)?
    private lazy var fallback: any SnapPreview = ZonePreviewOverlayController()

    public init(_ configuration: Configuration = .init()) {
        self.configuration = configuration
        super.init(frame: .zero)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { cancelActiveDrag() }

    private var preview: any SnapPreview { configuration.preview ?? fallback }

    // --- [RESPONDER]

    public override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        cancelActiveDrag()
        super.viewWillMove(toWindow: newWindow)
    }

    public override func mouseDown(with event: NSEvent) { begin(with: event) { event in super.mouseDown(with: event) } }
    public override func rightMouseDown(with event: NSEvent) { begin(with: event) { event in super.rightMouseDown(with: event) } }
    public override func otherMouseDown(with event: NSEvent) { begin(with: event) { event in super.otherMouseDown(with: event) } }

    public override func mouseDragged(with event: NSEvent) { move?.session.receive(event) }
    public override func rightMouseDragged(with event: NSEvent) { move?.session.receive(event) }
    public override func otherMouseDragged(with event: NSEvent) { move?.session.receive(event) }

    public override func mouseUp(with event: NSEvent) { move?.session.receive(event) }
    public override func rightMouseUp(with event: NSEvent) { move?.session.receive(event) }
    public override func otherMouseUp(with event: NSEvent) { move?.session.receive(event) }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveDrag()
        super.mouseCancelled(with: event)
    }

    private func begin(with event: NSEvent, otherwise forward: (NSEvent) -> Void) {
        cancelActiveDrag()
        let origin = configuration.previewOrigin?()
        let isAdmitted = configuration.modifiers.isSubset(of: EventModifiers(appKitFlags: event.modifierFlags))
        let opening = unsafe window.flatMap { window in isAdmitted ? Move(window, from: origin, configuration: configuration.drag) { [weak self] in self?.showPreview() } : nil }
        move = opening
        switch opening {
        case let active?
        where active.session.begin(
            with: event, in: self, coordinateMode: .screenQuartz, onTransition: { [weak self, weak active] transition, reason in self?.handle(transition, in: active, reason: reason) }):
            return
        case .some:
            cancelActiveDrag()
            forward(event)
        case nil: forward(event)
        }
    }

    // --- [SNAPPING]

    public func cancelActiveDrag() {
        releasing = nil
        move.take()?.retire()
        presented.take()?.dismiss(animated: false)
    }

    private func handle(_ transition: Drag.Transition, in active: Move?, reason: Drag.Session.ReleaseReason?) {
        switch (transition.phase, transition.sample, active) {
        case (_, _, nil), (.idle, _, _), (.pending, _, _): return
        case (_, _, let active?) where active !== move: return
        case (.active, let sample?, let active?) where active.isCurrent:
            active.sample = sample
            active.window?.setFrameOrigin(active.origin(of: sample))
            showPreview()
        case (.ended, let sample?, let active?): finish(active, at: sample)
        case (.cancelled, _, let active?) where reason == .escapeKey: finish(active, at: nil)
        case (.active, _, _), (.cancelled, _, _), (.ended, nil, _): cancelActiveDrag()
        }
    }

    private func finish(_ completed: Move, at sample: Drag.Sample?) {
        (move, releasing) = (nil, completed)
        defer { completed.retire() }
        presented.take()?.dismiss(animated: false)
        completed.refresh()
        let target = sample.flatMap { sample in completed.resolve(sample, under: configuration) }
        let window = releasing === completed && completed.window === (unsafe self.window) && completed.isCurrent ? completed.window : nil
        switch (window, sample, target) {
        case (nil, _, _): return
        case (let window?, nil, _): window.setFrameOrigin(completed.initialOrigin)
        case (let window?, let sample?, nil): window.setFrameOrigin(completed.origin(of: sample))
        case (let window?, _, let (snap, frame)?):
            let accept = configuration.acceptSnap ?? { [animatesSnap = configuration.animatesSnap] frame, _ in window.setFrame(frame, display: true, animate: animatesSnap) }
            accept(frame, snap)
        }
    }

    private func showPreview() {
        let sample = move?.sample
        let target = sample.flatMap { sample in move?.resolve(sample, under: configuration) }
        switch (move, sample, target) {
        case (nil, _, _): return
        case (let active?, _, _) where !active.isCurrent: cancelActiveDrag()
        case (let active?, let sample?, let (snap, frame)?):
            presented = preview
            presented?.show(snap, at: frame, for: active.window, cursor: sample.location, displays: active.displays)
        case (_, _, _): presented.take()?.dismiss(animated: false)
        }
    }
}

@MemberwiseInit(.public) public struct WindowSnapHandleView: NSViewRepresentable {
    @Init(label: "_") public var configuration: WindowSnapHandle.Configuration = .init()

    public func makeNSView(context _: Context) -> WindowSnapHandle { WindowSnapHandle(configuration) }
    public func updateNSView(_ view: WindowSnapHandle, context _: Context) { view.configuration = configuration }
    public static func dismantleNSView(_ view: WindowSnapHandle, coordinator _: ()) { view.cancelActiveDrag() }
}
