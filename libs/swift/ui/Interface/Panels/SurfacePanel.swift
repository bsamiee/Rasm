internal import Algorithms
public import AppKit
internal import DequeModule
public import Desktop
internal import Observation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private final class Showing: Equatable {
    var returning: PanelReturn
    var anchor: PanelAnchorWatch?
    var input: PanelInput?
    var pin: NotchSurfacePin?
    var reservation: Overlay.Hold?
    var dismissed: (@MainActor (DismissReason) -> Void)?
    var afterward: Deque<@MainActor () -> Void> = []

    init(returning: PanelReturn = PanelReturn()) { self.returning = returning }

    nonisolated static func == (lhs: Showing, rhs: Showing) -> Bool { lhs === rhs }

    func detach() { (anchor, input) = (nil, nil) }

    func releasePin() { pin.take()?.invalidate() }

    func reserveQueue(_ isHeld: Bool, in overlays: OverlayController) { reservation = isHeld ? reservation.take() ?? overlays.reserve(.notch, priority: .max) : nil }

    func finish(_ reason: DismissReason) {
        dismissed.take()?(reason)
        sequence(state: self) { $0.afterward.popFirst() }.forEach { $0() }
    }
}

@MainActor @Observable public final class SurfacePanel<Content: View> {
    private enum Phase {
        case hidden
        case presented(Showing)
        case leaving(Showing, DismissReason)
        case hiding(Showing, DismissReason, pending: (opening: Opening, request: UInt)?)
    }

    private var presentation: (showing: Showing?, active: Showing?, leaving: Showing?, pending: (opening: Opening, request: UInt)?, isClosing: Bool) {
        switch phase {
        case .hidden: (nil, nil, nil, nil, false)
        case .presented(let owner): (owner, owner, nil, nil, false)
        case .leaving(let owner, _): (owner, nil, owner, nil, true)
        case .hiding(let owner, _, let pending): (owner, nil, nil, pending, true)
        }
    }

    private enum Event {
        case presentation(Bool)
        case pin(Bool)
        case profile(PanelProfile)
        case theme, screen
        case retiring(DismissReason)
        case failedOpening(Opening?)
        case notch(NotchBehavior?)
        case focus(FocusInputEvent?)
        case keyboard
        case scroll(WheelEvent?, CGPoint)
    }

    private func handle(_ event: Event) {
        switch (phase, event) {
        case (.presented, .presentation(false)), (.hiding(_, _, .some), .presentation(false)): dismiss()
        case (.hidden, .presentation(true)), (.leaving, .presentation(true)), (.hiding(_, _, nil), .presentation(true)): show()
        case (_, .pin(let value)) where value != box.isPinned:
            box.isPinned = value
            reconfigure(refitting: true)
            didChangePin?(value)
            onPinChanged?(value)
        case (_, .profile(let updated)) where updated != profile:
            let previous = exchange(&box.profile, with: updated)
            let layout = previous.constrainToVisibleFrame != updated.constrainToVisibleFrame || previous.sizing != updated.sizing
            let notch = previous.ignoresMouseEvents != updated.ignoresMouseEvents || previous.notchPresentation != updated.notchPresentation
            reconfigure(refitting: layout || box.notch != nil && notch)
        case (_, .theme) where host.offscreen != nil, (.presented, .screen) where box.notch == nil: refit()
        case (_, .retiring(.closed)): release()
        case (_, .failedOpening(.some)) where !isPresented && presentation.pending == nil: onPresentationChanged?(false)
        case (_, .notch(let next)) where box.notch != nil && box.notch !== next: stopNotch()
        case (.presented, .focus(let input?)) where input.modality == .pointer && mount?.window.isKeyWindow == true:
            let window = mount?.window
            switch window?.firstResponder {
            case let responder? where responder !== window && !(responder is any NSTextInputClient): window?.makeFirstResponder(nil)
            default: return
            }
        case (_, .keyboard) where profile.keyFocus != .never && profile.installsEditMenu:
            let app = NSApplication.shared
            let menu = app.mainMenu ?? NSMenu()
            menu.installEditMenu()
            app.assign(menu, to: \.mainMenu)
        case (.presented, .scroll(let event?, let point)): foldingNotch?.scroll(event, at: point)
        default: return
        }
    }

    private struct Source {
        enum Target {
            case placement(PanelPlacement)
            case view(@MainActor (CGRect) -> PanelPlacement)
            case control(@MainActor () -> NSControl?, anchor: PanelPlacement.StatusAnchor?)
        }

        var target: Target
        weak var anchor: NSView?
        var screen: NSScreen?
        var explicitSize: CGSize?
        var cascade: CGFloat = 0

        var fitsContent: Bool {
            switch target {
            case .placement(.notch): false
            case .placement, .view, .control: explicitSize == nil
            }
        }

