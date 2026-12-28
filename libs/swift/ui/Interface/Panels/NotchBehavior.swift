public import AppKit
internal import Concurrency
public import Desktop
internal import Pointer
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class NotchSurfacePin {
    private var releaseAction: (@MainActor () -> Void)?

    fileprivate init(releaseAction: @escaping @MainActor () -> Void) { self.releaseAction = releaseAction }

    isolated deinit { invalidate() }

    public func invalidate() { releaseAction.take()?() }
}

@MainActor @Observable public final class NotchBehavior {
    private struct Attachment {
        let choice: DisplayChoice
        let reference: NSScreen?
        let offscreen: WindowState?
    }

    private(set) var scene = NotchScene()
    private(set) var envelope = CGRect.null
    private(set) var lastDisplayError: DesktopError?
    private var hover = NotchHover()
    private var staysOpen = false
    public var hidesStrip = false

    @ObservationIgnored public var hoverSlop: CGFloat
    @ObservationIgnored public var pressDelay: Duration
    @ObservationIgnored public var swipeDistance: CGFloat?
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    @ObservationIgnored private let clearanceProvider: @MainActor @Sendable (NSScreen) -> MenuBarClearance?
    @ObservationIgnored public var expandedSize: CGSize? { didSet { change { [expandedSize] in $0.openSize = expandedSize } } }
    @ObservationIgnored private var attachment: Attachment?
    @ObservationIgnored private var fitted: [NotchSlot: FittedSize] = [:]
    @ObservationIgnored private var dwell: HoverDwell?
    @ObservationIgnored private var swipe = NotchSwipe()
    @ObservationIgnored private var wait: Task<Void, Never>? { didSet { oldValue?.cancel() } }
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    @ObservationIgnored private var screenParamToken: NotificationCenter.ObservationToken?
    @ObservationIgnored private var pointerMonitors: [EventMonitor] = []

    public init(
        expandedSize: CGSize? = nil, hoverSlop: CGFloat = 12, pressDelay: Duration = .milliseconds(400), swipeDistance: CGFloat? = 30, clock: any Clock<Duration> = ContinuousClock(),
        clearanceProvider: @escaping @MainActor @Sendable (NSScreen) -> MenuBarClearance? = NotchBehavior.defaultMenuBarClearance
    ) {
        self.expandedSize = expandedSize
        self.hoverSlop = hoverSlop
        self.pressDelay = pressDelay
        self.swipeDistance = swipeDistance
        self.clock = clock
        self.clearanceProvider = clearanceProvider
        scene.openSize = expandedSize
    }

    isolated deinit {
        displayTask?.cancel()
        wait?.cancel()
    }

    public var geometry: NotchGeometry { scene.geometry }
    public var isExpanded: Bool { staysOpen || hover.isOpen }
    public var stage: NotchStage { isExpanded ? .open : scene.peek == nil ? .closed : .peeking }

    public static func defaultMenuBarClearance(on screen: NSScreen) -> MenuBarClearance? {
        screen.display().map { display in
            MenuBarClearance(
                displayID: display.id, menuBarHeight: max(display.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY, NotchGeometry.defaultMenuBarHeight),
                leftOccupiedMaxX: display.bounds.minX, rightOccupiedMinX: display.bounds.maxX, notch: display.notch.map { $0.minX..<$0.maxX })
        }
    }

    // --- [PLACEMENT]

    public func bind(to choice: DisplayChoice = .housing) {
        attachment = Attachment(choice: choice, reference: nil, offscreen: nil)
        refreshDisplayGeometry()
    }

    func place(
        on choice: DisplayChoice, reference: NSScreen?, size: CGSize?, bleed: CGFloat, presentation: NotchPresentation, ignoresPointer: Bool, theme: Theme, direction: LayoutDirection,
        offscreen: WindowState?
    ) {
        attachment = Attachment(choice: choice, reference: reference, offscreen: offscreen)
        (staysOpen, dwell) = (presentation == .expanded, ignoresPointer ? nil : presentation.dwell)
        envelope = .null
        refreshDisplayGeometry { [expandedSize] scene in
            scene.openSize = size ?? expandedSize
            (scene.bleed, scene.style, scene.spacing, scene.isRightToLeft) = (bleed.isFinite ? bleed : 0, theme.surface.notch, theme.spacing.sm, direction == .rightToLeft)
        }
    }

    func measure(_ size: CGSize, of slot: NotchSlot) {
        let room = geometry.screenFrame.isEmpty ? nil : geometry.screenFrame.size
        fitted[slot, default: FittedSize()].follow(size, within: room, at: .seconds(ProcessInfo.processInfo.systemUptime))
        change { [fitted] in $0.sizes[slot] = fitted[slot]?.value }
    }

    func peek(_ size: CGSize?) { change { $0.peek = size.flatMap { $0.isPositiveFinite ? $0 : nil } } }

