public import AppKit
internal import KeyLayout
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public typealias WindowSpaceBinder = @MainActor @Sendable (NSWindow) -> Void

public enum PanelDismissReason: Hashable, Sendable {
    case programmatic
    case resignedKey
    case outsideClick
    case escapeKey
    case closed
}

// --- [MODELS] --------------------------------------------------------------------------

@MainActor
public struct SurfacePanelPresenter {
    public var activateApplication: @MainActor () -> NSRunningApplication?
    public var yieldActivation: @MainActor (NSRunningApplication) -> Void
    public var present: @MainActor (SurfacePanelWindow, PanelProfile) -> Void
    public var dismiss: @MainActor (SurfacePanelWindow) -> Void

    public static let live = Self(
        activateApplication: {
            let previous = NSWorkspace.shared.frontmostApplication
            NSApp.activate()
            return previous
        },
        yieldActivation: { application in
            NSApp.yieldActivation(to: application)
        },
        present: { panel, profile in
            switch profile.allowsKeyWindow {
                case true: panel.makeKeyAndOrderFront(nil)
                case false: panel.orderFrontRegardless()
            }
        },
        dismiss: { panel in
            panel.orderOut(nil)
        },
    )

    public static let headless = Self()

    public init(
        activateApplication: @escaping @MainActor () -> NSRunningApplication? = { nil },
        yieldActivation: @escaping @MainActor (NSRunningApplication) -> Void = { _ in },
        present: @escaping @MainActor (SurfacePanelWindow, PanelProfile) -> Void = { _, _ in },
        dismiss: @escaping @MainActor (SurfacePanelWindow) -> Void = { _ in },
    ) {
        self.activateApplication = activateApplication
        self.yieldActivation = yieldActivation
        self.present = present
        self.dismiss = dismiss
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class SurfaceGlassView: NSGlassEffectView {
    public var cornerPolicy: SurfaceCornerPolicy {
        didSet {
            guard cornerPolicy != oldValue else { return }
            refreshCornerGeometry()
        }
    }

    public var perCornerRadii: SurfaceCornerRadii? {
        didSet {
            guard perCornerRadii != oldValue else { return }
            refreshCornerGeometry()
        }
    }

    public var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    private var shadowInvalidationTask: Task<Void, Never>?

    public override var style: NSGlassEffectView.Style {
        didSet {
            guard style != oldValue else { return }
            invalidateShadowOnNextTurn()
        }
    }

    public override var cornerConfiguration: NSViewCornerConfiguration? {
        resolvedCornerConfiguration()
    }

    public init(
        frame: NSRect = .zero,
        chrome: PanelChromeConfiguration = PanelChromeConfiguration(),
        tintColor: NSColor? = nil,
    ) {
        self.cornerPolicy = chrome.cornerPolicy
        super.init(frame: frame)
        apply(chrome, tintColor: tintColor)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    isolated deinit {
        shadowInvalidationTask?.cancel()
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hitRegion else { return super.hitTest(point) }
        let localPoint = unsafe convert(point, from: superview)
        guard hitRegion(localPoint, bounds) else { return nil }
        return super.hitTest(point)
    }

    public func apply(_ chrome: PanelChromeConfiguration, tintColor: NSColor? = nil) {
        cornerPolicy = chrome.cornerPolicy
        style =
            switch chrome.glassStyle {
                case .regular, nil: .regular
                case .clear: .clear
            }
        effectIsInteractive = chrome.isInteractiveGlass
        self.tintColor = tintColor ?? (chrome.tintOpacity > 0 ? NSColor.controlAccentColor.withAlphaComponent(chrome.tintOpacity) : nil)
        cornerRadius =
            switch (chrome.cornerPolicy, perCornerRadii) {
                case (.fixed(let radius), nil): radius
                default: 0
            }
        refreshCornerGeometry()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshCornerGeometry()
    }

    public override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        invalidateShadowOnNextTurn()
    }

    public func resolvedCornerConfiguration() -> NSViewCornerConfiguration {
        if let perCornerRadii {
            return .corners(
                topLeftRadius: perCornerRadii.topLeft.map { value in .fixed(value) },
                topRightRadius: perCornerRadii.topRight.map { value in .fixed(value) },
                bottomLeftRadius: perCornerRadii.bottomLeft.map { value in .fixed(value) },
                bottomRightRadius: perCornerRadii.bottomRight.map { value in .fixed(value) },
            )
        }
        return switch cornerPolicy {
            case .concentric:
                .uniformCorners(radius: .containerConcentric)
            case .concentricMinimum(let minimum):
                .uniformCorners(radius: .containerConcentric(minimum))
            case .fixed(let radius):
                .uniformCorners(radius: .fixed(radius))
            case .capsule(let maximumRadius):
                maximumRadius.map { cap in NSViewCornerConfiguration.capsule(maximumRadius: cap) } ?? .capsule
        }
    }

    private func refreshCornerGeometry() {
        invalidateCornerConfiguration()
        invalidateShadowOnNextTurn()
    }

    private func invalidateShadowOnNextTurn() {
        shadowInvalidationTask?.cancel()
        shadowInvalidationTask = Task { @MainActor [weak self] in
            let targetWindow = unsafe self?.window
            targetWindow?.invalidateShadow()
        }
    }
}

open class SurfacePanelWindow: NSPanel {
    public var allowsKeyFocus = true
    public var allowsMainFocus = false
    public var constrainsToVisibleFrame = true
    public var onEscapeKey: (@MainActor () -> Bool)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?

    public override var canBecomeKey: Bool {
        allowsKeyFocus
    }

    public override var canBecomeMain: Bool {
        allowsMainFocus
    }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        constrainsToVisibleFrame ? super.constrainFrameRect(frameRect, to: screen) : frameRect
    }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
            CGKeyCode(event.keyCode) == Key.Special.escape.codes.key,
            onEscapeKey?() == true
        {
            return
        }
        if event.type == .leftMouseDown,
            let textResponder = firstResponder as? NSTextView,
            unsafe textResponder.window === self
        {
            let hitView = contentView?.hitTest(event.locationInWindow)
            if hitView?.isDescendant(of: textResponder) != true {
                makeFirstResponder(nil)
                onClickOutsideTextInput?()
            }
        }
        super.sendEvent(event)
    }
}

