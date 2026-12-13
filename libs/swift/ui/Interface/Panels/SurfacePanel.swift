public import AppKit
internal import Desktop
internal import Keyboard
internal import QuartzCore
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum PanelDismissReason: Hashable, Sendable {
    case programmatic
    case resignedKey
    case outsideClick
    case escapeKey
    case closed
}

// --- [MODELS] --------------------------------------------------------------------------

@MainActor public struct SurfacePanelPresenter {
    public var activateApplication: @MainActor () -> NSRunningApplication?
    public var yieldActivation: @MainActor (NSRunningApplication) -> Void
    public var present: @MainActor (SurfacePanelWindow, PanelProfile) -> Void
    public var dismiss: @MainActor (SurfacePanelWindow) -> Void

    public static let live = Self(
        activateApplication: {
            let previous = NSWorkspace.shared.frontmostApplication
            NSApp.activate()
            return previous
        }, yieldActivation: { application in NSApp.yieldActivation(to: application) },
        present: { panel, profile in
            switch profile {
            case let profile where profile.allowsKeyWindow && profile.takesKeyOnPresentation: panel.makeKeyAndOrderFront(nil)
            default: panel.orderFrontRegardless()
            }
        }, dismiss: { panel in panel.orderOut(nil) })

    public static let headless = Self()

    public init(
        activateApplication: @escaping @MainActor () -> NSRunningApplication? = { nil }, yieldActivation: @escaping @MainActor (NSRunningApplication) -> Void = { _ in },
        present: @escaping @MainActor (SurfacePanelWindow, PanelProfile) -> Void = { _, _ in }, dismiss: @escaping @MainActor (SurfacePanelWindow) -> Void = { _ in }
    ) {
        self.activateApplication = activateApplication
        self.yieldActivation = yieldActivation
        self.present = present
        self.dismiss = dismiss
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class SurfaceGlassView: NSGlassEffectView {
    var cornerPolicy: SurfaceCornerPolicy {
        didSet {
            switch cornerPolicy == oldValue ? nil : cornerPolicy {
            case .some: refreshCornerGeometry()
            case nil: break
            }
        }
    }

    var perCornerRadii: SurfaceCornerRadii? {
        didSet {
            switch perCornerRadii == oldValue ? nil : perCornerRadii {
            case .some: refreshCornerGeometry()
            case nil: break
            }
        }
    }

    var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?
    var onEffectiveCornerRadiiChange: (@MainActor (RectangleCornerRadii?) -> Void)?
    var acceptsFirstMouseClick = true

    private let contentMask = CAShapeLayer()
    private var resolvedCapsuleSize: CGSize?
    private var shadowInvalidationTask: Task<Void, Never>?

    override var style: NSGlassEffectView.Style {
        didSet {
            switch style == oldValue ? nil : style {
            case .some: invalidateShadowOnNextTurn()
            case nil: break
            }
        }
    }

    override var cornerConfiguration: NSViewCornerConfiguration? { resolvedCornerConfiguration() }

    init(chrome: PanelChromeConfiguration, tintColor: NSColor? = nil, frame: NSRect = .zero) {
        self.cornerPolicy = chrome.cornerPolicy
        super.init(frame: frame)
        apply(chrome, tintColor: tintColor)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) { nil }

    isolated deinit { shadowInvalidationTask?.cancel() }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { acceptsFirstMouseClick }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = unsafe convert(point, from: superview)
        return (hitRegion?(topLeftPoint(localPoint), CGRect(origin: .zero, size: bounds.size)) ?? true) ? super.hitTest(point) : nil
    }

    func apply(_ chrome: PanelChromeConfiguration, tintColor: NSColor? = nil) {
        cornerPolicy = chrome.cornerPolicy
        perCornerRadii = chrome.cornerRadii
        style = chrome.glassStyle ?? .regular
        cornerRadius =
            switch chrome.cornerPolicy {
            case .fixed(let radius), .concentricMinimum(let radius): max(0, radius)
            case .themed, .concentric, .capsule: 0
            }
        effectIsInteractive = chrome.interaction == .interactive
        self.tintColor = tintColor ?? chrome.tint.map { NSColor($0) }
        refreshCornerGeometry()
    }

    override func layout() {
        super.layout()
        switch (cornerPolicy, perCornerRadii) {
        case (.capsule, .some) where bounds.size != resolvedCapsuleSize:
            resolvedCapsuleSize = bounds.size
            invalidateCornerConfiguration()
        default: break
        }
        updateContentMask()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshCornerGeometry()
    }

    override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        updateContentMask()
        onEffectiveCornerRadiiChange?(logicalCornerRadii())
        invalidateShadowOnNextTurn()
    }

    func logicalCornerRadii() -> RectangleCornerRadii? {
        effectiveCornerRadii.map { radii in
            let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
            return RectangleCornerRadii(
                topLeading: max(0, rightToLeft ? radii.topRight : radii.topLeft), bottomLeading: max(0, rightToLeft ? radii.bottomRight : radii.bottomLeft),
                bottomTrailing: max(0, rightToLeft ? radii.bottomLeft : radii.bottomRight), topTrailing: max(0, rightToLeft ? radii.topLeft : radii.topRight))
        }
    }

    func resolvedCornerConfiguration() -> NSViewCornerConfiguration {
        let uniform: NSViewCornerRadius =
            switch cornerPolicy {
            case .themed, .concentric: .containerConcentric
            case .concentricMinimum(let minimum): .containerConcentric(max(0, minimum))
            case .fixed(let radius): .fixed(max(0, radius))
            case .capsule(let maximum): .fixed(min(max(0, maximum ?? .infinity), min(bounds.width, bounds.height) * 0.5))
            }
        func corner(_ radius: CGFloat?) -> NSViewCornerRadius { radius.map { .fixed(max(0, $0)) } ?? uniform }
        return switch (cornerPolicy, perCornerRadii) {
        case (.capsule(let maximum), nil): maximum.map { NSViewCornerConfiguration.capsule(maximumRadius: max(0, $0)) } ?? .capsule
        case (_, nil): .uniformCorners(radius: uniform)
        case (_, let radii?):
            .corners(topLeftRadius: corner(radii.topLeft), topRightRadius: corner(radii.topRight), bottomLeftRadius: corner(radii.bottomLeft), bottomRightRadius: corner(radii.bottomRight))
        }
    }

    func detachContent() {
        switch contentView?.layer {
        case let layer? where layer.mask === contentMask: layer.mask = nil
        default: break
        }
        contentView = nil
    }

