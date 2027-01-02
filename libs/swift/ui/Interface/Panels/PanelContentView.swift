public import AppKit
internal import ColorUI
internal import Desktop
internal import MemberwiseInit
internal import Observation
private import QuartzCore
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
    public var pointerLocation: (@MainActor () -> CGPoint)? = nil
    public var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    public var makeWindow: @MainActor (PanelProfile) -> SurfacePanelWindow = { SurfacePanelWindow(contentRect: .zero, styleMask: $0.styleMask, backing: .buffered, defer: false) }
    public var bindSpace: @MainActor (SurfacePanelWindow) -> Void = { _ in }
    public var activateApplication: @MainActor () -> NSRunningApplication? = { nil }
    public var returnActivation: @MainActor (NSRunningApplication) -> Void = { _ in }
    public var present: @MainActor (SurfacePanelWindow?, PanelProfile) -> Void = { _, _ in }
    public var dismiss: @MainActor (SurfacePanelWindow?) -> Void = { _ in }
    public var answer: (@MainActor (NSAlert) async -> NSApplication.ModalResponse)? = nil
}

@MainActor public struct DismissPanelAction {
    let presentationID = UUID()
    let perform: @MainActor ((@MainActor () -> Void)?) -> Void

    public func callAsFunction(then next: (@MainActor () -> Void)? = nil) { perform(next) }
}

struct PanelControls {
    let presentation: Binding<Bool>
    let pin: Binding<Bool>
    let dismissal: DismissPanelAction
}

struct PanelLayout: Equatable {
    let direction: LayoutDirection
    let statusItemMargin: CGFloat
    let fallbackSize: CGSize
    let notch: SurfaceStyle.Notch
    let spacing: CGFloat
}

@MainActor @Observable final class PanelContentBox<Content: View> {
    let standing: Content?
    private let transitionOverride: SurfaceTransitionConfiguration?
    var shown: Content?
    var scope: WindowScope?
    var notch: NotchBehavior?
    var controls: PanelControls?
    var corners: SurfaceCornerRadii?
    var availableSize: CGSize?
    var isPinned = false
    var isWhole = false
    var theme: Theme
    var profile: PanelProfile

    init(content: Content?, theme: Theme, profile: PanelProfile, transition: SurfaceTransitionConfiguration?) {
        (standing, self.theme, self.profile, transitionOverride) = (content, theme, profile, transition)
    }

    var transition: SurfaceTransitionConfiguration? { transitionOverride ?? profile.transition }
    var panelTheme: Theme { scope?.theme ?? theme }

    func layout(in direction: LayoutDirection) -> PanelLayout {
        let theme = panelTheme
        return PanelLayout(
            direction: direction, statusItemMargin: theme.panels.statusItemMargin, fallbackSize: theme.panels.fallbackSize, notch: theme.surface.notch,
            spacing: theme.surface.notch.spacing ?? theme.spacing.sm)
    }

    func chrome(reduceTransparency: Bool) -> (resolved: PanelChromeConfiguration, native: PanelChromeConfiguration?) {
        let theme = panelTheme
        let chrome = profile.chrome.resolved(in: theme)
        return (chrome, chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil)
    }
}

struct PanelRootView<Content: View>: View {
    let box: PanelContentBox<Content>
    let overlays: OverlayController
    let activityMonitor: RenderActivityMonitor
    let windowObserver: WindowObserver
    let onChromeChange: @MainActor (PanelChromeConfiguration, _ isNative: Bool) -> Void
    let onLayoutChange: @MainActor () -> Void
    let onEditingRegionChange: @MainActor (CGRect?) -> Void

    var body: some View {
        let takesKey = box.profile.keyFocus == .whenShown
        let hosted = WindowRoot(overlays: overlays) { fitted }.frame(maxHeight: box.profile.sizing.keepsTallestHeight ? .infinity : nil, alignment: .top).backgroundPreferenceValue(
            EditingRegionKey.self
        ) { region in
            Color.clear.onGeometryChange(for: CGRect?.self) { proxy in
                region.map { proxy[$0] }
            } action: { frame in
                onEditingRegionChange(frame)
            }
        }
        let themed = hosted.modifier(PanelChrome(box: box, report: onChromeChange, layoutChanged: onLayoutChange)).motionPolicy(box.profile.motionPolicy).environment(\.theme, box.panelTheme)
            .environment(\.surfaceGround, .unknown)
        let observed = themed.transformEnvironment(\.appearsActive) { isActive in isActive = isActive || !takesKey }.environment(\.renderActivity, activityMonitor.activity).environment(
            \.windowObserver, windowObserver)
        observed.environment(\.panelAvailableSize, box.availableSize).environment(\.panelPin, box.profile.allowsPinning ? box.controls?.pin : nil).environment(
            \.panelPresentation, box.controls?.presentation
        ).environment(\.dismissPanel, box.controls?.dismissal).inheritedWindowScope(box.scope)
    }