        var standing: Self? {
            switch target {
            case .control(let control, _): Self(target: .control(control, anchor: nil))
            case .placement, .view: nil
            }
        }
    }

    private enum Candidate {
        case fitted(Source, PanelPlacementResolver.Fitting)
        case notch(Source, NotchBehavior, NotchBehavior.Placement)
    }

    private struct Opening {
        let source: Source
        var content: Content?
        var point: CGPoint?
        var input: FocusInputEvent?
    }

    public let overlays: OverlayController
    public private(set) var notchBehavior: NotchBehavior?
    private var phase = Phase.hidden
    private var mount: PanelMount<Content>?
    private var offscreenFrame: CGRect?

    @ObservationIgnored public var onPresented: (@MainActor () -> Void)?
    @ObservationIgnored public var onDismiss: (@MainActor (DismissReason) -> Void)?
    @ObservationIgnored public var onClickOutsideTextInput: (@MainActor () -> Void)?
    @ObservationIgnored public var onInteractiveDismissRequest: (@MainActor (DismissReason) -> Void)?
    @ObservationIgnored public var onPinChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored package var onPresentationChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored var didChangePin: (@MainActor (Bool) -> Void)?
    @ObservationIgnored var ignoresOutsideClick: (@MainActor (NSEvent) -> Bool)?
    @ObservationIgnored weak var focusOwner: NSWindow?

    let activityMonitor: RenderActivityMonitor
    private let box: PanelContentBox<Content>
    private let host: PanelHost
    private let animator = SurfaceTransitionAnimator()

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var fit = FittedSize()
    @ObservationIgnored private var fitting: PanelPlacementResolver.Fitting?
    @ObservationIgnored private var resize: Reference<CGRect>?
    @ObservationIgnored private var request: UInt = 0
    @ObservationIgnored private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public init(
        profile: PanelProfile = .popover, theme: Theme = .system, transitionConfiguration: SurfaceTransitionConfiguration? = nil, notchBehavior: NotchBehavior? = nil,
        overlays: OverlayController? = nil, host: PanelHost = .live, @ContentBuilder content: () -> Content? = { Content?.none }
    ) {
        activityMonitor = RenderActivityMonitor(
            initialState: RenderActivityState(staysAboveLockScreen: profile.staysAboveLockScreen, isWindowOccluded: true, requestedThrottleHz: profile.renderThrottleHz))
        self.notchBehavior = notchBehavior
        self.overlays = overlays ?? OverlayController(host: host)
        self.host = host
        box = PanelContentBox(content: content(), theme: theme, profile: profile, transition: transitionConfiguration)
        self.overlays.onCardsMoved = { [weak self] in self?.admitPointer() }
    }

    isolated deinit {
        animator.cancel()
        stopNotch()
        func retire(_ showing: Showing) {
            showing.detach()
            mount?.dismissSheet()
            showing.returning.perform(from: mount?.window, reason: .programmatic, activate: host.returnActivation)
            host.dismiss(mount?.window)
        }
        let finish: (() -> Void)?
        switch phase {
        case .hidden: finish = nil
        case .presented(let showing):
            retire(showing)
            finish = nil
        case .leaving(let showing, let reason), .hiding(let showing, let reason, _):
            retire(showing)
            finish = { showing.finish(reason) }
        }
        mount?.retire()
        activityMonitor.stopMonitoring()
        finish?()
    }

    // --- [CONFIGURATION]

    public var panelWindow: SurfacePanelWindow? { mount?.window }
    public var profile: PanelProfile { box.profile }
    public var frame: CGRect? { resize?.value ?? mount?.window.frame ?? offscreenFrame }

    var eventUptime: TimeInterval { host.uptime() }

    public var theme: Theme {
        get { box.theme }
        set {
            box.theme = newValue
            handle(.theme)
        }
    }

    public var onMonitoringFailure: (@MainActor (DesktopError) -> Void)? {
        get { activityMonitor.onFailure }
        set { activityMonitor.onFailure = newValue }
    }

    public var isPresented: Bool {
        get { presentation.active != nil }
        set { handle(.presentation(newValue)) }
    }

    public var isPinned: Bool {
        get { box.isPinned }
        set { handle(.pin(newValue)) }
    }

    var inheritedScope: WindowScope? {
        get { box.scope }
        set { box.scope = newValue }
    }

    private var activeProfile: PanelProfile { isPinned ? profile.pinned : profile }

    private var motionPolicy: Motion.Policy {
        max(host.offscreen == nil ? Motion.Policy(reducesMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) : .disabled, profile.motionPolicy, inheritedScope?.motionPolicy ?? .system)
    }