    private func updateContentMask() {
        switch (contentView, effectiveCornerRadii) {
        case (let content?, let radii?):
            let radius = max(0, min(radii.topLeft, radii.topRight, radii.bottomLeft, radii.bottomRight))
            switch cornerRadius == radius ? nil : radius {
            case let next?: cornerRadius = next
            case nil: break
            }
            content.wantsLayer = true
            let corners = RectangleCornerRadii(
                topLeading: content.isFlipped ? radii.topLeft : radii.bottomLeft, bottomLeading: content.isFlipped ? radii.bottomLeft : radii.topLeft,
                bottomTrailing: content.isFlipped ? radii.bottomRight : radii.topRight, topTrailing: content.isFlipped ? radii.topRight : radii.bottomRight)
            let bounds = CGRect(origin: .zero, size: content.bounds.size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentMask.frame = content.bounds
            contentMask.path = UnevenRoundedRectangle(cornerRadii: corners).path(in: bounds).cgPath
            content.layer?.mask = contentMask
            CATransaction.commit()
        case (let content?, nil) where content.layer?.mask === contentMask: content.layer?.mask = nil
        default: break
        }
    }

    private func refreshCornerGeometry() {
        invalidateCornerConfiguration()
        needsLayout = true
        invalidateShadowOnNextTurn()
    }

    private func invalidateShadowOnNextTurn() {
        shadowInvalidationTask =
            shadowInvalidationTask
            ?? Task { @MainActor [weak self] in
                self?.shadowInvalidationTask = nil
                (unsafe self?.window)?.invalidateShadow()
            }
    }
}

open class SurfacePanelWindow: NSPanel {
    private enum CancellationDisposition { case handled, forward }

    public var allowsKeyFocus = true
    public var allowsMainFocus = false
    public var constrainsToVisibleFrame = true
    public var onEscapeKey: (@MainActor () -> Bool)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?
    var inheritActivation: (@MainActor (NSRunningApplication) -> Void)?

    public override var canBecomeKey: Bool { allowsKeyFocus }

    public override var canBecomeMain: Bool { allowsMainFocus }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { constrainsToVisibleFrame ? super.constrainFrameRect(frameRect, to: screen) : frameRect }

    public override func keyDown(with event: NSEvent) {
        switch CGKeyCode(event.keyCode) {
        case Key.Special.escape.codes.key where cancellationDisposition() == .handled: break
        default: super.keyDown(with: event)
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        switch cancellationDisposition() {
        case .handled: break
        case .forward: super.cancelOperation(sender)
        }
    }

    public override func sendEvent(_ event: NSEvent) {
        switch (event.type, firstResponder, contentView) {
        case (.leftMouseDown, let editor as NSTextView, let content?) where editor.isEditable && (unsafe editor.window) === self:
            let location = (unsafe content.superview)?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            let textInput = content.hitTest(location).flatMap { hit in
                sequence(first: hit) { view in unsafe view.superview }.first { view in view is any NSTextInputClient || (view as? NSTextField)?.isEditable == true }
            }
            switch textInput {
            case nil where makeFirstResponder(nil): onClickOutsideTextInput?()
            default: break
            }
        default: break
        }
        super.sendEvent(event)
    }

    private func cancellationDisposition() -> CancellationDisposition {
        attachedSheet == nil && (firstResponder as? any NSTextInputClient)?.hasMarkedText() != true && onEscapeKey?() == true ? .handled : .forward
    }

    func owns(_ candidate: NSWindow) -> Bool { sequence(first: candidate) { $0.sheetParent ?? $0.parent }.contains { $0 === self } }

    func handleEscape() -> Bool { cancellationDisposition() == .handled }
}

@MainActor final class RegionHostingView<Content: View>: NSHostingView<Content> {
    var acceptsFirstMouseClick = true
    var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { acceptsFirstMouseClick }

    var onFittingSizeInvalidated: (@MainActor () -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onFittingSizeInvalidated?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = unsafe convert(point, from: superview)
        return (hitRegion?(topLeftPoint(localPoint), CGRect(origin: .zero, size: bounds.size)) ?? true) ? super.hitTest(point) : nil
    }
}

extension NSView { fileprivate func topLeftPoint(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - bounds.minX, y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y) } }

@MainActor public final class DragInterceptingView: NSView {
    public var acceptsDrop: (@MainActor (any NSDraggingInfo) -> NSDragOperation)?
    public var updatesDrop: (@MainActor (any NSDraggingInfo) -> NSDragOperation)?
    public var performsDrop: (@MainActor (any NSDraggingInfo) -> Bool)?
    public var onDragEnded: (@MainActor (Int, Bool) -> Void)?
    fileprivate var holdOpen: (@MainActor () -> NotchSurfacePin?)?
    fileprivate var refreshPointer: (@MainActor () -> Void)?
    private var drag: (sequence: Int, pin: NotchSurfacePin?)?

    public override func hitTest(_: NSPoint) -> NSView? { nil }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let sequence = sender.draggingSequenceNumber
        switch drag {
        case let previous? where previous.sequence != sequence: finishDrag(sequence: previous.sequence)
        default: break
        }
        return admit(sender, operation: acceptsDrop?(sender) ?? [])
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        switch drag?.sequence {
        case sender.draggingSequenceNumber: admit(sender, operation: (updatesDrop ?? acceptsDrop)?(sender) ?? [])
        default: []
        }
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) { finishDrag(sequence: sender?.draggingSequenceNumber ?? drag?.sequence) }

    public override func draggingEnded(_ sender: any NSDraggingInfo) { finishDrag(sequence: sender.draggingSequenceNumber) }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        switch drag?.sequence {
        case sender.draggingSequenceNumber:
            let accepted = performsDrop?(sender) ?? false
            finishDrag(sequence: sender.draggingSequenceNumber, accepted: accepted)
            return accepted
        default: return false
        }
    }

    private func admit(_ sender: any NSDraggingInfo, operation: NSDragOperation) -> NSDragOperation {
        let previous = drag?.pin
        let pin = operation.isEmpty ? nil : previous ?? holdOpen?()
        drag = (sender.draggingSequenceNumber, pin)
        switch pin {
        case nil: previous?.invalidate()
        case .some: break
        }
        return operation
    }

    fileprivate func finishDrag(sequence: Int? = nil, accepted: Bool = false) {
        switch drag {
        case let current? where sequence == nil || current.sequence == sequence:
            drag = nil
            refreshPointer?()
            current.pin?.invalidate()
            onDragEnded?(current.sequence, accepted)
        default: break
        }
    }
}

