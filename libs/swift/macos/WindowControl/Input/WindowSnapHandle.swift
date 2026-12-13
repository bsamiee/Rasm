public import AppKit
public import Desktop
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ZonePreviewHandle: Sendable {
    public let update: @MainActor @Sendable (CGRect, EdgeSnapState) -> Void
    public let dismiss: @MainActor @Sendable () -> Void

    public init(update: @escaping @MainActor @Sendable (CGRect, EdgeSnapState) -> Void, dismiss: @escaping @MainActor @Sendable () -> Void) {
        self.update = update
        self.dismiss = dismiss
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class WindowSnapHandle: NSView {
    // --- [CONFIGURATION]

    public static let defaultMinimumDragDistance: CGFloat = 1

    public var policy: EdgeSnapPolicy
    public var previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState) -> ZonePreviewHandle?)?
    public var previewOrigin: (@MainActor () -> CGPoint)?
    public var acceptSnap: (@MainActor (CGRect, EdgeSnapState) -> Void)?

    public init(
        policy: EdgeSnapPolicy = .standard, minimumDragDistance: CGFloat = defaultMinimumDragDistance, previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState) -> ZonePreviewHandle?)? = nil,
        previewOrigin: (@MainActor () -> CGPoint)? = nil, acceptSnap: (@MainActor (CGRect, EdgeSnapState) -> Void)? = nil
    ) {
        self.policy = policy
        self.dragSession = Drag.Session(configuration: Drag.Configuration(minimumDistance: minimumDragDistance, cancelsOnEscape: true))
        self.previewPresenter = previewPresenter
        self.previewOrigin = previewOrigin
        self.acceptSnap = acceptSnap
        super.init(frame: .zero)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { nil }

    isolated deinit { cancelActiveDrag() }

    // --- [STATE]

    private struct Move {
        weak var window: NSWindow?
        let initialOrigin: CGPoint
        let dragOrigin: CGPoint
        var snap: EdgeSnapState?
        var preview: Preview?
    }

    private enum Preview {
        case custom(ZonePreviewHandle)
        case fallback
    }

    private let dragSession: Drag.Session
    private var move: Move?
    private lazy var fallbackPreviewPanel = {
        var profile = PanelProfile.hud
        profile.level = .floating
        return SurfacePanel(profile: profile) { DefaultZonePreviewView() }
    }()

    // --- [RESPONDER]

    public static func isNonactivating(_ window: NSWindow) -> Bool { window.styleMask.contains(.nonactivatingPanel) }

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

    public override func mouseDragged(with event: NSEvent) { dragSession.update(with: event) }

    public override func mouseUp(with event: NSEvent) { dragSession.end(with: event) }

    public override func mouseCancelled(with event: NSEvent) {
        cancelActiveDrag()
        super.mouseCancelled(with: event)
    }

    // --- [SNAPPING]

    public func cancelActiveDrag() {
        dragSession.cancel(reason: .cancelled)
        dismissPreview(move.take()?.preview)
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
            dismissPreview(completed?.preview)
            switch (completed, completed?.window, transition.sample) {
            case (let completed?, let window?, let sample?):
                let origin = WindowSnapCoordinateMath.appKitOrigin(initialOrigin: completed.dragOrigin, quartzTranslation: sample.translation)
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
            dismissPreview(cancelled?.preview)
            switch (releaseReason, cancelled) {
            case (.escapeKey, let cancelled?): cancelled.window?.setFrameOrigin(cancelled.initialOrigin)
            default: ()
            }
        }
    }

    private func updateWindowAndSnapPreview(for sample: Drag.Sample) {
        switch (move, move?.window) {
        case (let moving?, let window?):
            let origin = WindowSnapCoordinateMath.appKitOrigin(initialOrigin: moving.dragOrigin, quartzTranslation: sample.translation)
            window.setFrameOrigin(origin.pixelAligned(scale: window.backingScaleFactor))
            let candidate = snap(for: sample, previous: moving.snap)
            move?.snap = candidate?.0
            switch candidate {
            case (let snap, let frame)?: showPreview(frame: frame, snap: snap)
            case nil:
                let preview = move?.preview
                move?.preview = nil
                dismissPreview(preview)
            }
        default: ()
        }
    }

    private func snap(for sample: Drag.Sample, previous: EdgeSnapState?) -> (EdgeSnapState, CGRect)? {
        let areas = Desktop.Display.workAreas().filter(\.isUsable)
        let displays = areas.map(\.displayFrame)
        return DisplayFrame.containing(sample.location, in: displays, previous: previous?.displayID, velocity: sample.velocity).flatMap { display in
            let others = displays.filter { $0.id != display.id }
            return EdgeSnapState.resolve(cursor: sample.location, on: display, velocity: sample.velocity, otherDisplays: others, previous: previous, policy: policy).flatMap { snap in
                areas.first { $0.displayFrame.id == display.id }.map { area in (snap, WindowSnapCoordinateMath.appKitRect(quartzRect: snap.previewFrame, in: area)) }
            }
        }
    }

    // --- [PREVIEW]

    private func showPreview(frame: CGRect, snap: EdgeSnapState) {
        switch move?.preview {
        case .custom(let handle): handle.update(frame, snap)
        case .fallback: fallbackPreviewPanel.show(at: .frame(frame))
        case nil:
            switch previewPresenter?(frame, snap) {
            case let handle?: move?.preview = .custom(handle)
            case nil:
                move?.preview = .fallback
                fallbackPreviewPanel.show(at: .frame(frame))
            }
        }
    }

    private func dismissPreview(_ preview: Preview?) {
        switch preview {
        case .custom(let handle): handle.dismiss()
        case .fallback: fallbackPreviewPanel.dismiss(animated: false)
        case nil: ()
        }
    }
}

private struct DefaultZonePreviewView: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).surface(.selection(strength: .selected), in: theme.surfaceShape(.panel)).hairlineBorder(
            theme.colors[.accent], in: theme.surfaceShape(.panel))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum WindowSnapCoordinateMath: Sendable {
    public static func appKitOrigin(initialOrigin: CGPoint, quartzTranslation: CGSize) -> CGPoint {
        CGPoint(x: initialOrigin.x + quartzTranslation.width, y: initialOrigin.y - quartzTranslation.height)
    }

    internal static func appKitRect(quartzRect: CGRect, in workArea: Desktop.Display.WorkArea) -> CGRect {
        let converted = quartzRect.applying(workArea.toAppKit)
        return converted.pixelAligned(scale: CGFloat(workArea.scale))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowSnapHandleView: NSViewRepresentable {
    private let policy: EdgeSnapPolicy
    private let previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState) -> ZonePreviewHandle?)?
    private let acceptSnap: (@MainActor (CGRect, EdgeSnapState) -> Void)?

    public init(
        policy: EdgeSnapPolicy = .standard, previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState) -> ZonePreviewHandle?)? = nil,
        acceptSnap: (@MainActor (CGRect, EdgeSnapState) -> Void)? = nil
    ) {
        self.policy = policy
        self.previewPresenter = previewPresenter
        self.acceptSnap = acceptSnap
    }

    public func makeNSView(context _: Context) -> WindowSnapHandle { WindowSnapHandle(policy: policy, previewPresenter: previewPresenter, acceptSnap: acceptSnap) }

    public func updateNSView(_ view: WindowSnapHandle, context _: Context) {
        view.policy = policy
        view.previewPresenter = previewPresenter
        view.acceptSnap = acceptSnap
    }

    public static func dismantleNSView(_ view: WindowSnapHandle, coordinator _: ()) { view.cancelActiveDrag() }
}
