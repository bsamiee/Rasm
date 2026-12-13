internal import Algorithms
internal import CoreGraphics
internal import Encoding
public import Foundation
internal import Synchronization
public import Tagged
public import Desktop

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable public enum DisplaySelector: Hashable, Sendable {
    case next
    case previous
    case direction(direction: DisplayDirection)
    case index(slot: Int)
}

@TaggedCodable public enum SpaceSelector: Hashable, Sendable {
    case next
    case previous
    case index(slot: Int)
}

public enum SystemWindowCommand: String, Hashable, Codable, Sendable, CaseIterable {
    case close
    case minimize
    case minimizeOthers
    case fullscreen
    case hide
    case quit
}

public enum SwitcherNavigation: String, Hashable, Codable, Sendable, CaseIterable {
    // --- [CASES]

    case next
    case previous
    case up
    case down
    case left
    case right
    case first
    case last

    // --- [QUERIES]

    func destination(from index: Int, count: Int, columns: Int) -> Int {
        let size = max(1, count)
        let stride = min(size, max(1, columns))
        return switch self {
        case .down: min(size - 1, index + stride)
        case .up: max(0, index - stride)
        case .next, .right: (index + 1) % size
        case .previous, .left: (index + size - 1) % size
        case .first: 0
        case .last: size - 1
        }
    }

    fileprivate var opposite: Self {
        switch self {
        case .next: .previous
        case .previous: .next
        case .up: .down
        case .down: .up
        case .left: .right
        case .right: .left
        case .first: .last
        case .last: .first
        }
    }
}

@TaggedCodable public enum ZoneCommand: Hashable, Sendable {
    case edit(surface: ZoneSurfaceKey)
    case assign(layout: ZoneLayout, surface: ZoneSurfaceKey)
    case quickSwitch(hotkey: Int, displayID: DisplayFrame.ID?)
    case cycleTab(surface: ZoneSurfaceKey, zoneIndex: Int, reverse: Bool)
}

@TaggedCodable public enum WorkspaceTarget: Hashable, Sendable {
    case active
    case space(id: Tagged<Space, UInt64>)
    case logical(key: LogicalWorkspaceKey)
}

@TaggedCodable public enum WorkspaceCommand: Hashable, Sendable {
    case capture(name: String, id: WorkspaceLayoutSnapshot.ID)
    case editCapture(name: String, id: WorkspaceLayoutSnapshot.ID)
    case apply(id: WorkspaceLayoutSnapshot.ID)
    case applyNamed(name: String)
    case save(layout: WorkspaceLayoutSnapshot)
    case delete(id: WorkspaceLayoutSnapshot.ID)
    case undoLayout
    case redoLayout
    case switchTo(slot: Tagged<VirtualWorkspace, Int>, on: ZoneSurfaceKey? = nil)
    case toggleScratchpad(name: String)
    case setLayoutMode(on: WorkspaceTarget = .active, mode: LayoutMode)
    case moveWindow(workspace: LogicalWorkspaceKey)

    public static func capture(named name: String, reviewing: Bool = false) -> Self {
        let id = WorkspaceLayoutSnapshot.ID(UUID())
        return reviewing ? .editCapture(name: name, id: id) : .capture(name: name, id: id)
    }
}

