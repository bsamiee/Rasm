public import AppKit
internal import Concurrency
public import Desktop
internal import Pointer
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class NotchBehavior {
    fileprivate struct Attachment {
        let choice: DisplayChoice
        var reference: NSScreen?
        var offscreen: WindowState?
        var sizing: PanelSizing = .fitted
        var takesPointer = true
        var pointerLocation: (@MainActor () -> CGPoint)?

        @MainActor var screen: NSScreen? {
            offscreen == nil ? choice.screen(orElse: reference.flatMap { PanelPlacementResolver.matchedScreen(displayID: nil, in: NSScreen.screens, fallback: $0) }) : nil
        }
    }

    struct Placement {
        fileprivate let attachment: Attachment
        fileprivate let presentation: NotchPresentation
        fileprivate let scene: NotchScene
    }

    private struct State: Equatable {
        enum Effect {
            case dwell(HoverIntentState.Pending?)
            case report
        }

        var scene = NotchScene()
        var envelope = CGRect.zero
        var hover = NotchHover()
        var panelPresentation = NotchPresentation.onClick
        var presentation: NotchPresentation?
        var hidesStrip = false

        var interaction: NotchPresentation { presentation ?? panelPresentation }
        var isExpanded: Bool { interaction.staysOpen || hover.isOpen }
        var stage: NotchStage { isExpanded ? .open : scene.peek == nil ? .closed : .peeking }
        var isDrawn: Bool { envelope.isFiniteNonEmpty && (!hidesStrip || stage != .closed) }

        var regions: [CGRect] {
            let frame = scene.frame(in: isExpanded ? .open : .closed)
            let region = frame.insetBy(dx: -interaction.hoverSlop, dy: 0).intersection(scene.geometry.screenFrame)
            return [region] + (isExpanded ? scene.accessories(in: .open, around: frame) : [])
        }

        func envelope(after previous: Self) -> CGRect {
            switch scene {
            case previous.scene: envelope
            case _ where !scene.geometry.screenFrame.isFiniteNonEmpty: .zero
            case _ where scene.geometry == previous.scene.geometry: previous.envelope.union(scene.envelope)
            case _: scene.envelope
            }
        }

        func effects(since previous: Self) -> [Effect] {
            let isShownAlike = (scene, stage, envelope, isDrawn, presentation) == (previous.scene, previous.stage, previous.envelope, previous.isDrawn, previous.presentation)
            let effects: [Effect?] = [hover.pending == previous.hover.pending ? nil : .dwell(hover.pending), isShownAlike ? nil : .report]
            return effects.compactMap(\.self)
        }
    }

    private var state = State()
    private(set) var lastDisplayError: DesktopError?

    @ObservationIgnored public var collapsedWidth: CGFloat? { didSet { change { [collapsedWidth] in $0.scene.geometry.collapsedWidth = collapsedWidth } } }
    @ObservationIgnored public var expandedSize: CGSize? {
        didSet {
            change { state in
                state.scene.openSize = expandedSize
                state.scene.geometry = geometry(of: attachment, in: state.scene)
            }
        }
    }
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    @ObservationIgnored var onFailure: (@MainActor (DesktopError) -> Void)?
    @ObservationIgnored private let uptime: @MainActor () -> TimeInterval
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let pointerLocation: @MainActor () -> CGPoint
    @ObservationIgnored private let pixelsPerLine: @MainActor () -> CGFloat
    @ObservationIgnored private let clearanceProvider: @MainActor @Sendable (NSScreen) -> MenuBarClearance?
    @ObservationIgnored private var attachment: Attachment?
    @ObservationIgnored private var fitted: [NotchSlot: FittedSize] = [:]
    @ObservationIgnored private var swipe = NotchSwipe()
    @ObservationIgnored private var wait: Task<Void, any Error>? { didSet { oldValue?.cancel() } }
    @ObservationIgnored private var displays: DisplayWatch?
    @ObservationIgnored private var pointerMonitors: [EventMonitor] = []

    public init(
        expandedSize: CGSize? = nil, collapsedWidth: CGFloat? = nil, presentation: NotchPresentation? = nil, clock: any Clock<Duration> = ContinuousClock(),
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, pointerLocation: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation },
        pixelsPerLine: @escaping @MainActor () -> CGFloat = { CGEventSource(stateID: .combinedSessionState).map { CGFloat($0.pixelsPerLine) } ?? 1 },
        clearanceProvider: @escaping @MainActor @Sendable (NSScreen) -> MenuBarClearance? = NotchBehavior.defaultMenuBarClearance
    ) {
        self.expandedSize = expandedSize
        self.collapsedWidth = collapsedWidth
        self.clock = clock
        self.uptime = uptime
        self.pointerLocation = pointerLocation
        self.pixelsPerLine = pixelsPerLine
        self.clearanceProvider = clearanceProvider
        state.presentation = presentation
        state.scene.openSize = expandedSize
        state.scene.geometry = geometry(of: nil, in: state.scene)
    }

    isolated deinit { wait?.cancel() }

    public var hidesStrip: Bool {
        get { state.hidesStrip }
        set { change { $0.hidesStrip = newValue } }
    }

    public var presentation: NotchPresentation? {
        get { state.presentation }
        set { change(pointerRegion, resettingPointer: newValue != state.presentation) { $0.presentation = newValue } }
    }

    public var geometry: NotchGeometry { state.scene.geometry }
    public var isExpanded: Bool { state.isExpanded }
    public var stage: NotchStage { state.stage }
    var scene: NotchScene { state.scene }
    var envelope: CGRect { state.envelope }
    var interaction: NotchPresentation { state.interaction }
    var isDrawn: Bool { state.isDrawn }

    // --- [PLACEMENT]

    public static func defaultMenuBarClearance(on screen: NSScreen) -> MenuBarClearance? {
        screen.display().map { display in
            MenuBarClearance(
                displayID: display.id, displayBounds: display.bounds, menuBarHeight: screen.menuBarHeight, leftOccupiedMaxX: display.bounds.minX, rightOccupiedMinX: display.bounds.maxX,
                notch: display.notch.map { $0.minX..<$0.maxX })
        }
    }

    private var pointer: CGPoint { attachment?.pointerLocation?() ?? pointerLocation() }
    private var pointerRegion: NotchHover.Event? { displays.map { _ in .regionChanged(under: pointer) } }

    public func bind(to choice: DisplayChoice = .notched) {
        attachment = Attachment(choice: choice)
        refreshDisplayGeometry(resettingPointer: true)
    }

    func placement(on choice: DisplayChoice, reference: NSScreen?, size: CGSize?, bleed: CGFloat, profile: PanelProfile, layout: PanelLayout, host: PanelHost) -> Placement? {
        let attachment = Attachment(
            choice: choice, reference: reference, offscreen: host.offscreen, sizing: profile.sizing, takesPointer: !profile.ignoresMouseEvents, pointerLocation: host.pointerLocation)
        var scene = scene
        scene.openSize = size.flatMap { $0.isPositiveFinite ? $0 : nil } ?? expandedSize
        (scene.bleed, scene.style, scene.spacing, scene.isRightToLeft) = (bleed.isFinite ? bleed : 0, layout.notch, layout.spacing, layout.direction == .rightToLeft)
        scene.geometry = geometry(of: attachment, in: scene)
        return scene.envelope.isFiniteNonEmpty ? Placement(attachment: attachment, presentation: profile.notchPresentation, scene: scene) : nil
    }

    func accept(_ placement: Placement) {
        let (previous, next) = (attachment, placement.attachment)
        let isKept =
            placement.presentation == state.panelPresentation && previous?.choice == next.choice && previous?.takesPointer == next.takesPointer
            && geometry.displayUUID == placement.scene.geometry.displayUUID
        attachment = next
        change(pointerRegion, resettingPointer: !isKept) { state in (state.scene, state.panelPresentation) = (placement.scene, placement.presentation) }
    }

    func measure(_ natural: CGSize?, of slot: NotchSlot) {
        let room = geometry.screenFrame.isEmpty ? nil : geometry.screenFrame.size
        fitted[slot, default: FittedSize()].follow(natural, within: room, at: .seconds(uptime()), sizing: attachment?.sizing ?? .fitted)
        change { [fitted] state in state.scene.sizes[slot] = fitted[slot]?.value ?? state.scene.sizes[slot] }
    }

    func peek(_ size: CGSize?) { change { $0.scene.peek = size.flatMap { $0.isPositiveFinite ? $0 : nil } } }

    func settle(_ settled: NotchScene) { change { state in state.envelope = settled == state.scene && settled.envelope.isFiniteNonEmpty ? settled.envelope : state.envelope } }

    private func geometry(of attachment: Attachment?, in scene: NotchScene) -> NotchGeometry {
        let size = scene.openSize ?? NotchGeometry.defaultExpandedSize
        let resolved = attachment?.screen.map { NotchGeometry.resolve(for: $0, expandedSize: size, clearance: clearanceProvider($0)) }
        let offscreen = attachment?.offscreen.map { display in
            NotchGeometry(screenFrame: display.screenFrame.isFiniteNonEmpty ? display.screenFrame : display.screenVisibleFrame, expandedSize: size, backingScaleFactor: display.backingScaleFactor)
        }
        var geometry = resolved ?? offscreen ?? NotchGeometry(expandedSize: size)
        geometry.floatingGap = scene.style.floatingGap
        geometry.collapsedWidth = collapsedWidth
        return geometry
    }

    private func refreshDisplayGeometry(resettingPointer resets: Bool = false) {
        let resolved = geometry(of: attachment, in: scene)
        change(pointerRegion, resettingPointer: resets || resolved.displayUUID != geometry.displayUUID) { $0.scene.geometry = resolved }
    }

    private func change(_ event: NotchHover.Event? = nil, in regions: [CGRect]? = nil, resettingPointer resets: Bool = false, _ edit: (inout State) -> Void = { _ in }) {
        let previous = state
        var next = previous
        edit(&next)
        next.envelope = next.envelope(after: previous)
        next.hover.resetPointer(resets)
        next.hover.receive(event, in: regions ?? next.regions, dwell: attachment?.takesPointer == false ? nil : next.interaction.dwell, at: uptime())
        swipe = resets ? NotchSwipe() : swipe
        state = next
        next.effects(since: previous).forEach(perform)
    }

    private func perform(_ effect: State.Effect) {
        switch effect {
        case .dwell(let pending): wait = pending.map(dwelling)
        case .report: onChange?()
        }
    }

    // --- [POINTER]

    public func startMonitoring(pointer: PointerEventSource = .appKit) {
        lastDisplayError = displays == nil ? nil : lastDisplayError
        displays =
            displays
            ?? DisplayWatch { [weak self] in
                self?.refreshDisplayGeometry()
            } failed: { error in
                lastDisplayError = error
                onFailure?(error)
            }
        switch pointer {
        case .appKit:
            change { $0.panelPresentation.dwell = $0.panelPresentation.dwell ?? .asymmetric }
            pointerMonitors = pointerMonitors.isEmpty ? EventMonitor.everywhere(matching: .mouseMoved) { [weak self] _ in self?.follow() } : pointerMonitors
        case .owner: pointerMonitors = []
        }
        follow()
    }

    public func stopMonitoring() {
        (displays, pointerMonitors, swipe, fitted) = (nil, [], NotchSwipe(), [:])
        change(.stopped)
    }

    public func follow(_ point: CGPoint? = nil, isOverOwnWindow: () -> Bool = { false }) {
        let (place, regions) = (point ?? pointer, state.regions)
        change(.moved(to: place, isOverOwnWindow: isExpanded && !regions.contains { $0.includes(place) } && isOverOwnWindow()), in: regions)
    }

    func acceptsPress(_ event: NSEvent) -> Bool { state.hover.acceptsPress(at: event.timestamp, after: interaction.pressDelay) }

    func scroll(_ event: WheelEvent, at point: CGPoint) {
        let bar = scene.frame(in: stage).divided(atDistance: scene.barHeight, from: .maxYEdge).slice.insetBy(dx: -interaction.hoverSlop, dy: 0)
        let step = swipe.next(on: event, isInside: bar.includes(point), distance: interaction.swipeDistance ?? .infinity, lineHeight: pixelsPerLine())
        swipe = step.state
        change(step.opens.map { opens in opens ? .opened : .closed })
    }

    private func dwelling(_ pending: HoverIntentState.Pending) -> Task<Void, any Error> {
        Task { [weak self, clock] in
            try await clock.sleep(for: pending.delay)
            try Task.checkCancellation()
            self?.change(.dwelled(target: pending.target))
        }
    }

    // --- [CONTROL]

    public func open() { change(.opened) }
    public func close() { change(.closed) }

    public func acquirePin() -> NotchSurfacePin {
        let id = UUID()
        change(.held(id))
        return NotchSurfacePin { [weak self] in self?.change(.released(id)) }
    }

    func click() { change(attachment?.takesPointer == false ? nil : .clicked) }
}

@MainActor public final class NotchSurfacePin {
    private var releaseAction: (@MainActor () -> Void)?

    fileprivate init(releaseAction: @escaping @MainActor () -> Void) { self.releaseAction = releaseAction }

    isolated deinit { invalidate() }

    public func invalidate() { releaseAction.take()?() }
}

@MainActor private final class DisplayWatch {
    private let screens: NotificationCenter.ObservationToken
    private var reconfigurations: Task<Void, Never>?

    init(_ changed: @escaping @MainActor () -> Void, failed: (DesktopError) -> Void) {
        screens = NotificationCenter.default.addObserver(of: NSApplication.shared, for: NSApplication.DidChangeScreenParametersMessage.self) { _ in changed() }
        switch Result(catching: Desktop.Display.reconfigurations) {
        case .success(let changes): reconfigurations = Task { @MainActor in await changes.prefix { _ in !Task.isCancelled }.forEach { _ in changed() } }
        case .failure(let error): failed(error)
        }
    }

    isolated deinit { reconfigurations?.cancel() }
}
