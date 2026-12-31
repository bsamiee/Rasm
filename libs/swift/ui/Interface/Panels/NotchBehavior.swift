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

        @MainActor var screen: NSScreen? {
            offscreen == nil ? choice.screen(orElse: reference.flatMap { PanelPlacementResolver.matchedScreen(displayID: nil, in: NSScreen.screens, fallback: $0) }) : nil
        }
    }

    fileprivate struct Admission: Equatable {
        var staysOpen = false
        var dwell: HoverDwell?
        var takesPointer = true
    }

    struct Placement {
        fileprivate let attachment: Attachment
        fileprivate let admission: Admission
        fileprivate let scene: NotchScene
    }

    public var hidesStrip = false
    private(set) var scene = NotchScene()
    private(set) var envelope = CGRect.null
    private(set) var lastDisplayError: DesktopError?
    private var hover = NotchHover()
    private var admission = Admission()

    @ObservationIgnored public var hoverSlop: CGFloat
    @ObservationIgnored public var pressDelay: Duration
    @ObservationIgnored public var swipeDistance: CGFloat? {
        didSet {
            switch swipeDistance {
            case oldValue: ()
            default: swipe = NotchSwipe()
            }
        }
    }
    @ObservationIgnored public var collapsedWidth: CGFloat? { didSet { change { [collapsedWidth] in $0.geometry.collapsedWidth = collapsedWidth } } }
    @ObservationIgnored public var expandedSize: CGSize? {
        didSet {
            change { scene in
                scene.openSize = expandedSize
                scene.geometry = geometry(of: attachment, in: scene)
            }
        }
    }
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    @ObservationIgnored var onFailure: (@MainActor (DesktopError) -> Void)?
    @ObservationIgnored private let uptime: @MainActor () -> TimeInterval
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let clearanceProvider: @MainActor @Sendable (NSScreen) -> MenuBarClearance?
    @ObservationIgnored private var attachment: Attachment?
    @ObservationIgnored private var fitted: [NotchSlot: FittedSize] = [:]
    @ObservationIgnored private var swipe = NotchSwipe()
    @ObservationIgnored private var wait: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    @ObservationIgnored private var displays: DisplayWatch?
    @ObservationIgnored private var pointerMonitors: [EventMonitor] = []

    public init(
        expandedSize: CGSize? = nil, collapsedWidth: CGFloat? = nil, hoverSlop: CGFloat = 12, pressDelay: Duration = .milliseconds(400), swipeDistance: CGFloat? = 30,
        clock: any Clock<Duration> = ContinuousClock(), uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        clearanceProvider: @escaping @MainActor @Sendable (NSScreen) -> MenuBarClearance? = NotchBehavior.defaultMenuBarClearance
    ) {
        self.expandedSize = expandedSize
        self.collapsedWidth = collapsedWidth
        self.hoverSlop = hoverSlop
        self.pressDelay = pressDelay
        self.swipeDistance = swipeDistance
        self.clock = clock
        self.uptime = uptime
        self.clearanceProvider = clearanceProvider
        scene.openSize = expandedSize
        scene.geometry = geometry(of: nil, in: scene)
    }

    isolated deinit { wait?.cancel() }

    public var geometry: NotchGeometry { scene.geometry }
    public var isExpanded: Bool { admission.staysOpen || hover.isOpen }
    public var stage: NotchStage { isExpanded ? .open : scene.peek == nil ? .closed : .peeking }

    // --- [PLACEMENT]

    public static func defaultMenuBarClearance(on screen: NSScreen) -> MenuBarClearance? {
        screen.display().map { display in
            MenuBarClearance(
                displayID: display.id, displayBounds: display.bounds, menuBarHeight: screen.menuBarHeight, leftOccupiedMaxX: display.bounds.minX, rightOccupiedMinX: display.bounds.maxX,
                notch: display.notch.map { $0.minX..<$0.maxX })
        }
    }

    private var pointerRegion: NotchHover.Event? { displays.map { _ in .regionChanged(under: NSEvent.mouseLocation) } }

    public func bind(to choice: DisplayChoice = .notched) {
        attachment = Attachment(choice: choice)
        resetPointer()
        refreshDisplayGeometry()
    }

    private func resetPointer() {
        (swipe, wait) = (NotchSwipe(), nil)
        hover.resetPointer()
    }

    func placement(
        on choice: DisplayChoice, reference: NSScreen?, size: CGSize?, bleed: CGFloat, profile: PanelProfile, theme: Theme, direction: LayoutDirection, offscreen: WindowState?
    ) -> Placement? {
        let attachment = Attachment(choice: choice, reference: reference, offscreen: offscreen)
        var scene = scene
        scene.openSize = size.flatMap { $0.isPositiveFinite ? $0 : nil } ?? expandedSize
        (scene.bleed, scene.style, scene.spacing, scene.isRightToLeft) = (bleed.isFinite ? bleed : 0, theme.surface.notch, theme.surface.notch.spacing ?? theme.spacing.sm, direction == .rightToLeft)
        scene.geometry = geometry(of: attachment, in: scene)
        let admission = Admission(staysOpen: profile.notchPresentation == .expanded, dwell: profile.notchPresentation.dwell, takesPointer: !profile.ignoresMouseEvents)
        return scene.envelope.isFiniteNonEmpty ? Placement(attachment: attachment, admission: admission, scene: scene) : nil
    }

    func accept(_ placement: Placement) {
        switch placement.admission {
        case admission where attachment?.choice == placement.attachment.choice && scene.geometry.displayUUID == placement.scene.geometry.displayUUID: ()
        default: resetPointer()
        }
        (attachment, admission) = (placement.attachment, placement.admission)
        change(pointerRegion) { scene in scene = placement.scene }
    }

    func measure(_ natural: CGSize?, of slot: NotchSlot) {
        let room = geometry.screenFrame.isEmpty ? nil : geometry.screenFrame.size
        switch natural {
        case let size?:
            fitted[slot, default: FittedSize()].follow(size, within: room, at: .seconds(uptime()))
            change { [fitted] in $0.sizes[slot] = fitted[slot]?.value }
        case nil: ()
        }
    }

    func peek(_ size: CGSize?) { change { $0.peek = size.flatMap { $0.isPositiveFinite ? $0 : nil } } }

    func settle(_ settled: NotchScene) {
        let rest = settled == scene ? settled.envelope : envelope
        switch rest {
        case envelope: ()
        case let rest where rest.isFiniteNonEmpty:
            envelope = rest
            onChange?()
        default: ()
        }
    }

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

    private func refreshDisplayGeometry() {
        let resolved = geometry(of: attachment, in: scene)
        switch resolved.displayUUID {
        case geometry.displayUUID: ()
        default: resetPointer()
        }
        change(pointerRegion) { scene in scene.geometry = resolved }
    }

    private func change(_ event: NotchHover.Event? = nil, regions active: [CGRect]? = nil, _ edit: (inout NotchScene) -> Void = { _ in }) {
        let previous = (scene: scene, stage: stage, pending: hover.pending)
        var next = scene
        edit(&next)
        switch next {
        case scene where !envelope.isNull: ()
        default:
            scene = next
            envelope =
                switch next.geometry {
                case let geometry where !geometry.screenFrame.isFiniteNonEmpty: .zero
                case previous.scene.geometry: envelope.union(next.envelope)
                default: next.envelope
                }
        }
        switch event {
        case let event?:
            var updated = hover
            updated.receive(event, in: active ?? regions, dwell: admission.takesPointer ? admission.dwell : nil, at: uptime())
            switch updated {
            case hover: ()
            default: hover = updated
            }
        case nil: ()
        }
        switch hover.pending {
        case previous.pending: ()
        case let pending: wait = pending.map(dwelling)
        }
        switch (scene, stage) {
        case (previous.scene, previous.stage): ()
        case (_, _): onChange?()
        }
    }

    // --- [POINTER]

    private var regions: [CGRect] {
        let frame = scene.frame(in: isExpanded ? .open : .closed)
        let region = frame.insetBy(dx: -hoverSlop, dy: 0).intersection(geometry.screenFrame)
        return [region] + (isExpanded ? scene.companions(in: .open, around: frame) : [])
    }

    public func startMonitoring(pointer: PointerEventSource = .appKit) {
        switch displays {
        case .some: ()
        case nil:
            lastDisplayError = nil
            displays = DisplayWatch { [weak self] in
                self?.refreshDisplayGeometry()
            } failed: { error in
                lastDisplayError = error
                onFailure?(error)
            }
        }
        switch pointer {
        case .appKit:
            admission.dwell = admission.dwell ?? .asymmetric
            pointerMonitors = pointerMonitors.isEmpty ? EventMonitor.everywhere(matching: .mouseMoved) { [weak self] _ in self?.follow(NSEvent.mouseLocation) } : pointerMonitors
        case .owner: pointerMonitors = []
        }
        follow(NSEvent.mouseLocation)
    }

    public func stopMonitoring() {
        (displays, pointerMonitors, swipe, fitted, wait) = (nil, [], NotchSwipe(), [:], nil)
        change(.stopped)
    }

    public func follow(_ point: CGPoint, isOverOwnWindow: () -> Bool = { false }) {
        let active = regions
        change(.moved(to: point, isOverOwnWindow: isExpanded && !active.contains { $0.includes(point) } && isOverOwnWindow()), regions: active)
    }

    func acceptsPress(_ event: NSEvent) -> Bool { hover.acceptsPress(at: event.timestamp, after: pressDelay) }

    func scroll(_ event: WheelEvent, at point: CGPoint) {
        let bar = scene.frame(in: stage).divided(atDistance: scene.barHeight, from: .maxYEdge).slice.insetBy(dx: -hoverSlop, dy: 0)
        let lineHeight = event.unit == .lines ? CGEventSource(stateID: .combinedSessionState).map { CGFloat($0.pixelsPerLine) } : nil
        let step = swipe.next(on: event, isInside: bar.includes(point) && swipeDistance != nil, distance: swipeDistance ?? .infinity, lineHeight: lineHeight ?? 1)
        swipe = step.state
        change(step.opens.map { opens in opens ? .opened : .closed })
    }

    private func dwelling(_ pending: HoverIntentState.Pending) -> Task<Void, Never> {
        Task { [weak self, clock] in
            switch await Result(catching: { () async throws(any Error) in try await clock.sleep(for: pending.delay) }) {
            case .success where !Task.isCancelled && self?.hover.pending == pending: self?.change(.dwelled(target: pending.target))
            case .success, .failure: ()
            }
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

    func click() { change(admission.takesPointer ? .clicked : nil) }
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
