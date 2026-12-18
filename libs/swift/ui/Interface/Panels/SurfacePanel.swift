public import AppKit
private import Concurrency
internal import Desktop
internal import Keyboard
internal import QuartzCore
public import SwiftUI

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
    public let offscreen: WindowState?
    public var activateApplication: @MainActor () -> NSRunningApplication?
    public var yieldActivation: @MainActor (NSRunningApplication) -> Void
    public var present: @MainActor (SurfacePanelWindow?, PanelProfile) -> Void
    public var dismiss: @MainActor (SurfacePanelWindow?) -> Void

    public static let live = Self(
        activateApplication: {
            let previous = NSWorkspace.shared.frontmostApplication
            NSApp.activate()
            return previous
        }, yieldActivation: { application in NSApp.yieldActivation(to: application) },
        present: { panel, profile in
            switch profile {
            case let profile where profile.allowsKeyWindow && profile.takesKeyOnPresentation: panel?.makeKeyAndOrderFront(nil)
            default: panel?.orderFrontRegardless()
            }
        }, dismiss: { panel in panel?.orderOut(nil) })

    public static let headless = Self(offscreen: .detached)

    public init(
        offscreen: WindowState? = nil, activateApplication: @escaping @MainActor () -> NSRunningApplication? = { nil }, yieldActivation: @escaping @MainActor (NSRunningApplication) -> Void = { _ in },
        present: @escaping @MainActor (SurfacePanelWindow?, PanelProfile) -> Void = { _, _ in }, dismiss: @escaping @MainActor (SurfacePanelWindow?) -> Void = { _ in }
    ) {
        self.offscreen = offscreen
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

    private let outlineMask = CAShapeLayer()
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

    convenience init(chrome: PanelChromeConfiguration, hosting content: NSView, tintColor: NSColor? = nil) {
        self.init(chrome: chrome, tintColor: tintColor, frame: content.bounds)
        content.translatesAutoresizingMaskIntoConstraints = true
        contentView = content
        autoresizingMask = [.width, .height]
    }

    required init?(coder _: NSCoder) { nil }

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
        updateOutlineMask()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshCornerGeometry()
    }

    override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        updateOutlineMask()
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
        onEffectiveCornerRadiiChange = nil
        contentView = nil
    }

    private func updateOutlineMask() {
        switch effectiveCornerRadii {
        case let radii?:
            let radius = max(0, min(radii.topLeft, radii.topRight, radii.bottomLeft, radii.bottomRight))
            switch cornerRadius == radius ? nil : radius {
            case let next?: cornerRadius = next
            case nil: break
            }
            let corners = RectangleCornerRadii(
                topLeading: isFlipped ? radii.topLeft : radii.bottomLeft, bottomLeading: isFlipped ? radii.bottomLeft : radii.topLeft, bottomTrailing: isFlipped ? radii.bottomRight : radii.topRight,
                topTrailing: isFlipped ? radii.topRight : radii.bottomRight)
            let bounds = CGRect(origin: .zero, size: bounds.size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outlineMask.frame = bounds
            outlineMask.path = UnevenRoundedRectangle(cornerRadii: corners).path(in: bounds).cgPath
            layer?.mask = outlineMask
            CATransaction.commit()
        case nil where layer?.mask === outlineMask: layer?.mask = nil
        case nil: break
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
    var onLayout: (@MainActor () -> Void)?

    public override var canBecomeKey: Bool { allowsKeyFocus }

    public override var canBecomeMain: Bool { allowsMainFocus }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { constrainsToVisibleFrame ? super.constrainFrameRect(frameRect, to: screen) : frameRect }

    public override func layoutIfNeeded() {
        onLayout?()
        super.layoutIfNeeded()
    }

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

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = unsafe convert(point, from: superview)
        return (hitRegion?(topLeftPoint(localPoint), CGRect(origin: .zero, size: bounds.size)) ?? true) ? super.hitTest(point) : nil
    }
}

@MainActor final class SurfaceContentView: NSView {
    init(hosting content: NSView) {
        super.init(frame: content.frame)
        addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        [NSLayoutConstraint.Orientation.horizontal, .vertical].forEach { axis in
            content.setContentHuggingPriority(.fittingSizeCompression, for: axis)
            content.setContentCompressionResistancePriority(.fittingSizeCompression, for: axis)
        }
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor), content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder _: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).flatMap { hit in hit === self ? nil : hit } }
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
    var isPinned = false

    var theme: Theme
    var profile: PanelProfile

    var panelTheme: Theme { windowScope?.panelTheme ?? theme }

    init(content: Content, theme: Theme, profile: PanelProfile) {
        self.content = content
        self.theme = theme
        self.profile = profile
    }

    func nativeChrome(reduceTransparency: Bool) -> PanelChromeConfiguration? {
        let theme = panelTheme
        let chrome = profile.chrome.resolved(in: theme)
        return notchOutline == nil && chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil
    }
}

