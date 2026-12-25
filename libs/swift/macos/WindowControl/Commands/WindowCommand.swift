internal import Algorithms
internal import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
internal import Keyboard
internal import MemberwiseInit
internal import Search
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

// --- [COMMANDS]

@TaggedCodable(tag: "action") public enum SpaceSelector: Hashable, Sendable {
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
    case next
    case previous
    case up
    case down
    case left
    case right
    case first
    case last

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
}

@TaggedCodable(tag: "action") public enum ZoneCommand: Hashable, Sendable {
    case edit(surface: ZoneSurfaceKey? = nil)
    case assign(layout: ZoneLayout, surface: ZoneSurfaceKey)
    case quickSwitch(hotkey: Int, displayID: Display.ID? = nil)
    case cycleTab(surface: ZoneSurfaceKey, zoneIndex: Int, reverse: Bool)
}

@TaggedCodable public enum WorkspaceTarget: Hashable, Sendable {
    case active
    case space(id: Tagged<Space, UInt64>)
    case logical(key: LogicalWorkspaceKey)
}

@TaggedCodable(tag: "action") public enum WorkspaceCommand: Hashable, Sendable {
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

@TaggedCodable public indirect enum WindowCommand: Hashable, Sendable {
    @TaggedCodable(tag: "action") public enum Placement: Hashable, Sendable {
        case frame(by: WindowAction, name: String? = nil)
        case grid(GridCell)
        case zone(index: Int)
        case zoneSpan(start: Int, end: Int)
        case undo
        case initial

        public static func half(_ edge: DisplayDirection) -> Self { .frame(by: .region(rect: WindowPlacement.gridRegion().divided(atDistance: 0.5, from: edge.rectEdge).slice)) }
    }

    @TaggedCodable(tag: "action") public enum Tile: Hashable, Sendable {
        case focus(direction: DisplayDirection)
        case swap(direction: DisplayDirection)
        case move(direction: DisplayDirection)
        case promote
        case toggleFloating
        case balance
        case flatten
        case container(style: ContainerStyle)
    }

    @TaggedCodable(tag: "action") public enum Strip: Hashable, Sendable {
        case moveColumn(offset: Int)
        case resizeColumn(size: ProportionalSize)
        case centerColumn
        case toggleTabbed
        case consume(direction: DisplayDirection)
        case expel
    }

    @TaggedCodable(tag: "action") public enum Arrangement: Hashable, Sendable {
        case tile(columns: Int? = nil)
        case cascade
        case reverse
    }

    @TaggedCodable(tag: "action") public enum Switcher: Hashable, Sendable {
        case open(slot: Int = 1)
        case move(direction: SwitcherNavigation)
        case perform(command: SystemWindowCommand)
    }

    case place(Placement)
    case tile(Tile)
    case strip(Strip)
    case arrange(Arrangement)
    case switcher(Switcher)
    case zones(ZoneCommand)
    case workspace(WorkspaceCommand)
    case display(DisplaySelector)
    case space(SpaceSelector)
    case system(command: SystemWindowCommand)
    case stash(edge: DisplayDirection)
    case unstash(edge: DisplayDirection)
    case cycle(id: String, steps: [Self], reverseOnShift: Bool = false)
    case paired(primary: Self, opposite: Self)

    public var opposite: Self? {
        switch self {
        case .place(let placement): placement.opposite.map(Self.place)
        case .tile(let tile): tile.opposite.map(Self.tile)
        case .strip(let strip): strip.opposite.map(Self.strip)
        case .switcher(.move(let direction)): .switcher(.move(direction: direction.opposite))
        case .display(.next): .display(.previous)
        case .display(.previous): .display(.next)
        case .display(.direction(let direction)): .display(.direction(direction: direction.opposite))
        case .space(.next): .space(.previous)
        case .space(.previous): .space(.next)
        case .stash(let edge): .unstash(edge: edge)
        case .unstash(let edge): .stash(edge: edge)
        case .paired(_, let opposite): opposite
        case .arrange, .switcher, .zones, .workspace, .display(.index), .space(.index), .system, .cycle: nil
        }
    }

    public func requiresTargetWindow(shiftHeld: Bool = false) -> Bool {
        switch self {
        case .paired(let primary, let opposite): (shiftHeld ? opposite : primary).requiresTargetWindow()
        case .tile(let tile): tile.requiresTargetWindow
        case .place, .display, .system, .stash, .cycle, .workspace(.moveWindow): true
        case .strip, .arrange, .switcher, .zones, .workspace, .space, .unstash: false
        }
    }

    private static let presetTitles = Dictionary(PlacementPreset.catalog.map { entry in (entry.preset.action, entry.title) }) { first, _ in first }

    public var title: LocalizedStringResource {
        switch self {
        case .place(.frame(let action, nil)): Self.presetTitles[action].map { title in LocalizedStringResource(stringLiteral: title) } ?? traits.title
        case .paired(let primary, _): primary.title
        default: traits.title
        }
    }

    var symbol: String { traits.symbol }

    private var traits: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .place(let placement): placement.traits
        case .tile(let tile): tile.traits
        case .strip(let strip): strip.traits
        case .arrange(.tile): (LocalizedStringResource("Tile All Windows", bundle: .module), "square.grid.2x2")
        case .arrange(.cascade): (LocalizedStringResource("Cascade All Windows", bundle: .module), "square.stack")
        case .arrange(.reverse): (LocalizedStringResource("Reverse Window Order", bundle: .module), "arrow.left.arrow.right.square")
        case .switcher(.open): (LocalizedStringResource("Open Window Switcher", bundle: .module), "macwindow.on.rectangle")
        case .switcher(.move): (LocalizedStringResource("Move Switcher Selection", bundle: .module), "macwindow.on.rectangle")
        case .switcher(.perform(let command)), .system(let command): command.traits
        case .zones(let command): (command.title, "square.grid.2x2")
        case .workspace(let command): (command.title, "square.3.layers.3d")
        case .display: (LocalizedStringResource("Move to Display", bundle: .module), "display")
        case .space: (LocalizedStringResource("Switch Space", bundle: .module), "rectangle.3.group")
        case .stash: (LocalizedStringResource("Stash Window", bundle: .module), "tray.and.arrow.down")
        case .unstash: (LocalizedStringResource("Unstash Window", bundle: .module), "tray.and.arrow.up")
        case .cycle: (LocalizedStringResource("Cycle Window Placement", bundle: .module), "arrow.triangle.2.circlepath")
        case .paired(let primary, _): primary.traits
        }
    }
}

