public import AppKit
private import Concurrency
public import Desktop
internal import MemberwiseInit
internal import Pointer
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) @MainActor public struct SurfacePanelPresenter {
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
            switch profile {
            case let profile where profile.allowsKeyWindow && profile.takesKeyOnPresentation: panel?.makeKeyAndOrderFront(nil)
            default: panel?.orderFrontRegardless()
            }
        }, dismiss: { panel in panel?.orderOut(nil) })

    public static let headless = Self(offscreen: .detached)

    public var offscreen: WindowState? = nil
    public var activateApplication: @MainActor () -> NSRunningApplication? = { nil }
    public var returnActivation: @MainActor (NSRunningApplication) -> Void = { _ in }
    public var present: @MainActor (SurfacePanelWindow?, PanelProfile) -> Void = { _, _ in }
    public var dismiss: @MainActor (SurfacePanelWindow?) -> Void = { _ in }
    public var answer: (@MainActor (NSAlert) async -> NSApplication.ModalResponse)? = nil
}

@MainActor @Observable private final class SurfacePanelContentBox<Content: View> {
    let standing: Content?
    var shown: Content?
    var windowScope: WindowScope?
    var notchBehavior: NotchBehavior?
    var notchOutline: NotchIslandShape?
    var notchOffset: CGFloat = 0
    var notchKeepsContentVisible = true
    var effectiveCornerRadii: RectangleCornerRadii?
    var isPinned = false

    var theme: Theme
    var profile: PanelProfile

    init(content: Content?, theme: Theme, profile: PanelProfile) {
        standing = content
        self.theme = theme
        self.profile = profile
    }

    var panelTheme: Theme { windowScope?.environment.theme ?? theme }

    func chrome(reduceTransparency: Bool) -> (resolved: PanelChromeConfiguration, native: PanelChromeConfiguration?) {
        let theme = panelTheme
        let chrome = profile.chrome.resolved(in: theme)
        return (chrome, notchOutline == nil && chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil)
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
        let notch = box.notchOutline
        let drawsSurface = native == nil && chrome.glassStyle != nil
        let layer = theme.surface[keyPath: chrome.layer]
        let customGlass = allowsGlass ? layer.glass : nil
        let notchRadii = notch.map { RectangleCornerRadii(bottomLeading: $0.bottomCornerRadius, bottomTrailing: $0.bottomCornerRadius) }
        let resolvedRadii = notchRadii ?? box.effectiveCornerRadii ?? chrome.resolvedCornerRadii(in: theme, direction: direction)
        let containerShape = UnevenRoundedRectangle(cornerRadii: resolvedRadii, style: .continuous)
        let isGlass = allowsGlass && (native != nil || drawsSurface || notch != nil && box.notchKeepsContentVisible)
        let surfaceOutline = chrome.outline(in: direction)
        let heldHeight: CGFloat? = box.profile.sizing == .tallest ? .infinity : nil
        let clip = notch.map { AnyShape($0) } ?? (drawsSurface && customGlass == nil ? AnyShape(surfaceOutline) : AnyShape(Rectangle()))
        let isPinnable = box.profile.allowsPinning
        let isFolded = notch != nil && !box.notchKeepsContentVisible
        let hidesStrip = box.notchBehavior?.hidesStrip == true && !box.notchKeepsContentVisible
        let takesKey = box.profile.allowsKeyWindow && box.profile.takesKeyOnPresentation
        let rooted = WindowRoot(overlays: overlays) { panelContent.grounded(on: notch.map { _ in AdaptiveColor(theme.surface.notch.compactFill) }).environment(\.isOnGlass, isGlass) }.frame(
            maxHeight: heldHeight, alignment: .top
        ).background {
            switch (drawsSurface, customGlass, notch) {
            case (true, let treatment?, _):
                let glass = treatment.interactive(chrome.isInteractive == true)
                Color.clear.glassEffect(chrome.tint.map { glass.tint($0) } ?? glass, in: surfaceOutline)
            case (true, nil, _): surfaceOutline.fill(theme.colors[layer.opaqueFill]).overlay { chrome.tint.map { surfaceOutline.fill($0) } }
            case (false, _, let notch?): Color.clear.surface(.notch(isExpanded: box.notchKeepsContentVisible), in: notch).allowsHitTesting(false)
            default: EmptyView()
            }
        }
        return rooted.modifier(EditingRegionReader(report: onEditingRegionChange)).clipShape(clip).opacity(hidesStrip ? 0 : 1).contentShape(containerShape).gesture(
            WindowDragGesture(), isEnabled: isPinnable
        ).gesture(TapGesture().onEnded { box.notchBehavior?.click() }, isEnabled: isFolded).allowsWindowActivationEvents(isPinnable ? true : nil).containerShape(containerShape).environment(
            \.containerCornerRadii, resolvedRadii
        ).motionPolicy(box.profile.motionPolicy).environment(\.theme, theme).transformEnvironment(\.appearsActive) { isActive in isActive = isActive || !takesKey }.onChange(of: native, initial: true)
        { _, next in onChromeChange(next) }.environment(\.renderActivity, sleepGate.activity).environment(\.windowObserver, windowObserver).modifier(WindowActivity(observer: windowObserver))
            .environment(\.panelAvailableSize, availableSize).environment(\.panelPin, isPinnable ? pin : nil).environment(\.panelPresentation, presentation).onChange(of: direction) { _, _ in
                onDirectionChange()
            }.inheritedWindowScope(scope)
    }