    private var fitted: some View {
        let fill: CGFloat? = box.isWhole ? .infinity : nil
        return content.fixedSize(horizontal: box.isWhole, vertical: box.isWhole).frame(maxWidth: fill, maxHeight: fill, alignment: .top)
    }

    @ContentBuilder private var content: some View {
        switch box.notch {
        case let behavior?: NotchIsland(behavior: behavior, overlays: overlays, transition: box.transition, content: box.shown ?? box.standing).environment(behavior)
        case nil: box.shown ?? box.standing
        }
    }
}

private struct PanelChrome<Hosted: View>: ViewModifier {
    private struct Reading: Equatable {
        let chrome: PanelChromeConfiguration
        let isNative: Bool
    }

    @Environment(\.self) private var environment

    let box: PanelContentBox<Hosted>
    let report: @MainActor (PanelChromeConfiguration, _ isNative: Bool) -> Void
    let layoutChanged: @MainActor () -> Void

    func body(content: Content) -> some View {
        let direction = environment.layoutDirection
        let (chrome, native) = box.chrome(reduceTransparency: environment.accessibilityReduceTransparency)
        let radii = box.corners?.resolved(in: direction) ?? chrome.resolvedCornerRadii(in: box.panelTheme, direction: direction)
        let shape = UnevenRoundedRectangle(cornerRadii: radii, style: .continuous)
        let outline = box.corners == nil ? AnyShape(chrome.outline(in: direction, theme: box.panelTheme)) : AnyShape(shape)
        let isPinnable = box.profile.allowsPinning
        var resolved = chrome
        resolved.tint = native?.tint.map { SwiftUI.Color($0.resolvedHDR(in: environment)) }
        let reading = Reading(chrome: resolved, isNative: native != nil)
        let surface = content.clipShape(box.notch == nil ? outline : AnyShape(Rectangle())).modifier(
            SurfaceModifier(backing: .chrome(chrome, isNative: reading.isNative), outline: outline, elevation: nil))
        return surface.contentShape(shape).gesture(WindowDragGesture(), isEnabled: isPinnable).allowsWindowActivationEvents(isPinnable ? true : nil).containerShape(shape).environment(
            \.containerCornerRadii, radii
        ).onChange(of: box.layout(in: direction)) { layoutChanged() }.onChange(of: reading, initial: true) { _, next in report(next.chrome, next.isNative) }
    }
}

private final class RegionHostingView<Content: View>: NSHostingView<Content> {
    var acceptsFirstMouseClick = true
    var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { acceptsFirstMouseClick }

    override func hitTest(_ point: NSPoint) -> NSView? {
        hitRegion?(topLeftPoint(unsafe convert(point, from: superview)), CGRect(origin: .zero, size: bounds.size)) == false ? nil : super.hitTest(point)
    }
}

@MainActor final class PanelMount<Content: View> {
    let window: SurfacePanelWindow
    let observer: WindowObserver
    let input: FocusModalityTracker
    private let hosting: RegionHostingView<PanelRootView<Content>>
    private let shell: PanelShell
    private var observation: WindowObservation?
    private(set) var receiver: PanelDropReceiver?