@MainActor
public final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    public var acceptsFirstMouseClick = true

    public override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        acceptsFirstMouseClick
    }
}

@MainActor
public class RegionHostingView<Content: View>: NSHostingView<Content> {
    public var acceptsFirstMouseClick = true
    public var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        acceptsFirstMouseClick
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hitRegion else { return super.hitTest(point) }
        let localPoint = unsafe convert(point, from: superview)
        guard hitRegion(localPoint, bounds) else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
public final class DragInterceptingView: NSView {
    public var acceptsDrop: (@MainActor (any NSDraggingInfo) -> NSDragOperation)?
    public var performsDrop: (@MainActor (any NSDraggingInfo) -> Bool)?

    public override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        acceptsDrop?(sender) ?? []
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        performsDrop?(sender) ?? false
    }
}

@MainActor
@Observable
public final class SurfacePanelContentBox<Content: View> {
    public var content: Content

    public init(content: Content) {
        self.content = content
    }
}

private struct SurfacePanelRootView<Content: View>: View {
    let box: SurfacePanelContentBox<Content>
    let sleepGate: SurfaceSleepGate
    let windowObserver: WindowObserver

    var body: some View {
        box.content
            .environment(\.renderActivity, sleepGate.activity)
            .environment(\.windowState, windowObserver.state)
    }
}

@MainActor
@Observable
public final class SurfacePanel<Content: View> {
    private enum PresentationPhase: Equatable {
        case hidden
        case presented
        case closing(PanelDismissReason)
    }