    private func refreshDisplayGeometry(_ configure: (inout NotchScene) -> Void = { _ in }) {
        let choice = attachment?.offscreen == nil ? attachment?.choice : nil
        let screen = choice?.screen(orElse: attachment?.reference.flatMap { PanelPlacementResolver.matchedScreen(displayID: nil, in: NSScreen.screens, fallback: $0) })
        let resolved = screen.map { NotchGeometry.resolve(for: $0, clearance: clearanceProvider($0)) }
        let offscreen = attachment?.offscreen.map { display in
            let frame = display.screenFrame.isFiniteNonEmpty ? display.screenFrame : display.screenVisibleFrame
            return NotchGeometry(screenFrame: frame, backingScaleFactor: display.backingScaleFactor)
        }
        change(screen.map { _ in .regionChanged(under: NSEvent.mouseLocation) }) { scene in
            configure(&scene)
            scene.geometry = resolved ?? offscreen ?? NotchGeometry()
            scene.geometry.floatingGap = scene.style.floatingGap
        }
    }

    private func change(_ event: NotchHover.Event? = nil, _ edit: (inout NotchScene) -> Void = { _ in }) {
        let previous = (scene: scene, stage: stage, target: hover.pendingTarget)
        var next = scene
        edit(&next)
        switch next == scene {
        case false: scene = next
        case true: break
        }
        envelope =
            switch next.geometry {
            case let geometry where !geometry.screenFrame.isFiniteNonEmpty: .zero
            case previous.scene.geometry: envelope.union(next.envelope)
            default: next.envelope
            }
        switch event {
        case let event?: hover.receive(event, in: regions, dwell: dwell, at: ProcessInfo.processInfo.systemUptime)
        case nil: break
        }
        switch hover.pendingTarget {
        case previous.target: break
        case let target: wait = target.map(dwelling)
        }
        switch previous.scene == scene && previous.stage == stage {
        case false: onChange?()
        case true: break
        }
    }

    // --- [POINTER]

    private var regions: [CGRect] {
        let region = scene.frame(in: isExpanded ? .open : .closed).insetBy(dx: -hoverSlop, dy: 0).intersection(geometry.screenFrame)
        return [region] + (isExpanded ? scene.companions(in: stage) : [])
    }

    private func dwelling(to target: Bool) -> Task<Void, Never> {
        let delay = dwell.map { target ? $0.enterDelay : $0.exitDelay } ?? .zero
        return Task { [weak self, clock] in
            switch await Result(catching: { () async throws(any Error) in try await clock.sleep(for: delay) }) {
            case .success where !Task.isCancelled: self?.change(.dwelled(target: target))
            case .success, .failure: break
            }
        }
    }

    public func startMonitoring(pointer: PointerEventSource = .appKit) {
        screenParamToken =
            screenParamToken
            ?? NotificationCenter.default.addObserver(of: NSApplication.shared, for: NSApplication.DidChangeScreenParametersMessage.self) { [weak self] _ in self?.refreshDisplayGeometry() }
        displayTask =
            displayTask
            ?? {
                switch Result(catching: Desktop.Display.reconfigurations) {
                case .success(let stream):
                    lastDisplayError = nil
                    return Task { @MainActor [weak self] in await stream.forEach { _ in self?.refreshDisplayGeometry() } }
                case .failure(let error):
                    lastDisplayError = error
                    return nil
                }
            }()
        switch pointer {
        case .appKit where pointerMonitors.isEmpty:
            dwell = dwell ?? .asymmetric
            pointerMonitors = [
                .global(matching: .mouseMoved) { [weak self] _ in self?.follow(NSEvent.mouseLocation) },
                .local(matching: .mouseMoved) { [weak self] event in
                    self?.follow(NSEvent.mouseLocation)
                    return event
                }
            ]
            follow(NSEvent.mouseLocation)
        case .appKit: follow(NSEvent.mouseLocation)
        case .owner: pointerMonitors = []
        }
    }

    public func stopMonitoring() {
        displayTask.take()?.cancel()
        screenParamToken = nil
        pointerMonitors = []
        change(.stopped)
        dwell = nil
    }

    public func follow(_ point: CGPoint, isOverOwnWindow: () -> Bool = { false }) {
        change(.moved(to: point, isOverOwnWindow: isExpanded && !regions.contains { $0.includes(point) } && isOverOwnWindow()))
    }

    func acceptsPress(_ event: NSEvent) -> Bool { hover.acceptsPress(at: event.timestamp, after: pressDelay) }

    func scroll(_ event: WheelEvent, at point: CGPoint) {
        let bar = scene.frame(in: stage).divided(atDistance: scene.barHeight, from: .maxYEdge).slice.insetBy(dx: -hoverSlop, dy: 0)
        let step = swipe.next(on: event, isInside: bar.includes(point), distance: swipeDistance ?? .infinity)
        swipe = step.state
        switch step.opens {
        case true?: open()
        case false?: close()
        case nil: break
        }
    }

    // --- [CONTROL]

    func click() { change(.clicked) }

    public func open() { change(.opened) }

    public func close() { change(.closed) }

    public func acquirePin() -> NotchSurfacePin {
        let id = UUID()
        change(.held(id))
        return NotchSurfacePin { [weak self] in self?.change(.released(id)) }
    }
}
