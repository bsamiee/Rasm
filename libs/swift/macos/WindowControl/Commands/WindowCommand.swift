internal import Algorithms
public import CasePaths
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
public import OrderedCollections
public import Tagged
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @TaggedCodable public indirect enum WindowCommand: Hashable, Sendable {
    @CasePathable @TaggedCodable(tag: "action") public enum Placement: Hashable, Sendable {
        case frame(by: WindowAction, name: String? = nil)
        case grid(GridCell, displays: [UUID: GridCell] = [:], margins: PaddingInsets? = nil, gaps: PaddingInsets? = nil)
        case zone(index: Int)
        case zoneSpan(start: Int, end: Int)
        case undo
        case initial

        public static let maximize = Self.frame(by: .grid(cell: GridCell()))

        public static func half(_ edge: Direction) -> Self { .frame(by: .grid(cell: .half(edge))) }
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

    @CasePathable @TaggedCodable(tag: "action") public enum Switcher: Hashable, Sendable {
        case open(slot: Int = 1)
        case move(direction: SwitcherNavigation)
        case perform(SystemWindowCommand)
    }

    case focus(raises: Bool = true)
    case place(Placement)
    case tile(Tile)
    case strip(Strip)
    case arrange(WindowArrangement)
    case switcher(Switcher)
    case zones(ZoneCommand)
    case workspace(WorkspaceCommand)
    case display(DisplaySelector)
    case space(SpaceSelector)
    case moveToSpace(SpaceSelector)
    case system(SystemWindowCommand)
    case hideAtEdge(edge: Direction, display: DisplaySelector? = nil)
    case restoreFromEdge(edge: Direction? = nil, display: DisplaySelector? = nil)
    case cycle(id: String, steps: [Self], reverseOnShift: Bool = false)
    case paired(primary: Self, opposite: Self)

    public struct Group: Sendable {
        public let title: LocalizedStringResource
        public let symbol: String
        public let choices: [WindowCommand]

        fileprivate static let grid = Self(title: .init("Grid Cell", bundle: .module), symbol: "rectangle.split.2x2", choices: [])
        fileprivate static let halves = Self(title: .init("Half", bundle: .module), symbol: "rectangle.split.2x1", choices: Direction.allCases.map { .place(.half($0)) })
        fileprivate static let displays = Self(
            title: .init("Move to Display", bundle: .module), symbol: "display.2", choices: [.display(.next), .display(.previous)] + Direction.allCases.map { .display(.direction(direction: $0)) })
        fileprivate static let spaces = Self(title: .init("Switch Space", bundle: .module), symbol: "rectangle.split.3x1", choices: SpaceSelector.choices.map(WindowCommand.space))
        fileprivate static let destinations = Self(
            title: .init("Move Window to Space", bundle: .module), symbol: "rectangle.portrait.and.arrow.right", choices: SpaceSelector.choices.map(WindowCommand.moveToSpace))
    }

    @MemberwiseInit(.fileprivate, optionalsDefaultNil: true) public struct Descriptor: Sendable {
        @Init(label: "_") public let command: WindowCommand
        @Init(label: "_") public let title: LocalizedStringResource
        @Init(label: "_") public let symbol: String
        fileprivate let id: String?
        public let opposite: WindowCommand?
        public let group: Group?
        public var grid: GridCell? { command.grid }
        let side: Direction?
        let index: Int?
        @Init(default: LocalizedStringResource("Number", bundle: .module)) let indexTitle: LocalizedStringResource
        let nativeAction: SystemWindowAction?
        fileprivate let withDirection: (@Sendable (Direction) -> WindowCommand)?
        fileprivate let withIndex: (@Sendable (Int?) -> WindowCommand)?

        fileprivate init(_ command: WindowCommand, presenting primary: Self, opposite: WindowCommand? = nil) { self.init(command, primary.title, primary.symbol, opposite: opposite) }

        fileprivate static func directional(
            _ title: LocalizedStringResource, _ symbol: String, _ id: String?, _ side: Direction, opposite: WindowCommand? = nil, nativeAction: SystemWindowAction? = nil,
            withDirection: @escaping @Sendable (Direction) -> WindowCommand
        ) -> Self { Self(withDirection(side), title, symbol, id: id, opposite: opposite ?? withDirection(side.opposite), side: side, nativeAction: nativeAction, withDirection: withDirection) }

        public var entity: WindowCommandEntity? { WindowCommand.catalog[id: command]?.id.map { WindowCommandEntity(id: $0, command: command) } }

        var targeting: Targeting? { command.selecting(shiftHeld: false).targeting }

        var choices: [(command: WindowCommand, title: LocalizedStringResource)] {
            let named = group?.choices ?? withDirection.map { Direction.allCases.map($0) }
            let entries = named?.map { (command: $0, title: $0.descriptor.title) } ?? WindowCommand.catalog.map { (command: $0.command, title: $0.title) }
            let numbered = withIndex.map { (command: $0(index ?? 1), title: LocalizedStringResource("By number", bundle: .module)) }
            return chain(entries, [numbered, (command: command, title: title)].compacted()).uniqued(on: \.command)
        }
    }

    public static let catalog: IdentifiedArray<Self, Descriptor> = {
        let directions = Direction.allCases.flatMap { direction -> [Self] in
            [
                .hideAtEdge(edge: direction), .restoreFromEdge(edge: direction), .tile(.focus(direction: direction)), .tile(.swap(direction: direction)), .tile(.move(direction: direction)),
                .strip(.consume(direction: direction))
            ]
        }
        let actions: [Self] = [
            .focus(), .restoreFromEdge(), .tile(.promote), .tile(.toggleFloating), .tile(.balance), .tile(.flatten), .arrange(.tile()), .arrange(.cascade(.init())), .arrange(.reverse),
            .strip(.centerColumn), .strip(.toggleTabbed), .strip(.expel), .place(.undo), .place(.initial), .zones(.edit()), .switcher(.open()), .workspace(.undoLayout), .workspace(.redoLayout)
        ]
        let destinations = [Group.displays, .spaces, .destinations].flatMap(\.choices)
        let commands = Placement.presets.map { Self.place($0) } + directions + actions + destinations + SystemWindowCommand.allCases.map(Self.system)
        return IdentifiedArray(uniqueElements: commands.map { $0.makeDescriptor() }, id: \.command)
    }()

    public var descriptor: Descriptor { Self.catalog[id: self] ?? makeDescriptor() }

    private func makeDescriptor() -> Descriptor {
        switch self {
        case .focus: .init(self, .init("Focus Window", bundle: .module), "scope", id: "focus-window")
        case .place(let placement): placement.descriptor
        case .tile(.focus(let edge)): .directional(.init("Focus Tile \(edge.labels.direction)", bundle: .module), "scope", "tile-focus-\(edge.rawValue)", edge) { .tile(.focus(direction: $0)) }
        case .tile(.swap(let edge)):
            .directional(.init("Swap Tile \(edge.labels.direction)", bundle: .module), "arrow.left.arrow.right", "tile-swap-\(edge.rawValue)", edge) { .tile(.swap(direction: $0)) }
        case .tile(.move(let edge)):
            .directional(.init("Move Tile \(edge.labels.direction)", bundle: .module), "arrow.up.and.down.and.arrow.left.and.right", "tile-move-\(edge.rawValue)", edge) { .tile(.move(direction: $0)) }
        case .tile(.promote): .init(self, .init("Promote Tile", bundle: .module), "arrow.up.to.line", id: "tile-promote")
        case .tile(.toggleFloating): .init(self, .init("Toggle Floating", bundle: .module), "square.on.square", id: "tile-toggle-float", opposite: self)
        case .tile(.balance): .init(self, .init("Balance Tiles", bundle: .module), "equal.square", id: "tile-balance")
        case .tile(.flatten): .init(self, .init("Flatten Tiles", bundle: .module), "rectangle.compress.vertical", id: "tile-flatten")
        case .tile(.container): .init(self, .init("Change Tiling Layout", bundle: .module), "square.grid.2x2")
        case .strip(.moveColumn(let offset)):
            .init(self, .init("Move Column", bundle: .module), "arrow.up.and.down.and.arrow.left.and.right", opposite: offset == Int.min ? nil : .strip(.moveColumn(offset: -offset)))
        case .strip(.resizeColumn): .init(self, .init("Resize Column", bundle: .module), "arrow.left.and.right.square")
        case .strip(.centerColumn): .init(self, .init("Center Column", bundle: .module), "align.horizontal.center", id: "strip-center")
        case .strip(.toggleTabbed): .init(self, .init("Toggle Column Tabs", bundle: .module), "rectangle.stack", id: "strip-toggle-tabbed", opposite: self)
        case .strip(.consume(let edge)):
            .directional(.init("Add Window from \(edge.labels.direction) to Column", bundle: .module), "square.and.arrow.down", "strip-consume-\(edge.rawValue)", edge) { direction in
                .strip(.consume(direction: direction))
            }
        case .strip(.expel): .init(self, .init("Move Window to New Column", bundle: .module), "square.and.arrow.up", id: "strip-expel")
        case .arrange(.tile(let length, let direction, let reversesLines)):
            .init(
                self, .init("Tile All Windows", bundle: .module), "square.grid.2x2", id: "tile-all", index: length,
                indexTitle: direction.axis == .horizontal ? .init("Columns", bundle: .module) : .init("Rows", bundle: .module),
                withIndex: { length in .arrange(.tile(lineLength: length, direction: direction, reverseLines: reversesLines)) })
        case .arrange(.cascade): .init(self, .init("Cascade All Windows", bundle: .module), "square.stack", id: "cascade-all")
        case .arrange(.reverse): .init(self, .init("Reverse Window Order", bundle: .module), "arrow.left.arrow.right.square", id: "reverse-all")
        case .switcher(.open(let slot)):
            .init(self, .init("Open Window Switcher", bundle: .module), "interface.window.on.rectangle", id: "switcher-open", index: slot, withIndex: { .switcher($0.map(Switcher.open) ?? .open()) })
        case .switcher(.move(let direction)): .init(self, .init("Move Switcher Selection", bundle: .module), "interface.window.on.rectangle", opposite: .switcher(.move(direction: direction.opposite)))
        case .switcher(.perform(let command)): .init(self, presenting: Self.system(command).descriptor)
        case .zones(.edit): .init(self, .init("Edit Zones", bundle: .module), "square.grid.2x2", id: "edit-zones")
        case .zones(.assign), .zones(.quickSwitch): .init(self, .init("Switch Zone Layout", bundle: .module), "square.grid.2x2")
        case .zones(.cycleTab): .init(self, .init("Cycle Zone Tab", bundle: .module), "square.grid.2x2")
        case .workspace(.capture), .workspace(.editCapture): .init(self, .init("Capture Workspace", bundle: .module), "square.3.layers.3d")
        case .workspace(.apply), .workspace(.applyNamed), .workspace(.switchTo): .init(self, .init("Switch Workspace", bundle: .module), "square.3.layers.3d")
        case .workspace(.save): .init(self, .init("Save Workspace", bundle: .module), "square.3.layers.3d")
        case .workspace(.delete): .init(self, .init("Delete Workspace", bundle: .module), "square.3.layers.3d")
        case .workspace(.undoLayout): .init(self, .init("Undo Workspace Layout", bundle: .module), "arrow.uturn.backward", id: "workspace-undo", opposite: .workspace(.redoLayout))
        case .workspace(.redoLayout): .init(self, .init("Redo Workspace Layout", bundle: .module), "arrow.uturn.forward", id: "workspace-redo", opposite: .workspace(.undoLayout))
        case .workspace(.toggleScratchpad): .init(self, .init("Toggle Scratchpad", bundle: .module), "square.3.layers.3d")
        case .workspace(.setLayoutMode): .init(self, .init("Change Layout Mode", bundle: .module), "square.3.layers.3d")
        case .workspace(.moveWindow): .init(self, .init("Move Window to Workspace", bundle: .module), "square.3.layers.3d")
        case .display(let selector): selector.descriptor
        case .space(let selector):
            selector.descriptor(
                Self.space, in: .spaces, prefix: "space", next: .init("Switch to Next Space", bundle: .module), previous: .init("Switch to Previous Space", bundle: .module),
                slot: { .init("Switch to Space \($0)", bundle: .module) }, direction: { .init("Switch Space \($0)", bundle: .module) })
        case .moveToSpace(let selector):
            selector.descriptor(
                Self.moveToSpace, in: .destinations, prefix: "window-space", next: .init("Move Window to Next Space", bundle: .module),
                previous: .init("Move Window to Previous Space", bundle: .module), slot: { .init("Move Window to Space \($0)", bundle: .module) },
                direction: { .init("Move Window to Space \($0)", bundle: .module) })
        case .hideAtEdge(let edge, let display):
            .directional(
                .init("Hide at \(edge.labels.edge) Edge", bundle: .module), "tray.and.arrow.down", display == nil ? "hide-at-\(edge.labels.name)-edge" : nil, edge,
                opposite: .restoreFromEdge(edge: edge, display: display)
            ) { .hideAtEdge(edge: $0, display: display) }
        case .restoreFromEdge(let edge?, let display):
            .directional(
                .init("Restore from \(edge.labels.edge) Edge", bundle: .module), "tray.and.arrow.up", display == nil ? "restore-from-\(edge.labels.name)-edge" : nil, edge,
                opposite: .hideAtEdge(edge: edge, display: display)
            ) { .restoreFromEdge(edge: $0, display: display) }
        case .restoreFromEdge(nil, let display): .init(self, .init("Restore Windows from Every Edge", bundle: .module), "tray.and.arrow.up", id: display == nil ? "restore-from-edges" : nil)
        case .system(.close): .init(self, .init("Close Window", bundle: .module), "xmark.rectangle", id: "close", nativeAction: .close)
        case .system(.minimize): .init(self, .init("Minimize Window", bundle: .module), "minus.rectangle", id: "minimize", opposite: .system(.unminimize), nativeAction: .minimize)
        case .system(.unminimize): .init(self, .init("Unminimize Window", bundle: .module), "plus.rectangle", id: "unminimize", opposite: .system(.minimize), nativeAction: .unminimize)
        case .system(.minimizeOthers): .init(self, .init("Minimize Other Windows", bundle: .module), "minus.rectangle", id: "minimize-others")
        case .system(.fullscreen): .init(self, .init("Toggle Full Screen", bundle: .module), "arrow.up.left.and.arrow.down.right", id: "full-screen", opposite: self, nativeAction: .toggleFullScreen)
        case .system(.hide): .init(self, .init("Hide Application", bundle: .module), "eye.slash", id: "hide")
        case .system(.quit): .init(self, .init("Quit Application", bundle: .module), "xmark.rectangle", id: "quit")
        case .system(.tile(let layout)): layout.descriptor
        case .cycle: .init(self, .init("Cycle Window Placement", bundle: .module), "arrow.triangle.2.circlepath")
        case .paired(let primary, let opposite): .init(self, presenting: primary.descriptor, opposite: opposite)
        }
    }

    public var index: Int? {
        get { descriptor.index }
        set { self = descriptor.withIndex?(newValue) ?? self }
    }

    public var grid: GridCell? {
        get { self[case: \.place]?.grid }
        set {
            var placement = self[case: \.place]
            placement?.grid = newValue
            self = placement.map(Self.place) ?? self
        }
    }

    public var side: Direction? {
        get { descriptor.side }
        set { self = newValue.flatMap { descriptor.withDirection?($0) } ?? self }
    }

    enum Targeting: Equatable, Sendable {
        case window, application, lead, arrangement

        var requiresWindow: Bool { self != .arrangement }

        var inheritedTitle: LocalizedStringResource {
            switch self {
            case .arrangement: .init("All windows", bundle: .module)
            case .window, .application, .lead: .init("From input", bundle: .module)
            }
        }

        func retaining(_ target: WindowTarget?) -> WindowTarget? {
            switch (self, target) {
            case (.arrangement, .windows), (.window, _), (.application, _): target
            case (.lead, .windows(let ids)) where ids.count == 1: ids.first.map(WindowTarget.window)
            case (.arrangement, _), (.lead, .windows): nil
            case (.lead, _): target
            }
        }
    }

    func selecting(shiftHeld: Bool) -> (command: Self, shiftHeld: Bool, targeting: Targeting?) {
        switch self {
        case .system(.minimize), .system(.unminimize): (self, shiftHeld, .application)
        case .system(.tile(.halves)), .system(.tile(.halfAndQuarters)), .system(.tile(.quarters)), .system(.minimizeOthers): (self, shiftHeld, .lead)
        case .tile(.focus), .tile(.swap), .tile(.move), .tile(.promote), .tile(.toggleFloating): (self, shiftHeld, .window)
        case .focus, .place, .display, .moveToSpace, .system, .hideAtEdge, .cycle, .workspace(.moveWindow): (self, shiftHeld, .window)
        case .paired(let primary, let opposite): (shiftHeld ? opposite : primary).selecting(shiftHeld: false)
        case .arrange: (self, shiftHeld, .arrangement)
        case .tile, .strip, .switcher, .zones, .workspace, .space, .restoreFromEdge: (self, shiftHeld, nil)
        }
    }

    func region(on display: UUID) -> CGRect? {
        switch selecting(shiftHeld: false).command {
        case .place(.frame(.region(let rect), _)): rect
        case .place(.grid(let cell, let overrides, _, _)): (overrides[display] ?? cell).region
        case .focus, .place, .tile, .strip, .arrange, .switcher, .zones, .workspace, .display, .space, .moveToSpace, .system, .hideAtEdge, .restoreFromEdge, .cycle, .paired: nil
        }
    }

    public func requiresTargetWindow(shiftHeld: Bool = false) -> Bool { selecting(shiftHeld: shiftHeld).targeting?.requiresWindow == true }
}

extension WindowCommand.Placement {
    public static let presets = WindowAction.presets.ids.map { Self.frame(by: $0) }

    public func choices(in grid: GridCell) -> [Self] { Array(chain(Self.presets, [self.grid.map { _ in self } ?? .grid(grid), self]).uniqued()) }

    public var grid: GridCell? {
        get { self[case: \.grid]?.0 }
        set { self = newValue.map { cell in self[case: \.grid].map { .grid(cell, displays: $0.displays, margins: $0.margins, gaps: $0.gaps) } ?? .grid(cell) } ?? self }
    }

    public var descriptor: WindowCommand.Descriptor {
        let command = WindowCommand.place(self)
        switch self {
        case .frame(let action, let name):
            let entry = action.catalogEntry
            let side = name == nil ? action.half : nil
            let opposite = action.opposite.map { WindowCommand.place(.frame(by: $0, name: name)) }
            let traits = action.traits
            let title = name.map(LocalizedStringResource.init(stringLiteral:)) ?? entry?.title ?? traits.title
            let half: @Sendable (Direction) -> WindowCommand = { .place(.half($0)) }
            return .init(command, title, traits.symbol, id: entry?.id, opposite: opposite, group: side.map { _ in .halves }, side: side, withDirection: side.map { _ in half })
        case .grid(let cell, let displays, let margins, let gaps):
            let start = (column: cell.column + 1, row: cell.row + 1)
            let title: LocalizedStringResource =
                cell.columnSpan == 1 && cell.rowSpan == 1
                ? .init("Place in Cell \(start.column), \(start.row) of \(cell.columns) × \(cell.rows) Grid", bundle: .module)
                : .init("Place in Cells \(start.column)–\(cell.columnRange.upperBound), \(start.row)–\(cell.rowRange.upperBound) of \(cell.columns) × \(cell.rows) Grid", bundle: .module)
            let opposite = Self.grid(cell.opposite, displays: displays.mapValues(\.opposite), margins: margins, gaps: gaps)
            return .init(command, title, cell.region.symbol, opposite: .place(opposite), group: .grid)
        case .zone(let index): return .init(command, .init("Place in Zone \(min(index, Int.max - 1) + 1)", bundle: .module), "square.grid.2x2")
        case .zoneSpan: return .init(command, .init("Span Zones", bundle: .module), "square.grid.2x2")
        case .undo: return .init(command, .init("Undo Window Move", bundle: .module), "arrow.uturn.backward", id: "undo")
        case .initial: return .init(command, .init("Restore Initial Frame", bundle: .module), "arrow.uturn.backward", id: "initial")
        }
    }
}

// --- [SELECTORS]

@CasePathable @TaggedCodable public enum WindowTarget: Hashable, Sendable {
    case focused
    case window(id: WindowSnapshot.ID)
    case windows(ids: OrderedSet<WindowSnapshot.ID>)
    case instance(id: UUID)
    case frontmost
    case underCursor(point: CGPoint? = nil)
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
    case direction(direction: Direction, columns: Int? = nil)

    fileprivate static let choices: [Self] = [.next, .previous] + Direction.allCases.map { .direction(direction: $0) }

    func nativeTarget(in desktop: DesktopState, for window: WindowSnapshot? = nil) -> NativeSpaceTarget? {
        let surface =
            window.flatMap { window in desktop.display(id: window.displayID).map { ZoneSurfaceKey(displayUUID: $0.uuid, spaceID: window.spaceID) } }
            ?? desktop.activeDisplay.map(desktop.surfaceKey(for:))
        return nativeTarget(from: surface, among: desktop.managedSurfaces)
    }

    func nativeTarget(from surface: ZoneSurfaceKey?, among surfaces: some Sequence<ZoneSurfaceKey>) -> NativeSpaceTarget? {
        switch self {
        case .next: return .next
        case .previous: return .previous
        case .index(let slot): return .space(slot)
        case .direction(.left, nil), .direction(.up, nil): return .previous
        case .direction(.right, nil), .direction(.down, nil): return .next
        case .direction(let direction, let columns?):
            let spaces = surfaces.filter { $0.displayUUID == surface?.displayUUID }
            return spaces.firstIndex { $0 == surface }.flatMap { index -> NativeSpaceTarget? in
                let width = max(1, columns)
                let rows = (spaces.count - 1) / width + 1
                let cell = GridCell(columns: width, rows: rows, column: index % width, row: index / width)
                return cell.moved(direction).flatMap { destination in
                    let slot = destination.row * width + destination.column
                    return spaces.dropFirst(slot).first.map { .spaceID($0.spaceID) }
                }
            }
        }
    }

    fileprivate func descriptor(
        _ make: @escaping @Sendable (Self) -> WindowCommand, in group: WindowCommand.Group, prefix: String, next: LocalizedStringResource, previous: LocalizedStringResource,
        slot: (Int) -> LocalizedStringResource, direction: (LocalizedStringResource) -> LocalizedStringResource
    ) -> WindowCommand.Descriptor {
        let (title, name, opposite, side, index, reset): (LocalizedStringResource, String?, Self?, Direction?, Int?, Self) =
            switch self {
            case .next: (next, "next", .previous, nil, nil, self)
            case .previous: (previous, "previous", .next, nil, nil, self)
            case .index(let number): (slot(number), nil, nil, nil, number, .next)
            case .direction(let edge, let columns): (direction(edge.labels.direction), edge.rawValue, .direction(direction: edge.opposite, columns: columns), edge, columns, self)
            }
        return .init(
            make(self), title, group.symbol, id: name.map { "\(prefix)-\($0)" }, opposite: opposite.map(make), group: group, side: side, index: index,
            indexTitle: side.map { _ in .init("Columns", bundle: .module) } ?? .init("Number", bundle: .module),
            withDirection: { make(.direction(direction: $0, columns: side.flatMap { _ in index })) },
            withIndex: { value in make(side.map { .direction(direction: $0, columns: value) } ?? value.map(Self.index) ?? reset) })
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
        case .down: min(index, last - stride) + stride
        case .up: max(0, index - stride)
        case .next where index >= last, .right where index >= last: 0
        case .next, .right: index + 1
        case .previous where index == 0, .left where index == 0: last
        case .previous, .left: index - 1
        case .first: 0
        case .last: last
        }
    }
}

