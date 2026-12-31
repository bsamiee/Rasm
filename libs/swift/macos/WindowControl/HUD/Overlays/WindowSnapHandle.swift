public import AppKit
internal import Color
internal import Concurrency
public import Desktop
internal import Encoding
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public protocol SnapPreview: AnyObject {
    func show(_ snap: EdgeSnap, at frame: CGRect, for window: NSWindow?, cursor: CGPoint, displays: [Display])
    func dismiss(animated: Bool)
}

public final class PlainSnapPreview: SnapPreview {
    private var panel: SurfacePanel<PlainSnapPreviewView>?

    public init() {}

    public func show(_: EdgeSnap, at frame: CGRect, for _: NSWindow?, cursor _: CGPoint, displays _: [Display]) {
        var profile = PanelProfile.hud
        profile.level = .floating
        let panel = self.panel ?? SurfacePanel(profile: profile, content: { PlainSnapPreviewView() })
        self.panel = panel
        panel.show(at: .frame(frame))
    }

    public func dismiss(animated: Bool) { panel?.dismiss(animated: animated) }
}

public final class WindowSnapHandle: NSView {
    @MainActor private final class Move {
        weak var window: NSWindow?
        let initialOrigin: CGPoint
        let dragOrigin: CGPoint
        var sample: Drag.Sample?
        private var sourceID: Display.ID?
        private var source: Display.Configuration?
        private var changes: Task<Void, Never>?
        private var screens: NotificationCenter.ObservationToken?
        private var destination: Display.ID?
        private var snap: EdgeSnap?
        private(set) var displays: [Display] = []

        init(window: NSWindow, initialOrigin: CGPoint, dragOrigin: CGPoint) {
            self.window = window
            self.initialOrigin = initialOrigin
            self.dragOrigin = dragOrigin
        }

        func observe(_ changed: @escaping @MainActor () -> Void) {
            screens = NotificationCenter.default.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { _ in changed() }
            changes = (try? Desktop.Display.reconfigurations()).map { stream in Task { await stream.forEach { _ in changed() } } }
            sourceID = window?.screen?.displayID
        }

        func retire() {
            screens = nil
            changes.take()?.cancel()
        }

        @discardableResult func refresh() -> Bool {
            switch changes == nil ? Desktop.Display.screens() : Desktop.Display.observedScreens()?.displays {
            case let arrangement?:
                displays = arrangement.filter(\.isUsable)
                source = sourceID.take().map { id in displays[id: id]?.configuration } ?? source
                reset()
                return true
            case nil: return false
            }
        }

        func reset() {
            destination = nil
            snap = nil
        }

        func resolve(_ sample: Drag.Sample, policy: EdgeSnap.Policy, releasing: Bool = false) -> (EdgeSnap, CGRect)? {
            let isObserved = changes != nil
            switch (releasing, changes) {
            case (true, nil): refresh()
            default: ()
            }
            let isCurrent = { (configuration: Display.Configuration) in configuration.isCurrentAttachment || !isObserved && !configuration.hasAttachment }
            let isHeld = !releasing || source.map(isCurrent) ?? !isObserved
            let selected = isHeld ? displays.display(at: sample.location, leaving: destination, moving: sample.velocity) : nil
            let previous = selected?.id == destination ? snap : nil
            destination = selected?.id ?? destination
            snap = selected.flatMap { display in
                EdgeSnap(at: sample.location, on: display, among: displays, velocity: sample.velocity, previous: previous, policy: policy)
            }
            let placed = selected.flatMap { display in isCurrent(display.configuration) ? snap.flatMap { snap in display.placement(of: snap.frame) } : nil }
            return snap.flatMap { snap in placed.map { placed in (snap, placed.appKit) } }
        }
    }

    public static let defaultMinimumDragDistance: CGFloat = 1