private struct SurfacePanelRootView<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    let box: SurfacePanelContentBox<Content>
    let overlays: OverlayController
    let sleepGate: SurfaceSleepGate
    let windowObserver: WindowObserver
    let pin: Binding<Bool>
    var availableSize: CGSize?

    let onChromeChange: @MainActor (PanelChromeConfiguration?) -> Void
    let onDirectionChange: @MainActor () -> Void

    var body: some View {
        let scope = box.windowScope
        let direction = scope?.layoutDirection ?? layoutDirection
        let theme = box.panelTheme
        let chrome = box.profile.chrome.resolved(in: theme)
        let allowsGlass = theme.surface.usesGlass(reduceTransparency: reduceTransparency)
        let notch = box.notchOutline
        let native = box.nativeChrome(reduceTransparency: reduceTransparency)
        let drawsSurface = native == nil && chrome.glassStyle != nil
        let customGlass = allowsGlass ? theme.surface[chrome.role] : nil
        let resolvedRadii = box.effectiveCornerRadii ?? chrome.resolvedCornerRadii(in: theme, direction: direction)
        let containerShape = UnevenRoundedRectangle(cornerRadii: resolvedRadii, style: .continuous)
        let surfaceOutline = chrome.outline(in: direction)
        let heldHeight: CGFloat? = box.profile.sizing == .tallest ? .infinity : nil
        let rooted = WindowRoot(overlays: overlays) { panelContent(in: direction) }.frame(maxHeight: heldHeight, alignment: .top).background {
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
        }.modifier(PanelDragModifier(isEnabled: box.profile.allowsPinning, shape: containerShape)).containerShape(containerShape).environment(\.containerCornerRadii, resolvedRadii).motionPolicy(
            box.profile.motionPolicy
        ).environment(\.theme, theme).onChange(of: native, initial: true) { _, next in onChromeChange(next) }.environment(\.renderActivity, sleepGate.activity).environment(
            \.windowObserver, windowObserver
        ).modifier(WindowStateBridge(observer: windowObserver)).environment(\.panelAvailableSize, availableSize).environment(\.panelPin, box.profile.allowsPinning ? pin : nil).onChange(
            of: direction
        ) { _, _ in onDirectionChange() }.inheritedWindowScope(scope)
    }

    @ContentBuilder private func panelContent(in direction: LayoutDirection) -> some View {
        switch box.notchBehavior {
        case nil: box.content
        case let behavior?:
            let geometry = behavior.state.geometry
            NotchCompanionLayerLayout(geometry: geometry, notchOffset: box.notchOffset, spacing: box.panelTheme.spacing.sm, direction: direction) { box.content }.environment(behavior)
                .accessibilityHidden(!box.notchKeepsContentVisible)
        }
    }
}

private struct PanelDragModifier<Region: Shape>: ViewModifier {
    let isEnabled: Bool
    let shape: Region

    @ContentBuilder func body(content: Content) -> some View {
        switch isEnabled {
        case true: content.contentShape(shape).gesture(WindowDragGesture()).allowsWindowActivationEvents()
        case false: content
        }
    }
}

@MainActor @Observable public final class SurfacePanel<Content: View> {
    // --- [TYPES]

    private enum Phase: Equatable {
        case hidden
        case presented(UUID)
        case leaving(UUID, PanelDismissReason)
    }

    private enum Source {
        case placement(PanelPlacement, size: CGSize?, screen: NSScreen?)
        case control(@MainActor () -> NSControl?, anchor: PanelPlacement.StatusAnchor?)

        var explicitSize: CGSize? {
            switch self {
            case .placement(_, let size, _): size.flatMap { $0.isPositiveFinite ? $0 : nil }
            case .control: nil
            }
        }

        var fitsContent: Bool {
            switch self {
            case .placement(.notch, _, _): true
            case .placement, .control: explicitSize == nil
            }
        }

        var screen: NSScreen? {
            switch self {
            case .placement(_, _, let screen): screen
            case .control: nil
            }
        }
    }

    private struct FocusTarget {
        weak var window: NSWindow?
        weak var responder: NSView?
    }

    // --- [STATE]

    public let overlays: OverlayController
    public var profile: PanelProfile { contentBox.profile }
    public var theme: Theme {
        get { contentBox.theme }
        set { contentBox.theme = newValue }
    }
    private var phase: Phase = .hidden
    public var isPresented: Bool {
        switch phase {
        case .presented: true
        case .hidden, .leaving: false
        }
    }
    public var isPinned: Bool {
        get { contentBox.isPinned }
        set {
            switch contentBox.isPinned {
            case newValue: break
            default:
                contentBox.isPinned = newValue
                reconfigure()
                onPinChanged?(newValue)
            }
        }
    }
    private var activeProfile: PanelProfile { isPinned ? profile.pinned : profile }
    private var ignoresPointerInput: Bool {
        switch phase {
        case .leaving: true
        case .hidden, .presented: profile.ignoresMouseEvents
        }
    }
    public private(set) var panelWindow: SurfacePanelWindow?
    public var frame: CGRect? { panelWindow?.frame ?? offscreenFrame }
    private var offscreenFrame: CGRect?
    private var glassView: SurfaceGlassView?
    private var appliedChrome: PanelChromeConfiguration?
    let sleepGate: SurfaceSleepGate
    public private(set) var notchBehavior: NotchBehavior?

