internal import Algorithms
public import CoreGraphics
public import Desktop
public import Encoding
public import Foundation
public import Interface
internal import MemberwiseInit
public import Trackpad
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GestureBinding: Hashable, Codable, Sendable {
    public enum Action: Hashable, Codable, Sendable {
        case execute(WindowCommand)
        case stripViewport(fallback: WindowCommand?)
    }

    @Init(label: "_") public let direction: TouchRecognizer.Direction
    public let fingerCount: Int

    init?(_ event: TouchRecognizer.Event) {
        switch event.gesture {
        case .pinch where event.scale == 1, .rotation where event.rotation ?? 0 == 0: return nil
        case .swipe, .pinch, .rotation: self.init(event.direction, fingerCount: event.fingerCount)
        }
    }

    public static func focusingTiles(stripFingers: Int = 3, among fingerCounts: Set<Int> = TouchRecognizer.Configuration().supportedFingerCounts) -> [Self: Action] {
        let swipes = product(fingerCounts.filter { $0 >= stripFingers }, TouchRecognizer.Direction.allCases).compactMap { count, direction -> (Self, Action)? in
            let binding = Self(direction, fingerCount: count)
            return binding.edge.map { edge in
                let command = WindowCommand.tile(.focus(direction: edge))
                return (binding, count == stripFingers ? .stripViewport(fallback: command) : .execute(command))
            }
        }
        return Dictionary(uniqueKeysWithValues: swipes)
    }

    var dockMotion: DockSwipe.Motion? {
        switch direction {
        case .left, .right: .horizontal
        case .up, .down: .vertical
        case .inward, .outward: .pinch
        case .clockwise, .counterclockwise: nil
        }
    }

    var edge: Direction? {
        switch direction {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        case .inward, .outward, .clockwise, .counterclockwise: nil
        }
    }
}

public struct EdgeHideInteractionPolicy: Hashable, Codable, Sendable {
    public var geometry = EdgeHidePolicy()
    @Seconds public var hoverRevealDebounce = Duration.milliseconds(80)
    @Seconds public var hoverThrottle = Duration.milliseconds(32)
    public var revealOnApplicationActivate = true
    public var restoreOnShutdown = true

    public init() {}
}

public struct HoverFocusPolicy: Hashable, Codable, Sendable {
    @Seconds public var delay = Duration.milliseconds(150)
    public var raises = false

    public init() {}

    fileprivate var clamped: Self {
        var policy = self
        policy.delay = max(.zero, delay)
        return policy
    }
}

public struct DesktopPolicy: Hashable, Codable, Sendable {
    public static let standard = Self()

    private static let radialCommands = [Direction.up, .right, .down, .left, .up].adjacentPairs().flatMap { edge, next -> [WindowCommand] in
        let column = max(0, edge.step.dx + next.step.dx)
        let row = max(0, edge.step.dy + next.step.dy)
        return [.place(.half(edge)), .place(.frame(by: .grid(cell: GridCell(columns: 2, rows: 2, column: column, row: row))))]
    }

    public var padding = PaddingPolicy(stageManagerStrip: 190, stageManagerGap: 8)
    public var initialZoneKind: ZoneLayoutKind?
    public var radialMetrics = RadialMenuStyle.Metrics.standard
    public var radialSlotCount = Self.radialCommands.count
    public var radialSlotCommands = Dictionary(uniqueKeysWithValues: zip(Self.radialCommands.indices, Self.radialCommands))
    public var radialCenterCommand: WindowCommand? = .place(.maximize)
    public var radialPlacements: [RadialItem<Int>?]?
    public var radialCommit = RadialMenuStyle.Commit.release()
    public var radialGestures: Set<TouchRecognizer.Gesture> = [.swipe, .pinch]
    public var lockRadialMenuToCenter = false
    public var hideOnNoSelection = false

    public var gestureBindings = GestureBinding.focusingTiles()
    public var stripDynamics = StripDynamicsPolicy()
    public var stripLayout = StripLayoutPolicy()
    public var maximumTileStack = 32
    public var edgeHiding = EdgeHideInteractionPolicy()

    public var switcherProfiles: [SwitcherProfile] = [
        SwitcherProfile(slot: 1, title: String(localized: "All Windows", bundle: .module)),
        SwitcherProfile(slot: 2, title: String(localized: "Active App", bundle: .module), filter: SwitcherFilter(conditions: [.activeApp])),
        SwitcherProfile(slot: 3, title: String(localized: "Active Space", bundle: .module), filter: SwitcherFilter(conditions: [.activeSpace]), order: .spaceOrder)
    ]

