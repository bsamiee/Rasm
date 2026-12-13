internal import Algorithms
internal import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
internal import Synchronization
public import Tagged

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

public struct GridCell: Hashable, Codable, Sendable {
    public let columns: Int
    public let rows: Int
    public let column: Int
    public let row: Int
    public let columnSpan: Int
    public let rowSpan: Int

    public init(columns: Int, rows: Int, column: Int = 0, row: Int = 0, columnSpan: Int = 1, rowSpan: Int = 1) {
        (self.columns, self.rows, self.column, self.row, self.columnSpan, self.rowSpan) = (columns, rows, column, row, columnSpan, rowSpan)
    }

    public var region: CGRect { WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row, columnSpan: columnSpan, rowSpan: rowSpan) }
}

@TaggedCodable public enum PlacementPreset: Hashable, Sendable {
    // --- [DEFAULTS]

    public struct Defaults: Hashable, Codable, Sendable {
        public static let standard = Self()

        public var almostMaximizeMargin = 0.05
        public var sidebarFraction = 0.22

        public init(almostMaximizeMargin: Double = 0.05, sidebarFraction: Double = 0.22) { (self.almostMaximizeMargin, self.sidebarFraction) = (almostMaximizeMargin, sidebarFraction) }
    }

    public struct CatalogEntry: Hashable, Sendable {
        public let id: String
        public let title: String
        public let preset: PlacementPreset

        public init(id: String, title: String, preset: PlacementPreset) { (self.id, self.title, self.preset) = (id, title, preset) }
    }

    // --- [CASES]

    case grid(cell: GridCell)
    case maximize
    case inset(margin: Double)
    case maximizeAxis(axis: LayoutAxis)
    case edgeBand(edge: DisplayDirection, fraction: Double)
    case anchor(anchor: CustomAnchor)
    case reasonableSize
    case fill
    case scale(axis: LayoutAxis, factor: Double)

    // --- [PRESETS]