    public var onDismiss: (@MainActor (PanelDismissReason) -> Void)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?
    public var onInteractiveDismissRequest: (@MainActor (PanelDismissReason) -> Void)?
    public var onPinChanged: (@MainActor (Bool) -> Void)?
    package var onPresented: (@MainActor () -> Void)?
    package var onPresentationChanged: (@MainActor (Bool) -> Void)?
    package var ignoresOutsideClick: (@MainActor (NSEvent) -> Bool)?

    private let contentBox: SurfacePanelContentBox<Content>
    private let makePanel: (@MainActor () -> SurfacePanelWindow)?
    private let spaceBinder: @MainActor @Sendable (NSWindow) -> Void
    private let presenter: SurfacePanelPresenter
    private let transitionAnimator = SurfaceTransitionAnimator()
    private let transitionConfiguration: SurfaceTransitionConfiguration?
    private var hostingView: RegionHostingView<SurfacePanelRootView<Content>>?
    private var dragOverlayView: DragInterceptingView?
    private var source: Source?
    private var fittedSize: CGSize?
    private var observation: WindowObservation?
    private var inputMonitors: [EventMonitor] = []
    private var childFocusObservation: NotificationCenter.ObservationToken?
    private var focusCheck: Task<Void, Never>?
    weak var focusOwner: NSWindow?
    private var pendingFocusRestore: FocusTarget?
    private var previousActiveApplication: NSRunningApplication?
    private var notchRegion: CGRect?
    private var notchAnimation: FramePacer?
    private var notchDynamics: SecondOrderDynamics.State<AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>>>?
    private var notchKeyboardPin: NotchSurfacePin?
    private var activityTask: Task<Void, Never>?
    private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    package var inheritedScope: WindowScope? {
        get { contentBox.windowScope }
        set { contentBox.windowScope = newValue }
    }

    public init(
        profile: PanelProfile = .popover, theme: Theme = .system, transitionConfiguration: SurfaceTransitionConfiguration? = nil, notchBehavior: NotchBehavior? = nil,
        overlays: OverlayController? = nil, makePanel: (@MainActor () -> SurfacePanelWindow)? = nil, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live, @ContentBuilder content: () -> Content
    ) {
        self.transitionConfiguration = transitionConfiguration
        sleepGate = SurfaceSleepGate(initialState: SurfaceSleepState(isWindowOccluded: true, requestedThrottleHz: profile.renderThrottleHz))
        self.notchBehavior = notchBehavior ?? (profile.archetype == .notch ? NotchBehavior() : nil)
        self.makePanel = makePanel
        self.overlays = overlays ?? OverlayController(windowSpaceBinder: spaceBinder, panelHost: presenter.offscreen == nil ? .live : .headless())
        self.spaceBinder = spaceBinder
        self.presenter = presenter
        self.contentBox = SurfacePanelContentBox(content: content(), theme: theme, profile: profile)
        switch overlays {
        case nil: self.overlays.observeSleepGate(sleepGate)
        case .some: break
        }
    }

    isolated deinit {
        activityTask.take()?.cancel()
        transitionAnimator.cancel()
        tearDownMonitorsAndObservers()
        stopNotchMonitoring()
        switch phase {
        case .presented, .leaving:
            let previous = panelWindow.flatMap { relinquishedActivation(of: $0, reason: .programmatic) }
            panelWindow?.attachedSheet.map { panelWindow?.endSheet($0, returnCode: .abort) }
            presenter.dismiss(panelWindow)
            previous.map(presenter.yieldActivation)
        case .hidden: break
        }
        sleepGate.performTeardown()
    }

    // --- [CONTENT]

    public func updateContent(_ content: Content) { contentBox.content = content }

    public func applyProfile(_ updated: PanelProfile) {
        contentBox.profile = updated
        sleepGate.setThrottleHz(updated.renderThrottleHz)
        reconfigure()
    }

    public func setHitRegion(_ predicate: (@MainActor (CGPoint, CGRect) -> Bool)?) {
        hitRegion = predicate
        switch phase {
        case .presented: attachLifecycleMonitors()
        case .hidden, .leaving: refreshPointer()
        }
    }

