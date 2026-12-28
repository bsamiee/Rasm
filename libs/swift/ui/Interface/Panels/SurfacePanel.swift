public import AppKit
private import Concurrency
public import Desktop
internal import MemberwiseInit
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) @MainActor public struct PanelHost {
    public static let live = Self(
        activateApplication: {
            let previous = NSWorkspace.shared.frontmostApplication
            NSApp.activate()
            return previous
        },
        returnActivation: { application in
            NSApp.yieldActivation(to: application)
            _ = application.activate(from: .current)
        },
        present: { panel, profile in
            switch profile.keyFocus {
            case .whenShown: panel?.makeKeyAndOrderFront(nil)
            case .whenNeeded, .never: panel?.orderFrontRegardless()
            }
        }, dismiss: { panel in panel?.orderOut(nil) })

    public static let headless = Self(offscreen: .detached)

    public var offscreen: WindowState? = nil
    public var makeWindow: @MainActor (PanelProfile) -> SurfacePanelWindow = { SurfacePanelWindow(contentRect: .zero, styleMask: $0.styleMask, backing: .buffered, defer: false) }
    public var bindSpace: @MainActor (SurfacePanelWindow) -> Void = { _ in }
    public var activateApplication: @MainActor () -> NSRunningApplication? = { nil }
    public var returnActivation: @MainActor (NSRunningApplication) -> Void = { _ in }
    public var present: @MainActor (SurfacePanelWindow?, PanelProfile) -> Void = { _, _ in }
    public var dismiss: @MainActor (SurfacePanelWindow?) -> Void = { _ in }
    public var answer: (@MainActor (NSAlert) async -> NSApplication.ModalResponse)? = nil
}

@MainActor public struct DismissPanelAction {
    fileprivate let perform: @MainActor ((@MainActor () -> Void)?) -> Void

    public func callAsFunction(then next: (@MainActor () -> Void)? = nil) { perform(next) }
}

@MainActor @Observable private final class SurfacePanelContentBox<Content: View> {
    let standing: Content?
    var shown: Content?
    var windowScope: WindowScope?
    var notchBehavior: NotchBehavior?
    let transition: SurfaceTransitionConfiguration?
    var effectiveCornerRadii: RectangleCornerRadii?
    var isPinned = false
    var isWhole = false

    var theme: Theme
    var profile: PanelProfile

    init(content: Content?, theme: Theme, profile: PanelProfile, transition: SurfaceTransitionConfiguration?) {
        standing = content
        self.transition = transition
        self.theme = theme
        self.profile = profile
    }

    var panelTheme: Theme { windowScope?.environment.theme ?? theme }

    func chrome(reduceTransparency: Bool) -> (resolved: PanelChromeConfiguration, native: PanelChromeConfiguration?) {
        let theme = panelTheme
        let chrome = profile.chrome.resolved(in: theme)
        return (chrome, notchBehavior == nil && chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil)
    }
}

private struct SurfacePanelRootView<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    let box: SurfacePanelContentBox<Content>
    let overlays: OverlayController
    let sleepGate: SurfaceSleepGate
    let windowObserver: WindowObserver
    let presentation: Binding<Bool>
    let dismissal: DismissPanelAction
    let pin: Binding<Bool>
    var availableSize: CGSize?

    let onChromeChange: @MainActor (PanelChromeConfiguration?) -> Void
    let onDirectionChange: @MainActor () -> Void
    let onEditingRegionChange: @MainActor (CGRect?) -> Void

    var body: some View {
        let scope = box.windowScope
        let direction = scope?.environment.layoutDirection ?? layoutDirection
        let theme = box.panelTheme
        let (chrome, native) = box.chrome(reduceTransparency: reduceTransparency)
        let allowsGlass = theme.surface.usesGlass(reduceTransparency: reduceTransparency)
        let drawsSurface = native == nil && chrome.glassStyle != nil
        let layer = theme.surface[keyPath: chrome.layer]
        let customGlass = allowsGlass ? layer.glass : nil
        let resolvedRadii = box.effectiveCornerRadii ?? chrome.resolvedCornerRadii(in: theme, direction: direction)
        let containerShape = UnevenRoundedRectangle(cornerRadii: resolvedRadii, style: .continuous)
        let isGlass = allowsGlass && (native != nil || drawsSurface || box.notchBehavior?.stage == .open)
        let surfaceOutline = chrome.outline(in: direction)
        let heldHeight: CGFloat? = box.profile.sizing == .tallest ? .infinity : nil
        let clip = drawsSurface && customGlass == nil ? AnyShape(surfaceOutline) : AnyShape(Rectangle())
        let isPinnable = box.profile.allowsPinning
        let takesKey = box.profile.keyFocus == .whenShown
        let rooted = WindowRoot(overlays: overlays) {
            panelContent.environment(\.isOnGlass, isGlass).fixedSize(horizontal: box.isWhole, vertical: box.isWhole).frame(
                maxWidth: box.isWhole ? .infinity : nil, maxHeight: box.isWhole ? .infinity : nil, alignment: .top)
        }.frame(maxHeight: heldHeight, alignment: .top).background {
            switch (drawsSurface, customGlass) {
            case (true, let treatment?):
                let glass = treatment.interactive(chrome.isInteractive == true)
                Color.clear.glassEffect(chrome.tint.map { glass.tint($0) } ?? glass, in: surfaceOutline)
            case (true, nil): surfaceOutline.fill(theme.colors[layer.opaqueFill]).overlay { chrome.tint.map { surfaceOutline.fill($0) } }
            case (false, _): EmptyView()
            }
        }
        return rooted.modifier(EditingRegionReader(report: onEditingRegionChange)).clipShape(clip).contentShape(containerShape).gesture(WindowDragGesture(), isEnabled: isPinnable)
            .allowsWindowActivationEvents(isPinnable ? true : nil).containerShape(containerShape).environment(\.containerCornerRadii, resolvedRadii).motionPolicy(box.profile.motionPolicy).environment(
                \.theme, theme
            ).transformEnvironment(\.appearsActive) { isActive in isActive = isActive || !takesKey }.onChange(of: native, initial: true) { _, next in onChromeChange(next) }.environment(
                \.renderActivity, sleepGate.activity
            ).environment(\.windowObserver, windowObserver).modifier(WindowActivity(observer: windowObserver)).environment(\.panelAvailableSize, availableSize).environment(
                \.panelPin, isPinnable ? pin : nil
            ).environment(\.panelPresentation, presentation).environment(\.dismissPanel, dismissal).onChange(of: direction) { _, _ in onDirectionChange() }.inheritedWindowScope(scope)
    }

    @ContentBuilder private var panelContent: some View {
        switch box.notchBehavior {
        case let behavior?: NotchIsland(behavior: behavior, overlays: overlays, transition: box.transition, content: box.shown ?? box.standing).environment(behavior)
        case nil: box.shown ?? box.standing
        }
    }
}