// --- [SUBCOMMANDS]

@CasePathable @TaggedCodable(tag: "command") public enum SystemWindowCommand: Hashable, Sendable, CaseIterable {
    case close, minimize, unminimize, minimizeOthers, fullscreen, hide, quit
    case tile(SystemWindowAction.Tiling)

    public static let allCases: [Self] = [.close, .minimize, .unminimize, .minimizeOthers, .fullscreen, .hide, .quit] + SystemWindowAction.Tiling.allCases.map(Self.tile)
}

extension SystemWindowAction.Tiling {
    fileprivate var descriptor: WindowCommand.Descriptor {
        func layout(_ title: LocalizedStringResource, _ symbol: String, _ id: String, opposite: Self? = nil) -> WindowCommand.Descriptor {
            .init(.system(.tile(self)), title, symbol, id: id, opposite: opposite.map { .system(.tile($0)) }, nativeAction: .tile(self))
        }
        func directional(_ build: @escaping @Sendable (Direction) -> Self, _ edge: Direction, _ title: LocalizedStringResource, _ symbol: String, _ id: String) -> WindowCommand.Descriptor {
            .directional(title, symbol, id, edge, nativeAction: .tile(self)) { .system(.tile(build($0))) }
        }
        switch self {
        case .fill: return layout(.init("Fill", bundle: .module), "inset.filled.rectangle", "tile-fill")
        case .center: return layout(.init("Center Window", bundle: .module), "inset.filled.center.rectangle", "tile-center")
        case .returnToPreviousSize: return layout(.init("Return to Previous Size", bundle: .module), "arrow.uturn.backward", "return-to-previous-size")
        case .half(let edge):
            let side = edge.labels
            return directional(Self.half, edge, .init("Move & Resize to \(side.edge)", bundle: .module), GridCell.half(edge).region.symbol, "tile-\(side.name)")
        case .quarter(let corner):
            let cell = GridCell(columns: 2, rows: 2).aligned(to: corner)
            let (title, name): (LocalizedStringResource, String) =
                switch corner {
                case .topLeft: (.init("Top Left", bundle: .module), "top-left")
                case .topRight: (.init("Top Right", bundle: .module), "top-right")
                case .bottomLeft: (.init("Bottom Left", bundle: .module), "bottom-left")
                case .bottomRight: (.init("Bottom Right", bundle: .module), "bottom-right")
                }
            return layout(.init("Move & Resize to \(title)", bundle: .module), cell.region.symbol, "tile-\(name)", opposite: .quarter(corner: corner.opposite))
        case .halves(let edge):
            let (first, second) = (edge.labels, edge.opposite.labels)
            return directional(Self.halves, edge, .init("\(first.edge) & \(second.edge)", bundle: .module), first.halves, "arrange-\(first.name)-and-\(second.name)")
        case .halfAndQuarters(let edge):
            let first = edge.labels
            return directional(Self.halfAndQuarters, edge, .init("\(first.edge) & Quarters", bundle: .module), first.halfAndQuarters, "arrange-\(first.name)-and-quarters")
        case .quarters: return layout(.init("Quarters", bundle: .module), "inset.filled.topleft.topright.bottomleft.bottomright.rectangle", "arrange-quarters")
        }
    }
}