extension CustomAnchor {
    fileprivate var opposite: Self? {
        let reflected = CGPoint(x: 1 - traits.unit.x, y: 1 - traits.unit.y)
        return Self.allCases.first { anchor in anchor != self && anchor.traits.unit == reflected }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

@TaggedCodable public indirect enum WindowCommand: Hashable, Sendable {
    // --- [CASES]

    case place(action: WindowAction)
    case custom(name: String, placement: CustomPlacement)
    case cycle(id: String, steps: [Self], reverseOnShift: Bool)
    case snapEdge(edge: DisplayDirection)
    case zone(index: Int)
    case zoneSpan(start: Int, end: Int)
    case tileFocus(direction: DisplayDirection)
    case tileSwap(direction: DisplayDirection)
    case tileMove(direction: DisplayDirection)
    case tilePromote
    case tileToggleFloat
    case tileBalance
    case tileFlatten
    case tileLayout(style: ContainerStyle)
    case tileAll(columns: Int?)
    case cascadeAll
    case stripMove(offset: Int)
    case stripResize(size: ProportionalSize)
    case stripCenter
    case stripToggleTabbed
    case stripConsume(direction: DisplayDirection)
    case stripExpel
    case switcherMove(direction: SwitcherNavigation)
    case switcherAction(action: SystemWindowCommand)
    case switcherOpen(slot: Int)
    case editZones
    case zones(action: ZoneCommand)
    case workspace(action: WorkspaceCommand)
    case display(selector: DisplaySelector)
    case space(selector: SpaceSelector)
    case system(command: SystemWindowCommand)
    case stash(edge: DisplayDirection)
    case unstash(edge: DisplayDirection)
    case undo
    case initial
    case paired(primary: Self, opposite: Self)

    // --- [QUERIES]

    public func requiresTargetWindow(shiftHeld: Bool = false) -> Bool {
        switch self {
        case .paired(let primary, let opposite): (shiftHeld ? opposite : primary).requiresTargetWindow()
        case .workspace(.moveWindow): true
        case .space, .unstash, .switcherMove, .switcherAction, .switcherOpen, .editZones, .zones, .workspace, .tileBalance, .tileFlatten, .tileLayout, .tileAll, .cascadeAll, .stripMove, .stripResize,
            .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel:
            false
        case .place, .custom, .cycle, .snapEdge, .zone, .zoneSpan, .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .display, .system, .stash, .undo, .initial: true
        }
    }

    public var opposite: Self? {
        switch self {
        case .place(let action): action.opposite.map { .place(action: $0) }
        case .custom(let name, let placement): placement.opposite.map { .custom(name: name, placement: $0) }
        case .paired(_, let opposite): opposite
        case .snapEdge(let edge): .snapEdge(edge: edge.opposite)
        case .tileFocus(let direction): .tileFocus(direction: direction.opposite)
        case .tileSwap(let direction): .tileSwap(direction: direction.opposite)
        case .tileMove(let direction): .tileMove(direction: direction.opposite)
        case .stripConsume(let direction): .stripConsume(direction: direction.opposite)
        case .stripMove(let offset) where offset != Int.min: .stripMove(offset: -offset)
        case .switcherMove(let direction): .switcherMove(direction: direction.opposite)
        case .display(.next): .display(selector: .previous)
        case .display(.previous): .display(selector: .next)
        case .display(.direction(let direction)): .display(selector: .direction(direction: direction.opposite))
        case .space(.next): .space(selector: .previous)
        case .space(.previous): .space(selector: .next)
        case .stash(let edge): .unstash(edge: edge)
        case .unstash(let edge): .stash(edge: edge)
        case .tileToggleFloat, .stripToggleTabbed: self
        case .cycle, .zone, .zoneSpan, .tilePromote, .tileBalance, .tileFlatten, .tileLayout, .tileAll, .cascadeAll, .stripMove, .stripResize, .stripCenter, .stripExpel, .switcherAction,
            .switcherOpen, .editZones, .zones, .workspace, .display(.index), .space(.index), .system, .undo, .initial:
            nil
        }
    }
}

public enum PlacementPreset: String, CaseIterable, Hashable, Codable, Sendable {
    // --- [CASES]

    case leftHalf = "left-half"
    case rightHalf = "right-half"
    case topHalf = "top-half"
    case bottomHalf = "bottom-half"
    case centerHalf = "center-half"
    case verticalCenterHalf = "vertical-center-half"
    case topLeft = "top-left"
    case topRight = "top-right"
    case bottomLeft = "bottom-left"
    case bottomRight = "bottom-right"
    case leftThird = "left-third"
    case centerThird = "center-third"
    case rightThird = "right-third"
    case leftTwoThirds = "left-two-thirds"
    case centerTwoThirds = "center-two-thirds"
    case rightTwoThirds = "right-two-thirds"
    case topThird = "top-third"
    case middleThird = "middle-third"
    case bottomThird = "bottom-third"
    case topTwoThirds = "top-two-thirds"
    case bottomTwoThirds = "bottom-two-thirds"
    case firstFourth = "first-fourth"
    case secondFourth = "second-fourth"
    case thirdFourth = "third-fourth"
    case lastFourth = "last-fourth"
    case leftThreeFourths = "left-three-fourths"
    case centerThreeFourths = "center-three-fourths"
    case rightThreeFourths = "right-three-fourths"
    case topLeftThird = "top-left-third"
    case topRightThird = "top-right-third"
    case bottomLeftThird = "bottom-left-third"
    case bottomRightThird = "bottom-right-third"
    case topLeftSixth = "top-left-sixth"
    case topCenterSixth = "top-center-sixth"
    case topRightSixth = "top-right-sixth"
    case bottomLeftSixth = "bottom-left-sixth"
    case bottomCenterSixth = "bottom-center-sixth"
    case bottomRightSixth = "bottom-right-sixth"
    case topLeftEighth = "top-left-eighth"
    case topCenterLeftEighth = "top-center-left-eighth"
    case topCenterRightEighth = "top-center-right-eighth"
    case topRightEighth = "top-right-eighth"
    case bottomLeftEighth = "bottom-left-eighth"
    case bottomCenterLeftEighth = "bottom-center-left-eighth"
    case bottomCenterRightEighth = "bottom-center-right-eighth"
    case bottomRightEighth = "bottom-right-eighth"
    case topLeftNinth = "top-left-ninth"
    case topCenterNinth = "top-center-ninth"
    case topRightNinth = "top-right-ninth"
    case middleLeftNinth = "middle-left-ninth"
    case middleCenterNinth = "middle-center-ninth"
    case middleRightNinth = "middle-right-ninth"
    case bottomLeftNinth = "bottom-left-ninth"
    case bottomCenterNinth = "bottom-center-ninth"
    case bottomRightNinth = "bottom-right-ninth"
    case topLeftTwelfth = "top-left-twelfth"
    case topCenterLeftTwelfth = "top-center-left-twelfth"
    case topCenterRightTwelfth = "top-center-right-twelfth"
    case topRightTwelfth = "top-right-twelfth"
    case middleLeftTwelfth = "middle-left-twelfth"
    case middleCenterLeftTwelfth = "middle-center-left-twelfth"
    case middleCenterRightTwelfth = "middle-center-right-twelfth"
    case middleRightTwelfth = "middle-right-twelfth"
    case bottomLeftTwelfth = "bottom-left-twelfth"
    case bottomCenterLeftTwelfth = "bottom-center-left-twelfth"
    case bottomCenterRightTwelfth = "bottom-center-right-twelfth"
    case bottomRightTwelfth = "bottom-right-twelfth"
    case topLeftSixteenth = "top-left-sixteenth"
    case topCenterLeftSixteenth = "top-center-left-sixteenth"
    case topCenterRightSixteenth = "top-center-right-sixteenth"
    case topRightSixteenth = "top-right-sixteenth"
    case upperMiddleLeftSixteenth = "upper-middle-left-sixteenth"
    case upperMiddleCenterLeftSixteenth = "upper-middle-center-left-sixteenth"
    case upperMiddleCenterRightSixteenth = "upper-middle-center-right-sixteenth"
    case upperMiddleRightSixteenth = "upper-middle-right-sixteenth"
    case lowerMiddleLeftSixteenth = "lower-middle-left-sixteenth"
    case lowerMiddleCenterLeftSixteenth = "lower-middle-center-left-sixteenth"
    case lowerMiddleCenterRightSixteenth = "lower-middle-center-right-sixteenth"
    case lowerMiddleRightSixteenth = "lower-middle-right-sixteenth"
    case bottomLeftSixteenth = "bottom-left-sixteenth"
    case bottomCenterLeftSixteenth = "bottom-center-left-sixteenth"
    case bottomCenterRightSixteenth = "bottom-center-right-sixteenth"
    case bottomRightSixteenth = "bottom-right-sixteenth"
    case firstVerticalSixth = "first-vertical-sixth"
    case secondVerticalSixth = "second-vertical-sixth"
    case thirdVerticalSixth = "third-vertical-sixth"
    case fourthVerticalSixth = "fourth-vertical-sixth"
    case fifthVerticalSixth = "fifth-vertical-sixth"
    case lastVerticalSixth = "last-vertical-sixth"
    case firstVerticalEighth = "first-vertical-eighth"
    case secondVerticalEighth = "second-vertical-eighth"
    case thirdVerticalEighth = "third-vertical-eighth"
    case fourthVerticalEighth = "fourth-vertical-eighth"
    case fifthVerticalEighth = "fifth-vertical-eighth"
    case sixthVerticalEighth = "sixth-vertical-eighth"
    case seventhVerticalEighth = "seventh-vertical-eighth"
    case lastVerticalEighth = "last-vertical-eighth"
    case maximize
    case almostMaximize = "almost-maximize"
    case maximizeWidth = "maximize-width"
    case maximizeHeight = "maximize-height"
    case todo
    case center
    case macOSCenter = "macos-center"
    case reasonableSize = "reasonable-size"
    case fill
    case doubleWidth = "double-width"
    case doubleHeight = "double-height"
    case halveWidth = "halve-width"
    case halveHeight = "halve-height"

    // --- [COMMAND]

    public var command: WindowCommand { .place(action: action) }

    var action: WindowAction {
        switch self {
        case .leftHalf: .region(rect: WindowPlacement.leftHalf)
        case .rightHalf: .region(rect: WindowPlacement.rightHalf)
        case .topHalf: Self.grid(1, 2, column: 0, row: 0)
        case .bottomHalf: .region(rect: WindowPlacement.bottomHalf)
        case .centerHalf: Self.grid(4, 1, column: 1, row: 0, columnSpan: 2)
        case .verticalCenterHalf: Self.grid(1, 4, column: 0, row: 1, rowSpan: 2)
        case .topLeft: Self.grid(2, 2, column: 0, row: 0)
        case .topRight: Self.grid(2, 2, column: 1, row: 0)
        case .bottomLeft: Self.grid(2, 2, column: 0, row: 1)
        case .bottomRight: Self.grid(2, 2, column: 1, row: 1)
        case .leftThird: .region(rect: WindowPlacement.leftThird)
        case .centerThird: .region(rect: WindowPlacement.centerThird)
        case .rightThird: .region(rect: WindowPlacement.rightThird)
        case .leftTwoThirds: Self.grid(3, 1, column: 0, row: 0, columnSpan: 2)
        case .centerTwoThirds: Self.grid(6, 1, column: 1, row: 0, columnSpan: 4)
        case .rightTwoThirds: .region(rect: WindowPlacement.rightTwoThirds)
        case .topThird: Self.grid(1, 3, column: 0, row: 0)
        case .middleThird: Self.grid(1, 3, column: 0, row: 1)
        case .bottomThird: Self.grid(1, 3, column: 0, row: 2)
        case .topTwoThirds: Self.grid(1, 3, column: 0, row: 0, rowSpan: 2)
        case .bottomTwoThirds: Self.grid(1, 3, column: 0, row: 1, rowSpan: 2)
        case .firstFourth: Self.grid(4, 1, column: 0, row: 0)
        case .secondFourth: Self.grid(4, 1, column: 1, row: 0)
        case .thirdFourth: Self.grid(4, 1, column: 2, row: 0)
        case .lastFourth: Self.grid(4, 1, column: 3, row: 0)
        case .leftThreeFourths: Self.grid(4, 1, column: 0, row: 0, columnSpan: 3)
        case .centerThreeFourths: Self.grid(8, 1, column: 1, row: 0, columnSpan: 6)
        case .rightThreeFourths: Self.grid(4, 1, column: 1, row: 0, columnSpan: 3)
        case .topLeftThird: Self.grid(3, 2, column: 0, row: 0, columnSpan: 2)
        case .topRightThird: Self.grid(3, 2, column: 1, row: 0, columnSpan: 2)
        case .bottomLeftThird: Self.grid(3, 2, column: 0, row: 1, columnSpan: 2)
        case .bottomRightThird: Self.grid(3, 2, column: 1, row: 1, columnSpan: 2)
        case .topLeftSixth: Self.grid(3, 2, column: 0, row: 0)
        case .topCenterSixth: Self.grid(3, 2, column: 1, row: 0)
        case .topRightSixth: Self.grid(3, 2, column: 2, row: 0)
        case .bottomLeftSixth: Self.grid(3, 2, column: 0, row: 1)
        case .bottomCenterSixth: Self.grid(3, 2, column: 1, row: 1)
        case .bottomRightSixth: Self.grid(3, 2, column: 2, row: 1)
        case .topLeftEighth: Self.grid(4, 2, column: 0, row: 0)
        case .topCenterLeftEighth: Self.grid(4, 2, column: 1, row: 0)
        case .topCenterRightEighth: Self.grid(4, 2, column: 2, row: 0)
        case .topRightEighth: Self.grid(4, 2, column: 3, row: 0)
        case .bottomLeftEighth: Self.grid(4, 2, column: 0, row: 1)
        case .bottomCenterLeftEighth: Self.grid(4, 2, column: 1, row: 1)
        case .bottomCenterRightEighth: Self.grid(4, 2, column: 2, row: 1)
        case .bottomRightEighth: Self.grid(4, 2, column: 3, row: 1)
        case .topLeftNinth: Self.grid(3, 3, column: 0, row: 0)
        case .topCenterNinth: Self.grid(3, 3, column: 1, row: 0)
        case .topRightNinth: Self.grid(3, 3, column: 2, row: 0)
        case .middleLeftNinth: Self.grid(3, 3, column: 0, row: 1)
        case .middleCenterNinth: Self.grid(3, 3, column: 1, row: 1)
        case .middleRightNinth: Self.grid(3, 3, column: 2, row: 1)
        case .bottomLeftNinth: Self.grid(3, 3, column: 0, row: 2)
        case .bottomCenterNinth: Self.grid(3, 3, column: 1, row: 2)
        case .bottomRightNinth: Self.grid(3, 3, column: 2, row: 2)
        case .topLeftTwelfth: Self.grid(4, 3, column: 0, row: 0)
        case .topCenterLeftTwelfth: Self.grid(4, 3, column: 1, row: 0)
        case .topCenterRightTwelfth: Self.grid(4, 3, column: 2, row: 0)
        case .topRightTwelfth: Self.grid(4, 3, column: 3, row: 0)
        case .middleLeftTwelfth: Self.grid(4, 3, column: 0, row: 1)
        case .middleCenterLeftTwelfth: Self.grid(4, 3, column: 1, row: 1)
        case .middleCenterRightTwelfth: Self.grid(4, 3, column: 2, row: 1)
        case .middleRightTwelfth: Self.grid(4, 3, column: 3, row: 1)
        case .bottomLeftTwelfth: Self.grid(4, 3, column: 0, row: 2)
        case .bottomCenterLeftTwelfth: Self.grid(4, 3, column: 1, row: 2)
        case .bottomCenterRightTwelfth: Self.grid(4, 3, column: 2, row: 2)
        case .bottomRightTwelfth: Self.grid(4, 3, column: 3, row: 2)
        case .topLeftSixteenth: Self.grid(4, 4, column: 0, row: 0)
        case .topCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 0)
        case .topCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 0)
        case .topRightSixteenth: Self.grid(4, 4, column: 3, row: 0)
        case .upperMiddleLeftSixteenth: Self.grid(4, 4, column: 0, row: 1)
        case .upperMiddleCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 1)
        case .upperMiddleCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 1)
        case .upperMiddleRightSixteenth: Self.grid(4, 4, column: 3, row: 1)
        case .lowerMiddleLeftSixteenth: Self.grid(4, 4, column: 0, row: 2)
        case .lowerMiddleCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 2)
        case .lowerMiddleCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 2)
        case .lowerMiddleRightSixteenth: Self.grid(4, 4, column: 3, row: 2)
        case .bottomLeftSixteenth: Self.grid(4, 4, column: 0, row: 3)
        case .bottomCenterLeftSixteenth: Self.grid(4, 4, column: 1, row: 3)
        case .bottomCenterRightSixteenth: Self.grid(4, 4, column: 2, row: 3)
        case .bottomRightSixteenth: Self.grid(4, 4, column: 3, row: 3)
        case .firstVerticalSixth: Self.grid(6, 1, column: 0, row: 0)
        case .secondVerticalSixth: Self.grid(6, 1, column: 1, row: 0)
        case .thirdVerticalSixth: Self.grid(6, 1, column: 2, row: 0)
        case .fourthVerticalSixth: Self.grid(6, 1, column: 3, row: 0)
        case .fifthVerticalSixth: Self.grid(6, 1, column: 4, row: 0)
        case .lastVerticalSixth: Self.grid(6, 1, column: 5, row: 0)
        case .firstVerticalEighth: Self.grid(8, 1, column: 0, row: 0)
        case .secondVerticalEighth: Self.grid(8, 1, column: 1, row: 0)
        case .thirdVerticalEighth: Self.grid(8, 1, column: 2, row: 0)
        case .fourthVerticalEighth: Self.grid(8, 1, column: 3, row: 0)
        case .fifthVerticalEighth: Self.grid(8, 1, column: 4, row: 0)
        case .sixthVerticalEighth: Self.grid(8, 1, column: 5, row: 0)
        case .seventhVerticalEighth: Self.grid(8, 1, column: 6, row: 0)
        case .lastVerticalEighth: Self.grid(8, 1, column: 7, row: 0)
        case .maximize: .region(rect: WindowPlacement.maximize)
        case .almostMaximize: .region(rect: CGRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9))
        case .maximizeWidth: .maximizeAxis(axis: .horizontal)
        case .maximizeHeight: .maximizeAxis(axis: .vertical)
        case .todo: .region(rect: CGRect(x: 0.78, y: 0, width: 0.22, height: 1))
        case .center: .custom(placement: CustomPlacement(positionMode: .anchor(anchor: .center)))
        case .macOSCenter: .custom(placement: CustomPlacement(positionMode: .anchor(anchor: .macOSCenter)))
        case .reasonableSize: .reasonableSize
        case .fill: .fill(avoiding: [])
        case .doubleWidth: .scale(axes: [.horizontal], factor: 2, minimum: nil)
        case .doubleHeight: .scale(axes: [.vertical], factor: 2, minimum: nil)
        case .halveWidth: .scale(axes: [.horizontal], factor: 0.5, minimum: nil)
        case .halveHeight: .scale(axes: [.vertical], factor: 0.5, minimum: nil)
        }
    }

    private static func grid(_ columns: Int, _ rows: Int, column: Int, row: Int, columnSpan: Int = 1, rowSpan: Int = 1) -> WindowAction {
        .region(rect: WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row, columnSpan: columnSpan, rowSpan: rowSpan))
    }
}