    private static var fallbackPanelSize: CGSize { CGSize(width: 320, height: 240) }

    public private(set) var profile: PanelProfile
    private var phase: PresentationPhase = .hidden
    public var isPresented: Bool { phase == .presented }
    public private(set) var panelWindow: SurfacePanelWindow?
    public private(set) var glassView: SurfaceGlassView?
    public let sleepGate: SurfaceSleepGate
    public let notchBehavior: NotchBehavior?

    public var onDismiss: (@MainActor (PanelDismissReason) -> Void)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?

    private let contentBox: SurfacePanelContentBox<Content>
    private let makePanel: @MainActor () -> SurfacePanelWindow
    private let spaceBinder: WindowSpaceBinder
    private let presenter: SurfacePanelPresenter
    private let transitionAnimator = SurfaceTransitionAnimator()
    private let transitionConfiguration: SurfaceTransitionConfiguration
    private var hostingView: RegionHostingView<SurfacePanelRootView<Content>>?
    private var dragOverlayView: DragInterceptingView?
    private var observer: WindowObserver?
    private var observerToken: WindowObservationToken?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private weak var previousActiveApplication: NSRunningApplication?
    private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public init(
        archetype: PanelArchetype,
        profileOverride: PanelProfile? = nil,
        transitionConfiguration: SurfaceTransitionConfiguration = .standard,
        sleepGate: SurfaceSleepGate? = nil,
        notchBehavior: NotchBehavior? = nil,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping WindowSpaceBinder = { _ in },
        presenter: SurfacePanelPresenter = .live,
        @ContentBuilder content: () -> Content,
    ) {
        let resolvedProfile = profileOverride ?? archetype.profile
        self.profile = resolvedProfile
        self.transitionConfiguration = transitionConfiguration
        self.sleepGate = sleepGate ?? SurfaceSleepGate()
        self.notchBehavior = notchBehavior ?? (resolvedProfile.archetype == .notch ? NotchBehavior() : nil)
        self.makePanel = makePanel
        self.spaceBinder = spaceBinder
        self.presenter = presenter
        self.contentBox = SurfacePanelContentBox(content: content())
    }

    isolated deinit {
        transitionAnimator.cancel()
        tearDownMonitorsAndObservers()
        if let panelWindow, phase != .hidden {
            presenter.dismiss(panelWindow)
            restorePreviousApplicationActivation()
        }
        sleepGate.performTeardown()
    }

    public func updateContent(_ content: Content) {
        contentBox.content = content
    }

    public func setHitRegion(_ predicate: (@MainActor (CGPoint, CGRect) -> Bool)?) {
        hitRegion = predicate
        hostingView?.hitRegion = predicate
        glassView?.hitRegion = predicate
    }

    public func installDragOverlay(_ configure: @MainActor (DragInterceptingView) -> Void) {
        let panel = ensureWindow()
        guard let rootView = panel.contentView else { return }
        let overlay =
            dragOverlayView
            ?? {
                let created = DragInterceptingView(frame: rootView.bounds)
                created.autoresizingMask = [.width, .height]
                rootView.addSubview(created, positioned: .above, relativeTo: nil)
                dragOverlayView = created
                return created
            }()
        configure(overlay)
    }

    public func show(
        relativeToStatusAnchor anchorControl: NSControl?,
        statusAnchor: inout PanelPlacement.StatusAnchor?,
        placement: PanelPlacement = .center(),
        size: CGSize? = nil,
        referenceScreen: NSScreen? = nil,
    ) {
        let resolvedSize = resolvedPanelSize(explicit: size)
        let frame =
            anchorControl.map { control in
                PanelPlacementResolver.below(control, size: resolvedSize, fallbackScreen: referenceScreen, retaining: &statusAnchor)
            } ?? PanelPlacementResolver.resolve(placement, size: resolvedSize, referenceScreen: referenceScreen)
        present(frame: frame)
    }

