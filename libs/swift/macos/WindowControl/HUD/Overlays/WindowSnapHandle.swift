public import AppKit
internal import Color
internal import Concurrency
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
        private var sourceID: Display.ID?
        private var source: Display.Configuration?
        private var changes: Task<Void, Never>?
        private var observation: Display.Observation?
        private var screens: NotificationCenter.ObservationToken?
        private var destination: Display.ID?
        private var snap: EdgeSnap?
        private(set) var displays: [Display] = []

        init(window: NSWindow, initialOrigin: CGPoint, dragOrigin: CGPoint, minimumDistance: CGFloat) {
            (self.window, self.initialOrigin, self.dragOrigin) = (window, initialOrigin, dragOrigin)
            session = Drag.Session(configuration: Drag.Configuration(minimumDistance: minimumDistance, cancelsOnEscape: true))
        }

        func observe(_ changed: @escaping @MainActor () -> Void) {
            screens = NotificationCenter.default.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { _ in changed() }
            changes = (try? Desktop.Display.reconfigurations()).map { stream in Task { await stream.forEach { _ in changed() } } }
            sourceID = window?.screen?.displayID
        }

        func retire() {
            screens = nil
            changes.take()?.cancel()
            session.cancel(reason: .cancelled)
        }

        func refresh() {
            let observed = changes == nil ? nil : Desktop.Display.observedScreens()
            observation = observed?.observation
            displays = (changes == nil ? Desktop.Display.screens() : observed?.displays ?? []).filter(\.isUsable)
            source = source ?? sourceID.flatMap { id in displays[id: id]?.configuration }
            reset()
        }

        func reset() {
            destination = nil
            snap = nil
        }

        func resolve(_ sample: Drag.Sample, policy: EdgeSnap.Policy, releasing: Bool = false) -> (EdgeSnap, CGRect)? {
            let isObserved = changes != nil
            let resampling = releasing && !isObserved
            let candidates = resampling ? Desktop.Display.screens().filter(\.isUsable) : displays
            let isHeld = !isObserved || observation?.isCurrent == true && source?.isCurrentAttachment == true
            let selected = isHeld ? candidates.display(at: sample.location, leaving: resampling ? nil : destination, moving: sample.velocity) : nil
            let previous = !resampling && selected?.id == destination ? snap : nil
            displays = candidates
            destination = selected?.id ?? destination
            snap = selected.flatMap { display in EdgeSnap(at: sample.location, on: display, among: displays, velocity: sample.velocity, previous: previous, policy: policy) }
            return snap.flatMap { snap in selected?.placement(of: snap.frame).map { (snap, $0.appKit) } }
        }
    }

    public static let defaultMinimumDragDistance: CGFloat = 1

    public var policy: EdgeSnap.Policy {
        didSet {
            let active = oldValue == policy ? nil : move
            active?.reset()
            showPreview(for: active)
        }
    }

    public var preview: any SnapPreview {
        didSet {
            let active = oldValue === preview ? nil : move
            (active == nil ? nil : oldValue)?.dismiss(animated: false)
            showPreview(for: active)
        }
    }

    public var minimumDragDistance: CGFloat
    public var previewOrigin: (@MainActor () -> CGPoint)?
    public var acceptSnap: (@MainActor (CGRect, EdgeSnap) -> Void)?

    private var move: Move?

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
        cancel(newWindow != nil && newWindow === move?.window ? nil : move)
        super.viewWillMove(toWindow: newWindow)
    }

    public override func mouseDown(with event: NSEvent) {
        cancelActiveDrag()
        let moving = unsafe window.flatMap { opening -> Move? in
            let origin = opening.frame.origin
            let dragOrigin = previewOrigin?() ?? origin
            return move == nil && (unsafe window) === opening ? Move(window: opening, initialOrigin: origin, dragOrigin: dragOrigin, minimumDistance: minimumDragDistance) : nil
        }
        move = moving ?? move
        switch moving {
        case let moving? where capture(moving, with: event): ()
        case .some, nil: super.mouseDown(with: event)
        }
    }

    public override func mouseDragged(with event: NSEvent) { move?.session.receive(event) }

    public override func mouseUp(with event: NSEvent) { move?.session.receive(event) }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveDrag()
        super.mouseCancelled(with: event)
    }

    private func capture(_ moving: Move, with event: NSEvent) -> Bool {
        let current = { [weak self, weak moving] in moving.flatMap { moving in self?.move === moving ? moving : nil } }
        moving.observe { [weak self] in
            let active = current()
            active?.refresh()
            self?.showPreview(for: active)
        }
        moving.refresh()
        let isCaptured = moving.session.begin(with: event, in: self, coordinateMode: .screenQuartz) { [weak self] transition, reason in self?.handle(transition, in: current(), reason: reason) }
        cancel(isCaptured ? nil : moving)
        return isCaptured
    }

    // --- [SNAPPING]

    public func cancelActiveDrag() { cancel(move) }

    private func cancel(_ active: Move?) {
        switch active {
        case let active? where active === move:
            move = nil
            active.retire()
            preview.dismiss(animated: false)
        case .some, nil: ()
        }
    }

    private func handle(_ transition: Drag.Transition, in active: Move?, reason: Drag.Session.ReleaseReason?) {
        switch (active, transition.phase, transition.sample, active?.window) {
        case (let active?, .active, let sample?, let window?):
            active.sample = sample
            window.setFrameOrigin(active.dragOrigin.moved(byQuartz: sample.translation).pixelAligned(scale: window.backingScaleFactor))
            showPreview(for: active)
        case (_, .active, _, _): cancel(active)
        case (let active?, .ended, let sample, _): finish(active, at: sample, reason: reason)
        case (let active?, .cancelled, _, _): finish(active, at: nil, reason: reason)
        default: ()
        }
    }

    private func finish(_ completed: Move, at sample: Drag.Sample?, reason: Drag.Session.ReleaseReason?) {
        move = nil
        let target = sample.flatMap { sample in completed.resolve(sample, policy: policy, releasing: true) }
        completed.retire()
        let accept = acceptSnap
        preview.dismiss(animated: false)
        let destination = move == nil && completed.window === (unsafe window) ? completed.window : nil
        let origin = completed.dragOrigin.moved(byQuartz: sample?.translation ?? .zero)
        switch (reason, destination, target) {
        case (.escapeKey, let window?, _): window.setFrameOrigin(completed.initialOrigin)
        case (.ended, let window?, let (snap, frame)?): (accept ?? { frame, _ in window.setFrame(frame, display: true, animate: false) })(frame, snap)
        case (.ended, let window?, nil): window.setFrameOrigin(origin.pixelAligned(scale: window.backingScaleFactor))
        default: ()
        }
    }

    private func showPreview(for active: Move?) {
        let sample = move === active ? active?.sample : nil
        switch (active, sample, active?.window, sample.flatMap { sample in active?.resolve(sample, policy: policy) }) {
        case (let active?, let sample?, let window?, let (snap, frame)?): preview.show(snap, at: frame, for: window, cursor: sample.location, displays: active.displays)
        case (_, _?, _?, nil): preview.dismiss(animated: false)
        default: ()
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
        WindowSnapHandle(policy: policy, minimumDragDistance: minimumDragDistance, preview: preview ?? PlainSnapPreview(), previewOrigin: previewOrigin, acceptSnap: acceptSnap)
    }

    public func updateNSView(_ view: WindowSnapHandle, context _: Context) {
        (view.minimumDragDistance, view.previewOrigin, view.acceptSnap) = (minimumDragDistance, previewOrigin, acceptSnap)
        view.policy = policy
        view.preview = preview ?? (view.preview as? PlainSnapPreview) ?? PlainSnapPreview()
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