    private var panelContent: some View {
        let notch = box.notchBehavior.map { behavior in
            NotchCompanionLayerLayout(geometry: behavior.geometry, notchOffset: box.notchOffset, flare: box.notchOutline?.flare ?? 0, spacing: box.panelTheme.spacing.sm)
        }
        let layout = notch.map { AnyLayout($0) } ?? AnyLayout(VStackLayout())
        return layout { box.shown ?? box.standing }.environment(box.notchBehavior).accessibilityHidden(notch != nil && !box.notchKeepsContentVisible)
    }
}

private struct EditingRegionReader: ViewModifier {
    let report: @MainActor (CGRect?) -> Void

    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(EditingRegionKey.self) { region in GeometryReader { proxy in Color.clear.onChange(of: region.map { proxy[$0] }, initial: true) { _, frame in report(frame) } }
        }
    }
}

@MainActor @Observable public final class SurfacePanel<Content: View> {
    private enum Phase: Equatable {
        case hidden
        case presented(UUID)
        case leaving(UUID, DismissReason)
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

    public let overlays: OverlayController
    private var phase: Phase = .hidden
    public private(set) var panelWindow: SurfacePanelWindow?
    private var offscreenFrame: CGRect?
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
    private let makePanel: (@MainActor () -> SurfacePanelWindow)?
    private let spaceBinder: @MainActor @Sendable (NSWindow) -> Void
    private let presenter: SurfacePanelPresenter
    private let transitionAnimator = SurfaceTransitionAnimator()
    private let transitionConfiguration: SurfaceTransitionConfiguration?
    private var hostingView: RegionHostingView<SurfacePanelRootView<Content>>?
    private var dragOverlayView: DragInterceptingView?
    private var source: Source?
    private var fittedSize = FittedSize()
    private let epoch = ContinuousClock.now
    private var observation: WindowObservation?
    private var inputMonitors: [EventMonitor] = []
    private var childFocusObservation: NotificationCenter.ObservationToken?
    private var focusCheck: Task<Void, Never>?
    private var focusInput: FocusModalityTracker?
    weak var focusOwner: NSWindow?
    private var pendingFocusRestore: FocusTarget?
    private var previousActiveApplication: NSRunningApplication?
    private var notchRegion: CGRect?
    private var notchAnimation: FramePacer?
    private var notchDynamics: SecondOrderDynamics.State<AnimatablePair<AnimatablePair<Double, Double>, AnimatablePair<Double, Double>>>?
    private var notchKeyboardPin: NotchSurfacePin?
    private var activityTask: Task<Void, Never>?
    private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public init(
        profile: PanelProfile = .popover, theme: Theme = .system, transitionConfiguration: SurfaceTransitionConfiguration? = nil, notchBehavior: NotchBehavior? = nil,
        overlays: OverlayController? = nil, makePanel: (@MainActor () -> SurfacePanelWindow)? = nil, spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live, @ContentBuilder content: () -> Content? = { Content?.none }
    ) {
        self.transitionConfiguration = transitionConfiguration
        sleepGate = SurfaceSleepGate(initialState: SurfaceSleepState(staysAboveLockScreen: profile.staysAboveLockScreen, isWindowOccluded: true, requestedThrottleHz: profile.renderThrottleHz))
        self.notchBehavior = notchBehavior
        self.makePanel = makePanel
        self.overlays = overlays ?? OverlayController(spaceBinder: spaceBinder, presenter: presenter)
        self.spaceBinder = spaceBinder
        self.presenter = presenter
        self.contentBox = SurfacePanelContentBox(content: content(), theme: theme, profile: profile)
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
            previous.map(presenter.returnActivation)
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
    public var frame: CGRect? { panelWindow?.frame ?? offscreenFrame }

    package var inheritedScope: WindowScope? {
        get { contentBox.windowScope }
        set { contentBox.windowScope = newValue }
    }

    private var motionPolicy: Motion.Policy {
        let system: Motion.Policy = presenter.offscreen != nil ? .disabled : NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .reduced : .system
        return max(system, profile.motionPolicy, inheritedScope?.motionPolicy ?? .system)
    }

    private var anchorsTransitionAtTop: Bool {
        switch source {
        case .control, nil: true
        case .placement: contentBox.notchBehavior != nil
        }
    }

    private var resolvedTransition: SurfaceTransitionConfiguration { .resolved(for: motionPolicy, scale: contentBox.panelTheme.motion, configuration: transitionConfiguration) }

    // --- [CONTENT]

    public func installDragOverlay(_ configure: @MainActor (DragInterceptingView) -> Void) {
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

    public func show(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, @ContentBuilder content: () -> Content) {
        contentBox.shown = content()
        show(at: placement, size: size, referenceScreen: referenceScreen)
    }

    package func show(pressedAt point: CGPoint? = nil, input: FocusInputEvent? = nil) {
        switch source {
        case .control(let control, _) where !isPresented: source = .control(control, anchor: nil)
        default: break
        }
        switch (refit(pressedAt: point), panelWindow) {
        case (.some, let panel?) where !isPresented:
            focusInput = .for(panel)
            input.map { focusInput?.record($0) }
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

    @discardableResult package func refit(pressedAt point: CGPoint? = nil) -> CGRect? {
        let wasNotch = contentBox.notchBehavior != nil
        switch source {
        case .placement(.notch(let geometry, let bleed), let size, let screen): fitNotch(geometry, bleed: bleed, size: size, screen: screen)
        case .some:
            switch fitting(pressedAt: point) {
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

    private func fitting(pressedAt point: CGPoint?) -> PanelPlacementResolver.Fitting? {
        switch (source, frame) {
        case (_, let frame?) where isPinned && isPresented: return PanelPlacementResolver.detached(frame, availableSize: hostingView?.rootView.availableSize, offscreen: presenter.offscreen)
        case (.control(let control, var anchor), _):
            let fitting = PanelPlacementResolver.below(control(), retaining: &anchor, pressedAt: point)
            source = .control(control, anchor: anchor)
            return fitting
        case (.placement(let placement, _, let screen), _):
            let direction: LayoutDirection =
                inheritedScope?.environment.layoutDirection ?? (presenter.offscreen == nil && NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
            return PanelPlacementResolver.fitting(placement, referenceScreen: screen, direction: direction, constrained: profile.constrainToVisibleFrame, offscreen: presenter.offscreen)
        case (nil, _): return nil
        }
    }

    private func fitContent() {
        let next = followedSize(within: hostingView?.rootView.availableSize)
        switch phase {
        case _ where next.value == fittedSize.value: fittedSize = next
        case .presented where notchAnimation == nil: refit()
        case .hidden where next.value != nil && contentBox.notchBehavior == nil: refit()
        case .hidden, .presented, .leaving: break
        }
    }

    private func applyFitting(_ fitting: PanelPlacementResolver.Fitting, to window: SurfacePanelWindow?) {
        measure(within: fitting.availableSize)
        let heldHeight = profile.sizing == .tallest && isPresented ? frame?.height ?? 0 : 0
        let size = source?.explicitSize ?? fittedSize.value.map { CGSize(width: $0.width, height: max($0.height, heldHeight)) } ?? contentBox.panelTheme.panels.fallbackSize
        applyFrame(fitting.frame(size), to: window)
    }

    private func measure(within size: CGSize?) {
        switch hostingView {
        case let host? where host.rootView.availableSize != size: host.rootView.availableSize = size
        default: break
        }
        fittedSize = followedSize(within: size)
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
        case let window? where frame.isFiniteNonEmpty && window.frame != frame: window.setFrame(frame, display: false)
        case nil: offscreenFrame = frame.isFiniteNonEmpty ? frame : nil
        default: break
        }
        admitPointer()
    }

    // --- [PRESENTATION]

    private func present(_ panel: SurfacePanelWindow?, explicitKeyboardRequest: Bool = false) {
        panel.map { window in
            configure(window)
            (profile.allowsKeyWindow && profile.installsEditMenu ? NSApplication.shared : nil)?.installEditMenu()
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
        panel?.refreshShadow()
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

    public func dismiss(reason: DismissReason = .programmatic, animated: Bool = true) {
        switch phase {
        case .presented(let id): leave(id: id, reason: reason, animated: animated)
        case .leaving(let id, let pending) where reason == .closed || !animated:
            transitionAnimator.cancel()
            finishLeaving(id: id, reason: reason == .closed ? .closed : pending)
        case .hidden where reason == .closed: releaseWindow()
        default: break
        }
    }

    private func leave(id: UUID, reason: DismissReason, animated: Bool) {
        let pinChanged = isPinned ? onPinChanged : nil
        phase = .leaving(id, reason)
        contentBox.isPinned = false
        panelWindow?.ignoresMouseEvents = true
        stopInputMonitors()
        stopNotchMonitoring()
        let previous = panelWindow.flatMap { relinquishedActivation(of: $0, reason: reason) }
        onPresentationChanged?(false)
        didChangePin?(false)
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

    private func relinquishedActivation(of window: SurfacePanelWindow, reason: DismissReason) -> NSRunningApplication? {
        let previous = previousActiveApplication.take()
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
        let focus = pendingFocusRestore.take()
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
        previous.map(presenter.returnActivation)
    }

    private func yieldKeyboard(of window: NSWindow) {
        let next = NSApp.isActive ? NSApp.orderedWindows.first { $0 !== window && $0.isVisible && $0.canBecomeKey } : nil
        switch (window.isKeyWindow, next) {
        case (true, let next?): next.makeKey()
        case (true, nil): NSApp.deactivate()
        case (false, _): break
        }
    }

    private func finishLeaving(id: UUID, reason: DismissReason) {
        switch phase {
        case .leaving(id, _):
            phase = .hidden
            contentBox.shown = nil
            activityTask.take()?.cancel()
            tearDownMonitorsAndObservers()
            sleepGate.setOccluded(true)
            sleepGate.stopMonitoring()
            panelWindow?.attachedSheet.map { panelWindow?.endSheet($0, returnCode: .abort) }
            presenter.dismiss(panelWindow)
            switch reason {
            case .closed: releaseWindow()
            case .programmatic, .escape, .backdrop, .gesture, .outsideClick, .resignedKey: break
            }
            onDismiss?(reason)
        default: break
        }
    }

    private func releaseWindow() {
        detachNotch()
        source = nil
        fittedSize = FittedSize()
        panelWindow?.onLayout = nil
        panelWindow = nil
        offscreenFrame = nil
        glassView = nil
        hostingView = nil
        dragOverlayView = nil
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
                        pin: Binding { [weak self] in
                            self?.isPinned == true
                        } set: { [weak self] pinned in
                            self?.isPinned = pinned
                        }, availableSize: availableSize, onChromeChange: { [weak self] chrome in self?.applyChrome(chrome) }, onDirectionChange: { [weak self] in self?.refit() },
                        onEditingRegionChange: { [weak self] region in self?.panelWindow?.editingRegion = region })
                    let host = RegionHostingView(rootView: rootView)
                    host.acceptsFirstMouseClick = profile.usesFirstMouse
                    host.hitRegion = { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
                    host.sizingOptions = [.intrinsicContentSize]
                    host.autoresizingMask = [.width, .height]
                    panelWindow = panel
                    hostingView = host
                    mount(host, in: panel, chrome: contentBox.chrome(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency).native)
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
        panel.allowsKeyFocus = profile.allowsKeyWindow
        panel.becomesKeyOnlyIfNeeded = !profile.takesKeyOnPresentation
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
        panel.inheritActivation = { [weak self] application in self?.previousActiveApplication = self?.previousActiveApplication ?? application }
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
            tearDownMonitorsAndObservers()
            configure(window)
            switch (window.isKeyWindow, profile.allowsKeyWindow) {
            case (true, false):
                notchKeyboardPin.take()?.invalidate()
                yieldKeyboard(of: window)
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
            inputMonitors = pointerMonitors + (activeProfile.dismissal.dismissOnOutsideClick ? monitors(matching: clicks) { panel, event in panel?.dismissForOutsideClick(event) } : [])
            admitPointer()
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
            case .onHover, .onClick: notchKeyboardPin = notchKeyboardPin ?? contentBox.notchBehavior?.acquirePin()
            case .expanded: break
            }
        case .resignedKey where isPresented: scheduleFocusCheck()
        case .willMove where isPresented && profile.allowsPinning: isPinned = true
        case .didEndSheet where isPresented: layoutNotch(animate: false)
        case .screenParametersChanged where isPresented && contentBox.notchBehavior == nil: refit()
        case .changedBackingProperties where contentBox.notchBehavior == nil: admitPointer()
        case .activeSpaceChanged where isPresented, .changedScreen where isPresented:
            panelWindow.map { spaceBinder($0) }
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

    @discardableResult private func requestInteractiveDismiss(_ reason: DismissReason) -> Bool {
        switch (phase, panelWindow?.attachedSheet, foldingNotch) {
        case (.presented, nil, let notch?):
            let wasExpanded = notch.isExpanded
            notchKeyboardPin.take()?.invalidate()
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

    private func tearDownMonitorsAndObservers() {
        observation = nil
        stopInputMonitors()
    }

    private func stopInputMonitors() {
        focusCheck.take()?.cancel()
        inputMonitors = []
        childFocusObservation = nil
    }

    // --- [HIT_TESTING]

    public func setHitRegion(_ predicate: (@MainActor (CGPoint, CGRect) -> Bool)?) {
        let tracked = tracksPointer
        hitRegion = predicate
        switch phase {
        case .presented where tracksPointer != tracked: attachLifecycleMonitors()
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
        let inOutline = contentBox.notchOutline.map { $0.path(in: bounds).contains(point) } ?? true
        return inOutline && (hitRegion?(point, bounds) ?? true)
    }

    private var foldingNotch: NotchBehavior? { profile.notchPresentation != .expanded && !profile.ignoresMouseEvents ? contentBox.notchBehavior : nil }

    private var tracksPointer: Bool { !profile.ignoresMouseEvents && (hitRegion != nil || contentBox.notchOutline != nil || foldingNotch != nil) }

    private func followPointer() {
        let point = NSEvent.mouseLocation
        (isPresented ? foldingNotch : nil)?.follow(point, within: notchAnimation == nil ? nil : notchRegion) { isOverOwnWindow(point) }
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

    // --- [NOTCH]

    private func fitNotch(_ geometry: NotchGeometry, bleed: CGFloat, size: CGSize?, screen: NSScreen?) {
        _ = ensureWindow()
        let behavior = notchBehavior ?? NotchBehavior()
        notchBehavior = behavior
        contentBox.notchBehavior = behavior
        behavior.onChange = nil
        let requestedSize = size.flatMap { $0.isPositiveFinite ? $0 : nil }
        let describedSize = geometry.expandedSize != NotchGeometry.defaultExpandedSize ? geometry.expandedSize : nil
        let dwell = profile.ignoresMouseEvents ? nil : profile.notchPresentation.dwell
        let fitting = requestedSize ?? behavior.requestedSize ?? describedSize ?? behavior.initialSize ?? followedSize(within: geometry.screenFrame.size).value ?? geometry.expandedSize
        behavior.place(geometry, size: fitting, bleed: bleed, fallback: screen, dwell: dwell, offscreen: presenter.offscreen != nil)
        behavior.onChange = { [weak self] isSameGeometry in
            switch self {
            case let owner? where owner.isPresented: owner.layoutNotch(animate: isSameGeometry)
            case .some, nil: break
            }
        }
        layoutNotch(animate: false)
    }

    private func layoutNotch(animate: Bool) {
        switch (contentBox.notchBehavior, panelWindow, source) {
        case (let behavior?, let window, .placement(.notch(_, let bleed), _, _)) where window?.attachedSheet == nil:
            let geometry = behavior.geometry
            let expanded = profile.notchPresentation == .expanded || behavior.isExpanded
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
                    owner.contentBox.notchOutline = outline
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
                let dynamics = SecondOrderDynamics(frequency: max(1, 0.9 / duration), damping: 0.96) ?? .snappy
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
        contentBox.notchBehavior?.onChange = nil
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var panelAvailableSize: CGSize?
    @Entry public var panelPin: Binding<Bool>?
    @Entry public var panelPresentation: Binding<Bool>?
}