extension WindowCommand.Placement {
    fileprivate var opposite: Self? {
        switch self {
        case .frame(let action, let name): action.opposite.map { action in .frame(by: action, name: name) }
        case .grid(let cell): .grid(cell.opposite)
        case .zone, .zoneSpan, .undo, .initial: nil
        }
    }

    fileprivate var traits: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .frame(_, let name?): (LocalizedStringResource(stringLiteral: name), "macwindow")
        case .frame(.maximizeAxis(.horizontal), nil): (LocalizedStringResource("Maximize Width", bundle: .module), "arrow.left.and.right")
        case .frame(.maximizeAxis(.vertical), nil): (LocalizedStringResource("Maximize Height", bundle: .module), "arrow.up.and.down")
        case .frame(.reasonableSize, nil): (LocalizedStringResource("Use Reasonable Size", bundle: .module), "macwindow")
        case .frame(.move, nil): (LocalizedStringResource("Move Window", bundle: .module), "arrow.up.and.down.and.arrow.left.and.right")
        case .frame(.resize, nil), .frame(.adjustSize, nil), .frame(.scale, nil): (LocalizedStringResource("Resize Window", bundle: .module), "macwindow")
        case .frame(.fill, nil): (LocalizedStringResource("Fill Empty Space", bundle: .module), "macwindow")
        case .frame(.region, nil), .frame(.aligned, nil), .frame(.custom, nil), .frame(.proportional, nil), .grid: (LocalizedStringResource("Place Window", bundle: .module), "macwindow")
        case .zone(let index): (LocalizedStringResource("Place in Zone \(index == .max ? index : index + 1)", bundle: .module), "square.grid.2x2")
        case .zoneSpan: (LocalizedStringResource("Span Zones", bundle: .module), "square.grid.2x2")
        case .undo: (LocalizedStringResource("Undo Window Move", bundle: .module), "arrow.uturn.backward")
        case .initial: (LocalizedStringResource("Restore Initial Frame", bundle: .module), "arrow.uturn.backward")
        }
    }
}

extension WindowCommand.Tile {
    fileprivate var opposite: Self? {
        switch self {
        case .focus(let direction): .focus(direction: direction.opposite)
        case .swap(let direction): .swap(direction: direction.opposite)
        case .move(let direction): .move(direction: direction.opposite)
        case .toggleFloating: self
        case .promote, .balance, .flatten, .container: nil
        }
    }

    fileprivate var requiresTargetWindow: Bool {
        switch self {
        case .focus, .swap, .move, .promote, .toggleFloating: true
        case .balance, .flatten, .container: false
        }
    }

