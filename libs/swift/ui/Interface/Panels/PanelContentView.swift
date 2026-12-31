public import AppKit
internal import ColorUI
internal import MemberwiseInit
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

@MainActor @Observable final class PanelContentBox<Content: View> {
    let standing: Content?
    let transition: SurfaceTransitionConfiguration?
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
        (standing, self.theme, self.profile, self.transition) = (content, theme, profile, transition)
    }

    var panelTheme: Theme { scope?.theme ?? theme }

    func chrome(reduceTransparency: Bool) -> (resolved: PanelChromeConfiguration, native: PanelChromeConfiguration?) {
        let theme = panelTheme
        let chrome = profile.chrome.resolved(in: theme)
        return (chrome, chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil)
    }
}

struct PanelRootView<Content: View>: View {
    let box: PanelContentBox<Content>
    let overlays: OverlayController
    let sleepGate: SurfaceSleepGate
    let windowObserver: WindowObserver
    let onChromeChange: @MainActor (PanelChromeConfiguration, _ isNative: Bool) -> Void
    let onDirectionChange: @MainActor () -> Void
    let onEditingRegionChange: @MainActor (CGRect?) -> Void

    var body: some View {
        let takesKey = box.profile.keyFocus == .whenShown
        let hosted = WindowRoot(overlays: overlays) { fitted }.frame(maxHeight: box.profile.sizing == .tallest ? .infinity : nil, alignment: .top).backgroundPreferenceValue(EditingRegionKey.self) {
            region in
            Color.clear.onGeometryChange(for: CGRect?.self) { proxy in
                region.map { proxy[$0] }
            } action: { frame in
                onEditingRegionChange(frame)
            }
        }
        let themed = hosted.modifier(PanelChrome(box: box, report: onChromeChange, directionChanged: onDirectionChange)).motionPolicy(box.profile.motionPolicy).environment(\.theme, box.panelTheme)
            .environment(\.surfaceGround, .unknown)
        let observed = themed.transformEnvironment(\.appearsActive) { isActive in isActive = isActive || !takesKey }.environment(\.renderActivity, sleepGate.activity).environment(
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
    let directionChanged: @MainActor () -> Void

    func body(content: Content) -> some View {
        let direction = environment.layoutDirection
        let (chrome, native) = box.chrome(reduceTransparency: environment.accessibilityReduceTransparency)
        let radii = box.corners?.resolved(in: direction) ?? chrome.resolvedCornerRadii(in: box.panelTheme, direction: direction)
        let shape = UnevenRoundedRectangle(cornerRadii: radii, style: .continuous)
        let outline = box.corners == nil ? AnyShape(chrome.outline(in: direction)) : AnyShape(shape)
        let isPinnable = box.profile.allowsPinning
        var resolved = chrome
        resolved.tint = native?.tint.map { SwiftUI.Color($0.resolvedHDR(in: environment)) }
        let reading = Reading(chrome: resolved, isNative: native != nil)
        let surface = content.clipShape(box.notch == nil ? outline : AnyShape(Rectangle())).modifier(
            SurfaceModifier(backing: .chrome(chrome, isNative: reading.isNative), outline: outline, elevation: nil))
        return surface.contentShape(shape).gesture(WindowDragGesture(), isEnabled: isPinnable).allowsWindowActivationEvents(isPinnable ? true : nil).containerShape(shape).environment(
            \.containerCornerRadii, radii
        ).onChange(of: direction) { directionChanged() }.onChange(of: reading, initial: true) { _, next in report(next.chrome, next.isNative) }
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
        window.contentView = shell
        observer.synchronize()
    }

    // --- [MEASURING]

    var idealSize: CGSize { hosting.intrinsicContentSize }

    // --- [CONFIGURING]

    func configure(for profile: PanelProfile, ignoringPointer ignoresPointer: Bool) {
        switch profile.styleMask {
        case window.styleMask: ()
        default: window.styleMask = profile.styleMask
        }
        window.level = profile.level
        window.collectionBehavior = profile.collectionPolicy
        window.allowsKeyFocus = profile.keyFocus != .never
        window.becomesKeyOnlyIfNeeded = profile.keyFocus != .whenShown
        window.allowsMainFocus = profile.allowsMainWindow
        self.ignoresPointer = ignoresPointer
        window.hidesOnDeactivate = profile.hidesOnDeactivate
        window.worksWhenModal = profile.worksWhenModal
        window.allowsToolTipsWhenApplicationIsInactive = profile.allowsInactiveToolTips
        window.acceptsMouseMovedEvents = profile.prefersMouseMovedEvents
        window.hasShadow = profile.chrome.hasShadow
        hosting.acceptsFirstMouseClick = profile.usesFirstMouse
    }

    func apply(_ chrome: PanelChromeConfiguration, isNative: Bool) {
        switch (shell.chrome, shell.glass != nil) {
        case (chrome, isNative): ()
        case (_, _):
            shell.apply(chrome, isNative: isNative)
            observer.synchronize()
            window.refreshShadow()
        }
    }

    func install(_ handling: PanelDropReceiver.Handling, for types: [NSPasteboard.PasteboardType], creating create: (CGRect) -> PanelDropReceiver) {
        switch receiver {
        case .some: ()
        case nil:
            let overlay = create(shell.bounds)
            receiver = overlay
            shell.content.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
        receiver?.install(handling, for: types)
    }

    func observe(_ receive: @escaping @MainActor (WindowEvent) -> Void) { observation = WindowObservation(observer) { event, _ in receive(event) } }

    // --- [POINTER]

    var ignoresPointer: Bool {
        get { window.ignoresMouseEvents }
        set {
            switch newValue {
            case window.ignoresMouseEvents: ()
            default: window.ignoresMouseEvents = newValue
            }
        }
    }

    func admitPointer(where admits: (CGPoint, CGRect) -> Bool) {
        let point = NSEvent.mouseLocation
        let local = hosting.topLeftPoint(hosting.convert(window.convertPoint(fromScreen: point), from: nil))
        ignoresPointer = !window.frame.contains(point) || !admits(local, CGRect(origin: .zero, size: hosting.bounds.size))
    }

    // --- [ENDING]

    func dismissSheet() {
        switch window.attachedSheet {
        case let sheet?: window.endSheet(sheet, returnCode: .abort)
        case nil: ()
        }
    }

    func retire() {
        observation = nil
        receiver?.finishDrag()
        (window.onLayout, window.onClickOutsideTextInput, window.inheritActivation, window.acceptsPress, window.onEscapeKey) = (nil, nil, nil, nil, nil)
        window.retireEscapeActions()
        shell.onCornersChange = nil
        shell.detachContent()
    }
}

private final class PanelShell: NSView {
    private(set) var chrome: PanelChromeConfiguration
    private(set) var glass: NSGlassEffectView?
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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        panel?.glassChanged(to: glass)
        publishCorners()
    }

    private func host(in next: NSGlassEffectView?) {
        switch (next, unsafe content.superview) {
        case (glass, .some): ()
        case (_, _):
            let responder = FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder)
            detachContent()
            next?.contentView = content
            glass = next
            let filling: NSView = next ?? content
            filling.frame = bounds
            filling.autoresizingMask = [.width, .height]
            addSubview(filling, positioned: .below, relativeTo: nil)
            panel?.glassChanged(to: next)
            restore(responder)
        }
    }

    private func restore(_ responder: NSView?) {
        switch (unsafe window, responder) {
        case (let window?, let view?) where FocusRestoreStack.unwrapResponder(window.firstResponder) !== view && FocusRestoreStack.canRestore(view, in: window, requireKeyWindow: false):
            window.makeFirstResponder(view)
        case (_, _): ()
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
        let previous = bounds.size
        super.setFrameSize(size)
        switch bounds.size {
        case previous: ()
        case _ where !chrome.cornersDependOnSize: ()
        default: invalidateCornerConfiguration()
        }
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

    private func updateOutline() {
        switch (glass, corners?.resolved(in: .leftToRight)) {
        case (let glass?, let corners?):
            let radius = min(corners.topLeading, corners.topTrailing, corners.bottomLeading, corners.bottomTrailing)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glass.cornerRadius = radius
            switch max(corners.topLeading, corners.topTrailing, corners.bottomLeading, corners.bottomTrailing) {
            case radius: glass.layer?.mask = nil
            default:
                let drawn = glass.isFlipped ? corners : corners.upsideDown
                outlineMask.frame = CGRect(origin: .zero, size: bounds.size)
                outlineMask.path = UnevenRoundedRectangle(cornerRadii: drawn, style: .continuous).path(in: outlineMask.frame).cgPath
                glass.layer?.mask = outlineMask
            }
            CATransaction.commit()
        case (let glass?, nil):
            glass.cornerRadius = 0
            glass.layer?.mask = nil
        case (nil, _): ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSView { func topLeftPoint(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - bounds.minX, y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y) } }

extension RectangleCornerRadii { fileprivate var upsideDown: Self { Self(topLeading: bottomLeading, bottomLeading: topLeading, bottomTrailing: topTrailing, topTrailing: bottomTrailing) } }

extension EnvironmentValues {
    @Entry public var panelAvailableSize: CGSize?
    @Entry public var panelPin: Binding<Bool>?
    @Entry public var panelPresentation: Binding<Bool>?
    @Entry public var dismissPanel: DismissPanelAction?
}