    public func installDragOverlay(_ configure: @MainActor (DragInterceptingView) -> Void) {
        ensureWindow()?.contentView.map { root in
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
                    created.refreshPointer = { [weak self] in self?.refreshPointer() }
                    root.addSubview(created, positioned: .above, relativeTo: nil)
                    dragOverlayView = created
                    return created
                }()
            configure(overlay)
        }
    }

    // --- [PLACEMENT]

    public func prepare(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) { _ = place(at: placement, size: size, referenceScreen: referenceScreen) }

    package func prepare(below control: @escaping @MainActor () -> NSControl?) {
        source = .control(control, anchor: nil)
        refit()
    }

    public func show(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) {
        switch place(at: placement, size: size, referenceScreen: referenceScreen) {
        case let frame? where !isPresented && frame.isFiniteNonEmpty: present(panelWindow)
        default: break
        }
    }

    package func show(openingEvent: NSEvent? = nil, input: FocusInputEvent? = nil) {
        switch source {
        case .control(let control, _) where !isPresented: source = .control(control, anchor: nil)
        default: break
        }
        switch (refit(openingEvent: openingEvent), panelWindow) {
        case (.some, let panel?) where !isPresented:
            input.map { FocusModalityTracker.for(panel).record($0) }
            let keyboard = input == .keyDown || input == .accessibilityFocus
            present(panel, explicitKeyboardRequest: keyboard)
            switch panel.firstResponder {
            case let responder? where !keyboard && panel.isKeyWindow && responder !== panel && !(responder is any NSTextInputClient): panel.makeFirstResponder(nil)
            default: break
            }
        default: break
        }
    }

    public func updateFrame(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) {
        switch frame {
        case .some: _ = place(at: placement, size: size, referenceScreen: referenceScreen)
        case nil: break
        }
    }

    public func order(_ place: NSWindow.OrderingMode, relativeTo otherWindowNumber: Int) { panelWindow?.order(place, relativeTo: otherWindowNumber) }

    private func place(at placement: PanelPlacement, size: CGSize?, referenceScreen: NSScreen?) -> CGRect? {
        let request: Source? =
            switch placement {
            case .frame(let frame): frame.isFiniteNonEmpty ? .placement(placement, size: frame.size, screen: referenceScreen) : nil
            case .cursor(nil, let offset): presenter.offscreen == nil ? .placement(.cursor(at: NSEvent.mouseLocation, offset: offset), size: size, screen: referenceScreen) : nil
            case .notch: .placement(placement, size: size, screen: referenceScreen ?? (isPresented ? source?.screen : nil))
            default: .placement(placement, size: size, screen: referenceScreen)
            }
        return request.flatMap { request in
            source = request
            return refit()
        }
    }

    @discardableResult package func refit(openingEvent: NSEvent? = nil) -> CGRect? {
        let wasNotch = contentBox.notchBehavior != nil
        switch source {
        case .placement(.notch(let geometry, let bleed), let size, let screen): fitNotch(geometry, bleed: bleed, size: size, screen: screen)
        case .some:
            switch fitting(openingEvent: openingEvent) {
            case let fitting?:
                detachNotch()
                applyFitting(fitting, to: ensureWindow(availableSize: fitting.availableSize))
            case nil: return nil
            }
        case nil: return nil
        }
        switch contentBox.notchBehavior {
        case let behavior where isPresented && panelWindow != nil && wasNotch != (behavior != nil):
            behavior?.startMonitoring(pointer: .owner)
            attachLifecycleMonitors()
        default: break
        }
        return frame
    }

    private func fitting(openingEvent: NSEvent?) -> PanelPlacementResolver.Fitting? {
        switch (source, frame) {
        case (_, let frame?) where isPinned && isPresented: return PanelPlacementResolver.detached(frame, availableSize: hostingView?.rootView.availableSize, offscreen: presenter.offscreen)
        case (.control(let control, var anchor), _):
            let fitting = PanelPlacementResolver.below(control(), retaining: &anchor, openingEvent: openingEvent)
            source = .control(control, anchor: anchor)
            return fitting
        case (.placement(let placement, _, let screen), _):
            let direction: LayoutDirection =
                inheritedScope?.layoutDirection ?? (presenter.offscreen == nil && NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
            return PanelPlacementResolver.fitting(placement, referenceScreen: screen, direction: direction, constrained: profile.constrainToVisibleFrame, offscreen: presenter.offscreen)
        case (nil, _): return nil
        }
    }

    private func fitNotch(_ geometry: NotchGeometry, bleed: CGFloat, size: CGSize?, screen: NSScreen?) {
        _ = ensureWindow()
        let behavior = notchBehavior ?? NotchBehavior()
        notchBehavior = behavior
        contentBox.notchBehavior = behavior
        behavior.presentationStateChanged = nil
        let requestedSize = size.flatMap { $0.isPositiveFinite ? $0 : nil }
        let describedSize = geometry.expandedSize != NotchGeometry.defaultExpandedSize ? geometry.expandedSize : nil
        let hover = profile.notchPresentation == .onHover && !profile.ignoresMouseEvents
        let fitting = requestedSize ?? behavior.requestedSize ?? describedSize ?? behavior.initialSize ?? measuredPanelSize ?? geometry.expandedSize
        behavior.place(geometry, size: fitting, bleed: bleed, fallback: screen, hover: hover, offscreen: presenter.offscreen != nil)
        behavior.presentationStateChanged = { [weak self] previous, next in
            switch self {
            case let owner? where owner.isPresented && (previous.geometry != next.geometry || previous.isExpanded != next.isExpanded):
                owner.layoutNotch(animate: previous.geometry == next.geometry && previous.isExpanded != next.isExpanded)
            default: break
            }
        }
        layoutNotch(animate: false)
    }

    private func fitContent() {
        let measured = source?.fitsContent == true ? measuredPanelSize : fittedSize
        switch phase {
        case .presented where measured != fittedSize && notchAnimation == nil: refit()
        case .hidden where measured != nil && measured != fittedSize && contentBox.notchBehavior == nil: refit()
        case .hidden, .presented, .leaving: break
        }
    }

    private func applyFitting(_ fitting: PanelPlacementResolver.Fitting, to window: SurfacePanelWindow?) {
        measure(within: fitting.availableSize)
        let heldHeight = profile.sizing == .tallest && isPresented ? frame?.height ?? 0 : 0
        let size = source?.explicitSize ?? fittedSize.map { CGSize(width: $0.width, height: max($0.height, heldHeight)) } ?? contentBox.panelTheme.panels.fallbackSize
        applyFrame(fitting.frame(size), to: window)
    }

    private func applyFrame(_ frame: CGRect, to window: SurfacePanelWindow?) {
        switch window {
        case let window? where frame.isFiniteNonEmpty && window.frame != frame: window.setFrame(frame, display: false)
        case nil: offscreenFrame = frame.isFiniteNonEmpty ? frame : nil
        default: break
        }
        refreshPointer()
    }

    private func measure(within size: CGSize?) {
        switch hostingView {
        case let host? where host.rootView.availableSize != size: host.rootView.availableSize = size
        default: break
        }
        fittedSize = source?.fitsContent == true ? measuredPanelSize : nil
    }

    private var measuredPanelSize: CGSize? { hostingView.map(\.intrinsicContentSize).flatMap { $0.isPositiveFinite ? $0 : nil } }

    // --- [PRESENTATION]

    private func present(_ panel: SurfacePanelWindow?, explicitKeyboardRequest: Bool = false) {
        panel.map { window in
            configure(window)
            spaceBinder(window)
            contentBox.notchBehavior?.startMonitoring(pointer: .owner)
        }

        switch panel == nil ? nil : focusOwner ?? NSApp?.keyWindow {
        case let owner? where profile.allowsKeyWindow && pendingFocusRestore == nil && owner !== panel && owner.isKeyWindow:
            pendingFocusRestore = FocusTarget(window: owner, responder: FocusRestoreStack.unwrapResponder(owner.firstResponder))
        default: break
        }
        previousActiveApplication = previousActiveApplication ?? (profile.activatesApplication ? presenter.activateApplication() : nil)

        let id = UUID()
        let transition = resolvedTransition
        phase = .presented(id)
        attachLifecycleMonitors()
        panel.map { transitionAnimator.stage($0, for: transition) }

        var presentationProfile = activeProfile
        presentationProfile.takesKeyOnPresentation = profile.takesKeyOnPresentation || explicitKeyboardRequest
        presenter.present(panel, presentationProfile)
        switch phase {
        case .presented(id):
            hostingView.map { host in
                let observer = host.rootView.windowObserver
                observer.synchronize()
                sleepGate.attach(to: observer)
                sleepGate.startMonitoring()
            }
            startActivityObservation()
            onPresentationChanged?(true)
        default: break
        }
        switch phase {
        case .presented(id):
            transitionAnimator.animate(window: panel, phase: .opening, configuration: transition, activity: sleepGate.activity, anchorAtTop: anchorsTransitionAtTop) { [weak self] in
                switch self?.phase {
                case .presented(id): self?.onPresented?()
                default: break
                }
            }
        default: break
        }
    }

    public func dismiss(reason: PanelDismissReason = .programmatic, animated: Bool = true) {
        switch phase {
        case .presented(let id): leave(id: id, reason: reason, animated: animated)
        case .leaving(let id, let pending) where reason == .closed || !animated:
            transitionAnimator.cancel()
            finishLeaving(id: id, reason: reason == .closed ? .closed : pending)
        case .hidden where reason == .closed: releaseWindow()
        default: break
        }
    }

    private func leave(id: UUID, reason: PanelDismissReason, animated: Bool) {
        let pinChanged = isPinned ? onPinChanged : nil
        phase = .leaving(id, reason)
        contentBox.isPinned = false
        panelWindow?.ignoresMouseEvents = true
        stopInputMonitors()
        stopNotchMonitoring()
        let previous = panelWindow.flatMap { relinquishedActivation(of: $0, reason: reason) }
        onPresentationChanged?(false)
        pinChanged?(false)
        switch phase {
        case .leaving(id, reason): panelWindow.map { restoreFocus(from: $0, reason: reason, returning: previous) }
        default: previousActiveApplication = previousActiveApplication ?? previous
        }
        switch phase {
        case .leaving(id, reason):
            let transition = animated ? resolvedTransition : .instant
            transitionAnimator.animate(window: panelWindow, phase: .closing, configuration: transition, activity: sleepGate.activity, anchorAtTop: anchorsTransitionAtTop) { [weak self] in
                self?.finishLeaving(id: id, reason: reason)
            }
        default: break
        }
    }

    private func restoreFocus(from window: SurfacePanelWindow, reason: PanelDismissReason, returning application: NSRunningApplication?) {
        let focus = pendingFocusRestore.take()
        var previous = application
        switch focus?.window {
        case let owner?
        where (reason == .programmatic || reason == .escapeKey) && window.isKeyWindow && owner.isVisible && owner.canBecomeKey && owner.isOnActiveSpace && !owner.ignoresMouseEvents
            && owner.attachedSheet == nil:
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
        previous.map(presenter.yieldActivation)
    }

    private func finishLeaving(id: UUID, reason: PanelDismissReason) {
        switch phase {
        case .leaving(id, _):
            phase = .hidden
            activityTask.take()?.cancel()
            tearDownMonitorsAndObservers()
            sleepGate.setOccluded(true)
            sleepGate.stopMonitoring()
            panelWindow?.attachedSheet.map { panelWindow?.endSheet($0, returnCode: .abort) }
            presenter.dismiss(panelWindow)
            switch reason {
            case .closed: releaseWindow()
            case .programmatic, .resignedKey, .outsideClick, .escapeKey: break
            }
            onDismiss?(reason)
        default: break
        }
    }

    private func releaseWindow() {
        detachNotch()
        source = nil
        fittedSize = nil
        panelWindow?.onLayout = nil
        panelWindow = nil
        offscreenFrame = nil
        glassView = nil
        appliedChrome = nil
        hostingView = nil
        dragOverlayView = nil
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

    // --- [WINDOW]

    private func ensureWindow(availableSize: CGSize? = nil) -> SurfacePanelWindow? {
        presenter.offscreen != nil
            ? nil
            : panelWindow
                ?? {
                    let panel = makePanel?() ?? SurfacePanelWindow(contentRect: .zero, styleMask: profile.styleMask, backing: .buffered, defer: false)
                    panel.isReleasedWhenClosed = false
                    panel.isOpaque = false
                    panel.backgroundColor = .clear
                    panel.animationBehavior = .none
                    panel.constrainsToVisibleFrame = false
                    configure(panel)

                    let windowObserver = WindowObserver.observing(panel)
                    let rootView = SurfacePanelRootView(
                        box: contentBox, overlays: overlays, sleepGate: sleepGate, windowObserver: windowObserver,
                        pin: Binding { [weak self] in
                            self?.isPinned == true
                        } set: { [weak self] pinned in
                            self?.isPinned = pinned
                        }, availableSize: availableSize, onChromeChange: { [weak self] chrome in self?.applyChrome(chrome) }, onDirectionChange: { [weak self] in self?.refit() })
                    let host = RegionHostingView(rootView: rootView)
                    host.acceptsFirstMouseClick = profile.usesFirstMouse
                    host.hitRegion = { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
                    host.sizingOptions = [.intrinsicContentSize]
                    host.autoresizingMask = [.width, .height]
                    panelWindow = panel
                    hostingView = host
                    mount(host, in: panel, chrome: contentBox.nativeChrome(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency))
                    windowObserver.synchronize()
                    panel.onLayout = { [weak self] in self?.fitContent() }
                    return panel
                }()
    }

    private func configure(_ panel: SurfacePanelWindow) {
        let profile = activeProfile
        switch panel.styleMask {
        case profile.styleMask: break
        default: panel.styleMask = profile.styleMask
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

    private func reconfigure() {
        panelWindow.map { window in
            tearDownMonitorsAndObservers()
            configure(window)
            switch (window.isKeyWindow, profile.allowsKeyWindow) {
            case (true, false):
                notchKeyboardPin.take()?.invalidate()
                window.resignKey()
            default: break
            }
            switch phase {
            case .presented:
                refit()
                attachLifecycleMonitors()
            case .hidden, .leaving: break
            }
        }
    }

    private func applyChrome(_ chrome: PanelChromeConfiguration?) {
        switch (panelWindow, hostingView) {
        case (let window?, let host?) where chrome != appliedChrome:
            switch (glassView, chrome) {
            case (let glass?, let chrome?):
                appliedChrome = chrome
                glass.apply(chrome)
                contentBox.effectiveCornerRadii = glass.logicalCornerRadii()
            default:
                let responder = FocusRestoreStack.unwrapResponder(window.firstResponder)
                mount(host, in: window, chrome: chrome)
                switch responder {
                case let view? where FocusRestoreStack.unwrapResponder(window.firstResponder) !== view && FocusRestoreStack.canRestore(view, in: window, requireKeyWindow: false):
                    window.makeFirstResponder(view)
                default: break
                }
            }
            host.rootView.windowObserver.synchronize()
            window.invalidateShadow()
        default: break
        }
    }

    private func mount(_ host: NSView, in window: SurfacePanelWindow, chrome: PanelChromeConfiguration?) {
        glassView?.detachContent()
        let glass = chrome.map { chrome in SurfaceGlassView(chrome: chrome, hosting: host) }
        glass?.hitRegion = { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
        glass?.onEffectiveCornerRadiiChange = { [weak self] radii in self?.contentBox.effectiveCornerRadii = radii }
        glass?.acceptsFirstMouseClick = profile.usesFirstMouse
        glassView = glass
        appliedChrome = chrome
        let root = glass ?? SurfaceContentView(hosting: host)
        window.contentView = root
        contentBox.effectiveCornerRadii = glass?.logicalCornerRadii()
        dragOverlayView.map { overlay in
            overlay.removeFromSuperview()
            overlay.frame = root.bounds
            root.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
    }

    // --- [DISMISSAL]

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

    private func attachLifecycleMonitors() {
        tearDownMonitorsAndObservers()
        panelWindow.map { window in
            observation = WindowObservation(for: window) { [weak self] event, _ in self?.receive(event) }
            childFocusObservation = NotificationCenter.default.addObserver(for: NSWindow.DidResignKeyMessage.self) { [weak self] message in
                switch self {
                case let panel? where message.window !== panel.panelWindow && panel.containsWindow(message.window): panel.scheduleFocusCheck()
                default: break
                }
            }
            let needsGlobalNotchHover = !profile.ignoresMouseEvents && profile.notchPresentation == .onHover && contentBox.notchBehavior != nil
            let needsWindowRegionTracking = !profile.ignoresMouseEvents && (hitRegion != nil || contentBox.notchOutline != nil)
            let pointer: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp, .otherMouseUp]
            let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            let pointerMonitors: [EventMonitor] =
                needsGlobalNotchHover
                ? monitors(matching: pointer) { panel, _ in panel?.refreshPointer() }
                : (needsWindowRegionTracking
                    ? [
                        .local(matching: pointer) { [weak self] event in
                            self?.refreshPointer()
                            return event
                        }
                    ] : [])
            inputMonitors =
                pointerMonitors
                + (activeProfile.dismissal.dismissOnOutsideClick ? monitors(matching: clicks) { panel, event in panel?.dismissForOutsideClick(event) } : [])
            refreshPointer()
        }
    }

    private func startActivityObservation() {
        activityTask.take()?.cancel()
        let stream = sleepGate.activities()
        activityTask = Task { @MainActor [weak self] in
            await stream.forEach { activity in
                switch self {
                case let panel?:
                    panel.transitionAnimator.updateActivity(activity)
                    switch activity {
                    case .paused: panel.layoutNotch(animate: false)
                    case .active, .throttled: panel.notchAnimation?.updateActivity(activity)
                    }
                case nil: break
                }
            }
        }
    }

    private func monitors(matching mask: NSEvent.EventTypeMask, _ handle: @escaping @MainActor (SurfacePanel?, NSEvent) -> Void) -> [EventMonitor] {
        [
            .global(matching: mask) { [weak self] event in handle(self, event) },
            .local(matching: mask) { [weak self] event in
                handle(self, event)
                return event
            }
        ]
    }

    private func receive(_ event: WindowEvent) {
        switch event {
        case .becameKey where isPresented:
            focusCheck.take()?.cancel()
            switch profile.notchPresentation {
            case .onHover: notchKeyboardPin = notchKeyboardPin ?? contentBox.notchBehavior?.acquirePin()
            case .expanded: break
            }
        case .resignedKey where isPresented: scheduleFocusCheck()
        case .willMove where isPresented && profile.allowsPinning: isPinned = true
        case .didEndSheet where isPresented: layoutNotch(animate: false)
        case .screenParametersChanged where isPresented && contentBox.notchBehavior == nil: refit()
        case .changedBackingProperties where contentBox.notchBehavior == nil: refreshPointer()
        case .activeSpaceChanged where isPresented, .changedScreen where isPresented:
            panelWindow.map { spaceBinder($0) }
            refreshPointer()
        case .willClose: dismiss(reason: .closed, animated: false)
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
                    switch owner.activeProfile.dismissal {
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
        observation = nil
        stopInputMonitors()
    }

    private func stopInputMonitors() {
        focusCheck.take()?.cancel()
        inputMonitors = []
        childFocusObservation = nil
    }

    // --- [REGION]

    public func contains(_ localPoint: CGPoint) -> Bool {
        frame.map { frame in
            let bounds = CGRect(origin: .zero, size: frame.size)
            return isPresented && !ignoresPointerInput && bounds.contains(localPoint) && allowsPointer(at: localPoint, in: bounds)
        } ?? false
    }

    private func allowsPointer(at point: CGPoint, in bounds: CGRect) -> Bool {
        let inOutline = contentBox.notchOutline.map { $0.path(in: bounds).contains(point) } ?? true
        return inOutline && (hitRegion?(point, bounds) ?? true)
    }

    private func refreshPointer() {
        switch (panelWindow, hostingView) {
        case (let window?, let host?):
            let point = NSEvent.mouseLocation
            switch (isPresented, profile.ignoresMouseEvents, profile.notchPresentation) {
            case (true, false, .onHover): contentBox.notchBehavior?.evaluatePointerLocation(point, retainingWithin: notchAnimation == nil ? nil : notchRegion)
            default: break
            }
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

    private func layoutNotch(animate: Bool) {
        switch (contentBox.notchBehavior, panelWindow, source) {
        case (let behavior?, let window, .placement(.notch(_, let bleed), _, _)) where window?.attachedSheet == nil:
            let geometry = behavior.state.geometry
            let interactive = profile.notchPresentation == .onHover
            let expanded = !interactive || behavior.isExpanded
            let destination = expanded ? geometry.expandedFrame(bleed: bleed) : geometry.collapsedFrame()
            let previous = notchRegion
            let configuration = resolvedTransition
            let duration = expanded ? configuration.openDuration : configuration.closeDuration
            let scale = geometry.backingScaleFactor
            let apply: @MainActor (CGRect, CGRect) -> Void = { [weak self, weak window] region, envelope in
                switch self {
                case let owner?:
                    owner.notchRegion = region
                    owner.contentBox.notchKeepsContentVisible = expanded
                    owner.contentBox.notchOffset = geometry.notchCenterX - envelope.midX
                    owner.measure(within: geometry.screenFrame.size)
                    let notch = owner.contentBox.panelTheme.surface.notch
                    var outline = NotchIslandShape(
                        topCornerRadius: geometry.hasHardwareNotch ? notch.concaveTopCornerRadius : notch.convexTopCornerRadius, bottomCornerRadius: notch.bottomCornerRadius)
                    outline.viewport = CGRect(x: region.minX - envelope.minX, y: envelope.maxY - region.maxY, width: region.width, height: region.height)
                    owner.contentBox.notchOutline = interactive ? outline : nil
                    owner.applyFrame(envelope, to: window)
                default: break
                }
            }
            notchAnimation.take()?.stop()
            let animatedScreen = animate && motionPolicy == .system && !sleepGate.activity.isPaused && duration > 0 ? window?.screen : nil
            switch (previous, animatedScreen) {
            case (let previous?, let screen?) where previous != destination:
                let encode: (CGRect) -> AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>> = { rect in
                    AnimatablePair(AnimatablePair(Double(rect.minX), Double(rect.minY)), AnimatablePair(Double(rect.width), Double(rect.height)))
                }
                let decode: (AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>>) -> CGRect = { pair in
                    CGRect(x: pair.first.first, y: pair.first.second, width: max(1, pair.second.first), height: max(1, pair.second.second))
                }
                let reserved = previous.union(destination).pixelAligned(scale: scale)
                let start = CACurrentMediaTime()
                let target = encode(destination)
                let initialVelocity = notchDynamics?.velocity ?? .zero
                let parameters = SecondOrderDynamicsParameters(frequency: max(1.0, 0.9 / duration), damping: 0.96, response: 0) ?? .snappy
                let dynamics = SecondOrderDynamics(parameters: parameters)
                notchDynamics = SecondOrderDynamics.State(position: encode(previous), velocity: initialVelocity, at: start, target: target)
                let pacer = FramePacer { [weak self] tick in
                    switch self {
                    case let owner?:
                        let current = owner.notchDynamics ?? SecondOrderDynamics.State(position: encode(previous), velocity: .zero, at: start, target: target)
                        let next = dynamics.sample(target: target, at: tick.targetTimestamp, from: current)
                        owner.notchDynamics = next
                        let finished = next.isAtRest || (tick.targetTimestamp - start) >= max(duration * 3.0, 0.05)
                        switch finished ? Optional(destination) : nil {
                        case let settled?:
                            owner.notchAnimation.take()?.stop()
                            owner.notchDynamics = nil
                            apply(settled, settled)
                        case nil: apply(decode(next.position).pixelAligned(scale: scale), reserved)
                        }
                    case nil: break
                    }
                }
                pacer.updateActivity(sleepGate.activity)
                notchAnimation = pacer
                apply(previous, reserved)
                switch notchAnimation {
                case let active? where active === pacer: pacer.attach(to: screen)
                default: break
                }
            default:
                notchDynamics = nil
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
        notchDynamics = nil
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
            notchDynamics = nil
        case nil: break
        }
    }

    private var motionPolicy: MotionPolicy {
        let system: MotionPolicy = presenter.offscreen != nil ? .disabled : NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .reduced : .system
        return max(system, profile.motionPolicy, inheritedScope?.requestedPanelMotion ?? .system)
    }

    private var anchorsTransitionAtTop: Bool {
        switch source {
        case .control, nil: true
        case .placement: contentBox.notchBehavior != nil
        }
    }

    private var resolvedTransition: SurfaceTransitionConfiguration { .resolved(for: motionPolicy, scale: contentBox.panelTheme.motion, configuration: transitionConfiguration) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor package enum SurfaceChrome {
    public static func makeGlassHost(chrome: PanelChromeConfiguration, contentView: NSView, tintColor: NSColor? = nil) -> NSView {
        chrome.glassStyle.map { _ in SurfaceGlassView(chrome: chrome, hosting: contentView, tintColor: tintColor) } ?? contentView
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

extension EnvironmentValues {
    @Entry public var panelAvailableSize: CGSize?
    @Entry public var panelPin: Binding<Bool>?
}
