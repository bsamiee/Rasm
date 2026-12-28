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
    var maxVisibleCandidateRows = 4
    var maxVisibleArgumentRows = 3
    var argumentLineLimit: ClosedRange<Int> = 1...3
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
    let id: UUID
    let referenceSize: CGSize
    private var template: ZoneLayout?
    var name: String
    private(set) var mode: ZoneEditorMode
    var showSpacing: Bool
    var spacing: Double
    var sensitivityRadius: Double
    var quickHotkey: Int?
    var overlappingAlgorithm: OverlappingZonesAlgorithm
    var selection: Set<Int>
    var metrics = ZoneEditorMetrics.standard

    init(layout: ZoneLayout, referenceSize: CGSize, selection: Set<Int> = [], metrics: ZoneEditorMetrics = .standard) {
        let reference = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let resolved: (mode: ZoneEditorMode, size: CGSize, spaced: Bool) =
            switch (layout.kind, layout.kind.editorGrid) {
            case (_, let grid?): (.grid(grid), reference, layout.showSpacing)
            case (.canvas(let canvas), _) where canvas.referenceSize.isPositiveFinite: (.canvas(canvas), canvas.referenceSize, layout.showSpacing)
            case (.canvas(let canvas), _): (.canvas(CanvasZoneModel(referenceSize: reference, zones: canvas.zones)), reference, layout.showSpacing)
            default: (.canvas(CanvasZoneModel(referenceSize: reference, zones: layout.resolvedZoneRects(in: CGRect(origin: .zero, size: reference)))), reference, false)
            }
        (id, self.referenceSize, template, name, mode, showSpacing, spacing, sensitivityRadius) = (
            layout.id, resolved.size, layout, layout.name, resolved.mode, resolved.spaced, layout.spacing, layout.sensitivityRadius
        )
        (quickHotkey, overlappingAlgorithm, self.selection, self.metrics) = (layout.quickHotkey, layout.overlappingAlgorithm, selection, metrics)
    }

    var layout: ZoneLayout {
        let form: (kind: ZoneLayoutKind, spaced: Bool) =
            switch (mode, template) {
            case (.grid(let grid), _): (template?.kind ?? .grid(grid), showSpacing)
            case (.canvas(let canvas), let source?) where !showSpacing:
                switch source.kind {
                case .focus, .blank: (source.kind, source.showSpacing)
                default: (.canvas(canvas), false)
                }
            case (.canvas(let canvas), _): (.canvas(canvas), showSpacing)
            }
        return ZoneLayout(
            name: name, kind: form.kind, id: id, sensitivityRadius: sensitivityRadius, showSpacing: form.spaced, spacing: spacing, quickHotkey: quickHotkey, overlappingAlgorithm: overlappingAlgorithm)
    }

    func applying(_ edit: ZoneEdit) -> Self {
        var next = self
        let bounds = CGRect(origin: .zero, size: referenceSize)
        let offset = metrics.duplicateOffset
        let minimumSize = metrics.minimumZoneSize
        let source: (grid: GridZoneModel, layout: ZoneLayout)? =
            switch (edit, mode, template) {
            case (.convert(to: .grid), .canvas, let original?) where !showSpacing: original.kind.editorGrid.map { ($0, original) }
            default: nil
            }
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
            case (.convert(to: .canvas), .grid): .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: layout.resolvedZoneRects(in: bounds)))
            case (.convert(to: .grid), .canvas): (source?.grid ?? GridZoneModel(zones: layout.resolvedZoneRects(in: bounds), in: bounds)).map(ZoneEditorMode.grid) ?? mode
            case (.resetGrid, .canvas): .grid(.uniform(rows: 1, columns: 1))
            case (.split, .canvas), (.merge, .canvas), (.moveDivider, .canvas), (.add, .grid), (.reshape, _), (.duplicate, _), (.remove, _), (.toggle, _), (.convert(to: .grid), .grid),
                (.convert(to: .canvas), .canvas), (.resetGrid, .grid):
                mode
            }
        let changed = mode != next.mode
        switch (edit, mode, next.mode) {
        case (.convert, .grid, .canvas): (next.template, next.showSpacing) = (layout, false)
        case (.convert, .canvas, .grid): (next.template, next.showSpacing) = (source?.layout, source?.layout.showSpacing ?? false)
        case _ where changed: next.template = nil
        default: ()
        }
        next.selection =
            switch (edit, mode, next.mode) {
            case (.toggle(let zone), _, _): selection.symmetricDifference([zone])
            case (.merge, .grid(let before), .grid(let after)) where changed:
                Set(zip(before.cellChildMap.joined(), after.cellChildMap.joined()).lazy.filter { prior, _ in prior >= 0 && selection.contains(prior) }.map(\.1))
            case (.remove(let zones), .canvas(let canvas), _) where changed:
                Set(canvas.zones.indices.lazy.filter { !zones.contains($0) }.enumerated().filter { selection.contains($0.element) }.map(\.offset))
            case (.resetGrid, .canvas, _): []
            default: selection
            }
        return next
    }

    func offers(_ edit: ZoneEdit) -> Bool { applying(edit) != self }

    var gridReset: ZoneEdit? {
        switch mode {
        case .canvas where !offers(.convert(to: .grid)): .resetGrid
        case .grid, .canvas: nil
        }
    }

    func removal(of zone: Int) -> ZoneEdit { .remove(selection.contains(zone) ? selection : [zone]) }

    func moving(_ zone: Int, toward direction: Direction, by distance: CGFloat) -> ZoneEdit? {
        switch mode {
        case .canvas(let canvas) where canvas.zones.indices.contains(zone):
            .reshape(zone, to: canvas.zones[zone].offsetBy(dx: CGFloat(direction.step.dx) * distance, dy: CGFloat(direction.step.dy) * distance))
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