    public var switcherColumns = 4
    public var dragOpacity: Float = 0.65
    public var minimumDragOpacity: Float = 0.1
    public var minimumRuleOpacity = 0.05
    public var directionalProjectionThreshold: CGFloat = 0.5
    public var makeDraggedWindowTransparent = false
    public var restoreWindowFrameOnDrag = false
    public var repositionOnDisplayChange = true
    public var displayOrder = DisplaySelector.Order.clockwise
    public var wrapDisplays = true
    public var minimumDisplayAlignment: Double?
    public var minimumEdgeOverlap: Double?
    public var frameWrite = FrameWritePolicy(settlingDelays: [.milliseconds(150), .milliseconds(150)])
    public var trackingFrameWrite = FrameWritePolicy()
    public var fallbackWindowCornerRadii = BezelRadii.uniform(16)
    public var undoDepth = 128
    public var newWindowPlacement: WindowAction?
    public var cursorFollowFocus = false
    public var hoverFocus: HoverFocusPolicy?
    public var cooperativeResizeTolerance = CGSize(width: 6, height: 6)
    public var minimumWindowSize = CGSize(width: 100, height: 100)
    @Seconds public var noticeDuration = Duration.milliseconds(1_200)
    @Seconds public var noticeDurationPerWord = Duration.milliseconds(400)
    public var defaultLayoutMode = LayoutMode.float
    public var displayLayoutModes: [UUID: LayoutMode] = [:]
    @Seconds public var spaceSwitchTimeout = Duration.milliseconds(250)
    @Seconds public var focusHandoffDelay = Duration.milliseconds(40)
    public var clickFocusExclusions = ApplicationMatcher()
    @Seconds public var focusVerificationTimeout = FocusVerification.standard.timeout
    @Seconds public var focusVerificationInterval = FocusVerification.standard.interval
    @Seconds public var windowReadinessTimeout = Duration.seconds(15)

    public init() {}

    var strip: StripLayoutPolicy {
        var strip = stripLayout
        strip.gap = strip.gap ?? padding.windowGap
        return strip
    }

    func layoutMode(on surface: ZoneSurfaceKey?) -> LayoutMode { surface.flatMap { surface in displayLayoutModes[surface.displayUUID] } ?? defaultLayoutMode }

    var focusVerification: FocusVerification { FocusVerification(timeout: focusVerificationTimeout, interval: focusVerificationInterval) }

    func noticeDuration(reading text: String) -> Duration { noticeDuration > .zero ? max(noticeDuration, noticeDurationPerWord * text.split(whereSeparator: \.isWhitespace).count) : noticeDuration }

    mutating func clamp() {
        radialSlotCount = max(1, radialSlotCount)
        switcherProfiles = switcherProfiles.isEmpty ? Self.standard.switcherProfiles : switcherProfiles
        switcherColumns = max(1, switcherColumns)
        maximumTileStack = max(1, maximumTileStack)
        minimumDragOpacity = minimumDragOpacity.clamped(to: 0...1, fallback: Self.standard.minimumDragOpacity)
        minimumRuleOpacity = minimumRuleOpacity.clamped(to: 0...1, fallback: Self.standard.minimumRuleOpacity)
        minimumDisplayAlignment = minimumDisplayAlignment.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        minimumEdgeOverlap = minimumEdgeOverlap.flatMap { $0.isFinite ? max(0, $0) : nil }
        directionalProjectionThreshold = directionalProjectionThreshold.clamped(fallback: Self.standard.directionalProjectionThreshold)
        dragOpacity = dragOpacity.clamped(to: minimumDragOpacity...1, fallback: Self.standard.dragOpacity)
        undoDepth = max(0, undoDepth)
        cooperativeResizeTolerance = CGSize(
            width: cooperativeResizeTolerance.width.clamped(fallback: Self.standard.cooperativeResizeTolerance.width),
            height: cooperativeResizeTolerance.height.clamped(fallback: Self.standard.cooperativeResizeTolerance.height))
        minimumWindowSize = CGSize(
            width: minimumWindowSize.width.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.minimumWindowSize.width),
            height: minimumWindowSize.height.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.minimumWindowSize.height))
        noticeDuration = max(.zero, noticeDuration)
        noticeDurationPerWord = max(.zero, noticeDurationPerWord)
        spaceSwitchTimeout = max(.zero, spaceSwitchTimeout)
        focusHandoffDelay = max(.zero, focusHandoffDelay)
        focusVerificationTimeout = max(.zero, focusVerificationTimeout)
        focusVerificationInterval = focusVerificationInterval > .zero ? focusVerificationInterval : Self.standard.focusVerificationInterval
        windowReadinessTimeout = max(.zero, windowReadinessTimeout)
        edgeHiding.hoverRevealDebounce = max(.zero, edgeHiding.hoverRevealDebounce)
        edgeHiding.hoverThrottle = max(.zero, edgeHiding.hoverThrottle)
        hoverFocus = hoverFocus?.clamped
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyedDecodingContainer {
    fileprivate func decode(_ type: RadialMenuStyle.Commit.Type, forKey key: Key) throws(any Error) -> RadialMenuStyle.Commit { try decodeIfPresent(type, forKey: key) ?? .release() }
}