    private var direction: LayoutDirection {
        inheritedScope?.layoutDirection ?? (host.offscreen == nil && NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
    }

    private var transition: SurfaceTransitionConfiguration {
        var animation = SurfaceTransitionConfiguration.resolved(for: motionPolicy, scale: box.panelTheme.motion, configuration: box.transition)
        animation.anchor =
            switch (animation.anchor, source?.target) {
            case (let anchor?, _): anchor.physical(in: direction)
            case (nil, .control), (nil, .placement(.notch)), (nil, nil): .top
            default: nil
            }
        return animation
    }

    public func applyProfile(_ updated: PanelProfile) { handle(.profile(updated)) }

    private func reconfigure(refitting: Bool) {
        activityMonitor.follow(profile)
        configure()
        yieldKeyboard(when: profile.keyFocus == .never)
        let mounted = presentation.active
        let fitting = mounted.flatMap { _ in refitting ? source : nil }
        let changed = fitting.flatMap { candidate(for: $0) }.flatMap(accept)
        attachInput(to: changed == nil ? mounted : presentation.active)
    }

    public func installDragOverlay(
        for types: [NSPasteboard.PasteboardType], accepts: @escaping @MainActor (any NSDraggingInfo) -> NSDragOperation, updates: (@MainActor (any NSDraggingInfo) -> NSDragOperation)? = nil,
        onEnd: (@MainActor (_ sequence: Int, _ accepted: Bool) -> Void)? = nil, performs: @escaping @MainActor (any NSDraggingInfo) -> Bool
    ) {
        mountWindow()?.install(PanelDropReceiver.Handling(accepts: accepts, updates: updates, performs: performs, onEnd: onEnd), for: types) { [weak self] frame in
            PanelDropReceiver(frame: frame) {
                self?.foldingNotch?.acquirePin()
            } refreshPointer: {
                self?.followPointer()
            }
        }
    }

    private func configure() { mount?.configure(for: activeProfile, ignoringPointer: ignoresPointer) }

    private func yieldKeyboard(when requested: Bool = true) {
        switch mount?.window {
        case let window? where requested && window.isKeyWindow:
            let next = NSApp.isActive ? NSApp.orderedWindows.first { $0 !== window && $0.isVisible && $0.canBecomeKey } : nil
            presentation.showing?.releasePin()
            next?.makeKey() ?? NSApp.deactivate()
        case .some, nil: return
        }
    }

    // --- [PLACEMENT]

    @discardableResult public func prepare(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, cascade: CGFloat = 0) -> CGRect? {
        resolved(placement, size: size, referenceScreen: referenceScreen, cascade: cascade).flatMap { candidate(for: $0) }.flatMap(accept)
    }

    func prepare(below control: @escaping @MainActor () -> NSControl?) {
        source = Source(target: .control(control, anchor: nil))
        refit()
    }

    func updateContent(_ content: () -> Content, at placement: PanelPlacement, moved: Bool) -> Bool {
        switch phase {
        case .presented(let showing) where !moved:
            let current = startRequest()
            let next = content()
            switch phase {
            case .presented(showing) where request == current:
                box.shown = next
                return true
            case .hidden, .presented, .leaving, .hiding: return false
            }
        default: return show(at: placement, content: content)
        }
    }

    @discardableResult public func updateFrame(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, cascade: CGFloat = 0) -> CGRect? {
        frame.flatMap { _ in prepare(at: placement, size: size, referenceScreen: referenceScreen, cascade: cascade) }
    }

    public func order(_ place: NSWindow.OrderingMode, relativeTo otherWindowNumber: Int) { mount?.window.order(place, relativeTo: otherWindowNumber) }

    @discardableResult func refit(pressedAt point: CGPoint? = nil) -> CGRect? { source.flatMap { candidate(for: $0, pressedAt: point) }.flatMap(accept) }

    private func resolved(_ placement: PanelPlacement, size: CGSize?, referenceScreen: NSScreen?, cascade: CGFloat) -> Source? {
        let size = size.flatMap { $0.isPositiveFinite ? $0 : nil }
        switch placement {
        case .beside(let view, let edge, let alignment, let margin, let flips):
            let target = Source.Target.view { .anchored(rect: $0, edge: edge, alignment: alignment, margin: margin, flipIfOverflow: flips) }
            return Source(target: target, anchor: view, explicitSize: size, cascade: cascade)
        case .cursor(nil, let offset):
            let cursor = host.pointerLocation?() ?? (host.offscreen == nil ? NSEvent.mouseLocation : nil)
            return cursor.map { Source(target: .placement(.cursor(at: $0, offset: offset)), screen: referenceScreen, explicitSize: size, cascade: cascade) }
        case .notch: return Source(target: .placement(placement), screen: referenceScreen ?? (isPresented ? source?.screen : nil), explicitSize: size)
        case .frame(let frame): return Source(target: .placement(placement), screen: referenceScreen, explicitSize: frame.size, cascade: cascade)
        case .screen, .cursor, .anchored: return Source(target: .placement(placement), screen: referenceScreen, explicitSize: size, cascade: cascade)
        }
    }

    private func candidate(for request: Source, pressedAt point: CGPoint? = nil) -> Candidate? {
        let layout = box.layout(in: direction)
        func fitted(_ placement: PanelPlacement, on screen: NSScreen?) -> PanelPlacementResolver.Fitting? {
            PanelPlacementResolver.fitting(
                placement, referenceScreen: screen, direction: layout.direction, constrained: profile.constrainToVisibleFrame, offscreen: host.offscreen, cascade: request.cascade)
        }

        var source = request
        let fitting: PanelPlacementResolver.Fitting?
        switch request.target {
        case .placement(.notch(let choice, let bleed)):
            let behavior = notchBehavior ?? NotchBehavior(uptime: host.uptime)
            return behavior.placement(on: choice, reference: request.screen, size: request.explicitSize, bleed: bleed, profile: profile, layout: layout, host: host).map { placement in
                .notch(request, behavior, placement)
            }
        case _ where isPinned && isPresented: fitting = frame.map { PanelPlacementResolver.detached($0, availableSize: box.availableSize, offscreen: host.offscreen) }
        case .control(let control, var anchor):
            fitting = PanelPlacementResolver.below(control(), retaining: &anchor, pressedAt: point, margin: layout.statusItemMargin)
            source.target = .control(control, anchor: anchor)
        case .view(let placement):
            fitting = request.anchor.flatMap { view in (unsafe view.window).flatMap { window in fitted(placement(window.convertToScreen(view.convert(view.bounds, to: nil))), on: window.screen) } }
        case .placement(let placement): fitting = fitted(placement, on: request.screen)
        }
        return fitting.flatMap { $0.frame(source.explicitSize ?? layout.fallbackSize).isFiniteNonEmpty ? .fitted(source, $0) : nil }
    }

    @discardableResult private func accept(_ candidate: Candidate) -> CGRect? {
        let current = request
        let previous = box.notch
        switch candidate {
        case .notch(let request, let behavior, _):
            (source, fitting) = (request, nil)
            carry(behavior)
        case .fitted(let request, let fitting):
            (source, self.fitting) = (request, fitting)
            carry(nil)
        }
        let mounted = current == request && (host.offscreen != nil || mountWindow() != nil)
        switch (request, candidate) {
        case (current, .notch(_, let behavior, let placement)) where mounted:
            behavior.accept(placement)
            frameNotch()
        case (current, .fitted(_, let fitting)) where mounted:
            let frame = fitting.frame(size(within: fitting.availableSize))
            switch request {
            case current where frame.isFiniteNonEmpty: applyFrame(frame)
            default: return nil
            }
        default: return nil
        }
        let attach: (@MainActor () -> Void)? =
            switch (request, presentation.active) {
            case (current, let showing?) where previous !== box.notch && mount != nil:
                {
                    self.box.notch?.startMonitoring(pointer: .owner)
                    self.attachInput(to: showing)
                }
            case (current, let showing?) where showing.input != nil: { self.followAnchor(of: showing) }
            case (_, _): nil
            }
        attach?()
        return frame.flatMap { current == request && $0.isFiniteNonEmpty ? $0 : nil }
    }

    private func followAnchor(of showing: Showing) {
        showing.anchor = (isPinned ? nil : source?.anchor).map { view in
            let panel = { @MainActor [weak self, weak showing, weak view] in self?.source?.anchor === view ? self?.presenting(showing) : nil }
            return PanelAnchorWatch(view, retaining: showing.anchor) {
                panel()?.refit()
            } closed: {
                panel()?.dismiss(reason: .closed, animated: false)
            }
        }
    }

    // --- [LAYOUT]

    private func size(within room: CGSize?) -> CGSize {
        measure(within: room)
        return source?.explicitSize ?? fit.value ?? box.panelTheme.panels.fallbackSize
    }

    private func measure(within room: CGSize?) {
        box.availableSize = room
        let ideal = source?.fitsContent == true ? mount?.idealSize : nil
        let isWhole = !profile.sizing.keepsTallestHeight && ideal.map { $0 == $0.capped(to: room) } == true
        switch ideal {
        case let ideal? where ideal.isPositiveFinite:
            fit.follow(ideal, within: room ?? (mount?.window.screen ?? .main)?.frame.size, at: .seconds(host.uptime()), sizing: profile.sizing, currentHeight: isPresented ? frame?.height : 0)
        case .some, nil: fit = FittedSize()
        }
        box.isWhole = isWhole
    }

    @discardableResult private func fitContent() -> CGRect? {
        switch (source?.fitsContent, fitting, phase) {
        case (true?, let fitting?, .presented), (true?, let fitting?, .hidden):
            let previous = fit.value
            let size = size(within: fitting.availableSize)
            let detached = isPinned ? frame.map { PanelPlacementResolver.detached($0, availableSize: fitting.availableSize, offscreen: host.offscreen) } : nil
            return previous == fit.value ? nil : applyFrame((detached ?? fitting).frame(size))
        case (_, _, _): return nil
        }
    }

    @discardableResult private func applyFrame(_ frame: CGRect) -> CGRect? {
        defer { admitPointer() }
        switch mount?.window {
        case _ where !frame.isFiniteNonEmpty: return nil
        case let window? where (resize?.value ?? window.frame) != frame: move(window, to: frame)
        case .some: return frame
        case nil: offscreenFrame = frame
        }
        return frame
    }

    private func move(_ window: SurfacePanelWindow, to frame: CGRect) {
        let resizes = isPresented && source?.fitsContent == true && (resize != nil || window.frame.size != frame.size)
        let motion = box.panelTheme.motion
        switch resizes ? motion.animation(motion.panelResize, policy: motionPolicy, fallback: .cut) : nil {
        case let animation?:
            let next = Reference(frame)
            resize = next
            NSAnimationContext.animate(animation) {
                window.animator().setFrame(frame, display: false)
            } completion: { [weak self] in
                self?.resize = self?.resize.flatMap { $0 === next ? nil : $0 }
            }
        case nil where resize != nil:
            resize = nil
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                window.animator().setFrame(frame, display: false)
            }
        case nil: window.setFrame(frame, display: false)
        }
    }

