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
    var lane: Overlay.Hold?
    var isHiding = false
    var dismissed: (@MainActor (DismissReason) -> Void)?
    var afterward: Deque<@MainActor () -> Void> = []

    init(returning: PanelReturn = PanelReturn()) { self.returning = returning }

    nonisolated static func == (lhs: Showing, rhs: Showing) -> Bool { lhs === rhs }

    func detach() { (anchor, input) = (nil, nil) }

    func releasePin() { pin.take()?.invalidate() }

    func holdLane(_ isHeld: Bool, in overlays: OverlayController) {
        switch (isHeld, lane == nil) {
        case (true, true): lane = overlays.reserve(.notch, priority: .max)
        case (false, _): lane = nil
        case (true, false): ()
        }
    }

    func finish(_ reason: DismissReason) {
        dismissed.take()?(reason)
        sequence(state: self) { $0.afterward.popFirst() }.forEach { $0() }
    }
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

        func presents(_ showing: Showing?) -> Bool { showing.map { self == .presented($0) } ?? false }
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
            default: explicitSize == nil
            }
        }

        var standing: Self? {
            switch target {
            case .control(let control, _): Self(target: .control(control, anchor: nil))
            default: nil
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

    let sleepGate: SurfaceSleepGate
    private let box: PanelContentBox<Content>
    private let host: PanelHost
    private let animator = SurfaceTransitionAnimator()

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var fit = FittedSize()
    @ObservationIgnored private var fitting: PanelPlacementResolver.Fitting?
    @ObservationIgnored private var resize: Reference<CGRect>?
    @ObservationIgnored private var request: UInt = 0
    @ObservationIgnored private var pending: (opening: Opening, request: UInt)?
    @ObservationIgnored private var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    public init(
        profile: PanelProfile = .popover, theme: Theme = .system, transitionConfiguration: SurfaceTransitionConfiguration? = nil, notchBehavior: NotchBehavior? = nil,
        overlays: OverlayController? = nil, host: PanelHost = .live, @ContentBuilder content: () -> Content? = { Content?.none }
    ) {
        sleepGate = SurfaceSleepGate(initialState: SurfaceSleepState(staysAboveLockScreen: profile.staysAboveLockScreen, isWindowOccluded: true, requestedThrottleHz: profile.renderThrottleHz))
        self.notchBehavior = notchBehavior
        self.overlays = overlays ?? OverlayController(host: host)
        self.host = host
        box = PanelContentBox(content: content(), theme: theme, profile: profile, transition: transitionConfiguration)
        self.overlays.onCardsMoved = { [weak self] in self?.admitPointer() }
    }

    isolated deinit {
        animator.cancel()
        stopNotch()
        switch phase {
        case .presented(let showing), .leaving(let showing, _):
            showing.detach()
            mount?.dismissSheet()
            showing.returning.perform(from: mount?.window, reason: .programmatic, activate: host.returnActivation)
            host.dismiss(mount?.window)
        case .hidden: ()
        }
        mount?.retire()
        sleepGate.stopMonitoring()
        switch phase {
        case .leaving(let showing, let reason): showing.finish(reason)
        case .hidden, .presented: ()
        }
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
            switch host.offscreen {
            case .some: refit()
            case nil: ()
            }
        }
    }

    public var onMonitoringFailure: (@MainActor (DesktopError) -> Void)? {
        get { sleepGate.onFailure }
        set { sleepGate.onFailure = newValue }
    }

    public var isPresented: Bool {
        get { phase.presents(phase.showing) }
        set {
            switch (newValue, isPresented || pending != nil) {
            case (true, false): show()
            case (false, true): dismiss()
            case (true, true), (false, false): ()
            }
        }
    }

    public var isPinned: Bool {
        get { box.isPinned }
        set {
            switch newValue {
            case box.isPinned: ()
            default:
                box.isPinned = newValue
                reconfigure()
                didChangePin?(newValue)
                onPinChanged?(newValue)
            }
        }
    }

    var inheritedScope: WindowScope? {
        get { box.scope }
        set {
            switch newValue {
            case _ where box.scope === newValue: ()
            default: box.scope = newValue
            }
        }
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

    public func applyProfile(_ updated: PanelProfile) {
        switch profile {
        case updated: ()
        case let previous:
            let layout = previous.constrainToVisibleFrame != updated.constrainToVisibleFrame || previous.sizing != updated.sizing
            let notch = previous.ignoresMouseEvents != updated.ignoresMouseEvents || previous.notchPresentation != updated.notchPresentation
            box.profile = updated
            reconfigure(refitting: layout || box.notch != nil && notch)
        }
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

    private func reconfigure(refitting: Bool = true) {
        sleepGate.follow(profile)
        configure()
        switch mount?.window {
        case let window? where profile.keyFocus == .never && window.isKeyWindow: yieldKeyboard(of: window)
        default: ()
        }
        switch phase {
        case .presented(let showing):
            switch source {
            case .some where refitting: refit()
            case .some, nil: ()
            }
            attachInput(to: showing)
        case .hidden, .leaving: ()
        }
    }

    private func configure() { mount?.configure(for: activeProfile, ignoringPointer: ignoresPointer) }

    private func yieldKeyboard(of window: NSWindow) {
        let next = NSApp.isActive ? NSApp.orderedWindows.first { $0 !== window && $0.isVisible && $0.canBecomeKey } : nil
        phase.showing?.releasePin()
        switch next {
        case let next?: next.makeKey()
        case nil: NSApp.deactivate()
        }
    }

    // --- [PLACEMENT]

    public func prepare(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, cascade: CGFloat = 0) {
        switch resolved(placement, size: size, referenceScreen: referenceScreen, cascade: cascade).flatMap({ candidate(for: $0) }) {
        case let candidate?: accept(candidate)
        case nil: ()
        }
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
            case .hidden, .presented, .leaving: return false
            }
        default: return show(at: placement, content: content)
        }
    }

    public func updateFrame(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, cascade: CGFloat = 0) {
        switch frame {
        case .some: prepare(at: placement, size: size, referenceScreen: referenceScreen, cascade: cascade)
        case nil: ()
        }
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
        switch (request, phase) {
        case (current, .presented(let showing)) where previous !== box.notch && mount != nil:
            box.notch?.startMonitoring(pointer: .owner)
            attachInput(to: showing)
        case (current, .presented(let showing)) where showing.input != nil: followAnchor(of: showing)
        default: ()
        }
        return frame.flatMap { current == request && $0.isFiniteNonEmpty ? $0 : nil }
    }

    private func followAnchor(of showing: Showing) {
        showing.anchor = (isPinned ? nil : source?.anchor).map { view in
            let panel = { @MainActor [weak self, weak showing, weak view] in self?.phase.presents(showing) == true && self?.source?.anchor === view ? self : nil }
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
        switch room {
        case box.availableSize: ()
        default: box.availableSize = room
        }
        let ideal = source?.fitsContent == true ? mount?.idealSize : nil
        let isWhole = !profile.sizing.keepsTallestHeight && ideal.map { $0 == $0.capped(to: room) } == true
        switch ideal {
        case let ideal? where ideal.isPositiveFinite:
            fit.follow(ideal, within: room ?? (mount?.window.screen ?? .main)?.frame.size, at: .seconds(host.uptime()), sizing: profile.sizing, currentHeight: isPresented ? frame?.height : 0)
        case .some, nil: fit = FittedSize()
        }
        switch isWhole {
        case box.isWhole: ()
        default: box.isWhole = isWhole
        }
    }

    private func fitContent() {
        switch (source?.fitsContent, fitting, phase) {
        case (true?, let fitting?, .presented), (true?, let fitting?, .hidden):
            let previous = fit.value
            let size = size(within: fitting.availableSize)
            switch fit.value {
            case previous: ()
            case .some, nil:
                let detached = isPinned ? frame.map { PanelPlacementResolver.detached($0, availableSize: fitting.availableSize, offscreen: host.offscreen) } : nil
                applyFrame((detached ?? fitting).frame(size))
            }
        case (_, _, _): ()
        }
    }

    private func applyFrame(_ frame: CGRect) {
        switch mount?.window {
        case _ where !frame.isFiniteNonEmpty: ()
        case let window? where (resize?.value ?? window.frame) != frame: move(window, to: frame)
        case .some: ()
        case nil: offscreenFrame = frame
        }
        admitPointer()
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
                switch self?.resize {
                case let active? where active === next: self?.resize = nil
                case .some, nil: ()
                }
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
        case (current, .some, .leaving(let showing, _)) where showing.isHiding:
            pending = (opening, current)
            return true
        case (current, let candidate?, _):
            switch opening.content {
            case let content?: box.shown = content
            case nil: ()
            }
            let fitted = current == request ? accept(candidate) : nil
            switch (fitted, phase) {
            case (.some, .presented): return true
            case (.some, .hidden): begin(Showing(), input: opening.input)
            case (.some, .leaving(let showing, _)): begin(Showing(returning: showing.returning), input: opening.input)
            case (nil, _): return false
            }
            return current == request && isPresented
        default: return false
        }
    }

    private func startRequest() -> UInt {
        request &+= 1
        let current = request
        switch phase {
        case .leaving(let showing, let reason) where !showing.isHiding && (reason == .closed || showing.dismissed != nil || !showing.afterward.isEmpty):
            animator.cancel()
            finish(showing, reason: reason)
        case .hidden, .presented, .leaving: ()
        }
        return current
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
        func whilePresented(_ perform: () -> Void) {
            switch phase {
            case .presented(showing) where mount?.window === window: perform()
            case .hidden, .presented, .leaving: ()
            }
        }
        switch input {
        case let input?: mount?.input.record(input)
        case nil: ()
        }
        switch window {
        case let window?:
            configure()
            whilePresented { host.bindSpace(window) }
            whilePresented { box.notch?.startMonitoring(pointer: .owner) }
            whilePresented { takeKeyboard(for: showing, from: window) }
        case nil: ()
        }
        whilePresented { activateApplication(for: showing) }
        whilePresented { attachInput(to: showing) }
        whilePresented { showing.holdLane(foldingNotch?.stage == .open, in: overlays) }
        whilePresented { animator.stage(window, for: animation) }
        whilePresented { host.present(window, presented) }
        whilePresented { mount?.observer.synchronize() }
        whilePresented { observeActivity() }
        whilePresented { onPresentationChanged?(true) }
        whilePresented { animateOpening(of: showing, with: animation) }
        switch (window, window?.firstResponder) {
        case (let window?, let responder?) where input != nil && !keyboard && phase == .presented(showing) && window.isKeyWindow && responder !== window && !(responder is any NSTextInputClient):
            window.makeFirstResponder(nil)
        case (_, _): ()
        }
    }

    private func takeKeyboard(for showing: Showing, from window: SurfacePanelWindow) {
        let owner = (focusOwner ?? NSApp?.keyWindow).flatMap { $0 !== window && $0.isKeyWindow ? $0 : nil }
        switch profile {
        case let profile where profile.keyFocus != .never && profile.installsEditMenu: NSApplication.shared.installEditMenu()
        default: ()
        }
        showing.returning.capture(profile.keyFocus == .never ? nil : owner)
    }

    private func activateApplication(for showing: Showing) {
        let previous = profile.activatesApplication && showing.returning.application == nil ? host.activateApplication() : nil
        showing.returning.inherit(previous)
    }

    private func animateOpening(of showing: Showing, with transition: SurfaceTransitionConfiguration) {
        animator.animate(window: mount?.window, phase: .opening, configuration: transition, activity: sleepGate.activity) { [weak self] in
            switch self?.phase {
            case .presented(showing)?: self?.onPresented?()
            case .some, nil: ()
            }
        }
    }

    private func observeActivity() {
        switch mount {
        case let mount?:
            mount.window.refreshShadow()
            sleepGate.attach(to: mount.observer, onActivity: animator.updateActivity)
            sleepGate.startMonitoring()
        case nil: ()
        }
    }

    private func controls(for showing: Showing) -> PanelControls {
        let presented = { @MainActor [weak self, weak showing] in self?.phase.presents(showing) == true ? self : nil }
        return PanelControls(
            presentation: Binding(get: { presented() != nil }, set: { presented()?.isPresented = $0 }), pin: Binding(get: { presented()?.isPinned == true }, set: { presented()?.isPinned = $0 }),
            dismissal: DismissPanelAction { [weak showing] next in
                switch (presented(), next) {
                case (let panel?, let next?): panel.dismiss(then: next)
                case (let panel?, nil): panel.dismiss()
                case (nil, let next?): showing?.afterward.append(next)
                case (nil, nil): ()
                }
            })
    }

    // --- [DISMISSAL]

    public func dismiss(reason: DismissReason = .programmatic, animated: Bool = true) {
        request &+= 1
        let cancelled = pending.take()
        switch phase {
        case .presented(let showing): leave(showing, reason: reason, animated: animated)
        case .leaving(let showing, let original) where !showing.isHiding && (reason == .closed || !animated):
            animator.cancel()
            finish(showing, reason: original, interruptedBy: reason)
        case .hidden, .leaving: release(for: reason)
        }
        switch cancelled {
        case .some where !isPresented && pending == nil: onPresentationChanged?(false)
        case .some, nil: ()
        }
    }

    public func dismiss(then next: @escaping @MainActor () -> Void) {
        switch phase.showing {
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
        default: ()
        }
        stopNotch()
        switch phase {
        case .leaving(showing, reason): onPresentationChanged?(false)
        case .hidden, .presented, .leaving: return
        }
        unpinned.lazy.prefix { _ in self.phase == .leaving(showing, reason) }.forEach { $0?(false) }
        switch phase {
        case .leaving(showing, reason):
            animator.animate(window: mount?.window, phase: .closing, configuration: animated ? transition : .instant, activity: sleepGate.activity) { [weak self] in
                self?.finish(showing, reason: reason)
            }
        case .hidden, .presented, .leaving: ()
        }
    }

    private func finish(_ showing: Showing, reason: DismissReason, interruptedBy interruption: DismissReason? = nil) {
        switch phase {
        case .leaving(showing, _) where !showing.isHiding:
            let retiring = mount
            showing.isHiding = true
            box.shown = nil
            sleepGate.stopMonitoring()
            sleepGate.setOccluded(true)
            retiring?.dismissSheet()
            release(for: interruption == .closed ? .closed : reason)
            showing.returning.perform(from: retiring?.window, reason: reason, activate: host.returnActivation)
            host.dismiss(retiring?.window)
            showing.finish(reason)
            phase = .hidden
            let reopened = pending.take().map { show($0.opening, for: $0.request) }
            let changed = reopened == false && !isPresented && pending == nil ? onPresentationChanged : nil
            changed?(false)
        case .hidden, .presented, .leaving: ()
        }
    }

    private func release(for reason: DismissReason) {
        switch reason {
        case .closed:
            let retiring = mount.take()
            fitting = nil
            source = source?.standing
            (fit, offscreenFrame, resize, box.corners, box.availableSize) = (FittedSize(), nil, nil, nil, nil)
            carry(nil)
            retiring?.retire()
        default: ()
        }
    }

    // --- [WINDOW]

    @discardableResult private func mountWindow() -> PanelMount<Content>? {
        let current = request
        let window = mount == nil && host.offscreen == nil ? host.makeWindow(profile) : nil
        let created = window.flatMap { window in
            mount == nil && current == request ? PanelMount(window, box: box, root: rootView) { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false } : nil
        }
        switch (mount, created) {
        case (nil, let next?) where current == request: attach(next)
        default: ()
        }
        return mount
    }

    private func attach(_ next: PanelMount<Content>) {
        mount = next
        let window = next.window
        let panel = { @MainActor [weak self, weak next] in next != nil && self?.mount === next ? self : nil }
        window.onClickOutsideTextInput = { panel()?.onClickOutsideTextInput?() }
        window.inheritActivation = { application in panel()?.phase.showing?.returning.inherit(application) }
        window.acceptsPress = { event in panel()?.foldingNotch?.acceptsPress(event) ?? true }
        window.onEscapeKey = { panel()?.handleEscape() ?? false }
        window.onLayout = { panel()?.fitContent() }
        next.attach { event in panel()?.receive(event) }
        panel()?.configure()
    }

    private func rootView(observing observer: WindowObserver) -> PanelRootView<Content> {
        let current = { @MainActor [weak self, weak observer] () -> PanelMount<Content>? in self?.mount.flatMap { $0.observer === observer ? $0 : nil } }
        return PanelRootView(
            box: box, overlays: overlays, sleepGate: sleepGate, windowObserver: observer, onChromeChange: { chrome, isNative in current()?.apply(chrome, isNative: isNative) },
            onLayoutChange: { [weak self] in
                switch current() {
                case .some: self?.refit()
                case nil: ()
                }
            }, onEditingRegionChange: { region in current()?.window.editingRegion = region })
    }

    private func handleEscape() -> Bool {
        switch (mount?.window, phase) {
        case (let window?, .presented(let showing)):
            overlays.handlesEscape(in: window) || phase != .presented(showing) || mount?.window !== window || (profile.dismissal.dismissOnEscape && requestInteractiveDismiss(.escape))
                || profile.dismissal.consumesUnhandledEscape
        case (_, _): false
        }
    }

    // --- [OBSERVATION]

    private func attachInput(to showing: Showing) {
        switch mount {
        case .some where phase == .presented(showing):
            let current = { @MainActor [weak self, weak showing] () -> SurfacePanel? in self?.phase.presents(showing) == true ? self : nil }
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
        case .some, nil: ()
        }
    }

    private func track(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: dismiss(forClick: event)
        case .leftMouseDragged: admitPointer()
        case .scrollWheel:
            switch WheelEvent(event) {
            case let wheel?: foldingNotch?.scroll(wheel, at: event.screenLocation)
            case nil: ()
            }
        default: followPointer()
        }
    }

    private func receive(_ event: WindowEvent) {
        switch (event, phase) {
        case (.willClose, _): dismiss(reason: .closed, animated: false)
        case (.becameKey, .presented(let showing)):
            showing.input?.keepFocus()
            showing.pin = showing.pin ?? foldingNotch?.acquirePin()
        case (.resignedKey, .presented(let showing)): checkFocus(of: showing)
        case (.willMove, .presented) where profile.allowsPinning: isPinned = true
        case (.didEndSheet, .presented): frameNotch()
        case (.screenParametersChanged, .presented), (.changedBackingProperties, .presented):
            switch box.notch {
            case nil: refit()
            case .some: ()
            }
        case (.activeSpaceChanged, .presented(let showing)), (.changedScreen, .presented(let showing)):
            switch mount?.window {
            case let window?:
                host.bindSpace(window)
                switch phase {
                case .presented(showing) where mount?.window === window: admitPointer()
                case .hidden, .presented, .leaving: ()
                }
            case nil: ()
            }
        case (_, _): ()
        }
    }

    private func containsWindow(_ target: NSWindow) -> Bool { mount.map { mount in mount.window.owns(target) || overlays.owns(target, from: mount.window) } ?? false }

    private func dismiss(forClick event: NSEvent) {
        switch event.window {
        case let target? where containsWindow(target): ()
        case _ where ignoresOutsideClick?(event) == true: ()
        case .some, nil: requestInteractiveDismiss(.outsideClick)
        }
    }

    private func childResigned(_ window: NSWindow) {
        switch phase {
        case .presented(let showing) where window !== mount?.window && containsWindow(window): checkFocus(of: showing)
        case .hidden, .presented, .leaving: ()
        }
    }

    private func checkFocus(of showing: Showing) { showing.input?.checkFocus { [weak self, weak showing] in self?.loseFocus(of: showing) } }

    private func loseFocus(of showing: Showing?) {
        switch mount?.window {
        case let window? where phase.presents(showing) && !window.isKeyWindow && window.attachedSheet == nil && NSApp.keyWindow.map(containsWindow) != true:
            showing?.releasePin()
            requestInteractiveDismiss(.resignedKey)
        case .some, nil: ()
        }
    }

    @discardableResult private func requestInteractiveDismiss(_ reason: DismissReason) -> Bool {
        switch (phase, foldingNotch) {
        case (.presented, _) where mount?.window.attachedSheet != nil || reason == .resignedKey && !activeProfile.dismissal.dismissOnResignKey: return false
        case (.presented(let showing), let notch?):
            let wasExpanded = notch.isExpanded
            showing.releasePin()
            notch.close()
            switch mount?.window {
            case let window? where window.isKeyWindow: yieldKeyboard(of: window)
            case .some, nil: ()
            }
            return wasExpanded
        case (.presented, nil):
            switch onInteractiveDismissRequest {
            case let request?: request(reason)
            case nil: dismiss(reason: reason)
            }
            return true
        case (.hidden, _), (.leaving, _): return false
        }
    }

    // --- [HIT_TESTING]

    private var ignoresPointer: Bool {
        switch phase {
        case .leaving: true
        case .hidden, .presented: profile.ignoresMouseEvents
        }
    }

    private var hasRegion: Bool { hitRegion != nil || box.notch != nil || profile.takesClicksOnCardsAlone }
    private var tracksPointer: Bool { !profile.ignoresMouseEvents && hasRegion }

    public func setHitRegion(_ predicate: (@MainActor (CGPoint, CGRect) -> Bool)?) {
        let tracked = tracksPointer
        hitRegion = predicate
        switch phase {
        case .presented(let showing) where tracksPointer != tracked: attachInput(to: showing)
        case .presented, .hidden, .leaving: admitPointer()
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
        switch mount {
        case let mount?:
            let ignores = ignoresPointer || hasRegion && mount.window.attachedSheet == nil && !mount.admitsPointer(at: point ?? host.pointerLocation?() ?? NSEvent.mouseLocation, where: allowsPointer)
            mount.window.assign(ignores, to: \.ignoresMouseEvents)
        case nil: ()
        }
    }

    // --- [NOTCH]

    private var foldingNotch: NotchBehavior? { profile.ignoresMouseEvents || box.notch?.interaction.staysOpen == true ? nil : box.notch }

    private func carry(_ behavior: NotchBehavior?) {
        let current = request
        switch (box.notch, behavior) {
        case (nil, nil): return
        case (let held?, let next?) where held === next && held.onChange != nil: return
        case (let held?, _) where held !== behavior: stopNotch()
        default: ()
        }
        switch (request, behavior) {
        case (current, let next?):
            (box.notch, notchBehavior) = (next, next)
            next.onFailure = { [weak self] error in self?.onMonitoringFailure?(error) }
            next.onChange = { [weak self] in self?.frameNotch() }
        case (current, nil): box.notch = nil
        default: ()
        }
    }

    private func frameNotch() {
        let envelope = box.notch.flatMap { behavior in behavior.envelope.isFiniteNonEmpty ? behavior.envelope : nil }
        phase.showing?.holdLane(envelope != nil && foldingNotch?.stage == .open, in: overlays)
        switch envelope {
        case let envelope? where mount?.window.attachedSheet == nil:
            measure(within: box.notch?.geometry.screenFrame.size)
            applyFrame(envelope)
        case .some, nil: admitPointer()
        }
    }

    private func stopNotch() {
        box.notch?.onChange = nil
        phase.showing?.releasePin()
        phase.showing?.holdLane(false, in: overlays)
        box.notch?.stopMonitoring()
        mount?.receiver?.finishDrag()
    }
}
