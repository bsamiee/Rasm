internal import Algorithms
public import CoreGraphics
public import Desktop
public import Encoding
public import Interface
internal import Trackpad
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum GestureBinding: Hashable, Codable, Sendable {
    public enum Action: Hashable, Codable, Sendable {
        case execute(WindowCommand)
        case stripViewport(fallback: WindowCommand?)
    }

    case swipe(direction: Direction, fingerCount: Int)
    case pinchIn(fingerCount: Int)
    case pinchOut(fingerCount: Int)
    case rotateClockwise(fingerCount: Int)
    case rotateCounterclockwise(fingerCount: Int)
}

public struct StashInteractionPolicy: Hashable, Codable, Sendable {
    public var geometry = StashPolicy()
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
    public enum RadialPlacement: Hashable, Codable, Sendable {
        case slot(Int)
        case folder(Int, children: [Self?], reach: CGFloat, rootPreference: CGFloat)
    }

    public enum RadialCommit: Hashable, Codable, Sendable {
        case release(latchWithoutTravel: Bool = false)
        case click
    }

    public static let standard = Self()

    private static let radialCommands = [Direction.up, .right, .down, .left, .up].adjacentPairs().flatMap { edge, next -> [WindowCommand] in
        let column = max(0, edge.step.dx + next.step.dx)
        let row = max(0, edge.step.dy + next.step.dy)
        return [.place(.half(edge)), PlacementPreset.grid(cell: GridCell(columns: 2, rows: 2, column: column, row: row)).command]
    }

    public var padding = PaddingPolicy()
    public var initialZoneKind: ZoneLayoutKind?
    public var radialMetrics = RadialMetrics.standard
    public var radialSlotCount = Self.radialCommands.count
    public var radialSlotCommands = Dictionary(uniqueKeysWithValues: zip(Self.radialCommands.indices, Self.radialCommands))
    public var radialCenterCommand: WindowCommand? = PlacementPreset.maximize.command
    public var radialPlacements: [RadialPlacement?]?
    public var radialCommit = RadialCommit.release()
    public var lockRadialMenuToCenter = false
    public var hideOnNoSelection = false

    public var gestureBindings: [GestureBinding: GestureBinding.Action] = {
        let stripFingers = 3
        let fingers = MultitouchPolicy.default.recognition.supportedFingerCounts.filter { $0 >= stripFingers }
        return Dictionary(
            uniqueKeysWithValues: product(fingers, Direction.allCases).map { count, direction -> (GestureBinding, GestureBinding.Action) in
                let command = WindowCommand.tile(.focus(direction: direction))
                return (.swipe(direction: direction, fingerCount: count), count == stripFingers ? .stripViewport(fallback: command) : .execute(command))
            })
    }()

    public var stripDynamics = StripDynamicsPolicy()
    public var stripLayout = StripLayoutPolicy()
    public var maximumTileStack = 32
    public var stash = StashInteractionPolicy()

    public var switcherProfiles: [SwitcherProfile] = [
        SwitcherProfile(slot: 1, title: "All Windows"), SwitcherProfile(slot: 2, title: "Active App", filter: SwitcherFilter(conditions: [.activeApp])),
        SwitcherProfile(slot: 3, title: "Active Space", filter: SwitcherFilter(conditions: [.activeSpace]), order: .spaceOrder)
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
    public var minimumStashOverlap: Double?
    public var frameWrite = FrameWritePolicy()
    public var trackingFrameWrite = FrameWritePolicy(settlingDelays: [])
    public var cascade = WindowArrangement.Cascade()
    public var fallbackWindowCornerRadii = BezelRadii.uniform(16)
    public var undoDepth = 128
    public var openWindowOnActiveMonitor = false
    public var cursorFollowFocus = false
    public var hoverFocus: HoverFocusPolicy?
    public var cooperativeResizeTolerance = 6.0
    public var minimumWindowSize = CGSize(width: 100, height: 100)
    @Seconds public var flashDuration = Duration.milliseconds(1_200)
    @Seconds public var flashDurationPerWord = Duration.milliseconds(400)
    public var defaultLayoutMode = LayoutMode.float
    @Seconds public var spaceSwitchTimeout = Duration.milliseconds(250)
    @Seconds public var focusHandoffDelay = Duration.milliseconds(40)
    public var unclickedApplications = ApplicationSigns(executables: ["wine"], folders: ["winetemp-"], names: ["wine"])
    @Seconds public var focusVerificationTimeout = FocusVerification.standard.timeout
    @Seconds public var focusVerificationInterval = FocusVerification.standard.interval
    @Seconds public var windowReadinessTimeout = Duration.seconds(15)

    public init() {}

    var strip: StripLayoutPolicy {
        var strip = stripLayout
        strip.gap = strip.gap ?? padding.windowGap
        return strip
    }

    var focusVerification: FocusVerification { FocusVerification(timeout: focusVerificationTimeout, interval: focusVerificationInterval) }

    func flashDuration(reading text: String) -> Duration { flashDuration > .zero ? max(flashDuration, flashDurationPerWord * text.split(whereSeparator: \.isWhitespace).count) : flashDuration }

    mutating func clamp() {
        radialSlotCount = max(1, radialSlotCount)
        switcherProfiles = switcherProfiles.isEmpty ? Self.standard.switcherProfiles : switcherProfiles
        switcherColumns = max(1, switcherColumns)
        maximumTileStack = max(1, maximumTileStack)
        minimumDragOpacity = minimumDragOpacity.clamped(to: 0...1, fallback: Self.standard.minimumDragOpacity)
        minimumRuleOpacity = minimumRuleOpacity.clamped(to: 0...1, fallback: Self.standard.minimumRuleOpacity)
        minimumDisplayAlignment = minimumDisplayAlignment.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        minimumStashOverlap = minimumStashOverlap.flatMap { $0.isFinite ? max(0, $0) : nil }
        directionalProjectionThreshold = directionalProjectionThreshold.clamped(fallback: Self.standard.directionalProjectionThreshold)
        dragOpacity = dragOpacity.clamped(to: minimumDragOpacity...1, fallback: Self.standard.dragOpacity)
        undoDepth = max(0, undoDepth)
        cooperativeResizeTolerance = cooperativeResizeTolerance.clamped(fallback: Self.standard.cooperativeResizeTolerance)
        minimumWindowSize = CGSize(
            width: minimumWindowSize.width.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.minimumWindowSize.width),
            height: minimumWindowSize.height.clamped(to: 1...CGFloat.greatestFiniteMagnitude, fallback: Self.standard.minimumWindowSize.height))
        flashDuration = max(.zero, flashDuration)
        flashDurationPerWord = max(.zero, flashDurationPerWord)
        spaceSwitchTimeout = max(.zero, spaceSwitchTimeout)
        focusHandoffDelay = max(.zero, focusHandoffDelay)
        focusVerificationTimeout = max(.zero, focusVerificationTimeout)
        focusVerificationInterval = focusVerificationInterval > .zero ? focusVerificationInterval : Self.standard.focusVerificationInterval
        windowReadinessTimeout = max(.zero, windowReadinessTimeout)
        stash.hoverRevealDebounce = max(.zero, stash.hoverRevealDebounce)
        stash.hoverThrottle = max(.zero, stash.hoverThrottle)
        hoverFocus = hoverFocus?.clamped
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyedDecodingContainer {
    fileprivate func decode(_ type: DesktopPolicy.RadialCommit.Type, forKey key: Key) throws(any Error) -> DesktopPolicy.RadialCommit { try decodeIfPresent(type, forKey: key) ?? .release() }
}