@MainActor @Observable private final class SurfacePanelContentBox<Content: View> {
    var content: Content
    var windowScope: WindowScope?
    var notchBehavior: NotchBehavior?
    var notchOutline: NotchIslandShape?
    var notchOffset: CGFloat = 0
    var notchKeepsContentVisible = true
    var effectiveCornerRadii: RectangleCornerRadii?

    var theme: Theme
    var profile: PanelProfile

    var panelTheme: Theme { windowScope?.panelTheme ?? theme }

    init(content: Content, theme: Theme, profile: PanelProfile) {
        self.content = content
        self.theme = theme
        self.profile = profile
    }
}

private struct SurfacePanelRootView<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    let box: SurfacePanelContentBox<Content>
    let overlays: OverlayController
    let sleepGate: SurfaceSleepGate
    let windowObserver: WindowObserver
    var availableSize: CGSize?

    let onChromeChange: @MainActor (PanelChromeConfiguration?) -> Void
    let onFittingSizeChange: @MainActor () -> Void

    var body: some View {
        let scope = box.windowScope
        let direction = scope?.layoutDirection ?? layoutDirection
        let theme = box.panelTheme
        let chrome = box.profile.chrome.resolved(in: theme)
        let allowsGlass = theme.surface.usesGlass(reduceTransparency: reduceTransparency)
        let notch = box.notchOutline
        let native = notch == nil && chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil
        let drawsSurface = native == nil && chrome.glassStyle != nil
        let customGlass = allowsGlass ? theme.surface[chrome.role] : nil
        let resolvedRadii = box.effectiveCornerRadii ?? chrome.resolvedCornerRadii(in: theme, direction: direction)
        let containerShape = UnevenRoundedRectangle(cornerRadii: resolvedRadii, style: .continuous)
        let surfaceOutline = chrome.outline(in: direction)
        let rooted = WindowRoot(overlays: overlays) { panelContent(in: direction) }.background {
            switch (drawsSurface, customGlass, notch) {
            case (true, let treatment?, _):
                let glass = treatment.interactive(chrome.interaction == .interactive)
                Color.clear.glassEffect(chrome.tint.map { glass.tint($0) } ?? glass, in: surfaceOutline)
            case (true, nil, _): surfaceOutline.fill(theme.colors[chrome.role.opaqueBacking]).overlay { chrome.tint.map { surfaceOutline.fill($0) } }
            case (false, _, let notch?): Color.clear.surface(.notchBezel(box.notchKeepsContentVisible ? .expanded : .compact), in: notch).allowsHitTesting(false)
            default: EmptyView()
            }
        }
        return Group {
            switch (notch, drawsSurface && customGlass == nil) {
            case (let notch?, _): rooted.clipShape(notch)
            case (nil, true): rooted.clipShape(surfaceOutline)
            case (nil, false): rooted
            }
        }.containerShape(containerShape).environment(\.containerCornerRadii, resolvedRadii).motionPolicy(box.profile.motionPolicy).environment(\.theme, theme).onChange(of: native, initial: true) {
            _, next in onChromeChange(next)
        }.environment(\.renderActivity, sleepGate.activity).environment(\.windowState, windowObserver.state).environment(\.panelAvailableSize, availableSize).onGeometryChange(
            for: CGSize.self, of: \.size
        ) { _ in onFittingSizeChange() }.onChange(of: direction) { _, _ in onFittingSizeChange() }.inheritedWindowScope(scope)
    }

    @ViewBuilder private func panelContent(in direction: LayoutDirection) -> some View {
        switch box.notchBehavior {
        case nil: box.content
        case let behavior?:
            let geometry = behavior.state.geometry
            NotchCompanionLayerLayout(geometry: geometry, notchOffset: box.notchOffset, spacing: box.panelTheme.spacing.sm, direction: direction) { box.content }.environment(behavior)
                .accessibilityHidden(!box.notchKeepsContentVisible)
        }
    }
}

@MainActor @Observable public final class SurfacePanel<Content: View> {
    private enum PresentationPhase: Equatable {
        case hidden
        case presented
        case closing(PanelDismissReason)
    }

    private struct FocusTarget {
        weak var window: NSWindow?
        weak var responder: NSView?
    }

    public let overlays: OverlayController
    public var profile: PanelProfile { contentBox.profile }
    public var theme: Theme {
        get { contentBox.theme }
        set { contentBox.theme = newValue }
    }
    private var phase: PresentationPhase = .hidden
    private var presentationRevision: UInt64 = 0
    public var isPresented: Bool { phase == .presented }
    private var ignoresPointerInput: Bool {
        switch phase {
        case .closing: true
        case .hidden, .presented: profile.ignoresMouseEvents
        }
    }
    public private(set) var panelWindow: SurfacePanelWindow?
    private var glassView: SurfaceGlassView?
    package let sleepGate: SurfaceSleepGate
    public private(set) var notchBehavior: NotchBehavior?

    public var onDismiss: (@MainActor (PanelDismissReason) -> Void)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?

    private let contentBox: SurfacePanelContentBox<Content>
    private let makePanel: (@MainActor () -> SurfacePanelWindow)?
    private let spaceBinder: @MainActor @Sendable (NSWindow) -> Void
    private let presenter: SurfacePanelPresenter
    private let transitionAnimator = SurfaceTransitionAnimator()
    private let transitionConfiguration: SurfaceTransitionConfiguration?
    private var hostingView: RegionHostingView<SurfacePanelRootView<Content>>?
    private var dragOverlayView: DragInterceptingView?
    private var observer: WindowObserver?
    private var observerToken: Tagged<WindowObserver, UUID>?
    private var globalMouseMonitor: EventMonitor?
    private var localMouseMonitor: EventMonitor?
    private var globalPointerMonitor: EventMonitor?
    private var localPointerMonitor: EventMonitor?
    private var sheetObserver: NotificationCenter.ObservationToken?
    private var ownedWindowFocusObserver: NotificationCenter.ObservationToken?
    private var fittingTask: Task<Void, Never>?
    private var focusCheck: Task<Void, Never>?
    weak var focusOwner: NSWindow?
    private var pendingFocusRestore: FocusTarget?
    private var frameRequest: (placement: PanelPlacement, size: CGSize?, screen: NSScreen?, cursor: CGPoint?)?
    private var notchRegion: CGRect?
    private var notchAnimation: FramePacer?
    private var notchKeyboardPin: NotchSurfacePin?
    public var onInteractiveDismissRequest: (@MainActor (PanelDismissReason) -> Void)?
    package var onPresented: (@MainActor () -> Void)?
    package var onPresentationChanged: (@MainActor (Bool) -> Void)?
    package var onFittingSizeChange: (@MainActor () -> Void)?
    package var ignoresOutsideClick: (@MainActor (NSEvent) -> Bool)?

