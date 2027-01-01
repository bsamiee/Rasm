public import AppKit
internal import Color
public import Desktop
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public protocol SnapPreview: AnyObject {
    func show(_ snap: EdgeSnap, at frame: CGRect, for window: NSWindow?, cursor: CGPoint, displays: [Display])
    func dismiss(animated: Bool)
}

public final class WindowSnapHandle: NSView {
    @MainActor private final class Move {
        weak var window: NSWindow?
        let session: Drag.Session
        let initialOrigin: CGPoint
        let dragOrigin: CGPoint
        var sample: Drag.Sample?
        private var source: Display?
        private var changes: Task<Void, Never>?
        private var observation: Display.Observation?
        private var screens: NotificationCenter.ObservationToken?
        private var destination: Display?
        var snap: EdgeSnap?
        private(set) var displays: [Display] = []

        init(window: NSWindow, initialOrigin: CGPoint, dragOrigin: CGPoint, minimumDistance: CGFloat) {
            (self.window, self.initialOrigin, self.dragOrigin) = (window, initialOrigin, dragOrigin)
            session = Drag.Session(configuration: Drag.Configuration(minimumDistance: minimumDistance, cancelsOnEscape: true))
        }

        func observe(_ changed: @escaping @MainActor () -> Void) {
            do throws(DesktopError) {
                let stream = try Desktop.Display.reconfigurations()
                changes = Task {
                    var events = stream.makeAsyncIterator()
                    while await events.next(isolation: #isolation) != nil, !Task.isCancelled { changed() }
                }
            } catch { screens = NotificationCenter.default.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { _ in changed() } }
            refresh()
            source = (window?.screen?.displayID).flatMap { id in displays[id: id] }
        }

        func retire() {
            screens = nil
            changes.take()?.cancel()
            session.cancel()
        }

        func refresh() {
            switch screens {
            case .some: displays = Desktop.Display.screens().filter(\.isUsable)
            case nil:
                let reading = Desktop.Display.observedScreens()
                observation = reading?.observation
                displays = reading?.displays.filter(\.isUsable) ?? []
            }
        }

        var isCurrent: Bool {
            func holds(_ display: Display) -> Bool {
                displays[id: display.id]?.uuid == display.uuid && (display.configuration.hasAttachment ? display.configuration.isCurrentAttachment : screens != nil)
            }
            return source.map(holds) == true && destination.map(holds) != false && (screens != nil || observation?.isCurrent == true)
        }

        func resolve(_ sample: Drag.Sample, policy: EdgeSnap.Policy) -> (EdgeSnap, CGRect)? {
            let selected = displays.display(at: sample.location, leaving: destination?.id, moving: sample.velocity)
            let previous = selected == destination ? snap : nil
            destination = selected ?? destination
            snap = selected.flatMap { display in EdgeSnap(at: sample.location, on: display, among: displays, velocity: sample.velocity, previous: previous, policy: policy) }
            return snap.flatMap { snap in selected?.placement(of: snap.frame).map { (snap, $0.appKit) } }
        }
    }

    public static let defaultMinimumDragDistance: CGFloat = 1

    public var policy: EdgeSnap.Policy {
        didSet {
            switch move {
            case let active? where policy != oldValue:
                active.snap = nil
                showPreview(for: active)
            default: break
            }
        }
    }

    public var preview: any SnapPreview {
        didSet {
            switch move {
            case let active? where preview !== oldValue:
                oldValue.dismiss(animated: false)
                showPreview(for: active)
            default: break
            }
        }
    }

    public var minimumDragDistance: CGFloat
    public var previewOrigin: (@MainActor () -> CGPoint)?
    public var acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)?

    private var move: Move?
    private weak var releasing: Move?
    fileprivate var defaultPreview: (any SnapPreview)?

