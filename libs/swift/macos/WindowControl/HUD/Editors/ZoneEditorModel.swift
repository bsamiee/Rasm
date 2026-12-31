public import CoreGraphics
internal import Desktop
internal import Foundation
public import Interface
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ZoneEditorMetrics: Equatable, Sendable {
    public var duplicateOffset: CGFloat = 24
    public var nudgeDistance: CGFloat = 1
    public var acceleratedNudgeDistance: CGFloat = 10
    public var minimumZoneSize: CGSize = CGSize(width: 48, height: 48)
    public var addedZone: CGRect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    public var splitFraction: Double = 0.5
    public var spacing: NumericScale = NumericScale(in: 0...48, step: 2)
    public var sensitivity: NumericScale = NumericScale(in: 0...60, step: 2)
    public var selectedBorderWidthMultiplier: CGFloat = 2
    public var handleSize: CGFloat? = nil
}

enum ZoneEditorMode: Equatable, Sendable {
    enum Kind: Hashable, Sendable, CaseIterable {
        case grid
        case canvas
    }

    case grid(GridZoneModel)
    case canvas(CanvasZoneModel)

    var kind: Kind {
        switch self {
        case .grid: .grid
        case .canvas: .canvas
        }
    }
}

enum ZoneEdit: Hashable, Sendable {
    case split(Int, along: LayoutAxis)
    case merge(Set<Int>)
    case moveDivider(Int, along: LayoutAxis, to: Double)
    case add(CGRect)
    case reshape(Int, to: CGRect)
    case duplicate(Int)
    case remove(Set<Int>)
    case toggle(Int)
    case convert(to: ZoneEditorMode.Kind)
    case resetGrid
}

struct ZoneEditorModel: Equatable, Sendable {
    enum Hotkey: Equatable, Sendable {
        case registered(Int?)
        case chosen(Int?)
    }

    let id: UUID
    let referenceSize: CGSize
    private var template: ZoneLayout?
    private var conversion: GridZoneModel?
    var hotkey: Hotkey
    var name: String
    private(set) var mode: ZoneEditorMode
    var showSpacing: Bool { didSet { conversion = oldValue == showSpacing ? conversion : recoveredGrid } }
    var spacing: Double { didSet { conversion = showSpacing && oldValue != spacing ? recoveredGrid : conversion } }
    var sensitivityRadius: Double
    var overlappingAlgorithm: OverlappingZonesAlgorithm
    var selection: Set<Int> { didSet { merged = oldValue == selection ? merged : mergedGrid } }
    private var merged: GridZoneModel?
    var metrics: ZoneEditorMetrics

    init(layout: ZoneLayout, referenceSize: CGSize, selection: Set<Int> = [], metrics: ZoneEditorMetrics = .init()) {
        let reference = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let resolved: (mode: ZoneEditorMode, size: CGSize) =
            switch (layout.kind, layout.kind.editorGrid) {
            case (_, let grid?): (.grid(grid), reference)
            case (.canvas(let canvas), _) where canvas.referenceSize.isPositiveFinite: (.canvas(canvas), canvas.referenceSize)
            case (.canvas(let canvas), _): (.canvas(CanvasZoneModel(referenceSize: reference, zones: canvas.zones)), reference)
            default: (.canvas(CanvasZoneModel(referenceSize: reference, zones: layout.resolved(in: CGRect(origin: .zero, size: reference)).rects)), reference)
            }
        (id, self.referenceSize, template, name, mode) = (layout.id, resolved.size, layout, layout.name, resolved.mode)
        (showSpacing, spacing, sensitivityRadius) = (layout.spacing > 0, layout.spacing > 0 ? layout.spacing : ZoneLayout.Defaults.standard.spacing, layout.sensitivityRadius)
        (hotkey, overlappingAlgorithm, self.selection, self.metrics) = (.registered(layout.quickHotkey), layout.overlappingAlgorithm, selection, metrics)
        (conversion, merged) = (recoveredGrid, mergedGrid)
    }

    var quickHotkey: Int? {
        get {
            switch hotkey {
            case .registered(let digit), .chosen(let digit): digit
            }
        }
        set { hotkey = .chosen(newValue) }
    }

