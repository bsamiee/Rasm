internal import CasePaths
public import CoreGraphics
public import Desktop
internal import Foundation
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ZoneEditorMetrics: Equatable, Sendable {
    public var duplicateOffset: CGVector = CGVector(dx: 24, dy: 24)
    public var nudgeDistance: CGFloat = 1
    public var acceleratedNudgeDistance: CGFloat = 10
    public var minimumZoneSize: CGSize = CGSize(width: 48, height: 48)
    public var addedZone: CGRect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    public var splitFraction: Double = 0.5
    public var resetGrid: GridZoneModel = .uniform(rows: 1, columns: 1)
    public var initialSpacing: CGSize = CGSize(width: 16, height: 16)
    public var rowSplitModifiers: EventModifiers = .shift
    public var spacing: NumericScale = NumericScale(in: 0...48, step: 2)
    public var sensitivity: NumericScale = NumericScale(in: 0...60, step: 2)
    public var selectedBorderWidthMultiplier: CGFloat = 2
    public var handleSize: CGFloat? = nil
}

@CasePathable @dynamicMemberLookup enum ZoneEditorMode: Equatable, Sendable {
    enum Kind: Hashable, Sendable, CaseIterable {
        case grid
        case canvas
    }

    case grid(GridZoneModel)
    case canvas(CanvasZoneModel)

    var kind: Kind { self.is(\.grid) ? .grid : .canvas }
}

enum ZoneEdit: Hashable, Sendable {
    case split(Int, along: LayoutAxis, fraction: Double? = nil)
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

    private enum GridEdit: Equatable, Sendable {
        case merge(GridZoneModel, selection: Set<Int>)
        case convert(GridZoneModel, indices: RangeSet<Int>)
        case restore(GridZoneModel)
    }

    let id: UUID
    let referenceSize: CGSize
    private var template: ZoneLayout?
    var hotkey: Hotkey
    var name: String
    private(set) var mode: ZoneEditorMode
    var showSpacing: Bool
    var spacing: CGSize
    var sensitivityRadius: CGSize
    var overlappingAlgorithm: OverlappingZonesAlgorithm
    var selection: Set<Int>
    var metrics: ZoneEditorMetrics