    public init(
        policy: EdgeSnap.Policy = EdgeSnap.Policy(), minimumDragDistance: CGFloat = defaultMinimumDragDistance, preview: any SnapPreview = PlainSnapPreview(),
        previewOrigin: (@MainActor () -> CGPoint)? = nil, acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)? = nil
    ) {
        self.policy = policy
        self.minimumDragDistance = minimumDragDistance
        self.preview = preview
        self.previewOrigin = previewOrigin
        self.acceptSnap = acceptSnap
        super.init(frame: .zero)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { cancelActiveDrag() }

    public static func isNonactivating(_ window: NSWindow) -> Bool { window.styleMask.contains(.nonactivatingPanel) }

    // --- [RESPONDER]

    public override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch move ?? releasing {
        case let active? where newWindow == nil || newWindow !== active.window: cancelActiveDrag()
        default: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func mouseDown(with event: NSEvent) {
        cancelActiveDrag()
        let moving = unsafe window.map { opening in
            let origin = opening.frame.origin
            return Move(window: opening, initialOrigin: origin, dragOrigin: previewOrigin?() ?? origin, minimumDistance: minimumDragDistance)
        }
        switch moving {
        case let moving? where move == nil && moving.window != nil && moving.window === (unsafe window):
            move = moving
            capture(moving, with: event)
        default: super.mouseDown(with: event)
        }
    }

    public override func mouseDragged(with event: NSEvent) { move?.session.receive(event) }

    public override func mouseUp(with event: NSEvent) { move?.session.receive(event) }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveDrag()
        super.mouseCancelled(with: event)
    }

    private func capture(_ moving: Move, with event: NSEvent) {
        moving.observe { [weak self, weak moving] in
            moving?.refresh()
            self?.showPreview(for: moving)
        }
        let captured = moving.session.begin(with: event, in: self, coordinateMode: .screenQuartz) { [weak self, weak moving] transition, reason in
            switch moving {
            case let active? where active === self?.move: self?.handle(transition, in: active, reason: reason)
            default: break
            }
        }
        switch move {
        case let active? where active === moving && !captured:
            cancelActiveDrag()
            super.mouseDown(with: event)
        default: break
        }
    }

    // --- [SNAPPING]

    public func cancelActiveDrag() {
        releasing = nil
        switch move.take() {
        case let active?:
            active.retire()
            preview.dismiss(animated: false)
        case nil: break
        }
    }

    private func handle(_ transition: Drag.Transition, in active: Move, reason: Drag.Session.ReleaseReason?) {
        switch (transition.phase, transition.sample, active.window) {
        case (.active, let sample?, let window?) where active.isCurrent:
            active.sample = sample
            window.setFrameOrigin(active.dragOrigin.moved(byQuartz: sample.translation).pixelAligned(scale: window.backingScaleFactor))
            showPreview(for: active)
        case (.ended, let sample?, _): finish(active, at: sample)
        case (.cancelled, _, _) where reason == .escapeKey: finish(active, at: nil)
        case (.active, _, _), (.cancelled, _, _), (.ended, nil, _): cancelActiveDrag()
        case (.idle, _, _), (.pending, _, _): break
        }
    }

    private func finish(_ completed: Move, at sample: Drag.Sample?) {
        move = nil
        releasing = completed
        defer { completed.retire() }
        preview.dismiss(animated: false)
        completed.refresh()
        switch completed.window {
        case let window? where releasing === completed && window === (unsafe self.window) && completed.isCurrent:
            let target = sample.flatMap { completed.resolve($0, policy: policy) }
            switch (sample, target) {
            case (nil, _): window.setFrameOrigin(completed.initialOrigin)
            case (_, let (snap, frame)?) where completed.isCurrent: (acceptSnap ?? { frame, _ in window.setFrame(frame, display: true, animate: false) })(frame, snap)
            case (let sample?, nil) where completed.isCurrent: window.setFrameOrigin(completed.dragOrigin.moved(byQuartz: sample.translation).pixelAligned(scale: window.backingScaleFactor))
            default: break
            }
        default: break
        }
    }

    private func showPreview(for active: Move?) {
        switch (active, active?.sample, active?.window) {
        case (let active?, let sample?, let window?) where move === active && active.isCurrent:
            switch active.resolve(sample, policy: policy) {
            case (let snap, let frame)? where active.isCurrent: preview.show(snap, at: frame, for: window, cursor: sample.location, displays: active.displays)
            default: preview.dismiss(animated: false)
            }
        case (let active?, _, _) where move === active && !active.isCurrent: cancelActiveDrag()
        default: break
        }
    }
}

@MemberwiseInit(.public) public struct WindowSnapHandleView: NSViewRepresentable {
    public var policy: EdgeSnap.Policy = EdgeSnap.Policy()
    public var minimumDragDistance: CGFloat = WindowSnapHandle.defaultMinimumDragDistance
    public var preview: (any SnapPreview)? = nil
    public var previewOrigin: (@MainActor () -> CGPoint)? = nil
    public var acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)? = nil

    public func makeNSView(context _: Context) -> WindowSnapHandle {
        let view = WindowSnapHandle(policy: policy, minimumDragDistance: minimumDragDistance, previewOrigin: previewOrigin, acceptSnap: acceptSnap)
        view.defaultPreview = view.preview
        view.preview = preview ?? view.preview
        return view
    }

    public func updateNSView(_ view: WindowSnapHandle, context _: Context) {
        (view.minimumDragDistance, view.previewOrigin, view.acceptSnap) = (minimumDragDistance, previewOrigin, acceptSnap)
        view.policy = policy
        view.preview = preview ?? view.defaultPreview ?? view.preview
    }

    public static func dismantleNSView(_ view: WindowSnapHandle, coordinator _: ()) { view.cancelActiveDrag() }
}

public final class PlainSnapPreview: SnapPreview {
    private let panel: SurfacePanel<PlainSnapPreviewView>

    public init(theme: Theme = .system, level: NSWindow.Level = .floating, host: PanelHost = .live) {
        var profile = PanelProfile.hud
        profile.level = level
        panel = SurfacePanel(profile: profile, theme: theme, host: host) { PlainSnapPreviewView() }
    }

    public func show(_ snap: EdgeSnap, at frame: CGRect, for _: NSWindow?, cursor _: CGPoint, displays: [Display]) {
        panel.place(on: displays[id: snap.displayID], at: frame.isFiniteNonEmpty ? .frame(frame) : nil)
    }

    public func dismiss(animated: Bool) { panel.dismiss(animated: animated) }
}

private struct PlainSnapPreviewView: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).surface(.wash(.selected), in: theme.surfaceShape(.panel)).hairlineBorder(theme.colors[.accent], in: theme.surfaceShape(.panel))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPoint { func moved(byQuartz translation: CGSize) -> Self { Self(x: x + translation.width, y: y - translation.height) } }