extension WindowAction {
    fileprivate var opposite: Self? {
        switch self {
        case .region(let rect): .region(rect: rect.reflected)
        case .move(let delta): .move(delta: CGVector(dx: -delta.dx, dy: -delta.dy))
        case .resize(let edges, let delta, let threshold): .resize(edges: edges, delta: CGVector(dx: -delta.dx, dy: -delta.dy), pinThreshold: threshold)
        case .adjustSize(let axis, let delta, let threshold): .adjustSize(axis: axis, delta: -delta, pinThreshold: threshold)
        case .scale(let axes, let factor, let minimum) where factor > 0: .scale(axes: axes, factor: 1 / factor, minimum: minimum)
        case .proportional(let source, let target): .proportional(from: target, to: source)
        case .custom(let placement): placement.opposite.map { .custom(placement: $0) }
        case .aligned, .reasonableSize, .maximizeAxis, .scale, .fill: nil
        }
    }
}

extension CustomPlacement {
    fileprivate var opposite: Self? {
        switch positionMode {
        case .anchor(let anchor): anchor.opposite.map { Self(positionMode: .anchor(anchor: $0), sizeMode: sizeMode, unit: unit) }
        case .coordinates: nil
        }
    }
}

public struct BindingLink<Trigger: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let id: UUID
    public let trigger: Trigger
    public let command: WindowCommand
    public let sequenceOriginID: UUID?
    public let allowsReservedShortcut: Bool

    // --- [INITIALIZATION]

    public init(trigger: Trigger, command: WindowCommand, id: UUID = UUID(), sequenceOriginID: UUID? = nil, allowsReservedShortcut: Bool = false) {
        (self.id, self.trigger, self.command, self.sequenceOriginID, self.allowsReservedShortcut) = (id, trigger, command, sequenceOriginID, allowsReservedShortcut)
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        try self.init(
            trigger: fields.decodeField(forKey: .trigger), command: fields.decodeField(forKey: .command), id: fields.decodeField(forKey: .id), sequenceOriginID: fields.decodeField(forKey: .sequenceOriginID),
            allowsReservedShortcut: fields.decodeField(forKey: .allowsReservedShortcut, as: Bool?.self) ?? false)
    }
}