    package var inheritedScope: WindowScope? {
        get { contentBox.windowScope }
        set { contentBox.windowScope = newValue }
    }
    private var previousActiveApplication: NSRunningApplication?
    private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public init(
        profile: PanelProfile = .popover, theme: Theme = .system, transitionConfiguration: SurfaceTransitionConfiguration? = nil, notchBehavior: NotchBehavior? = nil,
        overlays: OverlayController? = nil, makePanel: (@MainActor () -> SurfacePanelWindow)? = nil, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live, @ContentBuilder content: () -> Content
    ) {
        self.transitionConfiguration = transitionConfiguration
        let gate = SurfaceSleepGate()
        gate.setOccluded(true)
        self.sleepGate = gate
        self.notchBehavior = notchBehavior ?? (profile.archetype == .notch ? NotchBehavior() : nil)
        self.makePanel = makePanel
        self.overlays = overlays ?? OverlayController(windowSpaceBinder: spaceBinder)
        self.spaceBinder = spaceBinder
        self.presenter = presenter
        self.contentBox = SurfacePanelContentBox(content: content(), theme: theme, profile: profile)
    }

    isolated deinit {
        transitionAnimator.cancel()
        fittingTask?.cancel()
        tearDownMonitorsAndObservers()
        stopNotchMonitoring()
        switch (panelWindow, phase) {
        case (let window?, .presented), (let window?, .closing):
            let previous = relinquishedActivation(of: window, reason: .programmatic)
            window.attachedSheet.map { window.endSheet($0, returnCode: .abort) }
            presenter.dismiss(window)
            previous.map(presenter.yieldActivation)
        default: break
        }
        sleepGate.performTeardown()
    }

    public func updateContent(_ content: Content) { contentBox.content = content }

    public func setHitRegion(_ predicate: (@MainActor (CGPoint, CGRect) -> Bool)?) {
        hitRegion = predicate
        switch (isPresented, observer) {
        case (true, let observer?): attachLifecycleMonitors(observer: observer)
        default: refreshPointer(at: NSEvent.mouseLocation)
        }
    }

    public func installDragOverlay(_ configure: @MainActor (DragInterceptingView) -> Void) {
        ensureWindow().contentView.map { root in
            let overlay =
                dragOverlayView
                ?? {
                    let created = DragInterceptingView(frame: root.bounds)
                    created.autoresizingMask = [.width, .height]
                    created.holdOpen = { [weak self] in
                        switch self {
                        case let owner? where owner.profile.notchPresentation == .onHover: owner.contentBox.notchBehavior?.acquirePin()
                        default: nil
                        }
                    }
                    created.refreshPointer = { [weak self] in self?.refreshPointer(at: NSEvent.mouseLocation) }
                    root.addSubview(created, positioned: .above, relativeTo: nil)
                    dragOverlayView = created
                    return created
                }()
            configure(overlay)
        }
    }

    package func show(
        relativeToStatusAnchor anchorControl: NSControl?, statusAnchor: inout PanelPlacement.StatusAnchor?, referenceScreen: NSScreen? = nil, openingEvent: NSEvent? = nil,
        input: FocusInputEvent? = nil
    ) {
        frameRequest = nil
        let wasNotch = contentBox.notchBehavior != nil
        detachNotch()
        switch phase {
        case .hidden, .closing: statusAnchor = nil
        case .presented: break
        }
        let fitting = PanelPlacementResolver.below(anchorControl, fallbackScreen: referenceScreen, retaining: &statusAnchor, openingEvent: openingEvent)
        let panel = ensureWindow(availableSize: fitting.availableSize)
        applyFitting(fitting, to: panel)
        switch phase {
        case .presented:
            switch (wasNotch, observer) {
            case (true, let observer?): attachLifecycleMonitors(observer: observer)
            default: break
            }
        case .hidden, .closing:
            input.map { FocusModalityTracker.for(panel).record($0) }
            let keyboard = input == .keyDown || input == .accessibilityFocus
            present(panel, explicitKeyboardRequest: keyboard)
            switch panel.firstResponder {
            case let responder? where !keyboard && panel.isKeyWindow && responder !== panel && !(responder is any NSTextInputClient): panel.makeFirstResponder(nil)
            default: break
            }
        }
    }

    public func show(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) {
        switch place(at: placement, size: size, referenceScreen: referenceScreen) {
        case let panel? where !isPresented && panel.frame.isFiniteNonEmpty: present(panel)
        default: break
        }
    }

    public func updateFrame(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) {
        switch panelWindow {
        case .some: _ = place(at: placement, size: size, referenceScreen: referenceScreen)
        case nil: break
        }
    }

    public func order(_ place: NSWindow.OrderingMode, relativeTo otherWindowNumber: Int) { panelWindow?.order(place, relativeTo: otherWindowNumber) }

    private func place(at placement: PanelPlacement, size: CGSize?, referenceScreen: NSScreen?) -> SurfacePanelWindow? {
        let request: (PanelPlacement, CGSize?, NSScreen?, CGPoint?)? =
            switch placement {
            case .frame(let frame): frame.isFiniteNonEmpty ? (placement, frame.size, referenceScreen, nil) : nil
            case .cursor: (placement, size, referenceScreen, NSEvent.mouseLocation)
            case .notch: (placement, size, referenceScreen ?? (isPresented ? frameRequest?.screen : nil) ?? NSScreen.main, nil)
            default: (placement, size, referenceScreen, nil)
            }
        return request.flatMap { request in
            frameRequest = request
            refit()
            return panelWindow
        }
    }