    fileprivate var traits: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .focus: (LocalizedStringResource("Focus Tile", bundle: .module), "scope")
        case .swap: (LocalizedStringResource("Swap Tiles", bundle: .module), "arrow.left.arrow.right")
        case .move: (LocalizedStringResource("Move Tile", bundle: .module), "arrow.up.and.down.and.arrow.left.and.right")
        case .promote: (LocalizedStringResource("Promote Tile", bundle: .module), "arrow.up.to.line")
        case .toggleFloating: (LocalizedStringResource("Toggle Floating", bundle: .module), "square.on.square")
        case .balance: (LocalizedStringResource("Balance Tiles", bundle: .module), "equal.square")
        case .flatten: (LocalizedStringResource("Flatten Tiles", bundle: .module), "rectangle.compress.vertical")
        case .container: (LocalizedStringResource("Change Tiling Layout", bundle: .module), "square.grid.2x2")
        }
    }
}

extension WindowCommand.Strip {
    fileprivate var opposite: Self? {
        switch self {
        case .moveColumn(let offset) where offset != Int.min: .moveColumn(offset: -offset)
        case .consume(let direction): .consume(direction: direction.opposite)
        case .toggleTabbed: self
        case .moveColumn, .resizeColumn, .centerColumn, .expel: nil
        }
    }

    fileprivate var traits: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .moveColumn: (LocalizedStringResource("Move Strip Column", bundle: .module), "arrow.up.and.down.and.arrow.left.and.right")
        case .resizeColumn: (LocalizedStringResource("Resize Strip Column", bundle: .module), "arrow.left.and.right.square")
        case .centerColumn: (LocalizedStringResource("Center Strip Column", bundle: .module), "align.horizontal.center")
        case .toggleTabbed: (LocalizedStringResource("Toggle Tabbed Strip", bundle: .module), "rectangle.stack")
        case .consume: (LocalizedStringResource("Consume into Strip Column", bundle: .module), "square.and.arrow.down")
        case .expel: (LocalizedStringResource("Expel from Strip Column", bundle: .module), "square.and.arrow.up")
        }
    }
}

extension SystemWindowCommand {
    fileprivate var traits: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .close: (LocalizedStringResource("Close Window", bundle: .module), "xmark")
        case .minimize: (LocalizedStringResource("Minimize Window", bundle: .module), "minus")
        case .minimizeOthers: (LocalizedStringResource("Minimize Other Windows", bundle: .module), "minus")
        case .fullscreen: (LocalizedStringResource("Toggle Full Screen", bundle: .module), "arrow.up.left.and.arrow.down.right")
        case .hide: (LocalizedStringResource("Hide Application", bundle: .module), "minus")
        case .quit: (LocalizedStringResource("Quit Application", bundle: .module), "xmark")
        }
    }
}

extension ZoneCommand {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .edit: LocalizedStringResource("Edit Zones", bundle: .module)
        case .assign, .quickSwitch: LocalizedStringResource("Switch Zone Layout", bundle: .module)
        case .cycleTab: LocalizedStringResource("Cycle Zone Tab", bundle: .module)
        }
    }
}

extension WorkspaceCommand {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .capture, .editCapture: LocalizedStringResource("Capture Workspace", bundle: .module)
        case .apply, .applyNamed, .switchTo: LocalizedStringResource("Switch Workspace", bundle: .module)
        case .save: LocalizedStringResource("Save Workspace", bundle: .module)
        case .delete: LocalizedStringResource("Delete Workspace", bundle: .module)
        case .undoLayout: LocalizedStringResource("Undo Workspace Layout", bundle: .module)
        case .redoLayout: LocalizedStringResource("Redo Workspace Layout", bundle: .module)
        case .toggleScratchpad: LocalizedStringResource("Toggle Scratchpad", bundle: .module)
        case .setLayoutMode: LocalizedStringResource("Change Layout Mode", bundle: .module)
        case .moveWindow: LocalizedStringResource("Move Window to Workspace", bundle: .module)
        }
    }
}

// --- [PLACEMENTS]

@DefaultedCodable @MemberwiseInit(.public) public struct GridCell: Hashable, Sendable {
    public let columns: Int
    public let rows: Int
    public var column: Int = 0
    public var row: Int = 0
    public var columnSpan: Int = 1
    public var rowSpan: Int = 1

    public var region: CGRect { WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row, columnSpan: columnSpan, rowSpan: rowSpan) }

    var opposite: Self { Self(columns: columns, rows: rows, column: columns - column - columnSpan, row: rows - row - rowSpan, columnSpan: columnSpan, rowSpan: rowSpan) }
}