public struct BindingStore<Trigger: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    // --- [PROPERTIES]

    public let bindings: [BindingLink<Trigger>]

    // --- [INITIALIZATION]

    public init(bindings: [BindingLink<Trigger>] = []) { self.bindings = bindings.uniqued(on: \.trigger) }

    public init(from decoder: any Decoder) throws(DecodingError) {
        try self.init(bindings: DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }.decodeField(forKey: .bindings))
    }

    // --- [OPERATIONS]

    public func adding(_ binding: BindingLink<Trigger>) -> Self { Self(bindings: bindings.filter { link in link.trigger != binding.trigger } + [binding]) }

    public func removing(id: UUID) -> Self { Self(bindings: bindings.filter { link in link.id != id }) }

    public func link(for trigger: Trigger) -> BindingLink<Trigger>? { bindings.first { link in link.trigger == trigger } }
}

public struct RuleTarget: Hashable, Codable, Sendable {
    public let appBundleID: String
    public let title: String
    public let role: String?
    public let subrole: String?

    public init(appBundleID: String, title: String, role: String? = nil, subrole: String? = nil) { (self.appBundleID, self.title, self.role, self.subrole) = (appBundleID, title, role, subrole) }
}

public final class RulePattern: RawRepresentable, Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let rawValue: String
    private let expression: Mutex<Regex<AnyRegexOutput>>

    public init?(rawValue: String) {
        switch try? Regex<AnyRegexOutput>(rawValue) {
        case let regex?:
            self.rawValue = rawValue
            expression = Mutex(regex)
        case nil: return nil
        }
    }

    // --- [MATCHING]

    func matches(_ text: String?) -> Bool { text.map { text in expression.withLock { regex in text.contains(regex) } } ?? false }
}