    // --- [PRESENTATION]

    @discardableResult public func show(
        at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, cascade: CGFloat = 0, @ContentBuilder content: () -> Content? = { Content?.none }
    ) -> Bool {
        let current = startRequest()
        let next = request == current ? content() : nil
        let target = request == current ? resolved(placement, size: size, referenceScreen: referenceScreen, cascade: cascade) : nil
        return target.map { show(Opening(source: $0, content: next), for: current) } ?? false
    }

    @discardableResult func show(pressedAt point: CGPoint? = nil, input: FocusInputEvent? = nil) -> Bool {
        let prepared = source
        let current = startRequest()
        let target = isPresented ? source : (source ?? prepared).map { $0.standing ?? $0 }
        return target.map { show(Opening(source: $0, point: point, input: input), for: current) } ?? false
    }

    private func show(_ opening: Opening, for current: UInt) -> Bool {
        let proposal = current == request ? candidate(for: opening.source, pressedAt: opening.point) : nil
        switch (request, proposal, phase) {
        case (current, .some, .hiding(let showing, let reason, _)):
            phase = .hiding(showing, reason, pending: (opening, current))
            return true
        case (current, let candidate?, _):
            box.shown = opening.content ?? box.shown
            let fitted = current == request ? accept(candidate) : nil
            switch (fitted, phase) {
            case (.some, .presented): return true
            case (.some, .hidden): begin(Showing(), input: opening.input)
            case (.some, .leaving(let showing, _)): begin(Showing(returning: showing.returning), input: opening.input)
            case (nil, _), (_, .hiding): return false
            }
            return current == request && isPresented
        default: return false
        }
    }