private struct EditingRegionReader: ViewModifier {
    let report: @MainActor (CGRect?) -> Void

    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(EditingRegionKey.self) { region in GeometryReader { proxy in Color.clear.onChange(of: region.map { proxy[$0] }, initial: true) { _, frame in report(frame) } }
        }
    }
}

@MainActor private final class Showing: Equatable {
    struct Anchor {
        weak var view: NSView?
        weak var host: NSWindow?
        let window: WindowObservation
        let scroll: NotificationCenter.ObservationToken?
    }

    struct FocusTarget {
        weak var window: NSWindow?
        weak var responder: NSView?
    }

    var anchor: Anchor?
    var focusLoss: NotificationCenter.ObservationToken?
    var inputs: [EventMonitor] = []
    var focusCheck: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var activity: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var returnsFocus: FocusTarget?
    var returnsTo: NSRunningApplication?
    var notchPin: NotchSurfacePin?
    var notchLane: Overlay.Hold?
    var isHiding = false
    var reopenWithKeyboard: Bool?
    var afterward: ArraySlice<@MainActor () -> Void> = []

    init(after previous: Showing?) { (returnsFocus, returnsTo) = (previous?.returnsFocus, previous?.returnsTo) }

    isolated deinit {
        focusCheck?.cancel()
        activity?.cancel()
    }

    nonisolated static func == (lhs: Showing, rhs: Showing) -> Bool { lhs === rhs }

    func stopInput() { (focusCheck, focusLoss, inputs) = (nil, nil, []) }

    func detach() {
        anchor = nil
        stopInput()
    }

    func holdNotchLane(_ isHeld: Bool, in overlays: OverlayController) {
        switch (isHeld, notchLane == nil) {
        case (true, true): notchLane = overlays.reserve(.notch, priority: .max)
        case (false, false): notchLane = nil
        case (true, false), (false, true): break
        }
    }

    func finish() { sequence(state: self) { $0.afterward.popFirst() }.forEach { $0() } }
}

@MainActor @Observable public final class SurfacePanel<Content: View> {
    private enum Phase: Equatable {
        case hidden
        case presented(Showing)
        case leaving(Showing, DismissReason)

        var showing: Showing? {
            switch self {
            case .hidden: nil
            case .presented(let showing), .leaving(let showing, _): showing
            }
        }
    }

    private enum Source {
        case placement(PanelPlacement, size: CGSize?, screen: NSScreen?, cascade: CGFloat = 0)
        case view(@MainActor () -> NSView?, @MainActor (CGRect) -> PanelPlacement, size: CGSize?)
        case control(@MainActor () -> NSControl?, anchor: PanelPlacement.StatusAnchor?)

        var explicitSize: CGSize? {
            switch self {
            case .placement(_, let size, _, _), .view(_, _, let size): size.flatMap { $0.isPositiveFinite ? $0 : nil }
            case .control: nil
            }
        }

        var fitsContent: Bool {
            switch self {
            case .placement(.notch, _, _, _): false
            case .placement, .view, .control: explicitSize == nil
            }
        }

        var screen: NSScreen? {
            switch self {
            case .placement(_, _, let screen, _): screen
            case .view, .control: nil
            }
        }

        @MainActor var anchor: NSView? {
            switch self {
            case .view(let view, _, _): view()
            case .placement, .control: nil
            }
        }
    }

    public let overlays: OverlayController
    private var phase: Phase = .hidden
    public private(set) var panelWindow: SurfacePanelWindow?
    @ObservationIgnored private var windowObservation: WindowObservation?
    private var offscreenFrame: CGRect?
    @ObservationIgnored private var resizeTarget: CGRect?
    private var glassView: SurfaceGlassView?
    let sleepGate: SurfaceSleepGate
    public private(set) var notchBehavior: NotchBehavior?

    public var onDismiss: (@MainActor (DismissReason) -> Void)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?
    public var onInteractiveDismissRequest: (@MainActor (DismissReason) -> Void)?
    public var onPinChanged: (@MainActor (Bool) -> Void)?
    public var onMonitoringFailure: (@MainActor (DesktopError) -> Void)? {
        get { sleepGate.onFailure }
        set { sleepGate.onFailure = newValue }
    }
    package var onPresented: (@MainActor () -> Void)?
    package var onPresentationChanged: (@MainActor (Bool) -> Void)?
    package var didChangePin: (@MainActor (Bool) -> Void)?
    package var ignoresOutsideClick: (@MainActor (NSEvent) -> Bool)?

