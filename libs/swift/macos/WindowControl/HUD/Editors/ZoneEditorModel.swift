internal import CoreGraphics
internal import Desktop
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct ZoneEditorMetrics: Equatable, Sendable {
    static let standard = Self()

    var duplicateOffset: CGFloat = 24
    var nudgeDistance: CGFloat = 1
    var acceleratedNudgeDistance: CGFloat = 10
    var minimumZoneSize = CGSize(width: 48, height: 48)
    var spacingRange: ClosedRange<Double> = 0...48
    var spacingStep: Double = 2
    var sensitivityRange: ClosedRange<Double> = 0...60
    var sensitivityStep: Double = 2
    var selectedBorderWidthMultiplier: CGFloat = 2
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
    private enum Hotkey: Equatable, Sendable {
        case registered(Int?)
        case chosen(Int?)

        var digit: Int? {
            switch self {
            case .registered(let digit), .chosen(let digit): digit
            }
        }
    }

    let id: UUID
    let referenceSize: CGSize
    private var template: ZoneLayout?
    private var conversion: GridZoneModel?
    private var hotkey: Hotkey
    var name: String
    private(set) var mode: ZoneEditorMode
    var showSpacing: Bool
    var spacing: Double
    var sensitivityRadius: Double
    var overlappingAlgorithm: OverlappingZonesAlgorithm
    var selection: Set<Int>
    var metrics = ZoneEditorMetrics.standard

    init(layout: ZoneLayout, referenceSize: CGSize, selection: Set<Int> = [], metrics: ZoneEditorMetrics = .standard) {
        let reference = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let resolved: (mode: ZoneEditorMode, size: CGSize, spaced: Bool) =
            switch (layout.kind, layout.kind.editorGrid) {
            case (_, let grid?): (.grid(grid), reference, layout.spacing > 0)
            case (.canvas(let canvas), _) where canvas.referenceSize.isPositiveFinite: (.canvas(canvas), canvas.referenceSize, layout.spacing > 0)
            case (.canvas(let canvas), _): (.canvas(CanvasZoneModel(referenceSize: reference, zones: canvas.zones)), reference, layout.spacing > 0)
            default: (.canvas(CanvasZoneModel(referenceSize: reference, zones: layout.resolved(in: CGRect(origin: .zero, size: reference)).rects)), reference, false)
            }
        (id, self.referenceSize, template, name, mode, showSpacing, spacing, sensitivityRadius) = (
            layout.id, resolved.size, layout, layout.name, resolved.mode, resolved.spaced, layout.spacing > 0 ? layout.spacing : ZoneLayout.Defaults.standard.spacing, layout.sensitivityRadius
        )
        (hotkey, overlappingAlgorithm, self.selection, self.metrics) = (.registered(layout.quickHotkey), layout.overlappingAlgorithm, selection, metrics)
        conversion = recoveredGrid
    }

    private var recoveredGrid: GridZoneModel? {
        switch mode {
        case .canvas(let canvas): GridZoneModel(zones: canvas.zones.filter(\.isFiniteNonEmpty), in: CGRect(origin: .zero, size: referenceSize))
        case .grid: nil
        }
    }

    private var original: (grid: GridZoneModel, layout: ZoneLayout)? { showSpacing ? nil : template.flatMap { template in template.kind.editorGrid.map { grid in (grid, template) } } }

    var quickHotkey: Int? {
        get { hotkey.digit }
        set { hotkey = .chosen(newValue) }
    }

    var layout: ZoneLayout { layout(on: quickHotkey) }

    func layout(registeredIn store: ZoneStore) -> ZoneLayout {
        switch hotkey {
        case .registered: layout(on: store.layouts[id]?.quickHotkey)
        case .chosen(let digit): layout(on: digit)
        }
    }

    private func layout(on digit: Int?) -> ZoneLayout {
        let form: (kind: ZoneLayoutKind, spaced: Bool) =
            switch (mode, template) {
            case (.grid(let grid), _): (template?.kind ?? .grid(grid), showSpacing)
            case (.canvas(let canvas), let source?) where !showSpacing:
                switch source.kind {
                case .focus, .blank: (source.kind, source.spacing > 0)
                default: (.canvas(canvas), false)
                }
            case (.canvas(let canvas), _): (.canvas(canvas), showSpacing)
            }
        return ZoneLayout(
            name: name, kind: form.kind, id: id, sensitivityRadius: sensitivityRadius, spacing: form.spaced ? spacing : 0, quickHotkey: digit, overlappingAlgorithm: overlappingAlgorithm)
    }

    func applying(_ edit: ZoneEdit) -> Self {
        var next = self
        let bounds = CGRect(origin: .zero, size: referenceSize)
        let offset = metrics.duplicateOffset
        let minimumSize = metrics.minimumZoneSize
        next.mode =
            switch (edit, mode) {
            case (.split(let zone, let axis), .grid(let grid)): .grid(grid.splittingCell(zone, along: axis, fraction: 0.5))
            case (.merge(let zones), .grid(let grid)): .grid(grid.mergingZones(zones))
            case (.moveDivider(let divider, let axis, let position), .grid(let grid)): .grid(grid.movingDivider(along: axis, dividerIndex: divider, normalizedPosition: position))
            case (.add(let rect), .canvas(let canvas)): canvas.holding(canvas.zones + [canvas.fitting(rect, minimumSize: minimumSize)])
            case (.reshape(let zone, let rect), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones[..<zone] + [canvas.fitting(rect, minimumSize: minimumSize)] + canvas.zones[(zone + 1)...])
            case (.duplicate(let zone), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones + [canvas.fitting(canvas.zones[zone].offsetBy(dx: offset, dy: offset), minimumSize: minimumSize)])
            case (.remove(let zones), .canvas(let canvas)) where !zones.isEmpty && zones.isStrictSubset(of: canvas.zones.indices):
                canvas.holding(canvas.zones.removingSubranges(RangeSet(zones, within: canvas.zones)))
            case (.convert(to: .canvas), .grid): .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: layout.resolved(in: bounds).rects))
            case (.convert(to: .grid), .canvas): (original?.grid ?? conversion).map(ZoneEditorMode.grid) ?? mode
            case (.resetGrid, .canvas): .grid(.uniform(rows: 1, columns: 1))
            case (.split, .canvas), (.merge, .canvas), (.moveDivider, .canvas), (.add, .grid), (.reshape, _), (.duplicate, _), (.remove, _), (.toggle, _), (.convert(to: .grid), .grid),
                (.convert(to: .canvas), .canvas), (.resetGrid, .grid):
                mode
            }
        let changed = mode != next.mode
        (next.template, next.showSpacing) =
            switch (edit, mode, next.mode) {
            case (.convert, .grid, .canvas): (layout, false)
            case (.convert, .canvas, .grid): (original?.layout, original.map { source in source.layout.spacing > 0 } ?? false)
            default: (changed ? nil : template, showSpacing)
            }
        next.conversion = changed ? next.recoveredGrid : conversion
        next.selection =
            switch (edit, mode, next.mode) {
            case (.toggle(let zone), _, _): selection.symmetricDifference([zone])
            case (.merge, .grid(let before), .grid(let after)) where changed:
                Set(zip(before.cellZones.joined(), after.cellZones.joined()).lazy.filter { prior, _ in prior >= 0 && selection.contains(prior) }.map(\.1))
            case (.remove(let zones), .canvas(let canvas), _) where changed:
                Set(canvas.zones.indices.filter { zone in !zones.contains(zone) }.enumerated().filter { _, zone in selection.contains(zone) }.map { index, _ in index })
            case (.resetGrid, .canvas, _): []
            default: selection
            }
        return next
    }

    func offers(_ edit: ZoneEdit) -> Bool {
        switch (edit, mode) {
        case (.toggle, _), (.add, .canvas), (.resetGrid, .canvas), (.convert(to: .canvas), .grid): true
        case (.split(let zone, _), .grid(let grid)): grid.cellZones.contains { row in row.contains(zone) }
        case (.merge(let zones), .grid(let grid)): zones.count > 1 && grid.mergingZones(zones) != grid
        case (.moveDivider(let index, let axis, _), .grid(let grid)): grid.dividers(along: axis).contains { divider in divider.index == index }
        case (.reshape(let zone, _), .canvas(let canvas)), (.duplicate(let zone), .canvas(let canvas)): canvas.zones.indices.contains(zone)
        case (.remove(let zones), .canvas(let canvas)): !zones.isEmpty && zones.isStrictSubset(of: canvas.zones.indices)
        case (.convert(to: .grid), .canvas): original != nil || conversion != nil
        case (.split, .canvas), (.merge, .canvas), (.moveDivider, .canvas), (.add, .grid), (.reshape, .grid), (.duplicate, .grid), (.remove, .grid), (.resetGrid, .grid), (.convert(to: .grid), .grid),
            (.convert(to: .canvas), .canvas):
            false
        }
    }

    var gridReset: ZoneEdit? { mode.kind == .canvas && !offers(.convert(to: .grid)) ? .resetGrid : nil }

    func removal(of zone: Int) -> ZoneEdit { .remove(selection.contains(zone) ? selection : [zone]) }

    func moving(_ zone: Int, toward direction: Direction, by distance: CGFloat) -> ZoneEdit? {
        let shift = direction.displacement(distance)
        return switch mode {
        case .canvas(let canvas) where canvas.zones.indices.contains(zone): .reshape(zone, to: canvas.zones[zone].offsetBy(dx: shift.dx, dy: shift.dy))
        case .canvas, .grid: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CanvasZoneModel {
    fileprivate func holding(_ zones: some Sequence<CGRect>) -> ZoneEditorMode { .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: Array(zones))) }

    func fitting(_ rect: CGRect, minimumSize: CGSize = ZoneEditorMetrics.standard.minimumZoneSize) -> CGRect { rect.clamped(to: CGRect(origin: .zero, size: referenceSize), minSize: minimumSize) }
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