    private func startRequest() -> UInt {
        request &+= 1
        let current = request
        switch phase {
        case .leaving(let showing, let reason) where reason == .closed || showing.dismissed != nil || !showing.afterward.isEmpty:
            animator.cancel()
            finish(showing, reason: reason)
            return current
        default: return current
        }
    }

    private func begin(_ showing: Showing, input: FocusInputEvent?) {
        let window = mount?.window
        let keyboard = input.map { $0.modality != .pointer } ?? false
        phase = .presented(showing)
        fit.rest()
        box.controls = controls(for: showing)
        window?.presentationID = box.controls?.dismissal.presentationID
        var presented = activeProfile
        presented.keyFocus = profile.keyFocus == .whenNeeded && keyboard ? .whenShown : profile.keyFocus
        let animation = transition
        func current() -> SurfacePanel? { mount?.window === window ? presenting(showing) : nil }
        mount?.input.record(input)
        let binding: [@MainActor () -> Void] =
            window.map { window in [{ self.configure() }, { self.host.bindSpace(window) }, { self.box.notch?.startMonitoring(pointer: .owner) }, { self.takeKeyboard(for: showing, from: window) }] }
            ?? []
        let opening: [@MainActor () -> Void] = [
            { self.activateApplication(for: showing) }, { self.attachInput(to: showing) }, { showing.reserveQueue(self.foldingNotch?.stage == .open, in: self.overlays) },
            { self.animator.stage(window, for: animation) }, { self.host.present(window, presented) }, { self.mount?.observer.synchronize() }, { self.observeActivity() },
            { self.onPresentationChanged?(true) }, { self.animateOpening(of: showing, with: animation) }
        ]
        (binding + opening).lazy.prefix { _ in current() != nil }.forEach { $0() }
        current()?.handle(.focus(input))
    }

    private func takeKeyboard(for showing: Showing, from window: SurfacePanelWindow) {
        let owner = (focusOwner ?? NSApp?.keyWindow).flatMap { $0 !== window && $0.isKeyWindow ? $0 : nil }
        handle(.keyboard)
        showing.returning.capture(profile.keyFocus == .never ? nil : owner)
    }