@TaggedCodable public enum PlacementPreset: Hashable, Sendable {
    @MemberwiseInit(.public) public struct CatalogEntry: Hashable, Sendable {
        public let id: String
        public let title: String
        public let preset: PlacementPreset
    }

    case grid(cell: GridCell)
    case maximize
    case inset(margin: Double)
    case maximizeAxis(axis: LayoutAxis)
    case edgeBand(edge: DisplayDirection, fraction: Double)
    case anchor(anchor: CustomPlacement.Anchor)
    case reasonableSize
    case fill
    case scale(axis: LayoutAxis, factor: Double)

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
    public static let almostMaximize: Self = .inset(margin: 0.05)
    public static let maximizeWidth: Self = .maximizeAxis(axis: .horizontal)
    public static let maximizeHeight: Self = .maximizeAxis(axis: .vertical)
    public static let rightSidebar: Self = .edgeBand(edge: .right, fraction: 0.22)
    public static let center: Self = .anchor(anchor: .center)
    public static let macOSCenter: Self = .anchor(anchor: .macOSCenter)
    public static let doubleWidth: Self = .scale(axis: .horizontal, factor: 2)
    public static let doubleHeight: Self = .scale(axis: .vertical, factor: 2)
    public static let halveWidth: Self = .scale(axis: .horizontal, factor: 0.5)
    public static let halveHeight: Self = .scale(axis: .vertical, factor: 0.5)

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
                entry("maximize", .maximize), entry("almost-maximize", .almostMaximize), entry("maximize-width", .maximizeWidth), entry("maximize-height", .maximizeHeight),
                entry("right-sidebar", .rightSidebar), entry("center", .center), entry("macos-center", .macOSCenter, title: "macOS Center"), entry("reasonable-size", .reasonableSize),
                entry("fill", .fill, title: "Fill Empty Space"), entry("double-width", .doubleWidth), entry("double-height", .doubleHeight), entry("halve-width", .halveWidth),
                entry("halve-height", .halveHeight)
            ]
    }()

    public var command: WindowCommand { .place(.frame(by: action)) }

    public var action: WindowAction {
        switch self {
        case .grid(let cell): .region(rect: cell.region)
        case .maximize: .region(rect: WindowPlacement.gridRegion())
        case .inset(let margin): .region(rect: Self.insetRegion(margin: margin))
        case .maximizeAxis(let axis): .maximizeAxis(axis: axis)
        case .edgeBand(let edge, let fraction): .region(rect: WindowPlacement.gridRegion().divided(atDistance: min(max(fraction, 0), 1), from: edge.rectEdge).slice)
        case .anchor(let anchor): .custom(placement: CustomPlacement(position: .anchor(anchor: anchor)))
        case .reasonableSize: .reasonableSize()
        case .fill: .fill(avoiding: [])
        case .scale(let axis, let factor): .scale(axes: [axis], factor: factor)
        }
    }

    private static func insetRegion(margin: Double) -> CGRect {
        let clamped = min(max(margin, 0), 0.45)
        return CGRect(x: clamped, y: clamped, width: 1 - 2 * clamped, height: 1 - 2 * clamped)
    }
}

// --- [BINDINGS]

@MemberwiseInit(.public) public struct BindingLink<Trigger: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    public let trigger: Trigger
    public let command: WindowCommand
    public var id: UUID = UUID()
    public var sequenceOriginID: UUID? = nil
    public var allowsReservedShortcut: Bool = false

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            trigger: fields.decode(forKey: .trigger), command: fields.decode(forKey: .command), id: fields.decode(forKey: .id), sequenceOriginID: fields.decode(forKey: .sequenceOriginID),
            allowsReservedShortcut: fields.decodeIfPresent(Bool.self, forKey: .allowsReservedShortcut) ?? false)
    }
}

public struct BindingStore<Trigger: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public let bindings: [BindingLink<Trigger>]

    public init(bindings: [BindingLink<Trigger>] = []) { self.bindings = bindings.uniqued(on: \.trigger) }

    public init(from decoder: any Decoder) throws(any Error) { self.init(bindings: try decoder.container(keyedBy: CodingKeys.self).decode(forKey: .bindings)) }

    public func adding(_ binding: BindingLink<Trigger>) -> Self { Self(bindings: bindings.filter { link in link.trigger != binding.trigger } + [binding]) }

    public func removing(id: UUID) -> Self { Self(bindings: bindings.filter { link in link.id != id }) }

    public func link(for trigger: Trigger) -> BindingLink<Trigger>? { bindings.first { link in link.trigger == trigger } }
}

extension BindingStore<SystemShortcut> { func link(matching pressed: SystemShortcut) -> BindingLink<SystemShortcut>? { bindings.first { link in link.trigger.matches(pressed) } } }