    init(_ window: SurfacePanelWindow, box: PanelContentBox<Content>, root: (WindowObserver) -> PanelRootView<Content>, allowing hitRegion: @escaping @MainActor (CGPoint, CGRect) -> Bool) {
        (window.isReleasedWhenClosed, window.isOpaque, window.backgroundColor, window.animationBehavior, window.constrainsToVisibleFrame) = (false, false, .clear, .none, false)
        let (chrome, native) = box.chrome(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        (self.window, observer, input) = (window, .observing(window), .for(window))
        hosting = RegionHostingView(rootView: root(observer))
        hosting.hitRegion = hitRegion
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.autoresizingMask = [.width, .height]
        var untinted = chrome
        untinted.tint = nil
        shell = PanelShell(chrome: untinted, isNative: native != nil, hosting: hosting)
        shell.onCornersChange = { [weak box] corners in box?.corners = corners }
    }

    // --- [MEASURING]

    var idealSize: CGSize { hosting.intrinsicContentSize }

    // --- [CONFIGURING]

    func configure(for profile: PanelProfile, ignoringPointer ignoresPointer: Bool) {
        window.assign(profile.styleMask, to: \.styleMask)
        window.assign(profile.level, to: \.level)
        window.assign(profile.collectionPolicy, to: \.collectionBehavior)
        window.assign(profile.keyFocus != .never, to: \.allowsKeyFocus)
        window.assign(profile.keyFocus != .whenShown, to: \.becomesKeyOnlyIfNeeded)
        window.assign(profile.allowsMainWindow, to: \.allowsMainFocus)
        window.assign(ignoresPointer, to: \.ignoresMouseEvents)
        window.assign(profile.hidesOnDeactivate, to: \.hidesOnDeactivate)
        window.assign(profile.worksWhenModal, to: \.worksWhenModal)
        window.assign(profile.allowsInactiveToolTips, to: \.allowsToolTipsWhenApplicationIsInactive)
        window.assign(profile.prefersMouseMovedEvents, to: \.acceptsMouseMovedEvents)
        window.assign(profile.chrome.hasShadow, to: \.hasShadow)
        hosting.acceptsFirstMouseClick = profile.usesFirstMouse
    }

    func apply(_ chrome: PanelChromeConfiguration, isNative: Bool) {
        shell.apply(chrome, isNative: isNative)
        observer.synchronize()
        window.refreshShadow()
    }

    func install(_ handling: PanelDropReceiver.Handling, for types: [NSPasteboard.PasteboardType], creating create: (CGRect) -> PanelDropReceiver) {
        let target = receiver ?? create(shell.bounds)
        receiver = target
        shell.content.addSubview(target, positioned: .above, relativeTo: nil)
        target.install(handling, for: types)
    }

    func attach(_ receive: @escaping @MainActor (WindowEvent) -> Void) {
        observation = WindowObservation(observer) { event, _ in receive(event) }
        window.contentView = shell
        observer.synchronize()
    }

    // --- [POINTER]

    func admitsPointer(at point: CGPoint, where admits: (CGPoint, CGRect) -> Bool) -> Bool {
        let local = hosting.topLeftPoint(hosting.convert(window.convertPoint(fromScreen: point), from: nil))
        return window.frame.contains(point) && admits(local, CGRect(origin: .zero, size: hosting.bounds.size))
    }

    // --- [ENDING]

    func dismissSheet() { window.attachedSheet?.abort() }

    func retire() {
        observation = nil
        (window.onLayout, window.onClickOutsideTextInput, window.inheritActivation, window.acceptsPress, window.onEscapeKey) = (nil, nil, nil, nil, nil)
        window.retireEscapeActions()
        shell.onCornersChange = nil
        hosting.hitRegion = nil
        receiver.take()?.finishDrag()
        shell.detachContent()
        window.assign(window.contentView === shell ? .some(nil) : nil, to: \.contentView)
    }
}

final class PanelShell: NSView {
    private var chrome: PanelChromeConfiguration
    private(set) var glass: NSGlassEffectView?
    private var followSize: (@MainActor () -> Void)?
    var onCornersChange: (@MainActor (SurfaceCornerRadii?) -> Void)?
    let content: NSView
    private lazy var outlineMask = CAShapeLayer()

    init(chrome: PanelChromeConfiguration, isNative: Bool, hosting: NSView) {
        (self.chrome, content) = (chrome, NSView(frame: hosting.frame))
        super.init(frame: content.frame)
        content.addSubview(hosting)
        apply(chrome, isNative: isNative)
    }

    required init?(coder _: NSCoder) { nil }

    // --- [HOSTING]

    private var panel: SurfacePanelWindow? { unsafe window as? SurfacePanelWindow }

    func apply(_ chrome: PanelChromeConfiguration, isNative: Bool) {
        self.chrome = chrome
        let refresh: @MainActor () -> Void = { [weak self] in self?.invalidateCornerConfiguration() }
        followSize = chrome.cornersDependOnSize ? refresh : nil
        host(in: isNative ? glass ?? NSGlassEffectView() : nil)
        glass?.style = chrome.glassStyle ?? .regular
        glass?.effectIsInteractive = chrome.isInteractive == true
        glass?.tintColor = chrome.tint.map { NSColor($0) }
        invalidateCornerConfiguration()
        needsLayout = true
    }