    public var policy: EdgeSnap.Policy {
        didSet {
            switch move {
            case let move? where oldValue != policy:
                move.reset()
                showPreview(for: move)
            case .some, nil: ()
            }
        }
    }
    public var preview: any SnapPreview {
        didSet {
            switch move {
            case let move? where oldValue !== preview:
                oldValue.dismiss(animated: false)
                showPreview(for: move)
            case .some, nil: ()
            }
        }
    }
    public var previewOrigin: (@MainActor () -> CGPoint)?
    public var acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)?

    private let dragSession: Drag.Session
    private var move: Move?

    public init(
        policy: EdgeSnap.Policy = EdgeSnap.Policy(), minimumDragDistance: CGFloat = defaultMinimumDragDistance, preview: any SnapPreview = PlainSnapPreview(),
        previewOrigin: (@MainActor () -> CGPoint)? = nil, acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)? = nil
    ) {
        self.policy = policy
        self.dragSession = Drag.Session(configuration: Drag.Configuration(minimumDistance: minimumDragDistance, cancelsOnEscape: true))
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
        switch newWindow {
        case let window? where window === move?.window: ()
        case .some, nil: cancelActiveDrag()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func mouseDown(with event: NSEvent) {
        cancelActiveDrag()
        let opening = unsafe window.map { window in (window: window, origin: window.frame.origin) }
        let dragOrigin = opening.map { opening in previewOrigin?() ?? opening.origin }
        let isUnmoved = move == nil && (unsafe window) === opening?.window
        let moving = opening.flatMap { opening in dragOrigin.flatMap { origin in isUnmoved ? Move(window: opening.window, initialOrigin: opening.origin, dragOrigin: origin) : nil } }
        move = moving ?? move
        switch moving {
        case let moving? where capture(moving, with: event): ()
        case .some, nil: super.mouseDown(with: event)
        }
    }

    private func capture(_ moving: Move, with event: NSEvent) -> Bool {
        let current = { [weak self, weak moving] in moving.flatMap { moving in self?.move === moving ? moving : nil } }
        moving.observe { [weak self] in
            switch current() {
            case let moving? where moving.refresh(): self?.showPreview(for: moving)
            case .some, nil: ()
            }
        }
        moving.refresh()
        let isCaptured = dragSession.begin(with: event, in: self, coordinateMode: .screenQuartz) { [weak self] transition, reason in
            switch current() {
            case let moving?: self?.handle(transition, in: moving, reason: reason)
            case nil: ()
            }
        }
        switch move {
        case let held? where held === moving && !isCaptured: cancelActiveDrag()
        case .some, nil: ()
        }
        return isCaptured
    }

    public override func mouseDragged(with event: NSEvent) { _ = dragSession.receive(event) }

    public override func mouseUp(with event: NSEvent) { _ = dragSession.receive(event) }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveDrag()
        super.mouseCancelled(with: event)
    }

    // --- [SNAPPING]

    public func cancelActiveDrag() {
        switch move.take() {
        case let active?:
            active.retire()
            dragSession.cancel(reason: .cancelled)
            preview.dismiss(animated: false)
        case nil: ()
        }
    }

    private func handle(_ transition: Drag.Transition, in active: Move, reason: Drag.Session.ReleaseReason?) {
        switch (transition.phase, transition.sample, active.window) {
        case (.pending, _, _), (.idle, _, _): return
        case (.active, let sample?, let window?):
            active.sample = sample
            window.setFrameOrigin(active.dragOrigin.moved(byQuartz: sample.translation).pixelAligned(scale: window.backingScaleFactor))
            showPreview(for: active)
        case (.active, _, _): cancelActiveDrag()
        case (.ended, let sample, _): finish(active, at: sample, reason: reason)
        case (.cancelled, _, _): finish(active, at: nil, reason: reason)
        }
    }

    private func finish(_ completed: Move, at sample: Drag.Sample?, reason: Drag.Session.ReleaseReason?) {
        move = nil
        defer { completed.retire() }
        let accept = acceptSnap
        preview.dismiss(animated: false)
        let window = move == nil && completed.window === (unsafe self.window) ? completed.window : nil
        let target = sample.flatMap { sample in completed.resolve(sample, policy: policy, releasing: true) }
        switch (reason, window, target) {
        case (.escapeKey, let window?, _): window.setFrameOrigin(completed.initialOrigin)
        case (.ended, let window?, let (snap, frame)?): (accept ?? { frame, _ in window.setFrame(frame, display: true, animate: false) })(frame, snap)
        case (.ended, let window?, nil):
            let origin = completed.dragOrigin.moved(byQuartz: sample?.translation ?? .zero)
            window.setFrameOrigin(origin.pixelAligned(scale: window.backingScaleFactor))
        default: return
        }
    }

    private func showPreview(for active: Move) {
        let sample = move === active ? active.sample : nil
        switch (sample, active.window, sample.flatMap { sample in active.resolve(sample, policy: policy) }) {
        case (let sample?, let window?, let (snap, frame)?): preview.show(snap, at: frame, for: window, cursor: sample.location, displays: active.displays)
        case (_?, _?, nil): preview.dismiss(animated: false)
        default: return
        }
    }
}

private struct PlainSnapPreviewView: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).surface(.wash(.selected), in: theme.surfaceShape(.panel)).hairlineBorder(theme.colors[.accent], in: theme.surfaceShape(.panel))
    }
}

public struct WindowSnapHandleView: NSViewRepresentable {
    private let policy: EdgeSnap.Policy
    private let preview: (any SnapPreview)?
    private let acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)?

    public init(policy: EdgeSnap.Policy = EdgeSnap.Policy(), preview: (any SnapPreview)? = nil, acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)? = nil) {
        (self.policy, self.preview, self.acceptSnap) = (policy, preview, acceptSnap)
    }

    public func makeNSView(context _: Context) -> WindowSnapHandle { WindowSnapHandle(policy: policy, preview: preview ?? PlainSnapPreview(), acceptSnap: acceptSnap) }

    public func updateNSView(_ view: WindowSnapHandle, context _: Context) {
        view.policy = policy
        view.preview = preview ?? (view.preview as? PlainSnapPreview) ?? PlainSnapPreview()
        view.acceptSnap = acceptSnap
    }

    public static func dismantleNSView(_ view: WindowSnapHandle, coordinator _: ()) { view.cancelActiveDrag() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPoint { func moved(byQuartz translation: CGSize) -> Self { Self(x: x + translation.width, y: y - translation.height) } }