    public static let leftHalf: Self = .grid(cell: GridCell(columns: 2, rows: 1, column: 0))
    public static let rightHalf: Self = .grid(cell: GridCell(columns: 2, rows: 1, column: 1))
    public static let topHalf: Self = .grid(cell: GridCell(columns: 1, rows: 2, row: 0))
    public static let bottomHalf: Self = .grid(cell: GridCell(columns: 1, rows: 2, row: 1))
    public static let centerHalf: Self = .grid(cell: GridCell(columns: 4, rows: 1, column: 1, columnSpan: 2))
    public static let verticalCenterHalf: Self = .grid(cell: GridCell(columns: 1, rows: 4, row: 1, rowSpan: 2))
    public static let topLeft: Self = .grid(cell: GridCell(columns: 2, rows: 2, column: 0, row: 0))
    public static let topRight: Self = .grid(cell: GridCell(columns: 2, rows: 2, column: 1, row: 0))
    public static let bottomLeft: Self = .grid(cell: GridCell(columns: 2, rows: 2, column: 0, row: 1))
    public static let bottomRight: Self = .grid(cell: GridCell(columns: 2, rows: 2, column: 1, row: 1))
    public static let leftThird: Self = .grid(cell: GridCell(columns: 3, rows: 1, column: 0))
    public static let centerThird: Self = .grid(cell: GridCell(columns: 3, rows: 1, column: 1))
    public static let rightThird: Self = .grid(cell: GridCell(columns: 3, rows: 1, column: 2))
    public static let leftTwoThirds: Self = .grid(cell: GridCell(columns: 3, rows: 1, column: 0, columnSpan: 2))
    public static let centerTwoThirds: Self = .grid(cell: GridCell(columns: 6, rows: 1, column: 1, columnSpan: 4))
    public static let rightTwoThirds: Self = .grid(cell: GridCell(columns: 3, rows: 1, column: 1, columnSpan: 2))
    public static let topThird: Self = .grid(cell: GridCell(columns: 1, rows: 3, row: 0))
    public static let middleThird: Self = .grid(cell: GridCell(columns: 1, rows: 3, row: 1))
    public static let bottomThird: Self = .grid(cell: GridCell(columns: 1, rows: 3, row: 2))
    public static let topTwoThirds: Self = .grid(cell: GridCell(columns: 1, rows: 3, row: 0, rowSpan: 2))
    public static let bottomTwoThirds: Self = .grid(cell: GridCell(columns: 1, rows: 3, row: 1, rowSpan: 2))
    public static let firstFourth: Self = .grid(cell: GridCell(columns: 4, rows: 1, column: 0))
    public static let secondFourth: Self = .grid(cell: GridCell(columns: 4, rows: 1, column: 1))
    public static let thirdFourth: Self = .grid(cell: GridCell(columns: 4, rows: 1, column: 2))
    public static let lastFourth: Self = .grid(cell: GridCell(columns: 4, rows: 1, column: 3))
    public static let leftThreeFourths: Self = .grid(cell: GridCell(columns: 4, rows: 1, column: 0, columnSpan: 3))
    public static let centerThreeFourths: Self = .grid(cell: GridCell(columns: 8, rows: 1, column: 1, columnSpan: 6))
    public static let rightThreeFourths: Self = .grid(cell: GridCell(columns: 4, rows: 1, column: 1, columnSpan: 3))
    public static let almostMaximize: Self = .inset(margin: Defaults.standard.almostMaximizeMargin)
    public static let maximizeWidth: Self = .maximizeAxis(axis: .horizontal)
    public static let maximizeHeight: Self = .maximizeAxis(axis: .vertical)
    public static let todo: Self = .edgeBand(edge: .right, fraction: Defaults.standard.sidebarFraction)
    public static let center: Self = .anchor(anchor: .center)
    public static let macOSCenter: Self = .anchor(anchor: .macOSCenter)
    public static let doubleWidth: Self = .scale(axis: .horizontal, factor: 2)
    public static let doubleHeight: Self = .scale(axis: .vertical, factor: 2)
    public static let halveWidth: Self = .scale(axis: .horizontal, factor: 0.5)
    public static let halveHeight: Self = .scale(axis: .vertical, factor: 0.5)

    // --- [CATALOG]