    func detachContent() {
        let filling: NSView = glass ?? content
        glass?.contentView = nil
        filling.removeFromSuperview()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).flatMap { hit in hit !== content && hit.isDescendant(of: content) ? hit : nil } }

    override func viewWillMove(toWindow next: NSWindow?) {
        super.viewWillMove(toWindow: next)
        panel?.glassChanged(to: nil)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        panel?.glassChanged(to: glass)
        publishCorners()
    }

    private func host(in next: NSGlassEffectView?) {
        switch (glass, next) {
        case (let current?, let next?) where current === next: ()
        case (nil, nil) where (unsafe content.superview) === self: ()
        case (.some, _), (nil, _):
            let responder = FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder)
            detachContent()
            next?.contentView = content
            glass = next
            let filling: NSView = next ?? content
            filling.frame = bounds
            filling.autoresizingMask = [.width, .height]
            addSubview(filling, positioned: .below, relativeTo: nil)
            panel?.glassChanged(to: next)
            (unsafe window)?.restoreResponder(responder, requiringKey: false)
        }
    }

    // --- [CORNERS]

    override var cornerConfiguration: NSViewCornerConfiguration? { chrome.cornerConfiguration(in: bounds.size) }

    private var corners: SurfaceCornerRadii? {
        effectiveCornerRadii.map { radii in
            SurfaceCornerRadii(topLeft: max(0, radii.topLeft), topRight: max(0, radii.topRight), bottomLeft: max(0, radii.bottomLeft), bottomRight: max(0, radii.bottomRight))
        }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        followSize?()
    }

    override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        publishCorners()
    }

    override func layout() {
        super.layout()
        updateOutline()
    }

    private func publishCorners() {
        updateOutline()
        onCornersChange?(corners)
        panel?.refreshShadow()
    }

    private func updateOutline() { glass?.follow(corners?.resolved(in: .leftToRight) ?? RectangleCornerRadii(), masking: outlineMask) }
}

struct HostedContent<Content: View>: View {
    @MainActor @Observable fileprivate final class Source {
        var shown: (content: Content, environment: EnvironmentValues)

        init(_ content: Content, environment: EnvironmentValues) { shown = (content, environment) }
    }

    private let source: Source

    init(_ content: Content, environment: EnvironmentValues) { source = Source(content, environment: environment) }

    var body: some View {
        let (content, environment) = source.shown
        content.environment(\.self, environment)
    }

    func update(_ content: Content, environment: EnvironmentValues, transaction: Transaction) { withTransaction(transaction) { source.shown = (content, environment) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSView { func topLeftPoint(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - bounds.minX, y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y) } }

extension NSWindow { fileprivate func abort() { sheetParent?.endSheet(self, returnCode: .abort) } }

extension NSGlassEffectView {
    fileprivate func follow(_ corners: RectangleCornerRadii, masking mask: CAShapeLayer) {
        let radii = [corners.topLeading, corners.topTrailing, corners.bottomLeading, corners.bottomTrailing]
        let radius = radii.min() ?? 0
        CATransaction.withoutActions {
            assign(radius, to: \.cornerRadius)
            mask.frame = CGRect(origin: .zero, size: bounds.size)
            mask.path = UnevenRoundedRectangle(cornerRadii: isFlipped ? corners : corners.upsideDown, style: .continuous).path(in: mask.frame).cgPath
            layer?.mask = radii.max() == radius ? nil : mask
        }
    }
}

extension RectangleCornerRadii { fileprivate var upsideDown: Self { Self(topLeading: bottomLeading, bottomLeading: topLeading, bottomTrailing: topTrailing, topTrailing: bottomTrailing) } }

extension EnvironmentValues {
    @Entry public var panelAvailableSize: CGSize?
    @Entry public var panelPin: Binding<Bool>?
    @Entry public var panelPresentation: Binding<Bool>?
    @Entry public var dismissPanel: DismissPanelAction?
}

extension NSHostingView {
    func update<Hosted: View>(_ content: Hosted, environment: EnvironmentValues, transaction: Transaction) where Content == HostedContent<Hosted> {
        rootView.update(content, environment: environment, transaction: transaction)
        switch (transaction.animation, transaction.disablesAnimations) {
        case (.some, false): layoutSubtreeIfNeeded()
        case (.some, true): ()
        case (nil, _): ()
        }
    }
}