// --- [RULES]

@MemberwiseInit(.public) public struct RuleTarget: Hashable, Codable, Sendable {
    public let appBundleID: String
    public let title: String
    public var role: String? = nil
    public var subrole: String? = nil
}

public final class RulePattern: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    private let expression: NSRegularExpression

    public init?(rawValue: String) {
        switch Result(catching: { try NSRegularExpression(pattern: rawValue, options: .useUnicodeWordBoundaries) }) {
        case .success(let expression): (self.rawValue, self.expression) = (rawValue, expression)
        case .failure: return nil
        }
    }

    func matches(_ text: String?, within limit: Duration) -> Bool {
        text.map { text in !expression.matches(in: text, range: NSRange(text.startIndex..., in: text), within: limit).found.isEmpty } ?? false
    }
}

@MemberwiseInit(.public) public struct WindowRuleOutcome: Hashable, Codable, Sendable {
    public var displayIndex: Int? = nil
    public var workspaceSlot: Tagged<VirtualWorkspace, Int>? = nil
    public var zoneIndex: Int? = nil
    public var manageFloating: Bool? = nil
    public var stickyAcrossSpaces: Bool? = nil
    public var opacity: Double? = nil
    public var scratchpadName: String? = nil
    public var command: WindowCommand? = nil
    public var isOneShot: Bool = false
}

@MemberwiseInit(.public) public struct WindowRule: Identifiable, Hashable, Codable, Sendable {
    public let outcome: WindowRuleOutcome
    public var id: UUID = UUID()
    public var appBundlePattern: RulePattern? = nil
    public var titlePattern: RulePattern? = nil
    public var rolePattern: RulePattern? = nil
    public var subrolePattern: RulePattern? = nil

    public func matches(_ target: RuleTarget, within limit: Duration = .milliseconds(50)) -> Bool {
        let tested: [(pattern: RulePattern?, text: String?)] = [(appBundlePattern, target.appBundleID), (titlePattern, target.title), (rolePattern, target.role), (subrolePattern, target.subrole)]
        return tested.allSatisfy { pattern, text in pattern?.matches(text, within: limit) ?? true }
    }
}

@MemberwiseInit(.public) public struct RuleMatcher: Hashable, Codable, Sendable {
    public var rules: [WindowRule] = []
    public var excludedApps: Set<String> = []

    public func matching(_ target: RuleTarget, since previous: RuleTarget? = nil, within limit: Duration = .milliseconds(50)) -> [WindowRule] {
        excludedApps.contains(target.appBundleID) ? [] : rules.filter { rule in rule.matches(target, within: limit) && previous.map { previous in rule.matches(previous, within: limit) } != true }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowAction {
    fileprivate var opposite: Self? {
        switch self {
        case .region(let rect): .region(rect: rect.reflected)
        case .move(let delta): .move(delta: CGVector(dx: -delta.dx, dy: -delta.dy))
        case .resize(let edges, let delta, let threshold): .resize(edges: edges, delta: CGVector(dx: -delta.dx, dy: -delta.dy), pinThreshold: threshold)
        case .adjustSize(let axis, let delta, let threshold): .adjustSize(axis: axis, delta: -delta, pinThreshold: threshold)
        case .scale(let axes, let factor, let minimum) where factor > 0: .scale(axes: axes, factor: 1 / factor, minimum: minimum)
        case .custom(let placement): placement.opposite.map { .custom(placement: $0) }
        case .aligned, .reasonableSize, .maximizeAxis, .scale, .proportional, .fill: nil
        }
    }
}

extension CustomPlacement {
    fileprivate var opposite: Self? {
        switch position {
        case .anchor(let anchor): anchor.opposite.map { Self(position: .anchor(anchor: $0), size: size, unit: unit) }
        case .coordinates: nil
        }
    }
}

extension CustomPlacement.Anchor {
    fileprivate var opposite: Self? {
        let reflected = CGPoint(x: 1 - unit.x, y: 1 - unit.y)
        return Self.allCases.first { anchor in anchor != self && anchor.unit == reflected }
    }
}

extension CGRect { fileprivate var reflected: Self { Self(x: (1 - maxX).nearestFraction, y: (1 - maxY).nearestFraction, width: width, height: height) } }

extension CGFloat {
    fileprivate var nearestFraction: Self {
        (1...64).lazy.map { (denominator: Int) -> Self in (self * Self(denominator)).rounded() / Self(denominator) }.first { (fraction: Self) -> Bool in abs(fraction - self) <= 2 * .ulpOfOne } ?? self
    }
}