    private func refit() {
        frameRequest.map { placement, size, screen, cursor in
            switch placement {
            case .notch(let geometry, let bleed):
                _ = ensureWindow()
                let behavior = notchBehavior ?? NotchBehavior()
                let wasAttached = contentBox.notchBehavior === behavior
                notchBehavior = behavior
                contentBox.notchBehavior = behavior
                behavior.presentationStateChanged = nil
                let requestedSize = size.flatMap { $0.isPositiveFinite ? $0 : nil }
                let describedSize = geometry.expandedSize != NotchGeometry.defaultExpandedSize ? geometry.expandedSize : nil
                let hover = profile.notchPresentation == .onHover && !profile.ignoresMouseEvents
                let fitting = requestedSize ?? behavior.requestedSize ?? describedSize ?? behavior.initialSize ?? measuredPanelSize ?? geometry.expandedSize
                behavior.place(geometry, size: fitting, bleed: bleed, fallback: screen, hover: hover)
                behavior.presentationStateChanged = { [weak self] previous, next in
                    switch self {
                    case let owner? where owner.isPresented && (previous.geometry != next.geometry || previous.isExpanded != next.isExpanded):
                        owner.layoutNotch(animate: previous.geometry == next.geometry && previous.isExpanded != next.isExpanded)
                    default: break
                    }
                }
                layoutNotch(animate: false)
                switch (isPresented, wasAttached, observer) {
                case (true, false, let observer?):
                    behavior.startMonitoring(pointer: .owner)
                    attachLifecycleMonitors(observer: observer)
                default: break
                }
            default:
                let wasAttached = contentBox.notchBehavior != nil
                detachNotch()
                let direction: LayoutDirection = inheritedScope?.layoutDirection ?? (NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
                let fitting = PanelPlacementResolver.fitting(placement, referenceScreen: screen, cursorLocation: cursor, direction: direction, constrained: profile.constrainToVisibleFrame)
                fitting.map { applyFitting($0, to: ensureWindow(availableSize: $0.availableSize), size: size) }
                switch (isPresented, wasAttached, observer) {
                case (true, true, let observer?): attachLifecycleMonitors(observer: observer)
                default: break
                }
            }
        }
    }

    public func dismiss(reason: PanelDismissReason = .programmatic, animated: Bool = true) {
        let dismissal: PanelDismissReason? =
            switch phase {
            case .hidden: nil
            case .presented: reason
            case .closing where reason == .closed: .closed
            case .closing where animated: nil
            case .closing(let pending): pending
            }
        switch (panelWindow, dismissal) {
        case (let window?, let dismissal?):
            let revision = phase == .presented ? presentationRevision &+ 1 : presentationRevision
            switch phase {
            case .presented:
                presentationRevision = revision
                phase = .closing(dismissal)
                window.ignoresMouseEvents = true
                stopInputMonitors()
                stopNotchMonitoring()
                fittingTask.take()?.cancel()
                onPresentationChanged?(false)
            default: break
            }
            switch phase {
            case .closing where presentationRevision == revision:
                let configuration = animated ? resolvedTransition : .instant
                transitionAnimator.animate(window: window, phase: .closing, configuration: configuration, anchorAtTop: anchorsTransitionAtTop) { [weak self, weak window] in
                    switch (self, window) {
                    case (let owner?, let window?) where owner.presentationRevision == revision: owner.finishDismissal(window, reason: dismissal)
                    default: break
                    }
                }
            default: break
            }
        default: break
        }
    }

    private func finishDismissal(_ window: SurfacePanelWindow, reason: PanelDismissReason) {
        let revision = presentationRevision
        var previous = relinquishedActivation(of: window, reason: reason)
        let focus = pendingFocusRestore.take()
        phase = .hidden
        tearDownMonitorsAndObservers()
        sleepGate.setOccluded(true)
        sleepGate.stopMonitoring()
        switch reason {
        case .closed:
            fittingTask.take()?.cancel()
            detachNotch()
            frameRequest = nil
            panelWindow = nil
            observer = nil
            glassView = nil
            hostingView = nil
            dragOverlayView = nil
        default: break
        }
        window.attachedSheet.map { window.endSheet($0, returnCode: .abort) }
        switch focus?.window {
        case let owner?
        where (reason == .programmatic || reason == .escapeKey) && presentationRevision == revision && window.isKeyWindow && owner.isVisible && owner.canBecomeKey && owner.isOnActiveSpace
            && !owner.ignoresMouseEvents && owner.attachedSheet == nil:
            owner.makeKey()
            switch focus?.responder {
            case let responder? where FocusRestoreStack.canRestore(responder, in: owner): owner.makeFirstResponder(responder)
            default: break
            }
            switch ((owner as? SurfacePanelWindow)?.inheritActivation, owner.isKeyWindow, previous) {
            case (let inherit?, true, let application?):
                previous = nil
                inherit(application)
            default: break
            }
        default: break
        }
        switch panelWindow {
        case let current? where current === window && presentationRevision != revision: break
        default: presenter.dismiss(window)
        }
        switch presentationRevision {
        case revision: previous.map(presenter.yieldActivation)
        default: break
        }
        onDismiss?(reason)
    }

    public func applyProfile(_ updated: PanelProfile) {
        contentBox.profile = updated
        panelWindow.map { window in
            tearDownMonitorsAndObservers()
            configure(window, with: updated)
            switch (window.isKeyWindow, updated.allowsKeyWindow) {
            case (true, false):
                notchKeyboardPin.take()?.invalidate()
                window.resignKey()
            default: break
            }
            switch (phase, observer) {
            case (.presented, let observer?):
                refit()
                attachLifecycleMonitors(observer: observer)
            default: break
            }
        }
    }

    private func applyChrome(_ chrome: PanelChromeConfiguration?) {
        switch panelWindow {
        case let window?:
            let responder = FocusRestoreStack.unwrapResponder(window.firstResponder)
            switch (glassView, chrome, hostingView) {
            case (let glass?, let chrome?, _):
                glass.apply(chrome)
                contentBox.effectiveCornerRadii = glass.logicalCornerRadii()
            case (let glass?, nil, let host?):
                glass.onEffectiveCornerRadiiChange = nil
                glass.detachContent()
                window.contentView = host
                glassView = nil
                contentBox.effectiveCornerRadii = nil
            case (nil, let chrome?, let host?):
                let glass = makeGlassHost(for: host, chrome: chrome)
                window.contentView = glass
                let surfaceGlass = glass as? SurfaceGlassView
                glassView = surfaceGlass
                contentBox.effectiveCornerRadii = surfaceGlass?.logicalCornerRadii()
            default: break
            }
            switch (dragOverlayView, window.contentView) {
            case (let overlay?, let root?) where (unsafe overlay.superview) !== root:
                overlay.removeFromSuperview()
                overlay.frame = root.bounds
                root.addSubview(overlay, positioned: .above, relativeTo: nil)
            default: break
            }
            switch responder {
            case let view? where FocusRestoreStack.unwrapResponder(window.firstResponder) !== view && FocusRestoreStack.canRestore(view, in: window, requireKeyWindow: false):
                window.makeFirstResponder(view)
            default: break
            }
            observer?.synchronize()
            window.invalidateShadow()
        case nil: break
        }
    }

    private func present(_ panel: SurfacePanelWindow, explicitKeyboardRequest: Bool = false) {
        configure(panel, with: profile)
        spaceBinder(panel)

        switch focusOwner ?? NSApp?.keyWindow {
        case let owner? where profile.allowsKeyWindow && pendingFocusRestore == nil && owner !== panel && owner.isKeyWindow:
            pendingFocusRestore = FocusTarget(window: owner, responder: FocusRestoreStack.unwrapResponder(owner.firstResponder))
        default: break
        }
        previousActiveApplication = previousActiveApplication ?? (profile.activatesApplication ? presenter.activateApplication() : nil)

        let windowObserver = WindowObserver.for(panel)
        observer = windowObserver
        contentBox.notchBehavior?.startMonitoring(pointer: .owner)

        presentationRevision &+= 1
        let revision = presentationRevision
        phase = .presented
        attachLifecycleMonitors(observer: windowObserver)

        var presentationProfile = profile
        presentationProfile.takesKeyOnPresentation = profile.takesKeyOnPresentation || explicitKeyboardRequest
        presenter.present(panel, presentationProfile)
        switch presentationRevision {
        case revision where isPresented:
            windowObserver.synchronize()
            sleepGate.attach(to: windowObserver)
            sleepGate.startMonitoring()
            onPresentationChanged?(true)
            switch presentationRevision {
            case revision where isPresented:
                transitionAnimator.animate(window: panel, phase: .opening, configuration: resolvedTransition, anchorAtTop: anchorsTransitionAtTop) { [weak self] in
                    switch self {
                    case let owner? where owner.isPresented && owner.presentationRevision == revision: owner.onPresented?()
                    default: break
                    }
                }
            default: break
            }
        default: break
        }
    }

    private func ensureWindow(availableSize: CGSize? = nil) -> SurfacePanelWindow {
        panelWindow
            ?? {
                let style: NSWindow.StyleMask = profile.isNonactivating ? [.borderless, .nonactivatingPanel] : [.borderless]
                let panel = makePanel?() ?? SurfacePanelWindow(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.animationBehavior = .none
                panel.constrainsToVisibleFrame = false
                configure(panel, with: profile)

                let windowObserver = WindowObserver.for(panel)
                let rootView = SurfacePanelRootView(
                    box: contentBox, overlays: overlays, sleepGate: sleepGate, windowObserver: windowObserver, availableSize: availableSize,
                    onChromeChange: { [weak self] chrome in self?.applyChrome(chrome) }
                ) { [weak self] in self?.scheduleFitting() }
                let host = RegionHostingView(rootView: rootView)
                host.acceptsFirstMouseClick = profile.usesFirstMouse
                host.hitRegion = { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
                host.sizingOptions = [.intrinsicContentSize]
                host.autoresizingMask = [.width, .height]
                host.onFittingSizeInvalidated = { [weak self] in self?.scheduleFitting() }
                panelWindow = panel
                hostingView = host
                observer = windowObserver
                panel.contentView = host
                windowObserver.synchronize()
                return panel
            }()
    }

    private func configure(_ panel: SurfacePanelWindow, with profile: PanelProfile) {
        let style: NSWindow.StyleMask = profile.isNonactivating ? [.borderless, .nonactivatingPanel] : [.borderless]
        switch panel.styleMask {
        case style: break
        default: panel.styleMask = style
        }
        panel.level = profile.level
        panel.collectionBehavior = profile.collectionPolicy
        panel.sharingType = profile.sharingType
        panel.allowsKeyFocus = profile.allowsKeyWindow
        panel.becomesKeyOnlyIfNeeded = !profile.takesKeyOnPresentation
        panel.allowsMainFocus = profile.allowsMainWindow
        panel.ignoresMouseEvents = ignoresPointerInput
        panel.hidesOnDeactivate = profile.hidesOnDeactivate
        panel.allowsToolTipsWhenApplicationIsInactive = profile.allowsInactiveToolTips
        panel.acceptsMouseMovedEvents = profile.prefersMouseMovedEvents
        panel.hasShadow = profile.chrome.hasShadow
        hostingView?.acceptsFirstMouseClick = profile.usesFirstMouse
        glassView?.acceptsFirstMouseClick = profile.usesFirstMouse

        panel.onClickOutsideTextInput = { [weak self] in self?.onClickOutsideTextInput?() }
        panel.inheritActivation = { [weak self] application in self?.previousActiveApplication = self?.previousActiveApplication ?? application }
        panel.onEscapeKey = { [weak self, weak panel] in
            switch (self, panel) {
            case (let surface?, let window?) where surface.isPresented:
                surface.overlays.handleHostedEscape(in: window) || (surface.profile.dismissal.dismissOnEscape && surface.requestInteractiveDismiss(.escapeKey))
            default: false
            }
        }
    }

    @discardableResult private func requestInteractiveDismiss(_ reason: PanelDismissReason) -> Bool {
        switch (phase, panelWindow?.attachedSheet) {
        case (.presented, nil):
            switch onInteractiveDismissRequest {
            case let request?: request(reason)
            case nil: dismiss(reason: reason)
            }
            return true
        default: return false
        }
    }

    private func attachLifecycleMonitors(observer: WindowObserver) {
        tearDownMonitorsAndObservers()
        observerToken = observer.addHandler { [weak self] event, _ in
            switch (event, self) {
            case (.becameKey, let owner?) where owner.isPresented:
                owner.focusCheck.take()?.cancel()
                switch owner.profile.notchPresentation {
                case .onHover: owner.notchKeyboardPin = owner.notchKeyboardPin ?? owner.contentBox.notchBehavior?.acquirePin()
                case .expanded: break
                }
            case (.resignedKey, let owner?) where owner.isPresented: owner.scheduleFocusCheck()
            case (.screenParametersChanged, let owner?) where owner.contentBox.notchBehavior == nil: owner.scheduleFitting()
            case (.changedBackingProperties, let owner?) where owner.contentBox.notchBehavior == nil: owner.refreshPointer(at: NSEvent.mouseLocation)
            case (.activeSpaceChanged, let owner?) where owner.isPresented, (.changedScreen, let owner?) where owner.isPresented:
                owner.panelWindow.map { owner.spaceBinder($0) }
                owner.refreshPointer(at: NSEvent.mouseLocation)
            case (.willClose, let owner?): owner.dismiss(reason: .closed, animated: false)
            default: break
            }
        }

        switch (profile.ignoresMouseEvents, hitRegion != nil || contentBox.notchOutline != nil) {
        case (false, true):
            let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp, .otherMouseUp]
            localPointerMonitor = EventMonitor.local(matching: mask) { [weak self] event in
                self?.refreshPointer(at: NSEvent.mouseLocation)
                return event
            }
            globalPointerMonitor = EventMonitor.global(matching: mask) { [weak self] _ in self?.refreshPointer(at: NSEvent.mouseLocation) }
        default: break
        }
        refreshPointer(at: NSEvent.mouseLocation)
        sheetObserver = panelWindow.map { window in NotificationCenter.default.addObserver(of: window, for: NSWindow.DidEndSheetMessage.self) { [weak self] _ in self?.layoutNotch(animate: false) } }
        ownedWindowFocusObserver = NotificationCenter.default.addObserver(for: NSWindow.DidResignKeyMessage.self) { [weak self] message in
            switch self {
            case let panel? where message.window !== panel.panelWindow && panel.containsWindow(message.window): panel.scheduleFocusCheck()
            default: break
            }
        }

        switch profile.dismissal {
        case let policy where policy.dismissOnOutsideClick:
            let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            globalMouseMonitor = EventMonitor.global(matching: mouseDown) { [weak self] event in self?.dismissForOutsideClick(event) }
            localMouseMonitor = EventMonitor.local(matching: mouseDown) { [weak self] event in
                self?.dismissForOutsideClick(event)
                return event
            }
        default: break
        }
    }

    private func containsWindow(_ target: NSWindow) -> Bool { panelWindow.map { window in window.owns(target) || overlays.containsNativeWindow(target, hostedBy: window) } ?? false }

    private func dismissForOutsideClick(_ event: NSEvent) {
        switch event.window {
        case let target? where containsWindow(target): break
        case _ where ignoresOutsideClick?(event) == true: break
        default: requestInteractiveDismiss(.outsideClick)
        }
    }

    private func scheduleFocusCheck() {
        focusCheck.take()?.cancel()
        focusCheck = Task { @MainActor [weak self] in
            switch (self, Task.isCancelled) {
            case (let owner?, false):
                owner.focusCheck = nil
                switch (owner.panelWindow, NSApp.keyWindow) {
                case (let window?, let key) where !window.isKeyWindow && window.attachedSheet == nil && key.map({ $0.isKeyWindow && owner.containsWindow($0) }) != true:
                    owner.notchKeyboardPin.take()?.invalidate()
                    switch owner.profile.dismissal {
                    case let policy where policy.dismissOnResignKey: owner.requestInteractiveDismiss(.resignedKey)
                    default: break
                    }
                default: break
                }
            default: break
            }
        }
    }

    private func tearDownMonitorsAndObservers() {
        observerToken.take().map { observer?.removeHandler($0) }
        stopInputMonitors()
    }

    private func stopInputMonitors() {
        focusCheck.take()?.cancel()
        ownedWindowFocusObserver.take().map(NotificationCenter.default.removeObserver)
        globalMouseMonitor.take()?.cancel()
        localMouseMonitor.take()?.cancel()
        globalPointerMonitor.take()?.cancel()
        localPointerMonitor.take()?.cancel()
        sheetObserver.take().map(NotificationCenter.default.removeObserver)
    }

    private func makeGlassHost(for host: NSView, chrome: PanelChromeConfiguration) -> NSView {
        let view = SurfaceChrome.makeGlassHost(chrome: chrome, contentView: host)
        switch view {
        case let glass as SurfaceGlassView:
            glass.hitRegion = { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
            glass.onEffectiveCornerRadiiChange = { [weak self] radii in self?.contentBox.effectiveCornerRadii = radii }
            glass.acceptsFirstMouseClick = profile.usesFirstMouse
        default: break
        }
        return view
    }

    private func allowsPointer(at point: CGPoint, in bounds: CGRect) -> Bool {
        let inOutline = contentBox.notchOutline.map { $0.path(in: bounds).contains(point) } ?? true
        return inOutline && (hitRegion?(point, bounds) ?? true)
    }

    private func refreshPointer(at point: CGPoint) {
        switch (isPresented, profile.ignoresMouseEvents, profile.notchPresentation) {
        case (true, false, .onHover): contentBox.notchBehavior?.evaluatePointerLocation(point, retainingWithin: notchAnimation == nil ? nil : notchRegion)
        default: break
        }
        switch (panelWindow, hostingView) {
        case (let window?, let host?):
            let ignores: Bool =
                switch (ignoresPointerInput, hitRegion == nil && contentBox.notchOutline == nil, window.attachedSheet) {
                case (true, _, _): true
                case (_, true, _), (_, _, .some): false
                default:
                    !window.frame.contains(point)
                        || !allowsPointer(at: host.topLeftPoint(host.convert(window.convertPoint(fromScreen: point), from: nil)), in: CGRect(origin: .zero, size: host.bounds.size))
                }
            switch window.ignoresMouseEvents {
            case ignores: break
            default: window.ignoresMouseEvents = ignores
            }
        default: break
        }
    }

    private func applyFrame(_ frame: CGRect, to window: SurfacePanelWindow, display: Bool) {
        switch frame {
        case _ where frame.isFiniteNonEmpty && window.frame != frame: window.setFrame(frame, display: display)
        default: break
        }
        refreshPointer(at: NSEvent.mouseLocation)
    }

    private func applyFitting(_ fitting: PanelPlacementResolver.Fitting, to window: SurfacePanelWindow, size: CGSize? = nil) {
        setAvailableSize(fitting.availableSize)
        applyFrame(fitting.frame(resolvedPanelSize(explicit: size)), to: window, display: isPresented)
    }

    private func setAvailableSize(_ size: CGSize?) {
        switch hostingView {
        case let host? where host.rootView.availableSize != size:
            host.rootView.availableSize = size
            host.layoutSubtreeIfNeeded()
        default: break
        }
    }

    private func layoutNotch(animate: Bool) {
        switch (contentBox.notchBehavior, panelWindow, frameRequest?.placement) {
        case (let behavior?, let window?, .notch(_, let bleed)) where window.attachedSheet == nil:
            let geometry = behavior.state.geometry
            let interactive = profile.notchPresentation == .onHover
            let expanded = !interactive || behavior.isExpanded
            let destination = expanded ? geometry.expandedFrame(bleed: bleed) : geometry.collapsedFrame()
            let previous = notchRegion
            let configuration = resolvedTransition
            let duration = expanded ? configuration.openDuration : configuration.closeDuration
            let visible = isPresented
            let scale = geometry.backingScaleFactor
            let apply: @MainActor (CGRect, CGRect) -> Void = { [weak self, weak window] region, envelope in
                switch (self, window) {
                case (let owner?, let window?):
                    owner.notchRegion = region
                    owner.contentBox.notchKeepsContentVisible = expanded
                    owner.contentBox.notchOffset = geometry.notchCenterX - envelope.midX
                    owner.setAvailableSize(geometry.screenFrame.size)
                    let notch = owner.contentBox.panelTheme.surface.notch
                    var outline = NotchIslandShape(
                        topCornerRadius: geometry.hasHardwareNotch ? notch.concaveTopCornerRadius : notch.convexTopCornerRadius, bottomCornerRadius: notch.bottomCornerRadius)
                    outline.viewport = CGRect(x: region.minX - envelope.minX, y: envelope.maxY - region.maxY, width: region.width, height: region.height)
                    owner.contentBox.notchOutline = interactive ? outline : nil
                    owner.applyFrame(envelope, to: window, display: visible)
                default: break
                }
            }
            notchAnimation.take()?.stop()
            switch (animate && motionPolicy == .system && duration > 0, previous, window.screen) {
            case (true, let previous?, let screen?) where previous != destination:
                let reserved = previous.union(destination).pixelAligned(scale: scale)
                let start = CACurrentMediaTime()
                let pacer = FramePacer { [weak self] tick in
                    let progress = min(max((tick.targetTimestamp - start) / duration, 0), 1)
                    let fraction = configuration.curve.value(at: progress)
                    switch progress {
                    case 1...:
                        self?.notchAnimation.take()?.stop()
                        apply(destination, destination)
                    default:
                        let rect = CGRect(
                            x: previous.minX + (destination.minX - previous.minX) * fraction, y: previous.minY + (destination.minY - previous.minY) * fraction,
                            width: previous.width + (destination.width - previous.width) * fraction, height: previous.height + (destination.height - previous.height) * fraction)
                        apply(rect.pixelAligned(scale: scale), reserved)
                    }
                }
                notchAnimation = pacer
                apply(previous, reserved)
                switch notchAnimation {
                case let active? where active === pacer: pacer.attach(to: screen)
                default: break
                }
            default:
                switch destination {
                case let frame where frame.isFiniteNonEmpty: apply(frame, frame)
                default: break
                }
            }
        default: break
        }
    }

    private func stopNotchMonitoring() {
        notchAnimation.take()?.stop()
        contentBox.notchBehavior?.presentationStateChanged = nil
        dragOverlayView?.finishDrag()
        notchKeyboardPin.take()?.invalidate()
        contentBox.notchBehavior?.stopMonitoring()
    }

    private func detachNotch() {
        switch contentBox.notchBehavior {
        case .some:
            stopNotchMonitoring()
            contentBox.notchBehavior = nil
            contentBox.notchOutline = nil
            contentBox.notchKeepsContentVisible = true
            notchRegion = nil
        case nil: break
        }
    }

    private func scheduleFitting() {
        switch (onFittingSizeChange != nil || frameRequest != nil, fittingTask, phase) {
        case (true, nil, .presented):
            fittingTask = Task { @MainActor [weak self] in
                switch self {
                case let owner? where owner.isPresented && !Task.isCancelled:
                    switch (owner.onFittingSizeChange, owner.frameRequest, owner.notchAnimation) {
                    case (let change?, _, _): change()
                    case (nil, .some, nil): owner.refit()
                    default: break
                    }
                    owner.fittingTask = nil
                default: break
                }
            }
        default: break
        }
    }

    private func relinquishedActivation(of window: SurfacePanelWindow, reason: PanelDismissReason) -> NSRunningApplication? {
        let previous = previousActiveApplication.take()
        let currentPID = ProcessInfo.processInfo.processIdentifier
        switch reason {
        case .outsideClick, .resignedKey: return nil
        case .closed, .programmatic, .escapeKey:
            return previous.flatMap { application in
                let ownsActivation = NSWorkspace.shared.frontmostApplication?.processIdentifier == currentPID && (NSApp.keyWindow == nil || NSApp.keyWindow === window)
                return ownsActivation && window.isOnActiveSpace && application.processIdentifier != currentPID && !application.isTerminated ? application : nil
            }
        }
    }

    private var motionPolicy: MotionPolicy {
        let system: MotionPolicy = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .reduced : .system
        return max(system, profile.motionPolicy, inheritedScope?.requestedPanelMotion ?? .system)
    }

    private var anchorsTransitionAtTop: Bool { frameRequest == nil || contentBox.notchBehavior != nil }

    private var resolvedTransition: SurfaceTransitionConfiguration { .resolved(for: motionPolicy, scale: contentBox.panelTheme.motion, configuration: transitionConfiguration) }

    private func resolvedPanelSize(explicit: CGSize?) -> CGSize { explicit.flatMap { $0.isPositiveFinite ? $0 : nil } ?? measuredPanelSize ?? contentBox.panelTheme.panels.fallbackSize }

    private var measuredPanelSize: CGSize? { hostingView.map(\.intrinsicContentSize).flatMap { $0.isPositiveFinite ? $0 : nil } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor package enum SurfaceChrome {
    public static func makeGlassHost(chrome: PanelChromeConfiguration, contentView: NSView, tintColor: NSColor? = nil) -> NSView {
        chrome.glassStyle.map { _ -> NSView in
            let glassView = SurfaceGlassView(chrome: chrome, tintColor: tintColor, frame: contentView.bounds)
            glassView.contentView = contentView
            glassView.autoresizingMask = [.width, .height]
            return glassView
        } ?? contentView
    }

    public static func makeGlassContainer(contentView: NSView, spacing: CGFloat = 0) -> NSGlassEffectContainerView {
        let container = NSGlassEffectContainerView(frame: contentView.bounds)
        container.spacing = spacing
        container.contentView = contentView
        container.autoresizingMask = [.width, .height]
        return container
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues { @Entry public var panelAvailableSize: CGSize? }
