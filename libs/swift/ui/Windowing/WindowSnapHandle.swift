public import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Host
import Observation
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class WindowSnapHandle: NSView {
    // --- [OWNERSHIP]

    public enum PreviewOrigin: Sendable {
        case screenCenter
        case dragStart
        case targetCenter
    }

    public typealias AcceptResize = @MainActor (_ window: NSWindow, _ proposedFrameSize: CGSize) -> CGSize?

    private var previewOrigin: PreviewOrigin
    private var acceptResize: AcceptResize?
    private var drag: Drag?

    public init(previewOrigin: PreviewOrigin = .targetCenter, acceptResize: AcceptResize? = nil) {
        self.previewOrigin = previewOrigin
        self.acceptResize = acceptResize
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) { nil }

    public override var mouseDownCanMoveWindow: Bool { false }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        Self.isNonactivating(event?.window) || super.acceptsFirstMouse(for: event)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== (unsafe window) { cancelDrag() }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidHide() {
        cancelDrag()
        super.viewDidHide()
    }

    public func cancelDrag() {
        guard let drag else { return }
        finish(drag)
    }

    private func finish(_ session: Drag) {
        guard drag === session else { return }
        drag = nil
        session.end()
    }

    // --- [INPUT]

    public override func mouseDown(with event: NSEvent) {
        let previous = drag
        if let previous, event.timestamp < previous.timestamp { return }
        guard let window = event.window, canTrack(window), let mouse = event.cgEvent else {
            super.mouseDown(with: event)
            return
        }
        let session = Drag(window: window, mouse: mouse, timestamp: event.timestamp)
        guard drag === previous else { return }
        drag = session
        previous?.end()
        guard check(session, in: window) else { return }

        let cancel: @MainActor () -> Void = { [weak self, weak session] in
            guard let session else { return }
            self?.finish(session)
        }
        let app = NSApplication.shared
        let center = NotificationCenter.default
        session.observers = [
            center.addObserver(of: window, for: .willClose) { _ in cancel() },
            center.addObserver(of: window, for: .didResignKey) { _ in cancel() },
            center.addObserver(of: window, for: .willMiniaturize) { _ in cancel() },
            center.addObserver(of: window, for: .willEnterFullScreen) { _ in cancel() },
            center.addObserver(of: window, for: .willStartLiveResize) { _ in cancel() },
            center.addObserver(of: window, for: .willBeginSheet) { _ in cancel() },
            center.addObserver(of: app, for: .didChangeScreenParameters) { _ in cancel() },
            NSWorkspace.shared.notificationCenter.addObserver(of: NSWorkspace.shared, for: .activeSpaceDidChange) { _ in await cancel() },
        ]
        session.observers.append(
            center.addObserver(of: window, for: .didResize) { [weak session] _ in
                if session?.phase != .applying { cancel() }
            }
        )
        session.observers += [
            center.addObserver(of: window, for: .didChangeOcclusionState) { [weak window] _ in
                if window?.isVisible != true || window?.isOnActiveSpace != true { cancel() }
            },
            center.addObserver(of: app, for: .willResignActive) { [weak window] _ in
                if !Self.isNonactivating(window) || window?.hidesOnDeactivate == true { cancel() }
            },
        ]
        session.escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak session, weak window] event in
            guard let session, self?.drag === session, let window, event.window === window,
                event.timestamp >= session.timestamp, event.keyCode == UInt16(kVK_Escape)
            else { return event }
            cancel()
            return nil
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let (session, window, mouse) = input(event), session.phase == .tracking,
            check(session, in: window), mouse.location != session.lastPoint
        else { return }
        session.phase = .updating
        defer { if session.phase == .updating { session.phase = .tracking } }
        session.move(window, to: mouse.location)
        guard check(session, in: window) else { return }
        let next = session.proposal(in: window, at: mouse.location, acceptResize: acceptResize)
        guard check(session, in: window) else { return }
        guard let next, next.frame != window.frame else {
            session.preview?.hide()
            return
        }
        let preview = session.preview ?? Preview()
        guard check(session, in: window) else { return }
        session.preview = preview
        preview.show(next, relativeTo: window, from: previewOrigin, dragStart: session.startPoint)
    }

    public override func mouseUp(with event: NSEvent) {
        guard let (session, window, mouse) = input(event), mouse.getIntegerValueField(.mouseEventNumber) == session.mouseNumber,
            check(session, in: window)
        else { return }
        if session.phase == .updating { finish(session) }
        guard session.phase == .tracking else { return }
        session.phase = .releasing
        defer { finish(session) }
        let shown = session.preview?.orderedProposal(relativeTo: window)
        session.preview = nil
        guard check(session, in: window) else { return }

        let point = mouse.location
        let release = shown == nil ? nil : session.proposal(in: window, at: point, acceptResize: acceptResize)
        guard check(session, in: window) else { return }
        guard let shown, let release, shown == release else {
            if session.lastPoint != session.startPoint, point != session.lastPoint { session.move(window, to: point) }
            return
        }
        let current = window.frame
        guard release.frame != current else { return }
        session.phase = .applying
        if release.frame.size == current.size {
            window.setFrameOrigin(release.frame.origin)
            return
        }
        guard window.styleMask.contains(.resizable) else { return }
        window.setFrame(release.frame, display: true)
    }

    private func input(_ event: NSEvent) -> (Drag, NSWindow, CGEvent)? {
        guard let drag, let window = drag.window, event.window === window,
            event.timestamp >= drag.timestamp, let mouse = event.cgEvent
        else { return nil }
        return (drag, window, mouse)
    }

    private func check(_ session: Drag, in window: NSWindow) -> Bool {
        guard drag === session else { return false }
        if canTrack(window) { return drag === session }
        finish(session)
        return false
    }

    private func canTrack(_ window: NSWindow) -> Bool {
        window === (unsafe self.window) && !isHiddenOrHasHiddenAncestor && window.isVisible && window.isOnActiveSpace && window.isMovable
            && !window.styleMask.contains(.fullScreen) && !window.inLiveResize && window.attachedSheet == nil
            && (NSApplication.shared.isActive || Self.isNonactivating(window))
    }

    private static func isNonactivating(_ window: NSWindow?) -> Bool {
        window?.styleMask.contains(.nonactivatingPanel) == true
    }

    // --- [DRAG_STATE]

    @MainActor private final class Drag {
        // --- [OWNERSHIP]

        enum Phase { case tracking, updating, releasing, applying, ended }

        weak var window: NSWindow?
        let timestamp: TimeInterval
        let mouseNumber: Int64
        let startPoint: CGPoint
        let startFrame: CGRect
        var lastPoint: CGPoint
        var phase = Phase.tracking
        var observers: [NotificationCenter.ObservationToken] = []
        var escape: Any?
        var preview: Preview?
        private lazy var screens = Screen.snapshot()
        private var selection: (point: CGPoint, snap: WindowArrangement.Snap, resizes: Bool)?

        init(window: NSWindow, mouse: CGEvent, timestamp: TimeInterval) {
            self.window = window
            self.timestamp = timestamp
            mouseNumber = mouse.getIntegerValueField(.mouseEventNumber)
            startPoint = mouse.location
            lastPoint = startPoint
            startFrame = window.frame
        }

        isolated deinit { end() }

        func end() {
            guard phase != .ended else { return }
            phase = .ended
            if let escape { NSEvent.removeMonitor(escape) }
            escape = nil
            observers.removeAll()
            preview = nil
        }

        // --- [ARRANGEMENT]

        func move(_ window: NSWindow, to point: CGPoint) {
            lastPoint = point
            let origin = CGPoint(x: startFrame.minX + point.x - startPoint.x, y: startFrame.minY + startPoint.y - point.y)
            if origin != window.frame.origin { window.setFrameOrigin(origin) }
        }

        func proposal(in window: NSWindow, at point: CGPoint, acceptResize owner: AcceptResize?) -> Proposal? {
            guard let screen = Screen.containing(point, in: screens) else {
                selection = nil
                return nil
            }
            let current = window.frame
            let style = window.styleMask
            let acceptResize = style.contains(.resizable) ? owner : nil
            let resizes = acceptResize != nil
            let snap =
                if let selection, selection.point == point, selection.resizes == resizes {
                    Optional(selection.snap)
                } else {
                    WindowArrangement.Snap.resolve(
                        at: point,
                        on: screen.area,
                        outside: screen.activationInterior,
                        continuing: selection?.snap,
                        currentFrame: current.applying(screen.area.toQuartz),
                        constraint: resizes ? .minimum(.zero) : .fixed,
                    )
                }
            selection = snap.map { (point, $0, resizes) }
            guard let snap, phase != .ended else { return nil }
            let plan = snap.arrangement
            let accepted: CGSize? = if let acceptResize { acceptResize(window, plan.frame.size) } else { current.size }
            guard let size = accepted, phase != .ended, window.frame == current, window.styleMask == style,
                size.width.isFinite, size.width > 0, size.height.isFinite, size.height > 0,
                let fitted = plan.frame(accepting: size)
            else { return nil }
            let requested = fitted.applying(screen.area.toAppKit)
            let frame = window.constrainFrameRect(requested, to: screen.screen)
            guard frame.size == size, DesktopGeometry.isUsable(frame), screen.area.usableBounds.contains(frame.applying(screen.area.toQuartz)),
                frame == requested || window.constrainFrameRect(frame, to: screen.screen) == frame,
                size == current.size || Self.satisfiesWindowLimits(frame, in: window),
                phase != .ended, window.frame == current, window.styleMask == style
            else { return nil }
            return Proposal(screen: screen, frame: frame)
        }

        private static func satisfiesWindowLimits(_ frame: CGRect, in window: NSWindow) -> Bool {
            func contains(_ size: CGSize, minimum: CGSize, maximum: CGSize) -> Bool {
                size.width >= minimum.width && size.width <= maximum.width && size.height >= minimum.height && size.height <= maximum.height
            }

            return contains(frame.size, minimum: window.minSize, maximum: window.maxSize)
                && contains(window.contentRect(forFrameRect: frame).size, minimum: window.contentMinSize, maximum: window.contentMaxSize)
        }
    }

    // --- [DISPLAY_GEOMETRY]

    private struct Proposal: Equatable {
        let screen: Screen
        let frame: CGRect

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.frame == rhs.frame && lhs.screen.area.id == rhs.screen.area.id
        }
    }

    private struct Screen {
        let screen: NSScreen
        let area: Display.WorkArea
        let activationInterior: CGRect

        @MainActor static func snapshot() -> [Self] {
            NSScreen.screens.compactMap { screen -> Self? in
                guard let area = Display.WorkArea(screen: screen) else { return nil }
                let bounds = area.bounds
                let edge: CGFloat = 2
                let top = max(edge, (area.usableBounds.minY - bounds.minY) / 2)
                let interior = CGRect(x: bounds.minX + edge, y: bounds.minY + top, width: bounds.width - 2 * edge, height: bounds.height - top - edge)
                return Self(screen: screen, area: area, activationInterior: interior)
            }
        }

        static func containing(_ point: CGPoint, in screens: [Self]) -> Self? {
            screens.first { entry in entry.area.bounds.contains(point) }
                ?? screens.first { entry in
                    let bounds = entry.area.bounds
                    return (bounds.minX...bounds.maxX).contains(point.x) && (bounds.minY...bounds.maxY).contains(point.y)
                }
        }
    }

    // --- [PREVIEW]

    @MainActor private final class Preview {
        // --- [OWNERSHIP]

        private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        private let state = SnapPreview.State()
        private var proposal: Proposal?

        func orderedProposal(relativeTo window: NSWindow) -> Proposal? {
            guard let proposal, let footprint = state.footprint, panel.isVisible, panel.isOnActiveSpace,
                panel.level == window.level, panel.occlusionState.contains(.visible), panel.frame == footprint.viewport
            else { return nil }
            return proposal
        }

        init() {
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.animationBehavior = .none
            panel.collectionBehavior = [.moveToActiveSpace, .transient, .ignoresCycle]
            let controller = NSHostingController(rootView: SnapPreview(state: state))
            controller.sizingOptions = []
            controller.safeAreaRegions = []
            panel.contentViewController = controller
        }

        isolated deinit {
            if panel.isVisible { panel.orderOut(nil) }
        }

        // --- [PRESENTATION]

        func show(_ next: Proposal, relativeTo window: NSWindow, from origin: PreviewOrigin, dragStart: CGPoint) {
            let ordered = panel.isVisible
            let level = window.level
            let levelChanged = panel.level != level
            let hidesOnDeactivate = !WindowSnapHandle.isNonactivating(window) || window.hidesOnDeactivate
            if panel.hidesOnDeactivate != hidesOnDeactivate { panel.hidesOnDeactivate = hidesOnDeactivate }
            if levelChanged { panel.level = level }
            defer {
                if !ordered || levelChanged { panel.order(.above, relativeTo: window.windowNumber) }
            }
            guard !ordered || proposal != next else { return }
            let animate = !ordered && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let frame = next.frame
            let display = next.screen.area.frame
            let start: CGPoint =
                switch origin {
                    case .screenCenter: CGPoint(x: display.midX, y: display.midY)
                    case .dragStart: dragStart.applying(next.screen.area.toAppKit)
                    case .targetCenter: CGPoint(x: frame.midX, y: frame.midY)
                }
            let (anchor, scale): (UnitPoint, Double) =
                switch origin {
                    case .screenCenter, .dragStart: (UnitPoint(x: (start.x - frame.minX) / frame.width, y: (frame.maxY - start.y) / frame.height), 0)
                    case .targetCenter: (.center, 0.8)
                }
            let viewport = animate ? frame.union(CGRect(origin: start, size: .zero)).intersection(display) : frame
            let footprint = SnapPreview.Footprint(frame: frame, viewport: viewport, scale: scale, anchor: anchor)
            proposal = next
            if panel.frame != viewport { panel.setFrame(viewport, display: false) }
            guard animate else {
                state.footprint = footprint
                return
            }
            state.footprint = nil
            withAnimation(.easeOut(duration: 0.18)) {
                state.footprint = footprint
            } completion: { [weak self] in
                guard let self, viewport != frame, state.footprint === footprint else { return }
                state.footprint = SnapPreview.Footprint(frame: frame, viewport: frame, scale: scale, anchor: anchor)
                panel.setFrame(frame, display: true)
            }
        }

        func hide() {
            proposal = nil
            state.footprint = nil
            if panel.isVisible { panel.orderOut(nil) }
        }
    }

    // --- [SWIFT_UI]

    public static func dragArea(previewOrigin: PreviewOrigin = .targetCenter, acceptResize: AcceptResize? = nil) -> some View {
        DragArea(previewOrigin: previewOrigin, acceptResize: acceptResize)
    }

    private struct DragArea: NSViewRepresentable {
        let previewOrigin: PreviewOrigin
        let acceptResize: AcceptResize?

        func makeNSView(context _: Context) -> WindowSnapHandle {
            WindowSnapHandle(previewOrigin: previewOrigin, acceptResize: acceptResize)
        }

        func updateNSView(_ view: WindowSnapHandle, context _: Context) {
            view.previewOrigin = previewOrigin
            view.acceptResize = acceptResize
        }

        static func dismantleNSView(_ view: WindowSnapHandle, coordinator _: Void) {
            view.cancelDrag()
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SnapPreview: View {
    // --- [FOOTPRINT]

    @Observable @MainActor final class State {
        var footprint: Footprint?
    }

    final class Footprint {
        let frame: CGRect
        let viewport: CGRect
        let scale: Double
        let anchor: UnitPoint

        init(frame: CGRect, viewport: CGRect, scale: Double, anchor: UnitPoint) {
            self.frame = frame
            self.viewport = viewport
            self.scale = scale
            self.anchor = anchor
        }
    }

    // --- [RENDERING]

    let state: State

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let footprint = state.footprint {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.regularMaterial)
                    .strokeBorder(.tint, lineWidth: 2)
                    .frame(width: footprint.frame.width, height: footprint.frame.height)
                    .transition(ScaleTransition(footprint.scale, anchor: footprint.anchor).combined(with: OpacityTransition()))
                    .offset(x: footprint.frame.minX - footprint.viewport.minX, y: footprint.viewport.maxY - footprint.frame.maxY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
        .layoutDirectionBehavior(.fixed)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