    var layout: ZoneLayout { layout(on: quickHotkey) }
    var minimumSize: CGSize { metrics.minimumZoneSize.isPositiveFinite ? metrics.minimumZoneSize : ZoneEditorMetrics().minimumZoneSize }
    var gridReset: ZoneEdit? { mode.kind == .canvas && conversion == nil ? .resetGrid : nil }
    var merge: [ZoneEdit] { merged == nil ? [] : [.merge(selection)] }

    private var mergedGrid: GridZoneModel? {
        func changed(_ result: GridZoneModel, from grid: GridZoneModel) -> GridZoneModel? { result == grid ? nil : result }
        return switch mode {
        case .grid(let grid) where selection.count > 1: changed(grid.mergingZones(selection), from: grid)
        case .grid, .canvas: nil
        }
    }

    private var recoveredGrid: GridZoneModel? {
        let bounds = CGRect(origin: .zero, size: referenceSize)
        return switch mode {
        case .grid: nil
        case .canvas(let canvas) where canvas.zones.isEmpty: nil
        case .canvas: (!showSpacing ? template?.kind.editorGrid : nil) ?? GridZoneModel(zones: layout.resolved(in: bounds).rects.filter(\.isFiniteNonEmpty), in: bounds)
        }
    }

    func layout(registeredIn store: ZoneStore) -> ZoneLayout {
        switch hotkey {
        case .registered: layout(on: store.layouts[id]?.quickHotkey)
        case .chosen(let digit): layout(on: digit)
        }
    }

    private func layout(on digit: Int?) -> ZoneLayout {
        let kind: ZoneLayoutKind =
            switch (mode, template?.kind) {
            case (.grid(let grid), let original): original ?? .grid(grid)
            case (.canvas, .focus(let count, let offset, let metrics)): .focus(count: count, offset: offset, metrics: metrics)
            case (.canvas, .blank): .blank
            case (.canvas(let canvas), _): .canvas(canvas)
            }
        return ZoneLayout(name: name, kind: kind, id: id, sensitivityRadius: sensitivityRadius, spacing: showSpacing ? spacing : 0, quickHotkey: digit, overlappingAlgorithm: overlappingAlgorithm)
    }