@TaggedCodable(tag: "action") public enum ZoneCommand: Hashable, Sendable {
    case edit(surface: ZoneSurfaceKey? = nil)
    case assign(layout: ZoneLayout, surface: ZoneSurfaceKey)
    case quickSwitch(hotkey: Int, displayID: Display.ID? = nil)
    case cycleTab(surface: ZoneSurfaceKey, zoneIndex: Int, reverse: Bool)
}

@TaggedCodable public enum WorkspaceCaptureScope: Hashable, Sendable {
    case all
    case activeSpace
    case space(id: Tagged<Space, UInt64>)
    case display(uuid: UUID)
    case application(bundleID: String)
    case windows(ids: OrderedSet<WindowSnapshot.ID>)
}

@TaggedCodable(tag: "action") public enum WorkspaceCommand: Hashable, Sendable {
    case capture(name: String, id: WorkspaceLayoutSnapshot.ID, scope: WorkspaceCaptureScope = .all)
    case editCapture(name: String, id: WorkspaceLayoutSnapshot.ID, scope: WorkspaceCaptureScope = .all)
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

    public static func capture(named name: String, of scope: WorkspaceCaptureScope = .all, reviewing: Bool = false, id: WorkspaceLayoutSnapshot.ID = .init(rawValue: UUID())) -> Self {
        reviewing ? .editCapture(name: name, id: id, scope: scope) : .capture(name: name, id: id, scope: scope)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Direction {
    @MemberwiseInit(.fileprivate) fileprivate struct Labels {
        @Init(label: "_") let direction: LocalizedStringResource
        @Init(label: "_") let display: LocalizedStringResource
        @Init(label: "_") let edge: LocalizedStringResource
        @Init(label: "_") let name: String
        @Init(label: "_") let halves: String
        @Init(label: "_") let halfAndQuarters: String
    }

    fileprivate var labels: Labels {
        switch self {
        case .left:
            let left = LocalizedStringResource("Left", bundle: .module)
            return Labels(left, .init("Move to Left Display", bundle: .module), left, rawValue, "inset.filled.lefthalf.righthalf.rectangle", "inset.filled.lefthalf.topright.bottomright.rectangle")
        case .right:
            let right = LocalizedStringResource("Right", bundle: .module)
            return Labels(right, .init("Move to Right Display", bundle: .module), right, rawValue, "inset.filled.righthalf.lefthalf.rectangle", "inset.filled.topleft.bottomleft.righthalf.rectangle")
        case .up:
            return Labels(
                .init("Up", bundle: .module), .init("Move to Upper Display", bundle: .module), .init("Top", bundle: .module), "top", "inset.filled.tophalf.bottomhalf.rectangle",
                "inset.filled.tophalf.bottomleft.bottomright.rectangle")
        case .down:
            return Labels(
                .init("Down", bundle: .module), .init("Move to Lower Display", bundle: .module), .init("Bottom", bundle: .module), "bottom", "inset.filled.bottomhalf.tophalf.rectangle",
                "inset.filled.topleft.topright.bottomhalf.rectangle")
        }
    }
}

extension Direction { var edgeTitle: LocalizedStringResource { labels.edge } }

extension DisplaySelector {
    fileprivate var descriptor: WindowCommand.Descriptor {
        let group = WindowCommand.Group.displays
        func destination(_ title: LocalizedStringResource, _ name: String? = nil, opposite: Self? = nil, side: Direction? = nil, index: Int? = nil) -> WindowCommand.Descriptor {
            .init(
                .display(self), title, group.symbol, id: name.map { "display-\($0)" }, opposite: opposite.map(WindowCommand.display), group: group, side: side, index: index,
                withDirection: { .display(.direction(direction: $0)) }, withIndex: { .display($0.map(Self.index) ?? index.map { _ in Self.next } ?? self) })
        }
        return switch self {
        case .next: destination(.init("Move to Next Display", bundle: .module), "next", opposite: .previous)
        case .previous: destination(.init("Move to Previous Display", bundle: .module), "previous", opposite: .next)
        case .direction(let edge): destination(edge.labels.display, edge.rawValue, opposite: .direction(direction: edge.opposite), side: edge)
        case .index(let slot): destination(.init("Move to Display \(slot)", bundle: .module), index: slot)
        }
    }
}

extension WindowAction {
    fileprivate var traits: (title: LocalizedStringResource, symbol: String) {
        let place = LocalizedStringResource("Place Window", bundle: .module)
        return switch self {
        case .region(let rect): (place, rect.symbol)
        case .custom(let placement): (place, placement.symbol)
        case .aligned, .proportional: (place, "interface.window")
        case .defaultSize: (LocalizedStringResource("Use Default Size", bundle: .module), "interface.window")
        case .maximize([.horizontal]): (LocalizedStringResource("Maximize Width", bundle: .module), "arrow.left.and.right")
        case .maximize([.vertical]): (LocalizedStringResource("Maximize Height", bundle: .module), "arrow.up.and.down")
        case .maximize: (LocalizedStringResource("Maximize", bundle: .module), "inset.filled.rectangle")
        case .move: (LocalizedStringResource("Move Window", bundle: .module), "arrow.up.and.down.and.arrow.left.and.right")
        case .resize, .adjustSize, .scale: (LocalizedStringResource("Resize Window", bundle: .module), "interface.window")
        case .fill: (LocalizedStringResource("Fill Empty Space", bundle: .module), "interface.window")
        }
    }
}

extension CGRect {
    private static let symbols: [Set<Direction>: String] = [
        Set(Direction.allCases): "inset.filled.rectangle", [.left, .up, .down]: "rectangle.lefthalf.filled", [.right, .up, .down]: "rectangle.righthalf.filled",
        [.left, .right, .up]: "rectangle.tophalf.filled", [.left, .right, .down]: "rectangle.bottomhalf.filled", [.left, .up]: "inset.filled.topleft.rectangle",
        [.right, .up]: "inset.filled.topright.rectangle", [.left, .down]: "inset.filled.bottomleft.rectangle", [.right, .down]: "inset.filled.bottomright.rectangle",
        [.left]: "inset.filled.leftthird.rectangle", [.right]: "inset.filled.rightthird.rectangle", [.up]: "inset.filled.topthird.rectangle", [.down]: "inset.filled.bottomthird.rectangle"
    ]

    fileprivate var symbol: String {
        let unit = GridCell().region
        let touched = Set(Direction.allCases.filter { edge in facing(edge).maxX >= unit.facing(edge).maxX - CGFloat.ulpOfOne })
        let narrow = touched.count == 3 && min(width, height) <= 1 / 3 ? touched.subtracting(touched.filter { edge in touched.contains(edge.opposite) }) : touched
        return Self.symbols[narrow] ?? "inset.filled.center.rectangle"
    }
}

extension CustomPlacement {
    fileprivate var symbol: String {
        switch position {
        case .anchor(let anchor): CGRect(origin: anchor.unit, size: .zero).symbol
        case .coordinates: "interface.window"
        }
    }
}
