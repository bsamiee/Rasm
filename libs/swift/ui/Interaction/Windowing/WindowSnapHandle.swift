public import AppKit
internal import Appearance
internal import Desktop
public import SwiftUI
public import WindowLayout
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public struct ZonePreviewHandle: Sendable {
    public let update: @MainActor @Sendable (CGRect, EdgeSnapState<CGDirectDisplayID>) -> Void
    public let dismiss: @MainActor @Sendable () -> Void

    public init(
        update: @escaping @MainActor @Sendable (CGRect, EdgeSnapState<CGDirectDisplayID>) -> Void,
        dismiss: @escaping @MainActor @Sendable () -> Void,
    ) {
        self.update = update
        self.dismiss = dismiss
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class WindowSnapHandle: NSView {
    public static let defaultMinimumDragDistance: CGFloat = 1

    public var policy: EdgeSnapPolicy
    public var previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState<CGDirectDisplayID>) -> ZonePreviewHandle?)?
    public var previewOrigin: (@MainActor () -> CGPoint)?
    public var acceptSnap: (@MainActor (CGRect, EdgeSnapState<CGDirectDisplayID>) -> Void)?

    private let dragSession: Drag.Session
    private var initialWindowOrigin: CGPoint?
    private var activeSnap: EdgeSnapState<CGDirectDisplayID>?
    private var previewHandle: ZonePreviewHandle?
    private var fallbackPreviewPanel: SurfacePanel<DefaultZonePreviewView>?

    public init(
        policy: EdgeSnapPolicy = .standard,
        minimumDragDistance: CGFloat = defaultMinimumDragDistance,
        previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState<CGDirectDisplayID>) -> ZonePreviewHandle?)? = nil,
        previewOrigin: (@MainActor () -> CGPoint)? = nil,
        acceptSnap: (@MainActor (CGRect, EdgeSnapState<CGDirectDisplayID>) -> Void)? = nil,
    ) {
        self.policy = policy
        self.dragSession = Drag.Session(
            configuration: Drag.Configuration(
                minimumDistance: minimumDragDistance,
                cancelsOnEscape: true,
            )
        )
        self.previewPresenter = previewPresenter
        self.previewOrigin = previewOrigin
        self.acceptSnap = acceptSnap
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    isolated deinit {
        cancelActiveDrag()
    }

    public static func isNonactivating(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.nonactivatingPanel)
    }

    public override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    public override func mouseDown(with event: NSEvent) {
        guard let window = unsafe window else {
            super.mouseDown(with: event)
            return
        }
        initialWindowOrigin = previewOrigin?() ?? window.frame.origin
        activeSnap = nil
        dragSession.begin(with: event, in: self, coordinateMode: .screenQuartz) { [weak self] transition, releaseReason in
            self?.handleDragTransition(transition, releaseReason: releaseReason)
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        dragSession.update(with: event)
    }

    public override func mouseUp(with event: NSEvent) {
        dragSession.end(with: event)
    }

    public func cancelActiveDrag() {
        dragSession.cancel(reason: .cancelled)
        resetSessionState(restoreOrigin: false)
    }

    private func handleDragTransition(_ transition: Drag.Transition, releaseReason: Drag.Session.ReleaseReason?) {
        switch transition.phase {
            case .pending, .idle:
                break
            case .active:
                guard let sample = transition.sample else { return }
                updateWindowAndSnapPreview(for: sample)
            case .ended:
                commitActiveSnap()
                resetSessionState(restoreOrigin: false)
            case .cancelled:
                resetSessionState(restoreOrigin: releaseReason == .escapeKey)
        }
    }

    private func updateWindowAndSnapPreview(for sample: Drag.Sample) {
        guard let window = unsafe window, let initialWindowOrigin else { return }
        let nextOrigin = WindowSnapCoordinateMath.appKitOrigin(
            initialOrigin: initialWindowOrigin,
            quartzTranslation: sample.translation,
        )
        window.setFrameOrigin(nextOrigin.pixelAligned(scale: window.backingScaleFactor))

        let resolved = resolveSnapCandidate(
            quartzCursor: sample.location,
            velocity: sample.velocity,
            previous: activeSnap,
        )
        activeSnap = resolved?.snap
        switch resolved {
            case let resolved?: showPreview(frame: resolved.appKitFrame, snap: resolved.snap)
            case nil: dismissPreview()
        }
    }

    private func commitActiveSnap() {
        guard let snap = activeSnap, let frame = appKitPreviewFrame(for: snap) else { return }
        switch acceptSnap {
            case let acceptSnap?:
                acceptSnap(frame, snap)
            case nil:
                let targetWindow = unsafe window
                targetWindow?.setFrame(frame, display: true, animate: false)
        }
    }

    private func resolveSnapCandidate(
        quartzCursor: CGPoint,
        velocity: CGVector,
        previous: EdgeSnapState<CGDirectDisplayID>?,
    ) -> (snap: EdgeSnapState<CGDirectDisplayID>, appKitFrame: CGRect)? {
        let workAreas = Desktop.Display.workAreas()
        guard let activeArea = workAreas.first(where: { area in area.bounds.contains(quartzCursor) }) else { return nil }
        let others = workAreas.filter { area in area.id != activeArea.id }
        guard
            let snap = EdgeSnapState<CGDirectDisplayID>.resolve(
                cursor: quartzCursor,
                on: activeArea,
                velocity: velocity,
                otherDisplays: others,
                previous: previous,
                policy: policy,
            )
        else { return nil }
        return (snap, WindowSnapCoordinateMath.appKitRect(quartzRect: snap.previewFrame, in: activeArea))
    }

    private func appKitPreviewFrame(for snap: EdgeSnapState<CGDirectDisplayID>) -> CGRect? {
        guard let workArea = Desktop.Display.workAreas().first(where: { area in area.id == snap.displayID }) else { return nil }
        return WindowSnapCoordinateMath.appKitRect(quartzRect: snap.previewFrame, in: workArea)
    }

    private func showPreview(frame: CGRect, snap: EdgeSnapState<CGDirectDisplayID>) {
        if let previewHandle {
            previewHandle.update(frame, snap)
            return
        }
        if let previewPresenter, let handle = previewPresenter(frame, snap) {
            previewHandle = handle
            return
        }
        let panel =
            fallbackPreviewPanel
            ?? {
                var hudProfile = PanelArchetype.hud.profile
                hudProfile.level = .floating
                let created = SurfacePanel(archetype: .hud, profileOverride: hudProfile) {
                    DefaultZonePreviewView()
                }
                fallbackPreviewPanel = created
                return created
            }()
        switch panel.isPresented {
            case true: panel.updateFrame(at: .frame(frame), size: frame.size)
            case false: panel.show(at: .frame(frame), size: frame.size)
        }
    }

    private func dismissPreview() {
        previewHandle?.dismiss()
        previewHandle = nil
        fallbackPreviewPanel?.dismiss(animated: false)
    }

    private func resetSessionState(restoreOrigin: Bool) {
        if restoreOrigin, let initialWindowOrigin {
            let targetWindow = unsafe window
            targetWindow?.setFrameOrigin(initialWindowOrigin)
        }
        initialWindowOrigin = nil
        activeSnap = nil
        dismissPreview()
    }
}