    private let contentBox: SurfacePanelContentBox<Content>
    private let host: PanelHost
    private let transitionAnimator = SurfaceTransitionAnimator()
    private var hostingView: RegionHostingView<SurfacePanelRootView<Content>>?
    private var dragOverlayView: DragInterceptingView?
    private var source: Source?
    private var fittedSize = FittedSize()
    private let epoch = ContinuousClock.now
    private var focusInput: FocusModalityTracker?
    weak var focusOwner: NSWindow?
    private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public init(
        profile: PanelProfile = .popover, theme: Theme = .system, transitionConfiguration: SurfaceTransitionConfiguration? = nil, notchBehavior: NotchBehavior? = nil,
        overlays: OverlayController? = nil, host: PanelHost = .live, @ContentBuilder content: () -> Content? = { Content?.none }
    ) {
        sleepGate = SurfaceSleepGate(initialState: SurfaceSleepState(staysAboveLockScreen: profile.staysAboveLockScreen, isWindowOccluded: true, requestedThrottleHz: profile.renderThrottleHz))
        self.notchBehavior = notchBehavior
        self.overlays = overlays ?? OverlayController(host: host)
        self.host = host
        self.contentBox = SurfacePanelContentBox(content: content(), theme: theme, profile: profile, transition: transitionConfiguration)
        self.overlays.onCardsMoved = { [weak self] in self?.admitPointer() }
    }

    isolated deinit {
        transitionAnimator.cancel()
        stopNotchMonitoring()
        switch phase {
        case .presented, .leaving:
            let previous = panelWindow.flatMap { relinquishedActivation(of: $0, reason: .programmatic) }
            panelWindow?.attachedSheet.map { panelWindow?.endSheet($0, returnCode: .abort) }
            host.dismiss(panelWindow)
            previous.map(host.returnActivation)
        case .hidden: break
        }
        sleepGate.performTeardown()
    }