public struct WindowRuleOutcome: Hashable, Codable, Sendable {
    public let displayIndex: Int?
    public let spaceIndex: Int?
    public let zoneIndex: Int?
    public let manageFloating: Bool?
    public let stickyAcrossSpaces: Bool?
    public let opacity: Double?
    public let scratchpadName: String?
    public let command: WindowCommand?
    public let isOneShot: Bool

    public init(
        displayIndex: Int? = nil, spaceIndex: Int? = nil, zoneIndex: Int? = nil, manageFloating: Bool? = nil, stickyAcrossSpaces: Bool? = nil, opacity: Double? = nil, scratchpadName: String? = nil,
        command: WindowCommand? = nil, isOneShot: Bool = false
    ) {
        (self.displayIndex, self.spaceIndex, self.zoneIndex) = (displayIndex, spaceIndex, zoneIndex)
        (self.manageFloating, self.stickyAcrossSpaces, self.opacity) = (manageFloating, stickyAcrossSpaces, opacity)
        (self.scratchpadName, self.command, self.isOneShot) = (scratchpadName, command, isOneShot)
    }
}

public struct WindowRule: Identifiable, Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let id: UUID
    public let outcome: WindowRuleOutcome
    public let appBundlePattern: RulePattern?
    public let titlePattern: RulePattern?
    public let rolePattern: RulePattern?
    public let subrolePattern: RulePattern?

    // --- [INITIALIZATION]

    public init(
        outcome: WindowRuleOutcome, id: UUID = UUID(), appBundlePattern: RulePattern? = nil, titlePattern: RulePattern? = nil, rolePattern: RulePattern? = nil, subrolePattern: RulePattern? = nil
    ) { (self.id, self.outcome, self.appBundlePattern, self.titlePattern, self.rolePattern, self.subrolePattern) = (id, outcome, appBundlePattern, titlePattern, rolePattern, subrolePattern) }

    // --- [MATCHING]

    public func matches(_ target: RuleTarget) -> Bool {
        let texts: [String?] = [target.appBundleID, target.title, target.role, target.subrole]
        return zip([appBundlePattern, titlePattern, rolePattern, subrolePattern], texts).allSatisfy { pattern, text in pattern?.matches(text) ?? true }
    }
}

public struct RuleMatcher: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let rules: [WindowRule]
    public let excludedApps: Set<String>

    public init(rules: [WindowRule] = [], excludedApps: Set<String> = []) { (self.rules, self.excludedApps) = (rules, excludedApps) }

    // --- [MATCHING]

    public func matching(_ target: RuleTarget, since previous: RuleTarget? = nil) -> [WindowRule] {
        excludedApps.contains(target.appBundleID) ? [] : rules.filter { rule in rule.matches(target) && previous.map(rule.matches) != true }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { fileprivate var reflected: Self { Self(x: (1 - maxX).nearestFraction, y: (1 - maxY).nearestFraction, width: width, height: height) } }

extension CGFloat {
    fileprivate var nearestFraction: Self {
        (1...64).lazy.map { (denominator: Int) -> Self in (self * Self(denominator)).rounded() / Self(denominator) }.first { (fraction: Self) -> Bool in abs(fraction - self) <= 2 * .ulpOfOne } ?? self
    }
}