    private func activateApplication(for showing: Showing) {
        let previous = profile.activatesApplication && showing.returning.application == nil ? host.activateApplication() : nil
        showing.returning.inherit(previous)
    }

    private func animateOpening(of showing: Showing, with transition: SurfaceTransitionConfiguration) {
        animator.animate(window: mount?.window, phase: .opening, configuration: transition, activity: activityMonitor.activity) { [weak self] in self?.presenting(showing)?.onPresented?() }
    }

    @discardableResult private func observeActivity() -> WindowObserver? {
        switch mount {
        case let mount?:
            mount.window.refreshShadow()
            activityMonitor.attach(to: mount.observer, onActivity: animator.updateActivity)
            activityMonitor.startMonitoring()
            return mount.observer
        case nil: return nil
        }
    }

    private func controls(for showing: Showing) -> PanelControls {
        let presented = { @MainActor [weak self, weak showing] in self?.presenting(showing) }
        return PanelControls(
            presentation: Binding(get: { presented() != nil }, set: { presented()?.isPresented = $0 }), pin: Binding(get: { presented()?.isPinned == true }, set: { presented()?.isPinned = $0 }),
            dismissal: DismissPanelAction { [weak showing] next in
                showing?.afterward.append(contentsOf: [next].compacted())
                presented()?.dismiss()
            })
    }

    // --- [DISMISSAL]

    public func dismiss(reason: DismissReason = .programmatic, animated: Bool = true) {
        request &+= 1
        switch phase {
        case .presented(let showing): leave(showing, reason: reason, animated: animated)
        case .leaving(let showing, let original) where reason == .closed || !animated:
            animator.cancel()
            finish(showing, reason: original, interruptedBy: reason)
        case .hiding(let showing, let original, let pending):
            phase = .hiding(showing, original, pending: nil)
            handle(.retiring(reason))
            handle(.failedOpening(pending?.opening))
        case .hidden, .leaving: handle(.retiring(reason))
        }
    }

    public func dismiss(then next: @escaping @MainActor () -> Void) {
        switch presentation.showing {
        case nil: next()
        case let showing?:
            showing.afterward.append(next)
            dismiss()
        }
    }

    private func leave(_ showing: Showing, reason: DismissReason, animated: Bool) {
        let unpinned = isPinned ? [didChangePin, onPinChanged] : []
        showing.dismissed = onDismiss
        phase = .leaving(showing, reason)
        box.isPinned = false
        mount?.window.assign(true, to: \.ignoresMouseEvents)
        mount?.window.retireEscapeActions()
        showing.detach()
        switch (resize, mount?.window) {
        case (let resize?, let window?): move(window, to: resize.value)
        case (_, _): resize = nil
        }
        stopNotch()
        ([onPresentationChanged] + unpinned).lazy.prefix { _ in self.presentation.leaving === showing }.forEach { $0?(false) }
        let closing = presentation.leaving === showing ? animator : nil
        closing?.animate(window: mount?.window, phase: .closing, configuration: animated ? transition : .instant, activity: activityMonitor.activity) { [weak self] in
            self?.finish(showing, reason: reason)
        }
    }

    @discardableResult private func finish(_ showing: Showing, reason: DismissReason, interruptedBy interruption: DismissReason? = nil) -> Bool {
        switch phase {
        case .leaving(showing, _):
            let retiring = mount
            phase = .hiding(showing, reason, pending: nil)
            box.shown = nil
            activityMonitor.stopMonitoring()
            activityMonitor.setOccluded(true)
            retiring?.dismissSheet()
            handle(.retiring(interruption == .closed ? .closed : reason))
            showing.returning.perform(from: retiring?.window, reason: reason, activate: host.returnActivation)
            host.dismiss(retiring?.window)
            showing.finish(reason)
            let pending = presentation.pending
            phase = .hidden
            let failed = pending.flatMap { show($0.opening, for: $0.request) ? nil : $0.opening }
            handle(.failedOpening(failed))
            return true
        case .hidden, .presented, .leaving, .hiding: return false
        }
    }

    private func release() {
        let retiring = mount.take()
        fitting = nil
        source = source?.standing
        (fit, offscreenFrame, resize, box.corners, box.availableSize) = (FittedSize(), nil, nil, nil, nil)
        carry(nil)
        retiring?.retire()
    }

    // --- [WINDOW]

    @discardableResult private func mountWindow() -> PanelMount<Content>? {
        let current = request
        let window = mount == nil && host.offscreen == nil ? host.makeWindow(profile) : nil
        let created = window.flatMap { window in
            mount == nil && current == request ? PanelMount(window, box: box, root: rootView) { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false } : nil
        }
        switch (mount, created) {
        case (nil, let next?) where current == request:
            attach(next)
            return mount
        case (let existing, _): return existing
        }
    }

