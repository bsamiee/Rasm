public import AppKit
internal import Color
public import Desktop
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public protocol SnapPreview: AnyObject {
    func show(_ snap: EdgeSnap, at frame: CGRect, for window: NSWindow?, cursor: CGPoint)
    func dismiss(animated: Bool)
}

public final class PlainSnapPreview: SnapPreview {
    private var panel: SurfacePanel<PlainSnapPreviewView>?

    public init() {}

    public func show(_: EdgeSnap, at frame: CGRect, for _: NSWindow?, cursor _: CGPoint) {
        var profile = PanelProfile.hud
        profile.level = .floating
        let panel = self.panel ?? SurfacePanel(profile: profile, content: { PlainSnapPreviewView() })
        self.panel = panel
        panel.show(at: .frame(frame))
    }

    public func dismiss(animated: Bool) { panel?.dismiss(animated: animated) }
}

public final class WindowSnapHandle: NSView {
    private struct Move {
        weak var window: NSWindow?
        let initialOrigin: CGPoint
        let dragOrigin: CGPoint
        var snap: EdgeSnap?
    }

    public static let defaultMinimumDragDistance: CGFloat = 1

    public var policy: EdgeSnap.Policy
    public var preview: any SnapPreview {
        didSet {
            switch oldValue === preview {
            case true: ()
            case false: oldValue.dismiss(animated: false)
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
        switch move?.window {
        case let owner? where owner !== newWindow: cancelActiveDrag()
        default: ()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func mouseDown(with event: NSEvent) {
        let unhandled: NSEvent?
        switch unsafe window {
        case let window?:
            cancelActiveDrag()
            let origin = window.frame.origin
            move = Move(window: window, initialOrigin: origin, dragOrigin: previewOrigin?() ?? origin)
            let captured = dragSession.begin(with: event, in: self, coordinateMode: .screenQuartz) { [weak self] transition, reason in self?.handleDragTransition(transition, releaseReason: reason) }
            move = captured ? move : nil
            unhandled = captured ? nil : event
        case nil: unhandled = event
        }
        switch unhandled {
        case let forwarded?: super.mouseDown(with: forwarded)
        case nil: ()
        }
    }

    public override func mouseDragged(with event: NSEvent) { _ = dragSession.receive(event) }

    public override func mouseUp(with event: NSEvent) { _ = dragSession.receive(event) }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveDrag()
        super.mouseCancelled(with: event)
    }

    // --- [SNAPPING]

    public func cancelActiveDrag() {
        dragSession.cancel(reason: .cancelled)
        move = nil
        preview.dismiss(animated: false)
    }

    private func handleDragTransition(_ transition: Drag.Transition, releaseReason: Drag.Session.ReleaseReason?) {
        switch transition.phase {
        case .pending, .idle: ()
        case .active:
            switch transition.sample {
            case let sample?: updateWindowAndSnapPreview(for: sample)
            case nil: ()
            }
        case .ended:
            let completed = move.take()
            preview.dismiss(animated: false)
            switch (completed, completed?.window, transition.sample) {
            case (let completed?, let window?, let sample?):
                let origin = completed.dragOrigin.moved(byQuartz: sample.translation)
                switch snap(for: sample, previous: completed.snap) {
                case (let snap, let frame)?:
                    switch acceptSnap {
                    case let accept?: accept(frame, snap)
                    case nil: window.setFrame(frame, display: true, animate: false)
                    }
                case nil: window.setFrameOrigin(origin.pixelAligned(scale: window.backingScaleFactor))
                }
            default: ()
            }
        case .cancelled:
            let cancelled = move.take()
            preview.dismiss(animated: false)
            switch (releaseReason, cancelled) {
            case (.escapeKey, let cancelled?): cancelled.window?.setFrameOrigin(cancelled.initialOrigin)
            default: ()
            }
        }
    }

    private func updateWindowAndSnapPreview(for sample: Drag.Sample) {
        switch (move, move?.window) {
        case (let moving?, let window?):
            let origin = moving.dragOrigin.moved(byQuartz: sample.translation)
            window.setFrameOrigin(origin.pixelAligned(scale: window.backingScaleFactor))
            let candidate = snap(for: sample, previous: moving.snap)
            move?.snap = candidate?.0
            switch candidate {
            case (let snap, let frame)?: preview.show(snap, at: frame, for: window, cursor: sample.location)
            case nil: preview.dismiss(animated: false)
            }
        default: ()
        }
    }

    private func snap(for sample: Drag.Sample, previous: EdgeSnap?) -> (EdgeSnap, CGRect)? {
        let displays = Desktop.Display.screens().filter(\.isUsable)
        return displays.display(at: sample.location, leaving: previous?.displayID, moving: sample.velocity).flatMap { display in
            EdgeSnap(at: sample.location, on: display, among: displays, velocity: sample.velocity, previous: previous, policy: policy).map { snap in
                (snap, snap.frame.applying(.quartzToAppKit).pixelAligned(scale: display.scale))
            }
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