private struct DefaultZonePreviewView: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .surface(.selection(strength: .selected), in: theme.radii.concentricShape(tier: .panel))
            .hairlineBorder(theme.colors[.accent], in: theme.radii.concentricShape(tier: .panel))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum WindowSnapCoordinateMath: Sendable {
    public static func appKitOrigin(
        initialOrigin: CGPoint,
        quartzTranslation: CGSize,
    ) -> CGPoint {
        CGPoint(
            x: initialOrigin.x + quartzTranslation.width,
            y: initialOrigin.y - quartzTranslation.height,
        )
    }

    internal static func appKitRect(
        quartzRect: CGRect,
        in workArea: Desktop.Display.WorkArea,
    ) -> CGRect {
        let converted = quartzRect.applying(workArea.toAppKit)
        return converted.pixelAligned(scale: CGFloat(workArea.scale))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowSnapHandleView: NSViewRepresentable {
    private let policy: EdgeSnapPolicy
    private let previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState<CGDirectDisplayID>) -> ZonePreviewHandle?)?
    private let acceptSnap: (@MainActor (CGRect, EdgeSnapState<CGDirectDisplayID>) -> Void)?

    public init(
        policy: EdgeSnapPolicy = .standard,
        previewPresenter: (@MainActor @Sendable (CGRect, EdgeSnapState<CGDirectDisplayID>) -> ZonePreviewHandle?)? = nil,
        acceptSnap: (@MainActor (CGRect, EdgeSnapState<CGDirectDisplayID>) -> Void)? = nil,
    ) {
        self.policy = policy
        self.previewPresenter = previewPresenter
        self.acceptSnap = acceptSnap
    }

    public func makeNSView(context _: Context) -> WindowSnapHandle {
        WindowSnapHandle(policy: policy, previewPresenter: previewPresenter, acceptSnap: acceptSnap)
    }

    public func updateNSView(_ view: WindowSnapHandle, context _: Context) {
        view.policy = policy
        view.previewPresenter = previewPresenter
        view.acceptSnap = acceptSnap
    }

    public static func dismantleNSView(_ view: WindowSnapHandle, coordinator _: ()) {
        view.cancelActiveDrag()
    }
}
