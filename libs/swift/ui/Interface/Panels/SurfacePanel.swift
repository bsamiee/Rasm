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
            switch cornerPolicy {
            case oldValue: break
            default: refreshCornerGeometry()
            }
        }
    }

    var perCornerRadii: SurfaceCornerRadii? {
        didSet {
            switch perCornerRadii {
            case oldValue: break
            default: refreshCornerGeometry()
            }
        }
    }

    var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?
    var acceptsFirstMouseClick = true

    private let contentMask = CAShapeLayer()
    private var resolvedCapsuleSize: CGSize?
    private var shadowInvalidationTask: Task<Void, Never>?

    override var style: NSGlassEffectView.Style {
        didSet {
            switch style {
            case oldValue: break
            default: invalidateShadowOnNextTurn()
            }
        }
    }

    override var cornerConfiguration: NSViewCornerConfiguration? { resolvedCornerConfiguration() }

    init(frame: NSRect = .zero, chrome: PanelChromeConfiguration = PanelChromeConfiguration(), tintColor: NSColor? = nil) {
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

    func apply(_ configuration: PanelChromeConfiguration, tintColor: NSColor? = nil) {
        let chrome = configuration.resolved(in: .default)
        cornerPolicy = chrome.cornerPolicy
        perCornerRadii = chrome.cornerRadii
        style = chrome.glassStyle ?? .regular
        cornerRadius =
            switch chrome.cornerPolicy {
            case .fixed(let radius), .concentricMinimum(let radius): max(0, radius)
            case .themed(let tier): Theme.default.radii.value(for: tier)
            case .concentric, .capsule: 0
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
        invalidateShadowOnNextTurn()
    }

    func resolvedCornerConfiguration() -> NSViewCornerConfiguration {
        let uniform: NSViewCornerRadius =
            switch cornerPolicy {
            case .themed(let tier): .containerConcentric(Theme.default.radii.value(for: tier))
            case .concentric: .containerConcentric
            case .concentricMinimum(let minimum): .containerConcentric(max(0, minimum))
            case .fixed(let radius): .fixed(max(0, radius))
            case .capsule(let maximum): .fixed(min(maximum ?? .infinity, min(bounds.width, bounds.height) * 0.5))
            }
        return switch (cornerPolicy, perCornerRadii) {
        case (.capsule(let maximum), nil): maximum.map { NSViewCornerConfiguration.capsule(maximumRadius: max(0, $0)) } ?? .capsule
        case (_, nil): .uniformCorners(radius: uniform)
        case (_, let radii?):
            .uniformCorners(
                radius: uniform, topLeftRadius: radii.topLeft.map { .fixed(max(0, $0)) }, topRightRadius: radii.topRight.map { .fixed(max(0, $0)) },
                bottomLeftRadius: radii.bottomLeft.map { .fixed(max(0, $0)) }, bottomRightRadius: radii.bottomRight.map { .fixed(max(0, $0)) })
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
            switch cornerRadius {
            case radius: break
            default: cornerRadius = radius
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
    public var allowsKeyFocus = true
    public var allowsMainFocus = false
    public var constrainsToVisibleFrame = true
    public var onEscapeKey: (@MainActor () -> Bool)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?

    public override var canBecomeKey: Bool { allowsKeyFocus }

    public override var canBecomeMain: Bool { allowsMainFocus }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { constrainsToVisibleFrame ? super.constrainFrameRect(frameRect, to: screen) : frameRect }

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown where CGKeyCode(event.keyCode) == Key.Special.escape.codes.key && (firstResponder as? any NSTextInputClient)?.hasMarkedText() != true && onEscapeKey?() == true: break
        case .leftMouseDown:
            switch firstResponder {
            case let editor as NSTextView where (unsafe editor.window) === self:
                let content = contentView
                let location = (unsafe content?.superview)?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
                let hit = content?.hitTest(location)
                switch hit {
                case let input? where input.isDescendant(of: editor): break
                default:
                    makeFirstResponder(nil)
                    onClickOutsideTextInput?()
                }
            default: break
            }
            super.sendEvent(event)
        default: super.sendEvent(event)
        }
    }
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
    var root: SurfacePanelRoot = .independent()
    var availableSize: CGSize?
    var notchBehavior: NotchBehavior?
    var notchOutline: NotchIslandShape?
    var notchOffset: CGFloat = 0
    var notchKeepsContentVisible = true

    var theme: Theme
    var chrome: PanelChromeConfiguration

    var panelTheme: Theme {
        switch root {
        case .independent: theme
        case .detached(let scope, _): scope?.panelTheme ?? theme
        }
    }

    init(content: Content, theme: Theme, chrome: PanelChromeConfiguration) {
        self.content = content
        self.theme = theme
        self.chrome = chrome
    }
}

@MainActor package enum SurfacePanelRoot {
    case independent(overlays: OverlayController? = nil)
    case detached(WindowScope?, overlays: OverlayController? = nil)
}

private struct SurfacePanelRootView<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    let box: SurfacePanelContentBox<Content>
    let sleepGate: SurfaceSleepGate
    let windowObserver: WindowObserver

    let onChromeChange: @MainActor (PanelChromeConfiguration?) -> Void
    let onFittingSizeChange: @MainActor () -> Void

    var body: some View {
        let theme = box.panelTheme
        let chrome = box.chrome.resolved(in: theme)
        let allowsGlass = theme.surface.usesGlass(reduceTransparency: reduceTransparency)
        let customGlass = box.notchOutline == nil ? theme.surface.glass[chrome.role] : theme.surface[chrome.role]
        let native = box.notchOutline == nil && chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil
        let drawsSurface = native == nil && chrome.glassStyle != nil
        let shape = drawsSurface ? chrome.outline(in: layoutDirection) : ConcentricRectangle(corners: .fixed(0))
        return surfaceContent(theme: theme, chrome: chrome, shape: shape, drawsSurface: drawsSurface, customGlass: allowsGlass ? customGlass : nil).environment(\.theme, theme).onChange(
            of: native, initial: true
        ) { _, next in onChromeChange(next) }.environment(\.renderActivity, sleepGate.activity).environment(\.windowState, windowObserver.state).environment(\.panelAvailableSize, box.availableSize)
            .onGeometryChange(for: CGSize.self, of: \.size) { _ in onFittingSizeChange() }
    }

    @ViewBuilder private func surfaceContent(theme: Theme, chrome: PanelChromeConfiguration, shape: ConcentricRectangle, drawsSurface: Bool, customGlass: Glass?) -> some View {
        let outline = box.notchOutline.map(AnyShape.init) ?? AnyShape(shape)
        let content = scopedContent.background {
            switch (drawsSurface, customGlass) {
            case (true, let customGlass?):
                let glass = customGlass.interactive(chrome.interaction == .interactive)
                Color.clear.glassEffect(chrome.tint.map { glass.tint($0) } ?? glass, in: outline)
            case (true, nil): outline.fill(theme.colors[chrome.role.opaqueBacking])
            case (false, _): EmptyView()
            }
        }.background {
            switch box.notchOutline {
            case let outline? where !drawsSurface: Color.clear.surface(box.notchKeepsContentVisible ? .notchBezel(.expanded) : .notchBezel(.compact), in: outline).allowsHitTesting(false)
            default: EmptyView()
            }
        }
        content.clipShape(outline)
    }

    @ViewBuilder private var scopedContent: some View {
        switch box.root {
        case .independent(let overlays): WindowRoot(overlays: overlays) { panelContent }
        case .detached(let scope, let overlays): WindowRoot(overlays: overlays) { panelContent }.inheritedWindowScope(scope)
        }
    }

    @ViewBuilder private var panelContent: some View {
        switch box.notchBehavior {
        case nil: box.content
        case let behavior?:
            let geometry = behavior.state.geometry
            NotchCompanionLayerLayout(geometry: geometry, notchOffset: box.notchOffset, spacing: box.panelTheme.spacing.sm, direction: layoutDirection) { box.content }.environment(behavior)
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

    private static var fallbackPanelSize: CGSize { CGSize(width: 320, height: 240) }

    public private(set) var profile: PanelProfile
    public var theme: Theme {
        get { contentBox.theme }
        set { contentBox.theme = newValue }
    }
    private var phase: PresentationPhase = .hidden
    private var presentationRevision: UInt64 = 0
    public var isPresented: Bool { phase == .presented }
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
    private var fittingTask: Task<Void, Never>?
    private var frameRequest: (placement: PanelPlacement, size: CGSize?, screen: NSScreen?)?
    private var notchRegion: CGRect?
    private var notchAnimation: FramePacer?
    private var notchKeyboardPin: NotchSurfacePin?
    package var onInteractiveDismissRequest: (@MainActor (PanelDismissReason) -> Void)?
    package var onPresented: (@MainActor () -> Void)?
    package var onPresentationChanged: (@MainActor (Bool) -> Void)?
    package var onFittingSizeChange: (@MainActor () -> Void)?
    package var ignoresOutsideClick: (@MainActor (NSEvent) -> Bool)?

    package var root: SurfacePanelRoot {
        get { contentBox.root }
        set { contentBox.root = newValue }
    }
    private var previousActiveApplication: NSRunningApplication?
    private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public init(
        profile: PanelProfile = .popover, theme: Theme = .default, transitionConfiguration: SurfaceTransitionConfiguration? = nil, notchBehavior: NotchBehavior? = nil,
        makePanel: (@MainActor () -> SurfacePanelWindow)? = nil, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live,
        @ContentBuilder content: () -> Content
    ) {
        self.profile = profile
        self.transitionConfiguration = transitionConfiguration
        let gate = SurfaceSleepGate()
        gate.setOccluded(true)
        self.sleepGate = gate
        self.notchBehavior = notchBehavior ?? (profile.archetype == .notch ? NotchBehavior() : nil)
        self.makePanel = makePanel
        self.spaceBinder = spaceBinder
        self.presenter = presenter
        self.contentBox = SurfacePanelContentBox(content: content(), theme: theme, chrome: profile.chrome)
    }

    isolated deinit {
        transitionAnimator.cancel()
        fittingTask?.cancel()
        tearDownMonitorsAndObservers()
        stopNotchMonitoring()
        switch (panelWindow, phase) {
        case (let window?, .presented), (let window?, .closing):
            let previous = relinquishedActivation(of: window, reason: .programmatic)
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
        relativeToStatusAnchor anchorControl: NSControl?, statusAnchor: inout PanelPlacement.StatusAnchor?, referenceScreen: NSScreen? = nil,
        beforePresentation: (@MainActor (SurfacePanelWindow) -> Void)? = nil
    ) {
        frameRequest = nil
        let wasNotch = contentBox.notchBehavior != nil
        detachNotch()
        let openingEvent = isPresented ? nil : NSApp.currentEvent
        switch phase {
        case .hidden, .closing: statusAnchor = nil
        case .presented: break
        }
        let placement = PanelPlacementResolver.below(anchorControl, fallbackScreen: referenceScreen, retaining: &statusAnchor, openingEvent: openingEvent)
        switch contentBox.availableSize {
        case let current? where current == placement.bounds.size: break
        default: contentBox.availableSize = placement.bounds.size
        }
        let panel = ensureWindow()
        let frame = placement.frame(for: resolvedPanelSize(explicit: nil))
        switch phase {
        case .presented:
            applyFrame(frame, to: panel, display: true)
            switch (wasNotch, observer) {
            case (true, let observer?): attachLifecycleMonitors(observer: observer)
            default: break
            }
        case .hidden, .closing:
            beforePresentation?(panel)
            applyFrame(frame, to: panel, display: false)
            present(panel, explicitKeyboardRequest: openingEvent?.type == .keyDown || openingEvent?.type == .keyUp)
        }
    }

    public func show(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) {
        let panel = ensureWindow()
        updateFrame(at: placement, size: size, referenceScreen: referenceScreen)
        switch phase {
        case .presented: break
        case .hidden, .closing: present(panel)
        }
    }

    public func updateFrame(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) {
        panelWindow.map { window in
            switch placement {
            case .notch(let geometry, let bleed):
                let reference = referenceScreen ?? (isPresented ? frameRequest?.screen : nil) ?? NSScreen.main
                frameRequest = (placement, size, reference)
                let behavior = notchBehavior ?? NotchBehavior()
                let wasAttached = contentBox.notchBehavior === behavior
                notchBehavior = behavior
                contentBox.notchBehavior = behavior
                behavior.presentationStateChanged = nil
                let requestedSize = size.flatMap { $0.isPositiveFinite ? $0 : nil }
                let describedSize = geometry.expandedSize != NotchGeometry.defaultExpandedSize ? geometry.expandedSize : nil
                let hover = profile.notchPresentation == .onHover && !profile.ignoresMouseEvents
                let fitting = requestedSize ?? behavior.requestedSize ?? describedSize ?? behavior.initialSize ?? measuredPanelSize ?? geometry.expandedSize
                behavior.place(geometry, size: fitting, bleed: bleed, fallback: reference, hover: hover)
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
                let (attachment, screen): (PanelPlacement, NSScreen?) =
                    switch placement {
                    case .cursor(let offset):
                        {
                            let pointer = NSEvent.mouseLocation
                            let anchor = CGRect(x: pointer.x + offset.width, y: pointer.y + offset.height, width: 0, height: 0)
                            let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? referenceScreen
                            return (.anchored(rect: anchor, margin: 0, flipIfOverflow: false), screen)
                        }()
                    default: (placement, referenceScreen)
                    }
                frameRequest = (attachment, size, screen)
                let wasAttached = contentBox.notchBehavior != nil
                detachNotch()
                contentBox.availableSize = nil
                let fitting =
                    switch placement {
                    case .frame(let frame): frame.size
                    default: resolvedPanelSize(explicit: size)
                    }
                applyFrame(PanelPlacementResolver.resolve(attachment, size: fitting, referenceScreen: screen), to: window, display: isPresented)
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
        let previous = relinquishedActivation(of: window, reason: reason)
        phase = .hidden
        tearDownMonitorsAndObservers()
        presenter.dismiss(window)
        sleepGate.stopMonitoring()
        sleepGate.setOccluded(true)
        previous.map(presenter.yieldActivation)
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
        onDismiss?(reason)
    }

    public func applyProfile(_ updated: PanelProfile) {
        profile = updated
        contentBox.chrome = updated.chrome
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
                frameRequest.map { updateFrame(at: $0.placement, size: $0.size, referenceScreen: $0.screen) }
                attachLifecycleMonitors(observer: observer)
            default: break
            }
        }
    }

    private func applyChrome(_ chrome: PanelChromeConfiguration?) {
        panelWindow.map { window in
            let responder = window.firstResponder
            switch (glassView, chrome, hostingView) {
            case (let glass?, let chrome?, _): glass.apply(chrome)
            case (let glass?, nil, let host?):
                glass.detachContent()
                window.contentView = host
                glassView = nil
            case (nil, let chrome?, let host?):
                let glass = makeGlassHost(for: host, chrome: chrome)
                window.contentView = glass
                glassView = glass as? SurfaceGlassView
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
            case let responder? where window.firstResponder !== responder: window.makeFirstResponder(responder)
            default: break
            }
            window.invalidateShadow()
        }
    }

    private func present(_ panel: SurfacePanelWindow, explicitKeyboardRequest: Bool = false) {
        configure(panel, with: profile)
        spaceBinder(panel)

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
    }

    private func ensureWindow() -> SurfacePanelWindow {
        panelWindow
            ?? {
                let style: NSWindow.StyleMask = profile.isNonactivating ? [.borderless, .nonactivatingPanel] : [.borderless]
                let panel = makePanel?() ?? SurfacePanelWindow(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.animationBehavior = .none
                configure(panel, with: profile)

                let windowObserver = WindowObserver.for(panel)
                let rootView = SurfacePanelRootView(box: contentBox, sleepGate: sleepGate, windowObserver: windowObserver, onChromeChange: { [weak self] chrome in self?.applyChrome(chrome) }) {
                    [weak self] in self?.scheduleFitting()
                }
                let host = RegionHostingView(rootView: rootView)
                host.acceptsFirstMouseClick = profile.usesFirstMouse
                host.hitRegion = { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
                host.sizingOptions = [.intrinsicContentSize]
                host.autoresizingMask = [.width, .height]
                host.onFittingSizeInvalidated = { [weak self] in self?.scheduleFitting() }
                let theme = contentBox.panelTheme
                let chrome = profile.chrome.resolved(in: theme)
                let wraps = profile.notchPresentation != .onHover && chrome.usesNativeGlass(in: theme, reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
                let wrappedContent = wraps ? makeGlassHost(for: host, chrome: chrome) : host
                glassView = wrappedContent as? SurfaceGlassView
                panel.contentView = wrappedContent
                windowObserver.synchronize()

                panelWindow = panel
                hostingView = host
                observer = windowObserver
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
        panel.allowsKeyFocus = profile.allowsKeyWindow
        panel.becomesKeyOnlyIfNeeded = !profile.takesKeyOnPresentation
        panel.allowsMainFocus = profile.allowsMainWindow
        panel.constrainsToVisibleFrame = profile.constrainToVisibleFrame
        panel.ignoresMouseEvents = profile.ignoresMouseEvents
        panel.hidesOnDeactivate = profile.hidesOnDeactivate
        panel.allowsToolTipsWhenApplicationIsInactive = profile.allowsInactiveToolTips
        panel.acceptsMouseMovedEvents = profile.prefersMouseMovedEvents
        panel.hasShadow = profile.chrome.hasShadow
        hostingView?.acceptsFirstMouseClick = profile.usesFirstMouse
        glassView?.acceptsFirstMouseClick = profile.usesFirstMouse

        panel.onClickOutsideTextInput = { [weak self] in self?.onClickOutsideTextInput?() }
        let escapeHandler: @MainActor () -> Bool = { [weak self] in
            self?.requestInteractiveDismiss(.escapeKey)
            return true
        }
        panel.onEscapeKey = profile.dismissal.dismissOnEscape ? escapeHandler : nil
    }

    private func requestInteractiveDismiss(_ reason: PanelDismissReason) {
        switch onInteractiveDismissRequest {
        case let request?: request(reason)
        case nil: dismiss(reason: reason)
        }
    }

    private func attachLifecycleMonitors(observer: WindowObserver) {
        tearDownMonitorsAndObservers()
        observerToken = observer.addHandler { [weak self] event, _ in
            switch (event, self) {
            case (.becameKey, let owner?) where owner.isPresented && owner.profile.notchPresentation == .onHover:
                owner.notchKeyboardPin = owner.notchKeyboardPin ?? owner.contentBox.notchBehavior?.acquirePin()
            case (.resignedKey, let owner?) where owner.isPresented:
                owner.notchKeyboardPin.take()?.invalidate()
                switch owner.profile.dismissal {
                case let policy where policy.dismissOnResignKey: owner.requestInteractiveDismiss(.resignedKey)
                default: break
                }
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

        switch profile.dismissal {
        case let policy where policy.dismissOnOutsideClick:
            let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            globalMouseMonitor = EventMonitor.global(matching: mouseDown) { [weak self] event in
                switch self {
                case let panel? where panel.ignoresOutsideClick?(event) != true: panel.requestInteractiveDismiss(.outsideClick)
                default: break
                }
            }
            localMouseMonitor = EventMonitor.local(matching: mouseDown) { [weak self] event in
                switch self {
                case let panel? where event.window === panel.panelWindow || panel.ignoresOutsideClick?(event) == true: break
                default: self?.requestInteractiveDismiss(.outsideClick)
                }
                return event
            }
        default: break
        }
    }

    private func tearDownMonitorsAndObservers() {
        observerToken.take().map { observer?.removeHandler($0) }
        stopInputMonitors()
    }

    private func stopInputMonitors() {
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
                switch (profile.ignoresMouseEvents, hitRegion == nil && contentBox.notchOutline == nil, window.attachedSheet) {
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
        switch window.frame {
        case frame: break
        default: window.setFrame(frame, display: display)
        }
        refreshPointer(at: NSEvent.mouseLocation)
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
                    owner.contentBox.availableSize = geometry.screenFrame.size
                    var outline = NotchIslandShape(topCornerRadius: geometry.hasHardwareNotch ? -12 : 8, bottomCornerRadius: 18)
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
                    case (nil, let frame?, nil): owner.updateFrame(at: frame.placement, size: frame.size, referenceScreen: frame.screen)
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
        let requested =
            switch root {
            case .detached(let scope, _): scope?.requestedPanelMotion ?? MotionPolicy.system
            case .independent: MotionPolicy.system
            }
        return max(system, requested)
    }

    private var anchorsTransitionAtTop: Bool { frameRequest == nil || contentBox.notchBehavior != nil }

    private var resolvedTransition: SurfaceTransitionConfiguration {
        switch motionPolicy {
        case .system: transitionConfiguration ?? .standard
        case .reduced:
            transitionConfiguration.map { configured in
                let reduced = SurfaceTransitionConfiguration.reduced
                return SurfaceTransitionConfiguration(
                    openDuration: min(configured.openDuration, reduced.openDuration), closeDuration: min(configured.closeDuration, reduced.closeDuration), closedScale: 1, curve: reduced.curve)
            } ?? .reduced
        case .disabled: .instant
        }
    }

    private func resolvedPanelSize(explicit: CGSize?) -> CGSize { explicit.flatMap { $0.isPositiveFinite ? $0 : nil } ?? measuredPanelSize ?? Self.fallbackPanelSize }

    private var measuredPanelSize: CGSize? { hostingView.map(\.intrinsicContentSize).flatMap { $0.isPositiveFinite ? $0 : nil } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor package enum SurfaceChrome {
    public static func makeGlassHost(chrome: PanelChromeConfiguration, contentView: NSView, tintColor: NSColor? = nil) -> NSView {
        chrome.glassStyle.map { _ -> NSView in
            let glassView = SurfaceGlassView(frame: contentView.bounds, chrome: chrome, tintColor: tintColor)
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
