public import AppKit
internal import Concurrency
internal import DequeModule
public import Desktop
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private final class Showing: Equatable {
    var returning: PanelReturn
    var anchor: PanelAnchorWatch?
    var input: PanelInput?
    var activity: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    var pin: NotchSurfacePin?
    var lane: Overlay.Hold?
    var isHiding = false
    var reopensWithKeyboard: Bool?
    var afterward: Deque<@MainActor () -> Void> = []

    init(returning: PanelReturn = PanelReturn()) { self.returning = returning }

    isolated deinit { activity?.cancel() }

    nonisolated static func == (lhs: Showing, rhs: Showing) -> Bool { lhs === rhs }

    func pause() { (anchor, input) = (nil, nil) }

    func detach() {
        pause()
        activity = nil
    }

    func releasePin() { pin.take()?.invalidate() }

    func holdLane(_ isHeld: Bool, in overlays: OverlayController) {
        switch (isHeld, lane == nil) {
        case (true, true): lane = overlays.reserve(.notch, priority: .max)
        case (false, _): lane = nil
        case (true, false): ()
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

        func presents(_ showing: Showing?) -> Bool { showing.map { self == .presented($0) } ?? false }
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

        var standing: Self? {
            switch self {
            case .control(let control, _): .control(control, anchor: nil)
            case .placement, .view: nil
            }
        }

        @MainActor var anchor: NSView? {
            switch self {
            case .view(let view, _, _): view()
            case .placement, .control: nil
            }
        }
    }

    private struct Candidate {
        enum Place {
            case fitted(PanelPlacementResolver.Fitting)
            case notch(NotchBehavior, NotchBehavior.Placement)
        }

        let source: Source
        let place: Place
    }

    private struct Resize {
        let id = UUID()
        let target: CGRect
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
    @ObservationIgnored private var resize: Resize?
    @ObservationIgnored private var request = UUID()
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
            mount?.dismissSheet()
            showing.returning.perform(from: mount?.window, reason: .programmatic, activate: host.returnActivation)
            host.dismiss(mount?.window)
        case .hidden: ()
        }
        mount?.retire()
        sleepGate.performTeardown()
    }

    // --- [CONFIGURATION]

    public var panelWindow: SurfacePanelWindow? { mount?.window }
    public var profile: PanelProfile { box.profile }
    public var frame: CGRect? { resize?.target ?? mount?.window.frame ?? offscreenFrame }

    var eventUptime: TimeInterval { host.uptime() }

    public var theme: Theme {
        get { box.theme }
        set { box.theme = newValue }
    }

    public var onMonitoringFailure: (@MainActor (DesktopError) -> Void)? {
        get { sleepGate.onFailure }
        set { sleepGate.onFailure = newValue }
    }

    public var isPresented: Bool {
        get { phase.presents(phase.showing) }
        set {
            switch (newValue, isPresented) {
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

    private var transition: SurfaceTransitionConfiguration { .resolved(for: motionPolicy, scale: box.panelTheme.motion, configuration: box.transition) }

    private var growsFromTop: Bool {
        switch source {
        case .control, nil: true
        case .placement, .view: box.notch != nil
        }
    }

    public func applyProfile(_ updated: PanelProfile) {
        var carried = profile
        carried.dismissal.consumesUnhandledEscape = updated.dismissal.consumesUnhandledEscape
        switch updated {
        case profile: ()
        case carried: box.profile = updated
        default:
            box.profile = updated
            reconfigure()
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

    private func reconfigure() {
        sleepGate.follow(profile)
        switch mount {
        case let mount?:
            phase.showing?.pause()
            configure()
            switch profile.keyFocus {
            case .never where mount.window.isKeyWindow: yieldKeyboard(of: mount.window)
            case .never, .whenNeeded, .whenShown: ()
            }
            switch phase {
            case .presented(let showing):
                refit()
                attachInput(to: showing)
            case .hidden, .leaving: ()
            }
        case nil: ()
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

    public func prepare(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) { place(at: placement, size: size, referenceScreen: referenceScreen) }

    func prepare(below control: @escaping @MainActor () -> NSControl?) {
        source = .control(control, anchor: nil)
        refit()
    }

    func updateContent(_ content: () -> Content, at placement: PanelPlacement, moved: Bool) -> Bool {
        switch phase {
        case .presented(let showing) where !moved:
            let next = content()
            box.shown = phase.presents(showing) ? next : box.shown
            return phase.presents(showing)
        default: return show(at: placement, content: content)
        }
    }

    public func updateFrame(at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil) {
        switch frame {
        case .some: place(at: placement, size: size, referenceScreen: referenceScreen)
        case nil: ()
        }
    }

    public func order(_ place: NSWindow.OrderingMode, relativeTo otherWindowNumber: Int) { mount?.window.order(place, relativeTo: otherWindowNumber) }

    @discardableResult func refit(pressedAt point: CGPoint? = nil) -> CGRect? { source.flatMap { candidate(for: $0, pressedAt: point) }.flatMap(accept) }

    private func place(at placement: PanelPlacement, size: CGSize?, referenceScreen: NSScreen?) {
        switch resolved(placement, size: size, referenceScreen: referenceScreen).flatMap({ candidate(for: $0) }) {
        case let candidate?: accept(candidate)
        case nil: ()
        }
    }

    private func resolved(_ placement: PanelPlacement, size: CGSize?, referenceScreen: NSScreen?, cascade: CGFloat = 0) -> Source? {
        switch placement {
        case .frame(let frame): .placement(placement, size: frame.size, screen: referenceScreen, cascade: cascade)
        case .cursor(nil, let offset): host.offscreen == nil ? .placement(.cursor(at: NSEvent.mouseLocation, offset: offset), size: size, screen: referenceScreen) : nil
        case .beside(let view, let edge, let alignment, let margin, let flips):
            .view({ [weak view] in view }, { .anchored(rect: $0, edge: edge, alignment: alignment, margin: margin, flipIfOverflow: flips) }, size: size)
        case .notch: .placement(placement, size: size, screen: referenceScreen ?? (isPresented ? source?.screen : nil))
        case .screen, .cursor, .anchored: .placement(placement, size: size, screen: referenceScreen, cascade: cascade)
        }
    }

    private func candidate(for request: Source, pressedAt point: CGPoint? = nil) -> Candidate? {
        func fitted(_ fitting: PanelPlacementResolver.Fitting?, from source: Source) -> Candidate? {
            fitting.flatMap { fitting in fitting.frame(source.explicitSize ?? box.panelTheme.panels.fallbackSize).isFiniteNonEmpty ? Candidate(source: source, place: .fitted(fitting)) : nil }
        }
        switch request {
        case .placement(.notch(let choice, let bleed), let size, let screen, _):
            let behavior = notchBehavior ?? NotchBehavior(uptime: host.uptime)
            return behavior.placement(on: choice, reference: screen, size: size, bleed: bleed, profile: profile, theme: box.panelTheme, direction: direction, offscreen: host.offscreen).map {
                placement in Candidate(source: request, place: .notch(behavior, placement))
            }
        case _ where isPinned && isPresented: return fitted(frame.map { PanelPlacementResolver.detached($0, availableSize: box.availableSize, offscreen: host.offscreen) }, from: request)
        case .control(let control, var anchor):
            let fitting = PanelPlacementResolver.below(control(), retaining: &anchor, pressedAt: point, margin: box.panelTheme.panels.statusItemMargin)
            return fitted(fitting, from: .control(control, anchor: anchor))
        case .view(let view, let placement, _):
            let fitting = view().flatMap { view in
                (unsafe view.window).flatMap { window in
                    PanelPlacementResolver.fitting(
                        placement(window.convertToScreen(view.convert(view.bounds, to: nil))), referenceScreen: window.screen, direction: direction, constrained: profile.constrainToVisibleFrame,
                        offscreen: host.offscreen)
                }
            }
            return fitted(fitting, from: request)
        case .placement(let placement, _, let screen, let cascade):
            let fitting = PanelPlacementResolver.fitting(
                placement, referenceScreen: screen, direction: direction, constrained: profile.constrainToVisibleFrame, offscreen: host.offscreen, cascade: cascade)
            return fitted(fitting, from: request)
        }
    }

    @discardableResult private func accept(_ candidate: Candidate) -> CGRect? {
        let previous = box.notch
        source = candidate.source
        switch candidate.place {
        case .notch(let behavior, let placement):
            fitting = nil
            carry(behavior)
            mountWindow()
            behavior.accept(placement)
            frameNotch()
        case .fitted(let fitting):
            self.fitting = fitting
            carry(nil)
            mountWindow()
            applyFrame(fitting.frame(size(within: fitting.availableSize)))
        }
        switch phase {
        case .presented(let showing) where previous !== box.notch && mount != nil:
            box.notch?.startMonitoring(pointer: .owner)
            attachInput(to: showing)
        case .presented(let showing): followAnchor(of: showing)
        case .hidden, .leaving: ()
        }
        return frame
    }

    private func followAnchor(of showing: Showing) {
        let view = source?.anchor
        showing.anchor =
            switch (view, view.flatMap { unsafe $0.window }) {
            case (_, _) where showing.anchor?.follows(view) == true: showing.anchor
            case (let view?, let window?): PanelAnchorWatch(view, in: window) { [weak self] in self?.refit() }
            case (nil, _), (_, nil): nil
            }
    }

    // --- [LAYOUT]

    private func size(within room: CGSize?) -> CGSize {
        measure(within: room)
        let held = profile.sizing == .tallest && isPresented ? frame?.height ?? 0 : 0
        let fitted = fit.value.map { CGSize(width: $0.width, height: max($0.height, held)).capped(to: room) }
        return source?.explicitSize ?? fitted ?? box.panelTheme.panels.fallbackSize
    }

    private func measure(within room: CGSize?) {
        switch room {
        case box.availableSize: ()
        default: box.availableSize = room
        }
        let ideal = source?.fitsContent == true ? mount?.idealSize : nil
        let isWhole = profile.sizing != .tallest && ideal.map { $0 == $0.capped(to: room) } == true
        switch ideal {
        case let ideal? where ideal.isPositiveFinite: fit.follow(ideal, within: room ?? (mount?.window.screen ?? .main)?.frame.size, at: .seconds(host.uptime()))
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
        case let window? where (resize?.target ?? window.frame) != frame: move(window, to: frame)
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
            let next = Resize(target: frame)
            resize = next
            NSAnimationContext.animate(animation) {
                window.animator().setFrame(frame, display: false)
            } completion: { [weak self] in
                self?.resize = self?.resize?.id == next.id ? nil : self?.resize
            }
        case nil:
            resize = nil
            window.setFrame(frame, display: false)
        }
    }

    // --- [PRESENTATION]

    @discardableResult public func show(
        at placement: PanelPlacement, size: CGSize? = nil, referenceScreen: NSScreen? = nil, cascade: CGFloat = 0, @ContentBuilder content: () -> Content? = { Content?.none }
    ) -> Bool {
        finishPendingDismissal()
        let current = UUID()
        request = current
        let next = content()
        let proposed = request == current ? resolved(placement, size: size, referenceScreen: referenceScreen, cascade: cascade).flatMap({ candidate(for: $0) }) : nil
        switch proposed {
        case let candidate? where request == current:
            box.shown = next ?? box.shown
            accept(candidate)
            present()
            return true
        case .some, nil: return false
        }
    }

    func show(pressedAt point: CGPoint? = nil, input: FocusInputEvent? = nil) {
        let prepared = source
        finishPendingDismissal()
        let request = isPresented ? source : (source ?? prepared).map { $0.standing ?? $0 }
        switch request.flatMap({ candidate(for: $0, pressedAt: point) }).flatMap(accept) {
        case let frame? where frame.isFiniteNonEmpty && !isPresented: open(with: input)
        case .some, nil: ()
        }
    }

    private func open(with input: FocusInputEvent?) {
        let keyboard = input == .keyDown || input == .accessibilityFocus
        switch input {
        case let input?: mount?.input.record(input)
        case nil: ()
        }
        present(explicitKeyboardRequest: keyboard)
        switch (mount?.window, mount?.window.firstResponder) {
        case (let window?, let responder?) where isPresented && !keyboard && window.isKeyWindow && responder !== window && !(responder is any NSTextInputClient): window.makeFirstResponder(nil)
        case (_, _): ()
        }
    }

    private func finishPendingDismissal() {
        switch phase {
        case .leaving(let showing, let reason) where !showing.isHiding && (reason == .closed || !showing.afterward.isEmpty): dismiss(animated: false)
        case .hidden, .presented, .leaving: ()
        }
    }

    private func present(explicitKeyboardRequest: Bool = false) {
        switch phase {
        case .presented: ()
        case .hidden: begin(Showing(), explicitKeyboardRequest: explicitKeyboardRequest)
        case .leaving(let showing, _) where showing.isHiding: showing.reopensWithKeyboard = explicitKeyboardRequest || showing.reopensWithKeyboard == true
        case .leaving(let showing, _):
            showing.detach()
            begin(Showing(returning: showing.returning), explicitKeyboardRequest: explicitKeyboardRequest)
        }
    }

    private func begin(_ showing: Showing, explicitKeyboardRequest: Bool) {
        let window = mount?.window
        phase = .presented(showing)
        fit.rest()
        box.controls = controls(for: showing)
        var presented = activeProfile
        presented.keyFocus = profile.keyFocus == .whenNeeded && explicitKeyboardRequest ? .whenShown : profile.keyFocus
        let animation = transition
        func whilePresented(_ perform: () -> Void) {
            switch phase {
            case .presented(showing) where mount?.window === window: perform()
            case .hidden, .presented, .leaving: ()
            }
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
        whilePresented { observeActivity(of: showing) }
        whilePresented { onPresentationChanged?(true) }
        whilePresented { animateOpening(of: showing, with: animation) }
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
        animator.animate(window: mount?.window, phase: .opening, configuration: transition, activity: sleepGate.activity, anchorAtTop: growsFromTop) { [weak self] in
            switch self?.phase {
            case .presented(showing)?: self?.onPresented?()
            case .some, nil: ()
            }
        }
    }

    private func observeActivity(of showing: Showing) {
        showing.activity = mount.map { mount in
            mount.window.refreshShadow()
            mount.observer.synchronize()
            sleepGate.attach(to: mount.observer)
            sleepGate.startMonitoring()
            let changes = sleepGate.activities()
            return Task { @MainActor [weak self] in await changes.prefix { _ in !Task.isCancelled }.forEach { activity in self?.animator.updateActivity(activity) } }
        }
    }

    private func controls(for showing: Showing) -> PanelControls {
        .init(
            presentation: Binding { [weak self, weak showing] in
                self?.phase.presents(showing) == true
            } set: { [weak self, weak showing] isShown in
                self?.setPresented(isShown, for: showing)
            },
            pin: Binding { [weak self, weak showing] in
                self?.phase.presents(showing) == true && self?.isPinned == true
            } set: { [weak self, weak showing] isPinned in
                self?.setPinned(isPinned, for: showing)
            }, dismissal: DismissPanelAction { [weak self, weak showing] next in self?.dismiss(showing, then: next) })
    }

    private func setPinned(_ pinned: Bool, for showing: Showing?) { isPinned = phase.presents(showing) ? pinned : isPinned }

    private func setPresented(_ isShown: Bool, for showing: Showing?) {
        switch (isShown, phase) {
        case (false, .presented(let current)) where current === showing: dismiss()
        case (true, .leaving(let current, _)) where current === showing: show()
        case (_, _): ()
        }
    }

    // --- [DISMISSAL]

    public func dismiss(reason: DismissReason = .programmatic, animated: Bool = true) {
        switch phase {
        case .presented(let showing): leave(showing, reason: reason, animated: animated)
        case .leaving(let showing, let pending) where !showing.isHiding && (reason == .closed || !animated):
            animator.cancel()
            finish(showing, reason: reason == .closed ? .closed : pending)
        case _ where reason == .closed: release()
        case .hidden, .leaving: ()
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

    private func dismiss(_ showing: Showing?, then next: (@MainActor () -> Void)?) {
        switch (phase.showing, next) {
        case (let current?, let next?) where current === showing: dismiss(then: next)
        case (let current?, nil) where current === showing: dismiss()
        case (_, _): ()
        }
    }

    private func leave(_ showing: Showing, reason: DismissReason, animated: Bool) {
        let unpinned = isPinned ? [didChangePin, onPinChanged] : []
        phase = .leaving(showing, reason)
        box.isPinned = false
        mount?.window.assign(true, to: \.ignoresMouseEvents)
        mount?.window.retireEscapeActions()
        showing.input = nil
        stopNotch()
        onPresentationChanged?(false)
        unpinned.lazy.prefix { _ in self.phase == .leaving(showing, reason) }.forEach { $0?(false) }
        switch phase {
        case .leaving(showing, reason):
            animator.animate(window: mount?.window, phase: .closing, configuration: animated ? transition : .instant, activity: sleepGate.activity, anchorAtTop: growsFromTop) { [weak self] in
                self?.finish(showing, reason: reason)
            }
        case .hidden, .presented, .leaving: ()
        }
    }

    private func finish(_ showing: Showing, reason: DismissReason) {
        switch phase {
        case .leaving(showing, _) where !showing.isHiding:
            let (retiring, dismissed) = (mount, onDismiss)
            showing.isHiding = true
            box.shown = nil
            showing.detach()
            sleepGate.setOccluded(true)
            sleepGate.stopMonitoring()
            retiring?.dismissSheet()
            showing.returning.perform(from: retiring?.window, reason: reason, activate: host.returnActivation)
            host.dismiss(retiring?.window)
            switch reason {
            case .closed: release()
            case .programmatic, .escape, .backdrop, .gesture, .outsideClick, .resignedKey: ()
            }
            dismissed?(reason)
            showing.finish()
            phase = .hidden
            switch showing.reopensWithKeyboard {
            case let keyboard? where (frame ?? refit())?.isFiniteNonEmpty == true: present(explicitKeyboardRequest: keyboard)
            case .some, nil: ()
            }
        case .hidden, .presented, .leaving: ()
        }
    }

    private func release() {
        carry(nil)
        let retiring = mount.take()
        fitting = nil
        source = phase.showing?.reopensWithKeyboard == nil ? source?.standing : source
        (fit, offscreenFrame, resize, box.corners, box.availableSize) = (FittedSize(), nil, nil, nil, nil)
        retiring?.retire()
    }

    // --- [WINDOW]

    @discardableResult private func mountWindow() -> PanelMount<Content>? {
        switch mount {
        case nil where host.offscreen == nil:
            let next = PanelMount(host.makeWindow(profile), box: box, root: rootView) { [weak self] point, bounds in self?.allowsPointer(at: point, in: bounds) ?? false }
            mount = next
            configure()
            next.observe { [weak self, weak next] event in
                switch self?.mount {
                case let current? where current === next: self?.receive(event)
                case .some, nil: ()
                }
            }
            next.window.onClickOutsideTextInput = { [weak self] in self?.onClickOutsideTextInput?() }
            next.window.inheritActivation = { [weak self] application in self?.phase.showing?.returning.inherit(application) }
            next.window.acceptsPress = { [weak self] event in self?.foldingNotch?.acceptsPress(event) ?? true }
            next.window.onEscapeKey = { [weak self] in self?.handleEscape() ?? false }
            next.window.onLayout = { [weak self] in self?.fitContent() }
        case .some, nil: ()
        }
        return mount
    }

    private func rootView(observing observer: WindowObserver) -> PanelRootView<Content> {
        let current = { @MainActor [weak self, weak observer] in self?.mount?.observer === observer ? self?.mount : nil }
        return PanelRootView(
            box: box, overlays: overlays, sleepGate: sleepGate, windowObserver: observer, onChromeChange: { chrome, isNative in current()?.apply(chrome, isNative: isNative) },
            onDirectionChange: { [weak self] in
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
            let current = { [weak self, weak showing] in self?.phase.presents(showing) == true ? self : nil }
            let motion: NSEvent.EventTypeMask = tracksPointer ? [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel] : []
            let clicks: NSEvent.EventTypeMask = activeProfile.dismissal.dismissOnOutsideClick ? [.leftMouseDown, .rightMouseDown, .otherMouseDown] : []
            let input = EventMonitor.everywhere(matching: motion.union(clicks)) { event in current()?.track(event) }
            showing.input = PanelInput(input) { window in current()?.childResigned(window) }
            admitPointer()
        case .some, nil: ()
        }
        followAnchor(of: showing)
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
        case (.screenParametersChanged, .presented) where box.notch == nil, (.changedBackingProperties, .presented) where box.notch == nil: refit()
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
            box.notch.map { $0.scene.contains(point, in: $0.stage, of: $0.envelope) } ?? box.corners.map { corners in
                UnevenRoundedRectangle(cornerRadii: corners.resolved(in: .leftToRight), style: .continuous).path(in: bounds).contains(point)
            } ?? true
        let isOnCard = !profile.takesClicksOnCardsAlone || overlays.hasCard(at: point)
        return isInOutline && isOnCard && (hitRegion?(point, bounds) ?? true)
    }

    private func followPointer() {
        let point = NSEvent.mouseLocation
        let notch = isPresented ? foldingNotch : nil
        notch?.follow(point) { isOverOwnWindow(point) }
        admitPointer()
    }

    private func isOverOwnWindow(_ point: CGPoint) -> Bool {
        NSApp.window(withWindowNumber: NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)).map { $0 !== mount?.window && containsWindow($0) } ?? false
    }

    private func admitPointer() {
        mount.map { mount in
            let ignores = ignoresPointer || hasRegion && mount.window.attachedSheet == nil && !mount.admitsPointer(where: allowsPointer)
            mount.window.assign(ignores, to: \.ignoresMouseEvents)
        }
    }

    // --- [NOTCH]

    private var foldingNotch: NotchBehavior? { profile.notchPresentation != .expanded && !profile.ignoresMouseEvents ? box.notch : nil }

    private func carry(_ behavior: NotchBehavior?) {
        switch box.notch {
        case let held where held === behavior: ()
        case .some, nil:
            stopNotch()
            box.notch = behavior
            notchBehavior = behavior ?? notchBehavior
        }
        behavior?.onFailure = { [weak self] error in self?.onMonitoringFailure?(error) }
        behavior?.onChange = { [weak self] in self?.frameNotch() }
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
        mount?.receiver?.finishDrag()
        phase.showing?.releasePin()
        phase.showing?.holdLane(false, in: overlays)
        box.notch?.stopMonitoring()
    }
}