    public static let catalog: [CatalogEntry] = {
        func entry(_ id: String, _ preset: Self, title: String? = nil) -> CatalogEntry { CatalogEntry(id: id, title: title ?? id.replacingOccurrences(of: "-", with: " ").capitalized, preset: preset) }
        func matrix(rows: [String], columns: [String], suffix: String, columnSpan: Int = 1) -> [CatalogEntry] {
            let totalColumns = columns.count + columnSpan - 1
            return product(rows.indexed(), columns.indexed()).map { row, column in
                entry("\(row.element)-\(column.element)-\(suffix)", .grid(cell: GridCell(columns: totalColumns, rows: rows.count, column: column.index, row: row.index, columnSpan: columnSpan)))
            }
        }
        func strips(_ names: [String], suffix: String) -> [CatalogEntry] {
            names.indexed().map { index, name in entry("\(name)-\(suffix)", .grid(cell: GridCell(columns: names.count, rows: 1, column: index))) }
        }
        let twoRows = ["top", "bottom"]
        let threeRows = ["top", "middle", "bottom"]
        let fourRows = ["top", "upper-middle", "lower-middle", "bottom"]
        let twoCols = ["left", "right"]
        let threeCols = ["left", "center", "right"]
        let fourCols = ["left", "center-left", "center-right", "right"]
        return [
            entry("left-half", .leftHalf), entry("right-half", .rightHalf), entry("top-half", .topHalf), entry("bottom-half", .bottomHalf), entry("center-half", .centerHalf),
            entry("vertical-center-half", .verticalCenterHalf), entry("top-left", .topLeft, title: "Top Left Quarter"), entry("top-right", .topRight, title: "Top Right Quarter"),
            entry("bottom-left", .bottomLeft, title: "Bottom Left Quarter"), entry("bottom-right", .bottomRight, title: "Bottom Right Quarter"), entry("left-third", .leftThird),
            entry("center-third", .centerThird), entry("right-third", .rightThird), entry("left-two-thirds", .leftTwoThirds), entry("center-two-thirds", .centerTwoThirds),
            entry("right-two-thirds", .rightTwoThirds), entry("top-third", .topThird), entry("middle-third", .middleThird), entry("bottom-third", .bottomThird), entry("top-two-thirds", .topTwoThirds),
            entry("bottom-two-thirds", .bottomTwoThirds), entry("first-fourth", .firstFourth), entry("second-fourth", .secondFourth), entry("third-fourth", .thirdFourth),
            entry("last-fourth", .lastFourth), entry("left-three-fourths", .leftThreeFourths), entry("center-three-fourths", .centerThreeFourths), entry("right-three-fourths", .rightThreeFourths)
        ] + matrix(rows: twoRows, columns: twoCols, suffix: "third", columnSpan: 2) + matrix(rows: twoRows, columns: threeCols, suffix: "sixth")
            + matrix(rows: twoRows, columns: fourCols, suffix: "eighth") + matrix(rows: threeRows, columns: threeCols, suffix: "ninth") + matrix(rows: threeRows, columns: fourCols, suffix: "twelfth")
            + matrix(rows: fourRows, columns: fourCols, suffix: "sixteenth") + strips(["first", "second", "third", "fourth", "fifth", "last"], suffix: "vertical-sixth")
            + strips(["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "last"], suffix: "vertical-eighth") + [
                entry("maximize", .maximize), entry("almost-maximize", .almostMaximize), entry("maximize-width", .maximizeWidth), entry("maximize-height", .maximizeHeight), entry("todo", .todo),
                entry("center", .center), entry("macos-center", .macOSCenter, title: "macOS Center"), entry("reasonable-size", .reasonableSize), entry("fill", .fill, title: "Fill Empty Space"),
                entry("double-width", .doubleWidth), entry("double-height", .doubleHeight), entry("halve-width", .halveWidth), entry("halve-height", .halveHeight)
            ]
    }()

    // --- [COMMAND]

    public var command: WindowCommand { .place(action: action) }

    private static func insetRegion(margin: Double) -> CGRect {
        let clamped = min(max(margin, 0), 0.45)
        return CGRect(x: clamped, y: clamped, width: 1 - 2 * clamped, height: 1 - 2 * clamped)
    }

    public var action: WindowAction {
        switch self {
        case .grid(let cell): .region(rect: cell.region)
        case .maximize: .region(rect: WindowPlacement.maximize)
        case .inset(let margin): .region(rect: Self.insetRegion(margin: margin))
        case .maximizeAxis(let axis): .maximizeAxis(axis: axis)
        case .edgeBand(let edge, let fraction): .region(rect: WindowPlacement.maximize.divided(atDistance: min(max(fraction, 0), 1), from: edge.rectEdge).slice)
        case .anchor(let anchor): .custom(placement: CustomPlacement(positionMode: .anchor(anchor: anchor)))
        case .reasonableSize: .reasonableSize
        case .fill: .fill(avoiding: [])
        case .scale(let axis, let factor): .scale(axes: [axis], factor: factor, minimum: nil)
        }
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
            trigger: fields.decodeField(forKey: .trigger), command: fields.decodeField(forKey: .command), id: fields.decodeField(forKey: .id),
            sequenceOriginID: fields.decodeField(forKey: .sequenceOriginID), allowsReservedShortcut: fields.decodeField(forKey: .allowsReservedShortcut, as: Bool?.self) ?? false)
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
        switch Result(catching: { try Regex<AnyRegexOutput>(rawValue) }) {
        case .success(let regex):
            self.rawValue = rawValue
            expression = Mutex(regex)
        case .failure: return nil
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