    init(layout: ZoneLayout, referenceSize: CGSize, selection: Set<Int> = [], metrics: ZoneEditorMetrics = .init()) {
        let reference = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let resolved: (mode: ZoneEditorMode, size: CGSize, template: ZoneLayout?) =
            switch (layout.kind, layout.kind.editableGrid) {
            case (.grid(let grid), _): (.grid(grid), reference, nil)
            case (_, let grid?): (.grid(grid), reference, layout)
            case (.canvas(let canvas), _) where canvas.referenceSize.isPositiveFinite: (.canvas(canvas), canvas.referenceSize, nil)
            case (.canvas(let canvas), _): (.canvas(CanvasZoneModel(referenceSize: reference, zones: canvas.zones)), reference, nil)
            case (.blank, nil), (.focus, nil), (.columns, nil), (.rows, nil), (.priorityGrid, nil):
                (.canvas(CanvasZoneModel(referenceSize: reference, zones: layout.resolved(in: CGRect(origin: .zero, size: reference)).rects)), reference, layout)
            }
        (id, self.referenceSize, template, name, mode) = (layout.id, resolved.size, resolved.template, layout.name, resolved.mode)
        (showSpacing, spacing, sensitivityRadius) = (layout.spacing != .zero, layout.spacing == .zero ? metrics.initialSpacing : layout.spacing, layout.sensitivityRadius)
        (hotkey, overlappingAlgorithm, self.selection, self.metrics) = (.registered(layout.quickHotkey), layout.overlappingAlgorithm, selection, metrics)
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
    var reference: CGRect { CGRect(origin: .zero, size: referenceSize) }
    var minimumSize: CGSize { metrics.minimumZoneSize.isPositiveFinite ? metrics.minimumZoneSize : ZoneEditorMetrics().minimumZoneSize }
    var gridReset: ZoneEdit? { mode.kind == .canvas && gridEdit == nil ? .resetGrid : nil }
    var merge: [ZoneEdit] { mode.kind == .grid && gridEdit != nil ? [.merge(selection)] : [] }

    private var gridEdit: GridEdit? {
        switch mode {
        case .grid(let grid) where selection.count > 1:
            let joined = grid.mergingZones(selection, selection: selection)
            return grid == joined.grid ? nil : .merge(joined.grid, selection: joined.selection)
        case .grid: return nil
        case .canvas(let canvas) where canvas.zones.isEmpty: return nil
        case .canvas:
            func converted() -> GridEdit? {
                let rects = layout.resolved(in: reference).rects
                let indices = rects.indices(where: \.isFiniteNonEmpty)
                return indices.isEmpty ? nil : GridZoneModel(zones: Array(rects[indices]), in: reference).map { .convert($0, indices: indices) }
            }
            return showSpacing ? converted() : template?.kind.editableGrid.map(GridEdit.restore) ?? converted()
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
            case (.canvas, .focus(let count, let cascade)): .focus(count: count, cascade: cascade)
            case (.canvas, .blank): .blank
            case (.canvas(let canvas), _): .canvas(canvas)
            }
        return ZoneLayout(name: name, kind: kind, id: id, sensitivityRadius: sensitivityRadius, spacing: showSpacing ? spacing : .zero, quickHotkey: digit, overlappingAlgorithm: overlappingAlgorithm)
    }

    func applying(_ edit: ZoneEdit) -> Self {
        func remapped(afterKeeping indices: RangeSet<Int>) -> Set<Int> {
            selection.isEmpty ? [] : Set(indices.ranges.joined().enumerated().lazy.filter { selection.contains($0.element) }.map(\.offset))
        }
        var next = self
        let proposal: GridEdit? =
            switch edit {
            case .merge, .convert(to: .grid): gridEdit
            case .toggle, .split, .moveDivider, .add, .reshape, .duplicate, .remove, .convert, .resetGrid: nil
            }
        switch (edit, mode, proposal) {
        case (.toggle(let zone), _, _):
            next.selection.formSymmetricDifference([zone])
            return next
        case (.split(let zone, let axis, let fraction), .grid(let grid), _):
            let share = [fraction, metrics.splitFraction].lazy.compactMap(\.self).first { share in share > 0 && share < 1 } ?? ZoneEditorMetrics().splitFraction
            next.mode = .grid(grid.splittingCell(zone, along: axis, fraction: share))
        case (.merge(let zones), .grid(let grid), _) where zones != selection:
            let joined = grid.mergingZones(zones, selection: selection)
            next.mode = .grid(joined.grid)
            next.selection = joined.selection
        case (.merge, .grid, .merge(let grid, let selected)):
            next.mode = .grid(grid)
            next.selection = selected
        case (.moveDivider(let divider, let axis, let position), .grid(let grid), _): next.mode = .grid(grid.movingDivider(along: axis, dividerIndex: divider, normalizedPosition: position))
        case (.add(let rect), .canvas(let canvas), _): next.mode = canvas.editing { $0.append(canvas.fitting(rect, minimumSize: minimumSize)) }
        case (.reshape(let zone, let rect), .canvas(let canvas), _) where canvas.zones.indices.contains(zone): next.mode = canvas.editing { $0[zone] = canvas.fitting(rect, minimumSize: minimumSize) }
        case (.duplicate(let zone), .canvas(let canvas), _) where canvas.zones.indices.contains(zone):
            let offset = metrics.duplicateOffset.finiteOrZero
            next.mode = canvas.editing { $0.append(canvas.fitting(canvas.zones[zone].offsetBy(dx: offset.dx, dy: offset.dy), minimumSize: minimumSize)) }
        case (.remove(let zones), .canvas(let canvas), _) where !zones.isEmpty && zones.count < canvas.zones.count && zones.allSatisfy(canvas.zones.indices.contains):
            let kept = canvas.zones.removingSubranges(RangeSet(zones, within: canvas.zones))
            next.mode = .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: Array(kept)))
            next.selection = remapped(afterKeeping: kept.subranges)
        case (.convert(to: .canvas), .grid, _):
            let original = layout
            let canvas = CanvasZoneModel(referenceSize: referenceSize, zones: original.resolved(in: reference).rects)
            next.showSpacing = false
            (next.mode, next.template) = (.canvas(canvas), original)
            return next
        case (.convert(to: .grid), .canvas, .restore(let grid)):
            let gap = template?.spacing ?? .zero
            next.mode = .grid(grid)
            (next.showSpacing, next.spacing) = (gap != .zero, gap == .zero ? spacing : gap)
            return next
        case (.convert(to: .grid), .canvas, .convert(let grid, let indices)):
            next.mode = .grid(grid)
            (next.showSpacing, next.selection) = (false, remapped(afterKeeping: indices))
        case (.resetGrid, .canvas, _):
            next.mode = .grid(metrics.resetGrid)
            next.selection = []
        case (.split, _, _), (.merge, _, _), (.moveDivider, _, _), (.add, _, _), (.reshape, _, _), (.duplicate, _, _), (.remove, _, _), (.convert, _, _), (.resetGrid, _, _): return self
        }
        next.template = next.mode == mode ? template : nil
        return next
    }

    func removal(of zone: Int) -> ZoneEdit { .remove(targets(for: zone)) }

    private func targets(for zone: Int) -> Set<Int> { selection.contains(zone) ? selection : [zone] }

    func actions(for zone: Int, along axis: LayoutAxis) -> [ZoneEdit] {
        switch mode {
        case .grid: return [.split(zone, along: axis), .split(zone, along: axis.opposite)]
        case .canvas(let canvas):
            let targets = targets(for: zone)
            return targets.count < canvas.zones.count ? [.duplicate(zone), .remove(targets)] : [.duplicate(zone)]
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

    fileprivate func editing(_ edit: (inout [CGRect]) -> Void) -> ZoneEditorMode {
        var zones = zones
        edit(&zones)
        return .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: zones))
    }
}