    public func show(
        at placement: PanelPlacement,
        size: CGSize? = nil,
        referenceScreen: NSScreen? = nil,
    ) {
        present(frame: resolvedFrame(for: placement, size: size, referenceScreen: referenceScreen))
    }

    public func updateFrame(
        at placement: PanelPlacement,
        size: CGSize? = nil,
        referenceScreen: NSScreen? = nil,
    ) {
        guard let panelWindow else { return }
        panelWindow.setFrame(resolvedFrame(for: placement, size: size, referenceScreen: referenceScreen), display: true)
    }

    public func dismiss(reason: PanelDismissReason = .programmatic, animated: Bool = true) {
        guard let panelWindow else { return }
        let dismissalReason: PanelDismissReason
        switch (phase, animated) {
            case (.hidden, _), (.closing, true):
                return
            case (.presented, _):
                dismissalReason = reason
                phase = .closing(reason)
                tearDownMonitorsAndObservers()
                notchBehavior?.stopMonitoring()
            case (.closing(let pendingReason), false):
                dismissalReason = pendingReason
        }

        let effectiveConfiguration = animated ? transitionConfiguration : .instant
        transitionAnimator.animate(window: panelWindow, phase: .closing, configuration: effectiveConfiguration) { [weak self] in
            guard let self else { return }
            phase = .hidden
            presenter.dismiss(panelWindow)
            sleepGate.stopMonitoring()
            sleepGate.setOccluded(true)
            restorePreviousApplicationActivation()
            onDismiss?(dismissalReason)
        }
    }

    public func applyProfile(_ updated: PanelProfile) {
        profile = updated
        guard let panelWindow else { return }
        configure(panelWindow, with: updated)
        glassView?.apply(updated.chrome)
    }

    private func present(frame: CGRect) {
        let panel = ensureWindow()
        configure(panel, with: profile)
        panel.setFrame(frame, display: false)
        spaceBinder(panel)

        previousActiveApplication = profile.activatesApplication ? presenter.activateApplication() : nil

        let windowObserver = WindowObserver.for(panel)
        observer = windowObserver
        if let notchBehavior, let targetScreen = panel.screen ?? NSScreen.main {
            notchBehavior.bind(to: targetScreen)
            notchBehavior.startMonitoring()
        }

        attachLifecycleMonitors(observer: windowObserver)
        phase = .presented

        presenter.present(panel, profile)

        windowObserver.synchronize()
        sleepGate.attach(to: windowObserver)
        sleepGate.startMonitoring()

        transitionAnimator.animate(window: panel, phase: .opening, configuration: transitionConfiguration)
    }

    private func ensureWindow() -> SurfacePanelWindow {
        if let existing = panelWindow {
            return existing
        }

        let panel = makePanel()
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.animationBehavior = .none
        configure(panel, with: profile)

        let windowObserver = WindowObserver.for(panel)
        let rootView = SurfacePanelRootView(box: contentBox, sleepGate: sleepGate, windowObserver: windowObserver)
        let host = RegionHostingView(rootView: rootView)
        host.acceptsFirstMouseClick = profile.usesFirstMouse
        host.hitRegion = hitRegion
        host.autoresizingMask = [.width, .height]

        let wrappedContent = SurfaceChrome.makeGlassHost(chrome: profile.chrome, contentView: host)
        glassView = wrappedContent as? SurfaceGlassView
        glassView?.hitRegion = hitRegion
        panel.contentView = wrappedContent

        panelWindow = panel
        hostingView = host
        observer = windowObserver
        return panel
    }