    public var profile: PanelProfile { contentBox.profile }
    public var theme: Theme {
        get { contentBox.theme }
        set { contentBox.theme = newValue }
    }
    public var isPresented: Bool {
        get {
            switch phase {
            case .presented: true
            case .hidden, .leaving: false
            }
        }
        set {
            switch (newValue, isPresented) {
            case (true, false): show()
            case (false, true): dismiss()
            case (true, true), (false, false): break
            }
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
                didChangePin?(newValue)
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
    public var frame: CGRect? { resizeTarget ?? panelWindow?.frame ?? offscreenFrame }

    package var inheritedScope: WindowScope? {
        get { contentBox.windowScope }
        set { contentBox.windowScope = newValue }
    }

    private var motionPolicy: Motion.Policy {
        let system: Motion.Policy = host.offscreen != nil ? .disabled : NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .reduced : .system
        return max(system, profile.motionPolicy, inheritedScope?.motionPolicy ?? .system)
    }

    private var direction: LayoutDirection {
        inheritedScope?.environment.layoutDirection ?? (host.offscreen == nil && NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
    }

    private var anchorsTransitionAtTop: Bool {
        switch source {
        case .control, nil: true
        case .placement, .view: contentBox.notchBehavior != nil
        }
    }

    private var resolvedTransition: SurfaceTransitionConfiguration { .resolved(for: motionPolicy, scale: contentBox.panelTheme.motion, configuration: contentBox.transition) }

    // --- [CONTENT]

    public func installDragOverlay(
        for types: [NSPasteboard.PasteboardType], accepts: @escaping @MainActor (any NSDraggingInfo) -> NSDragOperation, updates: (@MainActor (any NSDraggingInfo) -> NSDragOperation)? = nil,
        onEnd: (@MainActor (_ sequence: Int, _ accepted: Bool) -> Void)? = nil, performs: @escaping @MainActor (any NSDraggingInfo) -> Bool
    ) {
        ensureWindow()?.contentView.map { root in
            let overlay =
                dragOverlayView
                ?? {
                    let created = DragInterceptingView(frame: root.bounds)
                    created.autoresizingMask = [.width, .height]
                    created.holdOpen = { [weak self] in
                        switch self {
                        case let owner? where owner.profile.notchPresentation != .expanded: owner.contentBox.notchBehavior?.acquirePin()
                        default: nil
                        }
                    }
                    created.refreshPointer = { [weak self] in self?.followPointer() }
                    root.addSubview(created, positioned: .above, relativeTo: nil)
                    dragOverlayView = created
                    return created
                }()
            overlay.unregisterDraggedTypes()
            overlay.registerForDraggedTypes(types)
            (overlay.acceptsDrop, overlay.updatesDrop, overlay.performsDrop, overlay.onDragEnded) = (accepts, updates, performs, onEnd)
        }
    }

    // --- [PLACEMENT]

    public func prepare(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) { _ = place(at: placement, size: size, referenceScreen: referenceScreen) }

    package func prepare(below control: @escaping @MainActor () -> NSControl?) {
        source = .control(control, anchor: nil)
        refit()
    }

    @discardableResult public func show(
        at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, cascade: CGFloat = 0, @ContentBuilder content: () -> Content? = { Content?.none }
    ) -> Bool {
        finishPendingDismissal()
        let next = content()
        let box = next == nil ? nil : contentBox
        let previous = (source: source, content: box?.shown)
        box?.shown = next
        switch place(at: placement, size: size, referenceScreen: referenceScreen, cascade: cascade) {
        case let frame? where frame.isFiniteNonEmpty:
            present(panelWindow)
            return true
        default:
            source = previous.source
            box?.shown = previous.content
            return false
        }
    }

    package func show(pressedAt point: CGPoint? = nil, input: FocusInputEvent? = nil) {
        let prepared = source
        finishPendingDismissal()
        switch source {
        case .control(let control, _) where !isPresented: source = .control(control, anchor: nil)
        case nil: source = prepared
        default: break
        }
        switch (refit(pressedAt: point), panelWindow) {
        case (let frame?, let panel) where frame.isFiniteNonEmpty && !isPresented:
            focusInput = panel.map { .for($0) }
            switch input {
            case let input?: focusInput?.record(input)
            case nil: break
            }
            let keyboard = input == .keyDown || input == .accessibilityFocus
            present(panel, explicitKeyboardRequest: keyboard)
            switch (panel, panel?.firstResponder) {
            case (let window?, let responder?) where window === panelWindow && isPresented && !keyboard && window.isKeyWindow && responder !== window && !(responder is any NSTextInputClient):
                window.makeFirstResponder(nil)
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

    private func place(at placement: PanelPlacement, size: CGSize?, referenceScreen: NSScreen?, cascade: CGFloat = 0) -> CGRect? {
        let request: Source? =
            switch placement {
            case .frame(let frame) where frame.isFiniteNonEmpty: .placement(placement, size: frame.size, screen: referenceScreen, cascade: cascade)
            case .frame: nil
            case .cursor(nil, let offset): host.offscreen == nil ? .placement(.cursor(at: NSEvent.mouseLocation, offset: offset), size: size, screen: referenceScreen) : nil
            case .beside(let view, let edge, let alignment, let margin, let flips):
                .view({ [weak view] in view }, { .anchored(rect: $0, edge: edge, alignment: alignment, margin: margin, flipIfOverflow: flips) }, size: size)
            case .notch: .placement(placement, size: size, screen: referenceScreen ?? (isPresented ? source?.screen : nil))
            default: .placement(placement, size: size, screen: referenceScreen, cascade: cascade)
            }
        return request.flatMap { request in
            source = request
            return refit()
        }
    }

    @discardableResult package func refit(pressedAt point: CGPoint? = nil) -> CGRect? {
        let wasNotch = contentBox.notchBehavior != nil
        switch source {
        case .placement(.notch(let choice, let bleed), let size, let screen, _):
            let behavior = notchBehavior ?? NotchBehavior()
            behavior.place(
                on: choice, reference: screen, size: size, bleed: bleed, presentation: profile.notchPresentation, ignoresPointer: profile.ignoresMouseEvents, theme: contentBox.panelTheme,
                direction: direction, offscreen: host.offscreen)
            switch behavior.envelope {
            case let envelope where envelope.isFiniteNonEmpty:
                (notchBehavior, contentBox.notchBehavior) = (behavior, behavior)
                _ = ensureWindow()
                behavior.onChange = { [weak self] in self?.frameNotch() }
                frameNotch()
            default: return nil
            }
        case .some:
            switch fitting(pressedAt: point).map(fittedFrame) {
            case let frame? where frame.isFiniteNonEmpty: applyFrame(frame, to: panelWindow)
            default: return nil
            }
        case nil: return nil
        }
        switch contentBox.notchBehavior {
        case let behavior where isPresented && panelWindow != nil && wasNotch != (behavior != nil):
            behavior?.startMonitoring(pointer: .owner)
            phase.showing.map(attachLifecycleMonitors)
        default: break
        }
        followAnchor()
        return frame
    }

    private func followAnchor() {
        let showing = isPresented ? phase.showing : nil
        let view = showing == nil ? nil : source?.anchor
        switch (view, view.flatMap { unsafe $0.window }) {
        case (let view?, let window?) where view === showing?.anchor?.view && window === showing?.anchor?.host: break
        case (let view?, let window?):
            showing?.anchor = Showing.Anchor(
                view: view, host: window,
                window: WindowObservation(for: window) { [weak self] event, _ in
                    switch event {
                    case .moved, .resized, .changedScreen: self?.refit()
                    default: break
                    }
                }, scroll: view.enclosingScrollView.map { scroll in NotificationCenter.default.addObserver(of: scroll.contentView as NSView, for: .boundsDidChange) { [weak self] _ in self?.refit() } }
            )
        case (_, nil), (nil, _): showing?.anchor = nil
        }
    }

    private func fitting(pressedAt point: CGPoint?) -> PanelPlacementResolver.Fitting? {
        switch (source, frame) {
        case (_, let frame?) where isPinned && isPresented: return PanelPlacementResolver.detached(frame, availableSize: hostingView?.rootView.availableSize, offscreen: host.offscreen)
        case (.control(let control, var anchor), _):
            let fitting = PanelPlacementResolver.below(control(), retaining: &anchor, pressedAt: point)
            source = .control(control, anchor: anchor)
            return fitting
        case (.view(let view, let placement, _), _):
            return view().flatMap { view in
                (unsafe view.window).flatMap { window in
                    PanelPlacementResolver.fitting(
                        placement(window.convertToScreen(view.convert(view.bounds, to: nil))), referenceScreen: window.screen, direction: direction, constrained: profile.constrainToVisibleFrame,
                        offscreen: host.offscreen)
                }
            }
        case (.placement(let placement, _, let screen, let cascade), _):
            return PanelPlacementResolver.fitting(placement, referenceScreen: screen, direction: direction, constrained: profile.constrainToVisibleFrame, offscreen: host.offscreen, cascade: cascade)
        case (nil, _): return nil
        }
    }

    private func fitContent() {
        let next = followedSize(within: hostingView?.rootView.availableSize)
        switch phase {
        case _ where next.value == fittedSize.value: fittedSize = next
        case .presented: refit()
        case .hidden where next.value != nil: refit()
        case .hidden, .leaving: break
        }
    }

    private func fittedFrame(in fitting: PanelPlacementResolver.Fitting) -> CGRect {
        detachNotch()
        _ = ensureWindow(availableSize: fitting.availableSize)
        measure(within: fitting.availableSize)
        let heldHeight = profile.sizing == .tallest && isPresented ? frame?.height ?? 0 : 0
        let size = source?.explicitSize ?? fittedSize.value.map { CGSize(width: $0.width, height: max($0.height, heldHeight)) } ?? contentBox.panelTheme.panels.fallbackSize
        return fitting.frame(size)
    }

    private func measure(within size: CGSize?) {
        switch hostingView {
        case let host? where host.rootView.availableSize != size: host.rootView.availableSize = size
        default: break
        }
        fittedSize = followedSize(within: size)
        let ideal = hostingView?.intrinsicContentSize
        let isWhole = source?.fitsContent == true && profile.sizing != .tallest && ideal.map { ideal in ideal.width <= size?.width ?? .infinity && ideal.height <= size?.height ?? .infinity } == true
        switch contentBox.isWhole {
        case isWhole: break
        default: contentBox.isWhole = isWhole
        }
    }

    private func followedSize(within room: CGSize?) -> FittedSize {
        switch (source, hostingView?.intrinsicContentSize) {
        case (let source?, let measured?) where source.fitsContent && measured.isPositiveFinite:
            var size = fittedSize
            size.follow(measured, within: room ?? (panelWindow?.screen ?? .main)?.frame.size, at: epoch.duration(to: .now))
            return size
        case (.some, _), (nil, _): return FittedSize()
        }
    }

    private func applyFrame(_ frame: CGRect, to window: SurfacePanelWindow?) {
        switch window {
        case let window? where frame.isFiniteNonEmpty && (resizeTarget ?? window.frame) != frame:
            let resizes = isPresented && source?.fitsContent == true && (resizeTarget != nil || window.frame.size != frame.size)
            let motion = contentBox.panelTheme.motion
            switch resizes ? motion.animation(motion.panelResize, policy: motionPolicy, fallback: .cut) : nil {
            case let animation?:
                resizeTarget = frame
                NSAnimationContext.animate(animation) {
                    window.animator().setFrame(frame, display: false)
                } completion: { [weak self] in
                    switch self?.resizeTarget {
                    case frame: self?.resizeTarget = nil
                    default: break
                    }
                }
            case nil:
                resizeTarget = nil
                window.setFrame(frame, display: false)
            }
        case nil: offscreenFrame = frame.isFiniteNonEmpty ? frame : nil
        default: break
        }
        admitPointer()
    }

    // --- [PRESENTATION]

    private func finishPendingDismissal() {
        switch phase {
        case .leaving(let showing, let reason) where !showing.isHiding && (reason == .closed || !showing.afterward.isEmpty): dismiss(animated: false)
        default: break
        }
    }

    private func present(_ panel: SurfacePanelWindow?, explicitKeyboardRequest: Bool = false) {
        let previous: Showing?
        switch phase {
        case .presented: return
        case .hidden: previous = nil
        case .leaving(let showing, _) where showing.isHiding:
            showing.reopenWithKeyboard = explicitKeyboardRequest || showing.reopenWithKeyboard == true
            return
        case .leaving(let showing, _): previous = showing
        }
        let showing = Showing(after: previous)
        phase = .presented(showing)
        previous?.activity = nil
        previous?.detach()
        switch panel {
        case let window?:
            configure(window)
            (profile.keyFocus != .never && profile.installsEditMenu ? NSApplication.shared : nil)?.installEditMenu()
            whilePresented(showing) { host.bindSpace(window) }
            whilePresented(showing) { contentBox.notchBehavior?.startMonitoring(pointer: .owner) }
            whilePresented(showing) {
                switch focusOwner ?? NSApp?.keyWindow {
                case let owner? where profile.keyFocus != .never && showing.returnsFocus == nil && owner !== window && owner.isKeyWindow:
                    showing.returnsFocus = Showing.FocusTarget(window: owner, responder: FocusRestoreStack.unwrapResponder(owner.firstResponder))
                default: break
                }
            }
        case nil: break
        }

        whilePresented(showing) { showing.returnsTo = showing.returnsTo ?? (profile.activatesApplication ? host.activateApplication() : nil) }

        let transition = resolvedTransition
        whilePresented(showing) {
            attachLifecycleMonitors(of: showing)
            showing.holdNotchLane(foldingNotch?.stage == .open, in: overlays)
        }
        whilePresented(showing) {
            transitionAnimator.stage(panel, for: transition)
            var presentationProfile = activeProfile
            presentationProfile.keyFocus = profile.keyFocus == .whenNeeded && explicitKeyboardRequest ? .whenShown : profile.keyFocus
            host.present(panel, presentationProfile)
        }
        whilePresented(showing) {
            panel?.refreshShadow()
            startActivityObservation(of: showing)
        }
        whilePresented(showing) { onPresentationChanged?(true) }
        whilePresented(showing) {
            transitionAnimator.animate(window: panel, phase: .opening, configuration: transition, activity: sleepGate.activity, anchorAtTop: anchorsTransitionAtTop) { [weak self] in
                self?.whilePresented(showing) { self?.onPresented?() }
            }
        }
    }

    private func whilePresented(_ showing: Showing, perform: () -> Void) {
        switch phase {
        case .presented(showing): perform()
        default: break
        }
    }

    private func startActivityObservation(of showing: Showing) {
        showing.activity = hostingView.map { view in
            let observer = view.rootView.windowObserver
            observer.synchronize()
            sleepGate.attach(to: observer)
            sleepGate.startMonitoring()
            let stream = sleepGate.activities()
            return Task { @MainActor [weak self] in await stream.prefix(while: { _ in !Task.isCancelled }).forEach { activity in self?.transitionAnimator.updateActivity(activity) } }
        }
    }

    public func dismiss(reason: DismissReason = .programmatic, animated: Bool = true) {
        switch phase {
        case .presented(let showing): leave(showing, reason: reason, animated: animated)
        case .leaving(let showing, let pending) where !showing.isHiding && (reason == .closed || !animated):
            transitionAnimator.cancel()
            finishLeaving(showing, reason: reason == .closed ? .closed : pending)
        case _ where reason == .closed: releaseWindow()
        default: break
        }
    }

    public func dismiss(then next: @escaping @MainActor () -> Void) {
        switch phase {
        case .hidden: next()
        case .presented(let showing), .leaving(let showing, _):
            showing.afterward.append(next)
            dismiss()
        }
    }

    private func leave(_ showing: Showing, reason: DismissReason, animated: Bool) {
        let pinChanged = isPinned ? (didChangePin, onPinChanged) : (nil, nil)
        phase = .leaving(showing, reason)
        contentBox.isPinned = false
        panelWindow?.ignoresMouseEvents = true
        showing.stopInput()
        stopNotchMonitoring()
        onPresentationChanged?(false)
        pinChanged.0?(false)
        pinChanged.1?(false)
        switch (phase, panelWindow) {
        case (.leaving(showing, reason), let window?): restoreFocus(from: window, reason: reason, returning: relinquishedActivation(of: window, reason: reason))
        default: break
        }
        switch phase {
        case .leaving(showing, reason):
            let transition = animated ? resolvedTransition : .instant
            transitionAnimator.animate(window: panelWindow, phase: .closing, configuration: transition, activity: sleepGate.activity, anchorAtTop: anchorsTransitionAtTop) { [weak self] in
                self?.finishLeaving(showing, reason: reason)
            }
        default: break
        }
    }

    private func inheritActivation(_ application: NSRunningApplication?) {
        let showing = phase.showing
        showing?.returnsTo = showing?.returnsTo ?? application
    }

    private func relinquishedActivation(of window: SurfacePanelWindow, reason: DismissReason) -> NSRunningApplication? {
        let previous = phase.showing.flatMap { showing in showing.returnsTo.take() }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        switch reason {
        case .outsideClick, .resignedKey: return nil
        case .programmatic, .escape, .backdrop, .gesture, .closed:
            return previous.flatMap { application in
                let ownsActivation = NSWorkspace.shared.frontmostApplication?.processIdentifier == currentPID && (NSApp.keyWindow == nil || NSApp.keyWindow === window)
                return ownsActivation && window.isOnActiveSpace && application.processIdentifier != currentPID && !application.isTerminated ? application : nil
            }
        }
    }

    private func restoreFocus(from window: SurfacePanelWindow, reason: DismissReason, returning application: NSRunningApplication?) {
        let focus = phase.showing.flatMap { showing in showing.returnsFocus.take() }
        var previous = application
        switch focus?.window {
        case let owner?
        where (reason == .programmatic || reason == .escape) && window.isKeyWindow && owner.isVisible && owner.canBecomeKey && owner.isOnActiveSpace && !owner.ignoresMouseEvents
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
        previous.map(host.returnActivation)
    }

    private func yieldKeyboard(of window: NSWindow) {
        let next = NSApp.isActive ? NSApp.orderedWindows.first { $0 !== window && $0.isVisible && $0.canBecomeKey } : nil
        switch (window.isKeyWindow, next) {
        case (true, let next?): next.makeKey()
        case (true, nil): NSApp.deactivate()
        case (false, _): break
        }
    }

    private func finishLeaving(_ showing: Showing, reason: DismissReason) {
        switch phase {
        case .leaving(showing, _) where !showing.isHiding:
            showing.isHiding = true
            contentBox.shown = nil
            showing.activity = nil
            showing.detach()
            sleepGate.setOccluded(true)
            sleepGate.stopMonitoring()
            panelWindow.map { window in restoreFocus(from: window, reason: reason, returning: relinquishedActivation(of: window, reason: reason)) }
            panelWindow?.attachedSheet.map { panelWindow?.endSheet($0, returnCode: .abort) }
            host.dismiss(panelWindow)
            switch reason {
            case .closed: releaseWindow()
            default: break
            }
            onDismiss?(reason)
            showing.finish()
            phase = .hidden
            switch showing.reopenWithKeyboard {
            case let keyboard? where (frame ?? refit())?.isFiniteNonEmpty == true: present(panelWindow, explicitKeyboardRequest: keyboard)
            default: break
            }
        default: break
        }
    }

    private func releaseWindow() {
        windowObservation = nil
        detachNotch()
        switch source {
        case _ where phase.showing?.reopenWithKeyboard != nil: break
        case .control(let control, _): source = .control(control, anchor: nil)
        default: source = nil
        }
        fittedSize = FittedSize()
        panelWindow?.onLayout = nil
        panelWindow?.onClickOutsideTextInput = nil
        panelWindow?.inheritActivation = nil
        panelWindow?.acceptsPress = nil
        panelWindow?.onEscapeKey = nil
        panelWindow = nil
        focusInput = nil
        (offscreenFrame, resizeTarget) = (nil, nil)
        glassView = nil
        hostingView = nil
        dragOverlayView = nil
    }

    // --- [WINDOW]

    private func ensureWindow(availableSize: CGSize? = nil) -> SurfacePanelWindow? {
        host.offscreen != nil
            ? nil
            : panelWindow
                ?? {
                    let panel = host.makeWindow(profile)
                    panel.isReleasedWhenClosed = false
                    panel.isOpaque = false
                    panel.backgroundColor = .clear
                    panel.animationBehavior = .none
                    panel.constrainsToVisibleFrame = false
                    installWindowCallbacks(on: panel)
                    configure(panel)

                    let windowObserver = WindowObserver.observing(panel)
                    let rootView = SurfacePanelRootView(
                        box: contentBox, overlays: overlays, sleepGate: sleepGate, windowObserver: windowObserver,
                        presentation: Binding { [weak self] in
                            self?.isPresented == true
                        } set: { [weak self] isPresented in
                            self?.isPresented = isPresented
                        },
                        dismissal: DismissPanelAction { [weak self] next in
                            switch next {
                            case let next?: self?.dismiss(then: next)
                            case nil: self?.dismiss()
                            }
                        },
                        pin: Binding { [weak self] in
                            self?.isPinned == true
                        } set: { [weak self] pinned in
                            self?.isPinned = pinned
                        }, availableSize: availableSize, onChromeChange: { [weak self] chrome in self?.applyChrome(chrome) }, onDirectionChange: { [weak self] in self?.refit() },
                        onEditingRegionChange: { [weak self] region in self?.panelWindow?.editingRegion = region })
                    let hosting = RegionHostingView(rootView: rootView)
                    hosting.acceptsFirstMouseClick = profile.usesFirstMouse
                    hosting.hitRegion = { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
                    hosting.sizingOptions = [.intrinsicContentSize]
                    hosting.autoresizingMask = [.width, .height]
                    panelWindow = panel
                    windowObservation = WindowObservation(windowObserver) { [weak self] event, _ in self?.receive(event) }
                    hostingView = hosting
                    mount(hosting, in: panel, chrome: contentBox.chrome(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency).native)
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
        panel.allowsKeyFocus = profile.keyFocus != .never
        panel.becomesKeyOnlyIfNeeded = profile.keyFocus != .whenShown
        panel.allowsMainFocus = profile.allowsMainWindow
        panel.ignoresMouseEvents = ignoresPointerInput
        panel.hidesOnDeactivate = profile.hidesOnDeactivate
        panel.worksWhenModal = profile.worksWhenModal
        panel.allowsToolTipsWhenApplicationIsInactive = profile.allowsInactiveToolTips
        panel.acceptsMouseMovedEvents = profile.prefersMouseMovedEvents
        panel.hasShadow = profile.chrome.hasShadow
        hostingView?.acceptsFirstMouseClick = profile.usesFirstMouse
        glassView?.acceptsFirstMouseClick = profile.usesFirstMouse
    }

    private func installWindowCallbacks(on panel: SurfacePanelWindow) {
        panel.onClickOutsideTextInput = { [weak self] in self?.onClickOutsideTextInput?() }
        panel.inheritActivation = { [weak self] application in self?.inheritActivation(application) }
        panel.acceptsPress = { [weak self] event in self?.foldingNotch?.acceptsPress(event) ?? true }
        panel.onEscapeKey = { [weak self, weak panel] in
            switch (self, panel) {
            case (let surface?, let window?) where surface.isPresented:
                surface.overlays.handlesEscape(in: window) || (surface.profile.dismissal.dismissOnEscape && surface.requestInteractiveDismiss(.escape))
            default: false
            }
        }
    }

    public func applyProfile(_ updated: PanelProfile) {
        contentBox.profile = updated
        sleepGate.follow(updated)
        reconfigure()
    }

    private func reconfigure() {
        panelWindow.map { window in
            phase.showing?.detach()
            configure(window)
            switch (window.isKeyWindow, profile.keyFocus != .never) {
            case (true, false):
                phase.showing?.notchPin.take()?.invalidate()
                yieldKeyboard(of: window)
            default: break
            }
            switch phase {
            case .presented(let showing):
                refit()
                attachLifecycleMonitors(of: showing)
            case .hidden, .leaving: break
            }
        }
    }

    private func applyChrome(_ chrome: PanelChromeConfiguration?) {
        switch (panelWindow, hostingView) {
        case (let window?, let host?) where chrome != glassView?.chrome:
            switch (glassView, chrome) {
            case (let glass?, let chrome?):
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

    private func mount(_ host: RegionHostingView<SurfacePanelRootView<Content>>, in window: SurfacePanelWindow, chrome: PanelChromeConfiguration?) {
        glassView?.detachContent()
        let glass = chrome.map { chrome in SurfaceGlassView(chrome: chrome, hosting: host) }
        glass?.hitRegion = host.hitRegion
        glass?.onEffectiveCornerRadiiChange = { [weak self] radii in self?.contentBox.effectiveCornerRadii = radii }
        glass?.acceptsFirstMouseClick = host.acceptsFirstMouseClick
        glassView = glass
        let root = glass ?? SurfaceContentView(hosting: host)
        window.contentView = root
        contentBox.effectiveCornerRadii = glass?.logicalCornerRadii()
        dragOverlayView.map { overlay in
            overlay.removeFromSuperview()
            overlay.frame = root.bounds
            root.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
    }

    // --- [MONITORING]

    private func attachLifecycleMonitors(of showing: Showing) {
        showing.detach()
        switch (phase, panelWindow) {
        case (.presented(showing), .some):
            showing.focusLoss = NotificationCenter.default.addObserver(for: NSWindow.DidResignKeyMessage.self) { [weak self] message in
                switch self {
                case let panel? where message.window !== panel.panelWindow && panel.containsWindow(message.window): panel.scheduleFocusCheck()
                default: break
                }
            }
            let pointer: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel]
            let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            let pointerMonitors =
                tracksPointer
                ? monitors(matching: pointer) { panel, event in
                    switch event.type {
                    case .leftMouseDragged: panel?.admitPointer()
                    case .scrollWheel: WheelEvent(event).map { wheel in panel?.foldingNotch?.scroll(wheel, at: NSEvent.mouseLocation) }
                    default: panel?.followPointer()
                    }
                } : []
            showing.inputs = pointerMonitors + (activeProfile.dismissal.dismissOnOutsideClick ? monitors(matching: clicks) { panel, event in panel?.dismissForOutsideClick(event) } : [])
            admitPointer()
        default: break
        }
        followAnchor()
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
            phase.showing?.focusCheck = nil
            switch profile.notchPresentation {
            case .onHover, .onClick: phase.showing.map { showing in showing.notchPin = showing.notchPin ?? contentBox.notchBehavior?.acquirePin() }
            case .expanded: break
            }
        case .resignedKey where isPresented: scheduleFocusCheck()
        case .willMove where isPresented && profile.allowsPinning: isPinned = true
        case .didEndSheet where isPresented: frameNotch()
        case .screenParametersChanged where isPresented && contentBox.notchBehavior == nil: refit()
        case .changedBackingProperties where isPresented && contentBox.notchBehavior == nil: admitPointer()
        case .activeSpaceChanged where isPresented, .changedScreen where isPresented:
            panelWindow.map { host.bindSpace($0) }
            admitPointer()
        case .willClose: dismiss(reason: .closed, animated: false)
        default: break
        }
    }

    private func containsWindow(_ target: NSWindow) -> Bool { panelWindow.map { window in window.owns(target) || overlays.owns(target, from: window) } ?? false }

    private func dismissForOutsideClick(_ event: NSEvent) {
        switch event.window {
        case let target? where containsWindow(target): break
        case _ where ignoresOutsideClick?(event) == true: break
        default: requestInteractiveDismiss(.outsideClick)
        }
    }

    private func scheduleFocusCheck() {
        switch phase {
        case .presented(let showing):
            showing.focusCheck = Task { @MainActor [weak self, weak showing] in
                switch (self, showing, self?.panelWindow) {
                case (let owner?, let showing?, let window?)
                where !Task.isCancelled && !window.isKeyWindow && window.attachedSheet == nil && NSApp.keyWindow.map({ $0.isKeyWindow && owner.containsWindow($0) }) != true:
                    owner.whilePresented(showing) {
                        showing.notchPin.take()?.invalidate()
                        owner.requestInteractiveDismiss(.resignedKey)
                    }
                default: break
                }
            }
        case .leaving, .hidden: break
        }
    }

    @discardableResult private func requestInteractiveDismiss(_ reason: DismissReason) -> Bool {
        switch (phase, panelWindow?.attachedSheet, foldingNotch) {
        case (.presented, nil, _) where reason == .resignedKey && !activeProfile.dismissal.dismissOnResignKey: return false
        case (.presented, nil, let notch?):
            let wasExpanded = notch.isExpanded
            phase.showing?.notchPin.take()?.invalidate()
            notch.close()
            panelWindow.map(yieldKeyboard)
            return wasExpanded
        case (.presented, nil, nil):
            switch onInteractiveDismissRequest {
            case let request?: request(reason)
            case nil: dismiss(reason: reason)
            }
            return true
        default: return false
        }
    }

    // --- [HIT_TESTING]

    public func setHitRegion(_ predicate: (@MainActor (CGPoint, CGRect) -> Bool)?) {
        let tracked = tracksPointer
        hitRegion = predicate
        switch phase {
        case .presented(let showing) where tracksPointer != tracked: attachLifecycleMonitors(of: showing)
        case .presented, .hidden, .leaving: admitPointer()
        }
    }

    public func contains(_ localPoint: CGPoint) -> Bool {
        frame.map { frame in
            let bounds = CGRect(origin: .zero, size: frame.size)
            return isPresented && !ignoresPointerInput && bounds.contains(localPoint) && allowsPointer(at: localPoint, in: bounds)
        } ?? false
    }

    private func allowsPointer(at point: CGPoint, in bounds: CGRect) -> Bool {
        let inOutline = contentBox.notchBehavior.map { $0.scene.contains(point, in: $0.stage, of: $0.envelope) } ?? true
        let onCard = !profile.takesClicksOnCardsAlone || overlays.hasCard(at: point)
        return inOutline && onCard && (hitRegion?(point, bounds) ?? true)
    }

    private var foldingNotch: NotchBehavior? { profile.notchPresentation != .expanded && !profile.ignoresMouseEvents ? contentBox.notchBehavior : nil }

    private var hasRegion: Bool { hitRegion != nil || contentBox.notchBehavior != nil || profile.takesClicksOnCardsAlone }

    private var tracksPointer: Bool { !profile.ignoresMouseEvents && hasRegion }

    private func followPointer() {
        let point = NSEvent.mouseLocation
        (isPresented ? foldingNotch : nil)?.follow(point) { isOverOwnWindow(point) }
        admitPointer()
    }

    private func isOverOwnWindow(_ point: CGPoint) -> Bool {
        NSApp.window(withWindowNumber: NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)).map { $0 !== panelWindow && containsWindow($0) } ?? false
    }

    private func admitPointer() {
        switch (panelWindow, hostingView) {
        case (let window?, let host?):
            let point = NSEvent.mouseLocation
            let ignores: Bool =
                switch (ignoresPointerInput, hasRegion, window.attachedSheet) {
                case (true, _, _): true
                case (_, false, _), (_, _, .some): false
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

    // --- [NOTCH]

    private func frameNotch() {
        let available = contentBox.notchBehavior?.envelope.isFiniteNonEmpty == true
        phase.showing?.holdNotchLane(available && foldingNotch?.stage == .open, in: overlays)
        switch (contentBox.notchBehavior, panelWindow?.attachedSheet) {
        case (let behavior?, nil) where available:
            measure(within: behavior.geometry.screenFrame.size)
            applyFrame(behavior.envelope, to: panelWindow)
        default: break
        }
    }

    private func stopNotchMonitoring() {
        contentBox.notchBehavior?.onChange = nil
        dragOverlayView?.finishDrag()
        phase.showing?.notchPin.take()?.invalidate()
        phase.showing?.holdNotchLane(false, in: overlays)
        contentBox.notchBehavior?.stopMonitoring()
    }

    private func detachNotch() {
        switch contentBox.notchBehavior {
        case .some:
            stopNotchMonitoring()
            contentBox.notchBehavior = nil
        case nil: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var panelAvailableSize: CGSize?
    @Entry public var panelPin: Binding<Bool>?
    @Entry public var panelPresentation: Binding<Bool>?
    @Entry public var dismissPanel: DismissPanelAction?
}