    func applying(_ edit: ZoneEdit) -> Self {
        var next = self
        let bounds = CGRect(origin: .zero, size: referenceSize)
        let offset = metrics.duplicateOffset.isFinite ? metrics.duplicateOffset : ZoneEditorMetrics().duplicateOffset
        let fraction = metrics.splitFraction > 0 && metrics.splitFraction < 1 ? metrics.splitFraction : ZoneEditorMetrics().splitFraction
        next.mode =
            switch (edit, mode) {
            case (.split(let zone, let axis), .grid(let grid)): .grid(grid.splittingCell(zone, along: axis, fraction: fraction))
            case (.merge(let zones), .grid(let grid)): .grid(zones == selection ? merged ?? grid : grid.mergingZones(zones))
            case (.moveDivider(let divider, let axis, let position), .grid(let grid)): .grid(grid.movingDivider(along: axis, dividerIndex: divider, normalizedPosition: position))
            case (.add(let rect), .canvas(let canvas)): canvas.holding(canvas.zones + [canvas.fitting(rect, minimumSize: minimumSize)])
            case (.reshape(let zone, let rect), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones.indices.map { index in index == zone ? canvas.fitting(rect, minimumSize: minimumSize) : canvas.zones[index] })
            case (.duplicate(let zone), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones + [canvas.fitting(canvas.zones[zone].offsetBy(dx: offset, dy: offset), minimumSize: minimumSize)])
            case (.remove(let zones), .canvas(let canvas)) where !zones.isEmpty && zones.count < canvas.zones.count && zones.allSatisfy(canvas.zones.indices.contains):
                canvas.holding(canvas.zones.removingSubranges(RangeSet(zones, within: canvas.zones)))
            case (.convert(to: .canvas), .grid): .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: layout.resolved(in: bounds).rects))
            case (.convert(to: .grid), .canvas): conversion.map(ZoneEditorMode.grid) ?? mode
            case (.resetGrid, .canvas): .grid(.uniform(rows: 1, columns: 1))
            case (.split, .canvas), (.merge, .canvas), (.moveDivider, .canvas), (.add, .grid), (.reshape, _), (.duplicate, _), (.remove, _), (.toggle, _), (.convert(to: .grid), .grid),
                (.convert(to: .canvas), .canvas), (.resetGrid, .grid):
                mode
            }
        let changed = mode != next.mode
        let original: ZoneLayout? =
            switch template?.kind {
            case .columns, .rows, .priorityGrid, .grid: changed && edit == .convert(to: .grid) && !showSpacing ? template : nil
            case .canvas, .focus, .blank, nil: nil
            }
        (next.template, next.showSpacing) =
            switch (edit, mode, next.mode) {
            case (.convert, .grid, .canvas): (layout, false)
            case (.convert, .canvas, .grid): (original, (original?.spacing ?? 0) > 0)
            default: (changed ? nil : template, showSpacing)
            }
        next.conversion = changed && next.showSpacing == showSpacing ? next.recoveredGrid : next.conversion
        next.spacing = next.showSpacing ? original?.spacing ?? spacing : spacing
        next.selection =
            switch (edit, mode, next.mode) {
            case (.toggle(let zone), _, _): selection.symmetricDifference([zone])
            case (.merge, .grid(let before), .grid(let after)) where changed:
                Set(zip(before.cellZones.joined(), after.cellZones.joined()).lazy.filter { prior, _ in prior >= 0 && selection.contains(prior) }.map(\.1))
            case (.remove(let zones), .canvas(let canvas), _) where changed: remapped(afterKeeping: canvas.zones.indices.filter { zone in !zones.contains(zone) })
            case (.convert, .canvas, .grid) where original == nil && !selection.isEmpty:
                remapped(afterKeeping: layout.resolved(in: bounds).rects.enumerated().compactMap { index, rect in rect.isFiniteNonEmpty ? index : nil })
            case (.resetGrid, .canvas, _): []
            default: selection
            }
        next.merged = changed && selection == next.selection ? next.mergedGrid : next.merged
        return next
    }

    private func remapped(afterKeeping indices: [Int]) -> Set<Int> { Set(indices.indices.filter { index in selection.contains(indices[index]) }) }

    func removal(of zone: Int) -> ZoneEdit { .remove(targets(for: zone)) }

    private func targets(for zone: Int) -> Set<Int> { selection.contains(zone) ? selection : [zone] }

    func actions(for zone: Int, along axis: LayoutAxis) -> [ZoneEdit] {
        switch mode {
        case .grid: [.split(zone, along: axis), .split(zone, along: axis.opposite)]
        case .canvas(let canvas): targets(for: zone).count < canvas.zones.count ? [.duplicate(zone), removal(of: zone)] : [.duplicate(zone)]
        }
    }

    func moving(_ zone: Int, toward direction: Direction, by distance: CGFloat) -> ZoneEdit? {
        let shift = direction.displacement(distance)
        return switch mode {
        case .canvas(let canvas) where shift != .zero && canvas.zones.indices.contains(zone): .reshape(zone, to: canvas.zones[zone].offsetBy(dx: shift.dx, dy: shift.dy))
        case .canvas, .grid: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CanvasZoneModel {
    func fitting(_ rect: CGRect, minimumSize: CGSize) -> CGRect { rect.clamped(to: CGRect(origin: .zero, size: referenceSize), minSize: minimumSize) }

    fileprivate func holding(_ zones: some Sequence<CGRect>) -> ZoneEditorMode { .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: Array(zones))) }
}

extension ZoneLayoutKind {
    fileprivate var editorGrid: GridZoneModel? {
        switch self {
        case .columns(let count): .uniform(rows: 1, columns: count)
        case .rows(let count): .uniform(rows: count, columns: 1)
        case .grid(let grid): grid
        case .priorityGrid(let count): .priorityGrid(count: count)
        case .blank, .focus, .canvas: nil
        }
    }
}