    private func attach(_ next: PanelMount<Content>) {
        mount = next
        let window = next.window
        let panel = { @MainActor [weak self, weak next] in next != nil && self?.mount === next ? self : nil }
        window.onClickOutsideTextInput = { panel()?.onClickOutsideTextInput?() }
        window.inheritActivation = { application in panel()?.presentation.showing?.returning.inherit(application) }
        window.acceptsPress = { event in panel()?.foldingNotch?.acceptsPress(event) ?? true }
        window.onEscapeKey = { panel()?.handleEscape() ?? false }
        window.onLayout = { panel()?.fitContent() }
        next.attach { event in panel()?.receive(event) }
        panel()?.configure()
    }

    private func rootView(observing observer: WindowObserver) -> PanelRootView<Content> {
        let current = { @MainActor [weak self, weak observer] in observer.flatMap { self?.mount?.observer === $0 ? self : nil } }
        return PanelRootView(
            box: box, overlays: overlays, activityMonitor: activityMonitor, windowObserver: observer, onChromeChange: { chrome, isNative in current()?.mount?.apply(chrome, isNative: isNative) },
            onLayoutChange: { current()?.refit() }, onEditingRegionChange: { region in current()?.mount?.window.editingRegion = region })
    }

    private func handleEscape() -> Bool {
        switch (mount?.window, phase) {
        case (let window?, .presented(let showing)):
            overlays.handlesEscape(in: window) || presentation.active !== showing || mount?.window !== window || (profile.dismissal.dismissOnEscape && requestInteractiveDismiss(.escape))
                || profile.dismissal.consumesUnhandledEscape
        case (_, _): false
        }
    }

    // --- [OBSERVATION]

    private func presenting(_ showing: Showing?) -> SurfacePanel? { showing != nil && presentation.active === showing ? self : nil }

    @discardableResult private func attachInput(to candidate: Showing?) -> PanelInput? {
        switch candidate {
        case let showing? where mount != nil && presenting(showing) != nil:
            let current = { @MainActor [weak self, weak showing] in self?.presenting(showing) }
            let motion: NSEvent.EventTypeMask = tracksPointer ? [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel] : []
            let clicks: NSEvent.EventTypeMask = activeProfile.dismissal.dismissOnOutsideClick ? [.leftMouseDown, .rightMouseDown, .otherMouseDown] : []
            let input = showing.input ?? PanelInput()
            showing.input = input
            let followsFocus = activeProfile.dismissal.dismissOnResignKey || foldingNotch != nil
            input.follow(motion.union(clicks), followsFocus: followsFocus) { event in
                current()?.track(event)
            } resigned: { window in
                current()?.childResigned(window)
            }
            followAnchor(of: showing)
            admitPointer()
            return input
        case .some, nil: return nil
        }
    }

