internal import Algorithms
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
}

struct ZoneEditorModel: Equatable, Sendable {
    let id: UUID
    let referenceSize: CGSize
    var name: String
    var mode: ZoneEditorMode
    var showSpacing: Bool
    var spacing: Double
    var sensitivityRadius: Double
    var quickHotkey: Int?
    var overlappingAlgorithm: OverlappingZonesAlgorithm
    var selection: Set<Int>
    var metrics = ZoneEditorMetrics.standard

    init(layout: ZoneLayout, referenceSize: CGSize, selection: Set<Int> = [], metrics: ZoneEditorMetrics = .standard) {
        let reference = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let resolved: (mode: ZoneEditorMode, referenceSize: CGSize) =
            switch layout.kind {
            case .blank: (.grid(.uniform(rows: 1, columns: 1)), reference)
            case .focus: (.canvas(CanvasZoneModel(referenceSize: reference, zones: layout.resolvedZoneRects(in: CGRect(origin: .zero, size: reference)))), reference)
            case .columns(let count): (.grid(.uniform(rows: 1, columns: count)), reference)
            case .rows(let count): (.grid(.uniform(rows: count, columns: 1)), reference)
            case .grid(let grid): (.grid(grid), reference)
            case .priorityGrid(let count): (.grid(.priorityGrid(count: count)), reference)
            case .canvas(let canvas) where canvas.referenceSize.isPositiveFinite: (.canvas(canvas), canvas.referenceSize)
            case .canvas(let canvas): (.canvas(CanvasZoneModel(referenceSize: reference, zones: canvas.zones)), reference)
            }
        (id, self.referenceSize, name, mode, showSpacing, spacing, sensitivityRadius) = (
            layout.id, resolved.referenceSize, layout.name, resolved.mode, layout.showSpacing, layout.spacing, layout.sensitivityRadius
        )
        (quickHotkey, overlappingAlgorithm, self.selection, self.metrics) = (layout.quickHotkey, layout.overlappingAlgorithm, selection, metrics)
    }

    var layout: ZoneLayout {
        let kind: ZoneLayoutKind =
            switch mode {
            case .grid(let grid): .grid(grid)
            case .canvas(let canvas): .canvas(canvas)
            }
        return ZoneLayout(
            name: name, kind: kind, id: id, sensitivityRadius: sensitivityRadius, showSpacing: showSpacing, spacing: spacing, quickHotkey: quickHotkey, overlappingAlgorithm: overlappingAlgorithm)
    }

    func applying(_ edit: ZoneEdit) -> Self {
        var next = self
        let offset = metrics.duplicateOffset
        let minimumSize = metrics.minimumZoneSize
        next.mode =
            switch (edit, mode) {
            case (.split(let zone, let axis), .grid(let grid)): .grid(grid.splittingCell(zone, along: axis, fraction: 0.5))
            case (.merge(let zones), .grid(let grid)): .grid(grid.mergingZones(zones))
            case (.moveDivider(let divider, let axis, let position), .grid(let grid)): .grid(grid.movingDivider(along: axis, dividerIndex: divider, normalizedPosition: position))
            case (.add(let rect), .canvas(let canvas)): canvas.holding(canvas.zones + [canvas.fitting(rect, minimumSize: minimumSize)])
            case (.reshape(let zone, let rect), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones.prefix(zone) + [canvas.fitting(rect, minimumSize: minimumSize)] + canvas.zones.dropFirst(zone + 1))
            case (.duplicate(let zone), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones + [canvas.fitting(canvas.zones[zone].offsetBy(dx: offset, dy: offset), minimumSize: minimumSize)])
            case (.remove(let zones), .canvas(let canvas)) where !zones.isEmpty && zones.isStrictSubset(of: canvas.zones.indices):
                canvas.holding(canvas.zones.indexed().filter { zone, _ in !zones.contains(zone) }.map(\.element))
            case (.convert(to: .canvas), .grid(let grid)):
                .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: ZoneLayout(name: name, kind: .grid(grid), spacing: 0).resolvedZoneRects(in: CGRect(origin: .zero, size: referenceSize))))
            case (.convert(to: .grid), .canvas): .grid(.uniform(rows: 1, columns: 2))
            case (.split, .canvas), (.merge, .canvas), (.moveDivider, .canvas), (.add, .grid), (.reshape, _), (.duplicate, _), (.remove, _), (.toggle, _), (.convert(to: .grid), .grid),
                (.convert(to: .canvas), .canvas):
                mode
            }
        next.selection =
            switch (edit, mode) {
            case (.toggle(let zone), _): selection.symmetricDifference([zone])
            case (.merge(let zones), .grid(let grid)) where mode != next.mode: grid.selection(selection, merging: zones)
            case (.remove(let zones), .canvas) where mode != next.mode: Set(selection.subtracting(zones).map { zone in zone - zones.count { removed in removed < zone } })
            case (.convert(to: .grid), .canvas): []
            default: selection
            }
        return next
    }

    func offers(_ edit: ZoneEdit) -> Bool { applying(edit) != self }

    func removal(of zone: Int) -> ZoneEdit { .remove(selection.contains(zone) ? selection : [zone]) }

    func moving(_ zone: Int, toward direction: DisplayDirection, by distance: CGFloat) -> ZoneEdit? {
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

extension GridZoneModel {
    fileprivate func selection(_ selected: Set<Int>, merging zones: Set<Int>) -> Set<Int> {
        let ids = Set(cellChildMap.joined().filter { $0 >= 0 })
        let merged = zones.intersection(ids)
        return merged.min().map { survivor in
            let order = ids.subtracting(merged.subtracting([survivor])).sorted()
            return Set(selected.compactMap { zone in order.firstIndex(of: merged.contains(zone) ? survivor : zone) })
        } ?? selected
    }
}