    private func configure(_ panel: SurfacePanelWindow, with profile: PanelProfile) {
        panel.styleMask = profile.isNonactivating ? [.borderless, .nonactivatingPanel] : [.borderless]
        panel.level = profile.level.appKitLevel
        panel.collectionBehavior = profile.collectionPolicy.appKitBehavior
        panel.allowsKeyFocus = profile.allowsKeyWindow
        panel.allowsMainFocus = profile.allowsMainWindow
        panel.constrainsToVisibleFrame = profile.constrainToVisibleFrame
        panel.ignoresMouseEvents = profile.ignoresMouseEvents
        panel.hidesOnDeactivate = profile.hidesOnDeactivate
        panel.allowsToolTipsWhenApplicationIsInactive = profile.allowsInactiveToolTips
        panel.acceptsMouseMovedEvents = profile.prefersMouseMovedEvents
        panel.hasShadow = profile.chrome.hasShadow
        hostingView?.acceptsFirstMouseClick = profile.usesFirstMouse

        panel.onClickOutsideTextInput = { [weak self] in
            self?.onClickOutsideTextInput?()
        }
        let escapeHandler: @MainActor () -> Bool = { [weak self] in
            self?.dismiss(reason: .escapeKey)
            return true
        }
        panel.onEscapeKey = profile.dismissal.dismissOnEscape ? escapeHandler : nil
    }

    private func attachLifecycleMonitors(observer: WindowObserver) {
        tearDownMonitorsAndObservers()
        observerToken = observer.addHandler { [weak self] event, _ in
            guard let self else { return }
            switch event {
                case .resignedKey where profile.dismissal.dismissOnResignKey:
                    dismiss(reason: .resignedKey)
                case .changedScreen:
                    if let notchBehavior, let screen = panelWindow?.screen {
                        notchBehavior.bind(to: screen)
                    }
                case .willClose:
                    dismiss(reason: .closed, animated: false)
                default:
                    break
            }
        }

        guard profile.dismissal.dismissOnOutsideClick else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismiss(reason: .outsideClick)
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let panelWindow else { return event }
            if event.window !== panelWindow {
                dismiss(reason: .outsideClick)
            }
            return event
        }
    }

    private func tearDownMonitorsAndObservers() {
        if let observer, let observerToken {
            observer.removeHandler(observerToken)
        }
        observerToken = nil
        globalMouseMonitor.take().map(NSEvent.removeMonitor)
        localMouseMonitor.take().map(NSEvent.removeMonitor)
    }

    private func resolvedFrame(
        for placement: PanelPlacement,
        size: CGSize?,
        referenceScreen: NSScreen?,
    ) -> CGRect {
        PanelPlacementResolver.resolve(
            placement,
            size: resolvedPanelSize(explicit: size),
            referenceScreen: referenceScreen,
        )
    }

    private func restorePreviousApplicationActivation() {
        guard profile.activatesApplication,
            let previousActiveApplication,
            previousActiveApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }
        presenter.yieldActivation(previousActiveApplication)
        self.previousActiveApplication = nil
    }

    private func resolvedPanelSize(explicit: CGSize?) -> CGSize {
        explicit
            ?? hostingView.flatMap { view in
                let fitting = view.fittingSize
                return (fitting.width > 0 && fitting.height > 0) ? fitting : nil
            }
            ?? Self.fallbackPanelSize
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor
public enum SurfaceChrome {
    public static func makeGlassHost(
        chrome: PanelChromeConfiguration,
        contentView: NSView,
        tintColor: NSColor? = nil,
    ) -> NSView {
        guard chrome.glassStyle != nil else { return contentView }
        let glassView = SurfaceGlassView(frame: contentView.bounds, chrome: chrome, tintColor: tintColor)
        glassView.contentView = contentView
        glassView.autoresizingMask = [.width, .height]
        return glassView
    }

    public static func makeGlassContainer(
        contentView: NSView,
        spacing: CGFloat = 0,
    ) -> NSGlassEffectContainerView {
        let container = NSGlassEffectContainerView(frame: contentView.bounds)
        container.spacing = spacing
        container.contentView = contentView
        container.autoresizingMask = [.width, .height]
        return container
    }
}