    private func track(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: dismiss(forClick: event)
        case .leftMouseDragged: admitPointer()
        case .scrollWheel: handle(.scroll(WheelEvent(event), event.screenLocation))
        default: followPointer()
        }
    }

    private func receive(_ event: WindowEvent) {
        switch (event, phase, mount?.window) {
        case (.willClose, _, _): dismiss(reason: .closed, animated: false)
        case (.becameKey, .presented(let showing), _):
            showing.input?.keepFocus()
            showing.pin = showing.pin ?? foldingNotch?.acquirePin()
        case (.resignedKey, .presented(let showing), _): checkFocus(of: showing)
        case (.willMove, .presented, _) where profile.allowsPinning: isPinned = true
        case (.didEndSheet, .presented, _): frameNotch()
        case (.screenParametersChanged, .presented, _), (.changedBackingProperties, .presented, _): handle(.screen)
        case (.activeSpaceChanged, .presented(let showing), let window?), (.changedScreen, .presented(let showing), let window?):
            host.bindSpace(window)
            presenting(showing)?.admitPointer()
        default: return
        }
    }

    private func containsWindow(_ target: NSWindow) -> Bool { mount.map { mount in mount.window.owns(target) || overlays.owns(target, from: mount.window) } ?? false }

    private func dismiss(forClick event: NSEvent) {
        let inside = event.window.map(containsWindow) == true
        requestInteractiveDismiss(inside || ignoresOutsideClick?(event) == true ? nil : .outsideClick)
    }

    private func childResigned(_ window: NSWindow) { checkFocus(of: presentation.active.flatMap { window !== mount?.window && containsWindow(window) ? $0 : nil }) }

    private func checkFocus(of showing: Showing?) { showing?.input?.checkFocus { [weak self, weak showing] in self?.loseFocus(of: showing) } }

    @discardableResult private func loseFocus(of showing: Showing?) -> Bool {
        switch mount?.window {
        case let window? where presenting(showing) != nil && !window.isKeyWindow && window.attachedSheet == nil && NSApp.keyWindow.map(containsWindow) != true:
            showing?.releasePin()
            return requestInteractiveDismiss(.resignedKey)
        case .some, nil: return false
        }
    }

    @discardableResult private func requestInteractiveDismiss(_ cause: DismissReason?) -> Bool {
        cause.map { reason in
            switch (phase, foldingNotch) {
            case (.presented, _) where mount?.window.attachedSheet != nil || reason == .resignedKey && !activeProfile.dismissal.dismissOnResignKey: return false
            case (.presented(let showing), let notch?):
                let wasExpanded = notch.isExpanded
                showing.releasePin()
                notch.close()
                yieldKeyboard()
                return wasExpanded
            case (.presented, nil):
                (onInteractiveDismissRequest ?? { self.dismiss(reason: $0) })(reason)
                return true
            case (.hidden, _), (.leaving, _), (.hiding, _): return false
            }
        } ?? false
    }

    // --- [HIT_TESTING]

    private var ignoresPointer: Bool { presentation.isClosing || profile.ignoresMouseEvents }

    private var hasRegion: Bool { hitRegion != nil || box.notch != nil || profile.takesClicksOnCardsAlone }
    private var tracksPointer: Bool { !profile.ignoresMouseEvents && hasRegion }

    public func setHitRegion(_ predicate: (@MainActor (CGPoint, CGRect) -> Bool)?) {
        let tracked = tracksPointer
        hitRegion = predicate
        switch phase {
        case .presented(let showing) where tracksPointer != tracked: attachInput(to: showing)
        case .presented, .hidden, .leaving, .hiding: admitPointer()
        }
    }

    public func contains(_ localPoint: CGPoint) -> Bool {
        frame.map { frame in
            let bounds = CGRect(origin: .zero, size: frame.size)
            return isPresented && !ignoresPointer && bounds.contains(localPoint) && allowsPointer(at: localPoint, in: bounds)
        } ?? false
    }

    private func allowsPointer(at point: CGPoint, in bounds: CGRect) -> Bool {
        let isInOutline =
            box.notch.map { $0.isDrawn && $0.scene.contains(point, in: $0.stage, of: $0.envelope) } ?? box.corners.map { corners in
                UnevenRoundedRectangle(cornerRadii: corners.resolved(in: .leftToRight), style: .continuous).path(in: bounds).contains(point)
            } ?? true
        let isOnCard = !profile.takesClicksOnCardsAlone || overlays.hasCard(at: point)
        return isInOutline && isOnCard && (hitRegion?(point, bounds) ?? true)
    }

    private func followPointer() {
        let point = host.pointerLocation?() ?? NSEvent.mouseLocation
        let notch = isPresented ? foldingNotch : nil
        notch?.follow(point) { isOverOwnWindow(point) }
        admitPointer(at: point)
    }

    private func isOverOwnWindow(_ point: CGPoint) -> Bool {
        NSApp.window(withWindowNumber: NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)).map { $0 !== mount?.window && containsWindow($0) } ?? false
    }

    private func admitPointer(at point: CGPoint? = nil) {
        let mounted = mount
        let ignores =
            ignoresPointer || hasRegion && mounted?.window.attachedSheet == nil && mounted?.admitsPointer(at: point ?? host.pointerLocation?() ?? NSEvent.mouseLocation, where: allowsPointer) == false
        mounted?.window.assign(ignores, to: \.ignoresMouseEvents)
    }

    // --- [NOTCH]

    private var foldingNotch: NotchBehavior? { profile.ignoresMouseEvents || box.notch?.interaction.staysOpen == true ? nil : box.notch }

    @discardableResult private func carry(_ behavior: NotchBehavior?) -> Bool {
        let current = request
        let unchanged = box.notch === behavior && (behavior == nil || behavior?.onChange != nil)
        handle(.notch(behavior))
        switch (request, behavior) {
        case _ where unchanged: return true
        case (current, let next?):
            (box.notch, notchBehavior) = (next, next)
            next.onFailure = { [weak self] error in self?.onMonitoringFailure?(error) }
            next.onChange = { [weak self] in self?.frameNotch() }
        case (current, nil): box.notch = nil
        case (_, _): return false
        }
        return true
    }

    private func frameNotch() {
        let envelope = box.notch.flatMap { behavior in behavior.envelope.isFiniteNonEmpty ? behavior.envelope : nil }
        presentation.showing?.reserveQueue(envelope != nil && foldingNotch?.stage == .open, in: overlays)
        switch envelope {
        case let envelope? where mount?.window.attachedSheet == nil:
            measure(within: box.notch?.geometry.screenFrame.size)
            applyFrame(envelope)
        case .some, nil: admitPointer()
        }
    }

    private func stopNotch() {
        box.notch?.onChange = nil
        presentation.showing?.releasePin()
        presentation.showing?.reserveQueue(false, in: overlays)
        box.notch?.stopMonitoring()
        mount?.receiver?.finishDrag()
    }
}
