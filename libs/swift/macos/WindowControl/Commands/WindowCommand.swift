public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable public indirect enum WindowCommand: Hashable, Sendable {
    @TaggedCodable(tag: "action") public enum Placement: Hashable, Sendable {
        case frame(by: WindowAction, name: String? = nil)
        case grid(GridCell)
        case zone(index: Int)
        case zoneSpan(start: Int, end: Int)
        case undo
        case initial

        public static func half(_ edge: Direction) -> Self { .frame(by: PlacementPreset.edgeBand(edge: edge, fraction: 0.5).action) }
    }

    @TaggedCodable(tag: "action") public enum Tile: Hashable, Sendable {
        case focus(direction: Direction)
        case swap(direction: Direction)
        case move(direction: Direction)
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
        case consume(direction: Direction)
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

    case focus(raises: Bool = true)
    case place(Placement)
    case tile(Tile)
    case strip(Strip)
    case arrange(Arrangement)
    case switcher(Switcher)
    case zones(ZoneCommand)
    case workspace(WorkspaceCommand)
    case display(DisplaySelector)
    case space(SpaceSelector)
    case moveToSpace(SpaceSelector)
    case system(command: SystemWindowCommand)
    case stash(edge: Direction)
    case unstash(edge: Direction)
    case cycle(id: String, steps: [Self], reverseOnShift: Bool = false)
    case paired(primary: Self, opposite: Self)

    fileprivate static let presets = Dictionary(PlacementPreset.catalog.map { entry in (entry.preset.action, entry) }) { first, _ in first }

    public var opposite: Self? {
        switch self {
        case .place(let placement): placement.opposite.map(Self.place)
        case .tile(let tile): tile.opposite.map(Self.tile)
        case .strip(let strip): strip.opposite.map(Self.strip)
        case .switcher(.move(let direction)): .switcher(.move(direction: direction.opposite))
        case .display(.next): .display(.previous)
        case .display(.previous): .display(.next)
        case .display(.direction(let direction)): .display(.direction(direction: direction.opposite))
        case .space(let selector): selector.opposite.map(Self.space)
        case .moveToSpace(let selector): selector.opposite.map(Self.moveToSpace)
        case .stash(let edge): .unstash(edge: edge)
        case .unstash(let edge): .stash(edge: edge)
        case .paired(_, let opposite): opposite
        case .focus, .arrange, .switcher, .zones, .workspace, .display(.index), .system, .cycle: nil
        }
    }

    public var title: LocalizedStringResource { traits.title }

    var symbol: String { traits.symbol }

    private var traits: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .focus: (LocalizedStringResource("Focus Window", bundle: .module), "scope")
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
        case .moveToSpace: (LocalizedStringResource("Move Window to Space", bundle: .module), "rectangle.portrait.and.arrow.right")
        case .stash: (LocalizedStringResource("Stash Window", bundle: .module), "tray.and.arrow.down")
        case .unstash: (LocalizedStringResource("Unstash Window", bundle: .module), "tray.and.arrow.up")
        case .cycle: (LocalizedStringResource("Cycle Window Placement", bundle: .module), "arrow.triangle.2.circlepath")
        case .paired(let primary, _): primary.traits
        }
    }

    func selecting(shiftHeld: Bool) -> (command: Self, shiftHeld: Bool) {
        switch self {
        case .paired(let primary, let opposite): (shiftHeld ? opposite : primary).selecting(shiftHeld: false)
        default: (self, shiftHeld)
        }
    }

    public func requiresTargetWindow(shiftHeld: Bool = false) -> Bool {
        switch selecting(shiftHeld: shiftHeld).command {
        case .tile(.focus), .tile(.swap), .tile(.move), .tile(.promote), .tile(.toggleFloating): true
        case .focus, .place, .display, .moveToSpace, .system, .stash, .cycle, .workspace(.moveWindow): true
        case .paired, .tile, .strip, .arrange, .switcher, .zones, .workspace, .space, .unstash: false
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
        let fallback: (title: LocalizedStringResource, symbol: String) =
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
        return switch self {
        case .frame(let action, nil): (WindowCommand.presets[action].map { entry in LocalizedStringResource(stringLiteral: entry.title) } ?? fallback.title, fallback.symbol)
        default: fallback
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

// --- [SELECTORS]

@TaggedCodable public enum WindowTarget: Hashable, Sendable {
    case focused
    case window(id: WindowSnapshot.ID)
    case instance(id: UUID)
    case frontmost
    case underCursor(point: CGPoint)
    case application(bundleID: String)
}

@TaggedCodable public enum WorkspaceTarget: Hashable, Sendable {
    case active
    case space(id: Tagged<Space, UInt64>)
    case logical(key: LogicalWorkspaceKey)
}

@TaggedCodable(tag: "action") public enum SpaceSelector: Hashable, Sendable {
    case next
    case previous
    case index(slot: Int)

    var nativeTarget: NativeSpaceTarget {
        switch self {
        case .next: .next
        case .previous: .previous
        case .index(let slot): .space(slot)
        }
    }

    fileprivate var opposite: Self? {
        switch self {
        case .next: .previous
        case .previous: .next
        case .index: nil
        }
    }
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
        let last = max(1, count) - 1
        let stride = min(last, max(1, columns))
        return switch self {
        case .down: index > last - stride ? last : index + stride
        case .up: max(0, index - stride)
        case .next, .right: index < last ? index + 1 : 0
        case .previous, .left: index > 0 ? index - 1 : last
        case .first: 0
        case .last: last
        }
    }
}

// --- [SUBCOMMANDS]

public enum SystemWindowCommand: String, Hashable, Codable, Sendable, CaseIterable {
    case close
    case minimize
    case unminimize
    case minimizeOthers
    case fullscreen
    case hide
    case quit
}

extension SystemWindowCommand {
    var traits: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .close: (LocalizedStringResource("Close Window", bundle: .module), "xmark")
        case .minimize: (LocalizedStringResource("Minimize Window", bundle: .module), "minus")
        case .unminimize: (LocalizedStringResource("Unminimize Window", bundle: .module), "macwindow")
        case .minimizeOthers: (LocalizedStringResource("Minimize Other Windows", bundle: .module), "minus")
        case .fullscreen: (LocalizedStringResource("Toggle Full Screen", bundle: .module), "arrow.up.left.and.arrow.down.right")
        case .hide: (LocalizedStringResource("Hide Application", bundle: .module), "minus")
        case .quit: (LocalizedStringResource("Quit Application", bundle: .module), "xmark")
        }
    }
}

@TaggedCodable(tag: "action") public enum ZoneCommand: Hashable, Sendable {
    case edit(surface: ZoneSurfaceKey? = nil)
    case assign(layout: ZoneLayout, surface: ZoneSurfaceKey)
    case quickSwitch(hotkey: Int, displayID: Display.ID? = nil)
    case cycleTab(surface: ZoneSurfaceKey, zoneIndex: Int, reverse: Bool)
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

    public static func capture(named name: String, reviewing: Bool = false, id: WorkspaceLayoutSnapshot.ID = .init(rawValue: UUID())) -> Self {
        reviewing ? .editCapture(name: name, id: id) : .capture(name: name, id: id)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PlacementPreset { public var command: WindowCommand { .place(.frame(by: action)) } }

extension WindowAction {
    fileprivate var opposite: Self? {
        switch self {
        case .region(let rect) where rect.midX == 0.5 && rect.midY == 0.5: self
        case .region(let rect):
            switch WindowCommand.presets[self]?.preset {
            case .grid(let cell): .region(rect: cell.opposite.region)
            default: .region(rect: CGRect(x: 1 - rect.maxX, y: 1 - rect.maxY, width: rect.width, height: rect.height))
            }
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
