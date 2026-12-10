public import CoreGraphics
internal import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlappingZonesAlgorithm: String, Hashable, Codable, Sendable, CaseIterable {
    case smallest
    case largest
    case positional
    case closestCenter
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GridZoneModel: Hashable, Codable, Sendable {
    public let rows: Int
    public let columns: Int
    public let rowsPercents: [Double]
    public let columnsPercents: [Double]
    public let cellChildMap: [[Int]]
    public let showSpacing: Bool
    public let spacing: Double
    public let sensitivityRadius: Double

    public init(
        rows: Int,
        columns: Int,
        rowsPercents: [Double],
        columnsPercents: [Double],
        cellChildMap: [[Int]],
        showSpacing: Bool = true,
        spacing: Double = 16,
        sensitivityRadius: Double = 20,
    ) {
        self.rows = rows
        self.columns = columns
        self.rowsPercents = rowsPercents
        self.columnsPercents = columnsPercents
        self.cellChildMap = cellChildMap
        self.showSpacing = showSpacing
        self.spacing = spacing
        self.sensitivityRadius = sensitivityRadius
    }

    // --- [TEMPLATES]

    public static func priorityGrid(count: Int) -> Self {
        let thirds: [Double] = [0.3333, 0.3334, 0.3333]
        let priorityColumns: [Double] = [0.25, 0.5, 0.25]
        let quarters: [Double] = [0.25, 0.25, 0.25, 0.25]
        let template: (rows: [Double], columns: [Double], cells: [[Int]]) =
            switch count {
                case ...0: ([], [], [])
                case 1: ([1], [1], [[0]])
                case 2: ([1], [0.6667, 0.3333], [[0, 1]])
                case 3: ([1], priorityColumns, [[0, 1, 2]])
                case 4: ([0.5, 0.5], priorityColumns, [[0, 1, 2], [0, 1, 3]])
                case 5: ([0.5, 0.5], priorityColumns, [[0, 1, 2], [3, 1, 4]])
                case 6: (thirds, priorityColumns, [[0, 1, 2], [0, 1, 3], [4, 1, 5]])
                case 7: (thirds, priorityColumns, [[0, 1, 2], [3, 1, 4], [5, 1, 6]])
                case 8: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 2, 5], [6, 1, 2, 7]])
                case 9: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 2, 5], [6, 1, 7, 8]])
                case 10: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 5, 6], [7, 1, 8, 9]])
                case 11: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 5, 6], [7, 8, 9, 10]])
                default: regularGridTemplate(count: count)
            }
        return Self(
            rows: template.rows.count,
            columns: template.columns.count,
            rowsPercents: template.rows,
            columnsPercents: template.columns,
            cellChildMap: template.cells,
        )
    }

    private static func regularGridTemplate(count: Int) -> (rows: [Double], columns: [Double], cells: [[Int]]) {
        let rows = max(1, Int(Double(count).squareRoot().rounded(.down)))
        let columns = (count - 1) / rows + 1
        return (
            Array(repeating: 1 / Double(rows), count: rows),
            Array(repeating: 1 / Double(columns), count: columns),
            (0..<rows).map { row in (0..<columns).map { column in min(count - 1, row * columns + column) } },
        )
    }

    // --- [EDITING]

    public func splittingCell(_ zoneIndex: Int, along axis: LayoutAxis, fraction: Double) -> Self {
        let ids = zoneIDs
        guard ids.indices.contains(zoneIndex), fraction > 0, fraction < 1 else { return self }
        let id = ids[zoneIndex]
        let tracks = axis == .horizontal ? columnWeights : rowWeights
        let map = axis == .horizontal ? transposedCells : cells
        let occupied = map.indices.filter { map[$0].contains(id) }
        guard let first = occupied.first, let last = occupied.last else { return self }
        let origins = DisplayFrame.cumulativeOffsets(for: tracks)
        let target = origins[first] + tracks[first...last].reduce(0, +) * fraction
        let existingBoundary = occupied.dropFirst().first { index in abs(origins[index] - target) <= 1e-9 }
        guard let track = existingBoundary ?? (first...last).first(where: { target < origins[$0] + tracks[$0] }) else { return self }
        let offset = target - origins[track]
        guard existingBoundary != nil || (offset > 0 && offset < tracks[track]) else { return self }
        let split = existingBoundary ?? track + 1
        let widths = existingBoundary != nil ? tracks : tracks.enumerated().flatMap { index, weight in index == track ? [offset, weight - offset] : [weight] }
        let expanded = existingBoundary != nil ? map : map.enumerated().flatMap { index, values in index == track ? [values, values] : [values] }
        let remapping = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, value in (value, index) })
        let divided = expanded.enumerated().map { index, values in
            values.map { value in value == id && index >= split ? ids.count : remapping[value] ?? -1 }
        }
        return replacingTracks(along: axis, with: widths, cells: divided)
    }

    public func mergingZones(_ indices: some Sequence<Int>) -> Self {
        let ids = zoneIDs
        let selected = Set(indices.compactMap { ids.indices.contains($0) ? ids[$0] : nil })
        guard selected.count > 1, let target = selected.min() else { return self }
        let positions: [(row: Int, column: Int)] = cells.enumerated().flatMap { row, values in
            values.indices.compactMap { column in selected.contains(values[column]) ? (row: row, column: column) : nil }
        }
        guard let firstRow = positions.map(\.row).min(), let lastRow = positions.map(\.row).max(),
            let firstColumn = positions.map(\.column).min(), let lastColumn = positions.map(\.column).max(),
            positions.count == (lastRow - firstRow + 1) * (lastColumn - firstColumn + 1)
        else { return self }
        return replacingTracks(along: .vertical, with: rowWeights, cells: cells.map { row in row.map { selected.contains($0) ? target : $0 } })
    }

    public func movingDivider(along axis: LayoutAxis, dividerIndex: Int, normalizedPosition: Double, minimumTrackFraction: Double = 0.05) -> Self {
        let tracks = axis == .horizontal ? columnWeights : rowWeights
        guard dividerIndex >= 0, dividerIndex < tracks.count - 1, normalizedPosition.isFinite else { return self }
        let prefix = tracks.prefix(dividerIndex).reduce(0, +)
        let total = tracks[dividerIndex] + tracks[dividerIndex + 1]
        let minimum = min(total / 2, max(Double.ulpOfOne, minimumTrackFraction))
        let leading = min(total - minimum, max(minimum, normalizedPosition - prefix))
        let widths = tracks.enumerated().map { index, weight in
            switch index {
                case dividerIndex: leading
                case dividerIndex + 1: total - leading
                default: weight
            }
        }
        return replacingTracks(along: axis, with: widths, cells: axis == .horizontal ? transposedCells : cells)
    }

    public func deletingZone(_ zoneIndex: Int) -> Self {
        let ids = zoneIDs
        guard ids.indices.contains(zoneIndex) else { return self }
        let id = ids[zoneIndex]
        return replacingTracks(along: .vertical, with: rowWeights, cells: cells.map { row in row.map { $0 == id ? -1 : $0 } })
    }

    // --- [GEOMETRY]

    fileprivate var cells: [[Int]] {
        (0..<max(0, rows)).map { row in
            (0..<max(0, columns)).map { column in
                cellChildMap.indices.contains(row) && cellChildMap[row].indices.contains(column) ? cellChildMap[row][column] : -1
            }
        }
    }

    fileprivate var zoneIDs: [Int] { Set(cells.joined().filter { $0 >= 0 }).sorted() }
    fileprivate var rowWeights: [Double] { Self.normalized(rowsPercents, count: max(0, rows)) }
    fileprivate var columnWeights: [Double] { Self.normalized(columnsPercents, count: max(0, columns)) }
    private var transposedCells: [[Int]] {
        let map = cells
        return (0..<max(0, columns)).map { column in map.map { $0[column] } }
    }

    private static func normalized(_ weights: [Double], count: Int) -> [Double] {
        guard count > 0 else { return [] }
        let total = weights.reduce(0, +)
        return weights.count == count && total.isFinite && total > 0 && weights.allSatisfy { value in value.isFinite && value > 0 }
            ? weights.map { $0 / total }
            : Array(repeating: 1 / Double(count), count: count)
    }

    private func replacingTracks(along axis: LayoutAxis, with weights: [Double], cells tracks: [[Int]]) -> Self {
        let map =
            switch axis {
                case .horizontal: (0..<max(0, rows)).map { row in tracks.map { $0[row] } }
                case .vertical: tracks
            }
        let ids = Set(map.joined().filter { $0 >= 0 }).sorted()
        let remapping = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in (id, index) })
        return Self(
            rows: map.count,
            columns: map.first?.count ?? columns,
            rowsPercents: axis == .vertical ? weights : rowWeights,
            columnsPercents: axis == .horizontal ? weights : columnWeights,
            cellChildMap: map.map { row in row.map { remapping[$0] ?? -1 } },
            showSpacing: showSpacing,
            spacing: spacing,
            sensitivityRadius: sensitivityRadius,
        )
    }
}

public struct CanvasZoneModel: Hashable, Codable, Sendable {
    public let referenceSize: CGSize
    public let zones: [CGRect]
    public let showSpacing: Bool
    public let spacing: Double
    public let sensitivityRadius: Double

    public init(
        referenceSize: CGSize,
        zones: [CGRect],
        showSpacing: Bool = false,
        spacing: Double = 0,
        sensitivityRadius: Double = 20,
    ) {
        self.referenceSize = referenceSize
        self.zones = zones
        self.showSpacing = showSpacing
        self.spacing = spacing
        self.sensitivityRadius = sensitivityRadius
    }
}

@TaggedEncodable
@TaggedDecodable
public enum ZoneLayoutKind: Hashable, Sendable {
    case blank
    case focus
    case columns(count: Int, spacing: Double)
    case rows(count: Int, spacing: Double)
    case grid(GridZoneModel)
    case priorityGrid(spacing: Double)
    case canvas(CanvasZoneModel)

    public static func priorityGrid(count: Int) -> Self {
        .grid(GridZoneModel.priorityGrid(count: count))
    }

    fileprivate var spacingDefaults: (showSpacing: Bool, spacing: Double, sensitivityRadius: Double) {
        switch self {
            case .blank, .focus: (true, 16, 20)
            case .columns(_, let spacing), .rows(_, let spacing), .priorityGrid(let spacing): (true, spacing, 20)
            case .grid(let model): (model.showSpacing, model.spacing, model.sensitivityRadius)
            case .canvas(let model): (model.showSpacing, model.spacing, model.sensitivityRadius)
        }
    }
}

public struct ZoneLayout: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let id: UUID
    public let name: String
    public let kind: ZoneLayoutKind
    public let sensitivityRadius: Double
    public let showSpacing: Bool
    public let spacing: Double
    public let quickHotkey: Int?
    public let overlappingAlgorithm: OverlappingZonesAlgorithm
    private var focusCascade: FocusCascade?

    private struct FocusCascade: Hashable, Codable, Sendable {
        let count: Int
        let offset: Double
    }

    // --- [INITIALIZATION]

    public init(
        name: String,
        kind: ZoneLayoutKind,
        id: UUID = UUID(),
        sensitivityRadius: Double? = nil,
        showSpacing: Bool? = nil,
        spacing: Double? = nil,
        quickHotkey: Int? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest,
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        let defaults = kind.spacingDefaults
        self.sensitivityRadius = max(0, sensitivityRadius ?? defaults.sensitivityRadius)
        self.showSpacing = showSpacing ?? defaults.showSpacing
        self.spacing = max(0, spacing ?? defaults.spacing)
        self.quickHotkey = quickHotkey.map { key in min(max(key, 0), 9) }
        self.overlappingAlgorithm = overlappingAlgorithm
        focusCascade = nil
    }

    public static func focus(
        name: String,
        count: Int,
        offset: Double,
        id: UUID = UUID(),
        sensitivityRadius: Double? = nil,
        quickHotkey: Int? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest,
    ) -> Self {
        var layout = Self(
            name: name,
            kind: .focus,
            id: id,
            sensitivityRadius: sensitivityRadius,
            quickHotkey: quickHotkey,
            overlappingAlgorithm: overlappingAlgorithm,
        )
        layout.focusCascade = FocusCascade(count: count, offset: offset)
        return layout
    }

    // --- [OPERATIONS]

    public func resolvedZoneRects(in bounds: CGRect) -> [CGRect] {
        guard bounds.width > 0, bounds.height > 0 else { return [] }
        let gap = showSpacing ? max(0, spacing) : 0
        return switch kind {
            case .blank: []
            case .focus:
                focusRects(count: focusCascade?.count ?? 3, offset: focusCascade?.offset ?? 50, in: bounds)
            case .columns(let count, _):
                linearDivisions(count: max(1, count), axis: .horizontal, in: bounds, spacing: gap)
            case .rows(let count, _):
                linearDivisions(count: max(1, count), axis: .vertical, in: bounds, spacing: gap)
            case .grid(let model):
                resolveGrid(model, in: bounds, gap: gap)
            case .priorityGrid:
                resolveGrid(GridZoneModel.priorityGrid(count: 3), in: bounds, gap: gap)
            case .canvas(let model):
                resolveCanvas(model, in: bounds, gap: gap)
        }
    }

    public func zones(at point: CGPoint, in bounds: CGRect, sensitivityRadius overrideRadius: Double? = nil) -> [Int] {
        matchingZones(at: point, in: resolvedZoneRects(in: bounds), sensitivityRadius: overrideRadius ?? sensitivityRadius)
    }

    public func selectZone(at point: CGPoint, in bounds: CGRect, cursorCycle: Int = 0) -> Int? {
        let rects = resolvedZoneRects(in: bounds)
        let matching = matchingZones(at: point, in: rects, sensitivityRadius: sensitivityRadius)
        guard !matching.isEmpty else { return nil }
        return switch overlappingAlgorithm {
            case .smallest:
                matching.min { lhs, rhs in
                    let a = rects[lhs].width * rects[lhs].height
                    let b = rects[rhs].width * rects[rhs].height
                    return abs(a - b) > 0.5 ? a < b : lhs < rhs
                }
            case .largest:
                matching.max { lhs, rhs in
                    let a = rects[lhs].width * rects[lhs].height
                    let b = rects[rhs].width * rects[rhs].height
                    return abs(a - b) > 0.5 ? a < b : lhs > rhs
                }
            case .positional:
                matching[Int(cursorCycle.magnitude % UInt(matching.count))]
            case .closestCenter:
                matching.min { lhs, rhs in
                    let da = hypot(rects[lhs].midX - point.x, rects[lhs].midY - point.y)
                    let db = hypot(rects[rhs].midX - point.x, rects[rhs].midY - point.y)
                    return abs(da - db) > 0.5 ? da < db : lhs < rhs
                }
        }
    }

    public func combinedZoneRange(from start: Int, to end: Int, in bounds: CGRect) -> [Int] {
        let rects = resolvedZoneRects(in: bounds)
        guard rects.indices.contains(start), rects.indices.contains(end) else { return [] }
        let span = rects[start].union(rects[end])
        return rects.enumerated().compactMap { index, rect in
            let intersection = rect.intersection(span)
            return !intersection.isNull && intersection.width > 1 && intersection.height > 1 ? index : nil
        }
    }

    public func combinedZonesRect(_ indices: some Sequence<Int>, in bounds: CGRect) -> CGRect? {
        let rects = resolvedZoneRects(in: bounds)
        let selected = indices.compactMap { index in rects.indices.contains(index) && !rects[index].isEmpty ? rects[index] : nil }
        return selected.dropFirst().reduce(selected.first) { union, rect in union?.union(rect) }
    }

    public static func combinedZonesRect(
        across selections: [(layout: Self, bounds: CGRect, indices: [Int])]
    ) -> CGRect? {
        let rects = selections.compactMap { selection in selection.layout.combinedZonesRect(selection.indices, in: selection.bounds) }
        return rects.dropFirst().reduce(rects.first) { union, rect in union?.union(rect) }
    }

    // --- [GRID_SOLVING]

    private func matchingZones(at point: CGPoint, in rects: [CGRect], sensitivityRadius radius: Double) -> [Int] {
        rects.enumerated().compactMap { index, rect in
            !rect.isEmpty && rect.insetBy(dx: -radius, dy: -radius).contains(point) ? index : nil
        }
    }

    private func focusRects(count: Int, offset: Double, in bounds: CGRect) -> [CGRect] {
        guard count > 0 else { return [] }
        let size = CGSize(width: bounds.width * 0.4, height: bounds.height * 0.4)
        let startX = min(100, bounds.width - size.width)
        let startY = min(100, bounds.height - size.height)
        let steps = Double(max(1, count - 1))
        let step = min(max(0, offset), (bounds.width - size.width - startX) / steps, (bounds.height - size.height - startY) / steps)
        return (0..<count).map { index in
            CGRect(x: bounds.minX + startX + Double(index) * step, y: bounds.minY + startY + Double(index) * step, width: size.width, height: size.height)
        }
    }

    private func linearDivisions(count: Int, axis: LayoutAxis, in bounds: CGRect, spacing gap: Double) -> [CGRect] {
        let total = axis == .horizontal ? bounds.width : bounds.height
        let gap = min(gap, total / Double(count + 1), (axis == .horizontal ? bounds.height : bounds.width) / 2)
        let available = max(0, total - gap * Double(count + 1))
        let step = available / Double(count)
        return (0..<count).map { index in
            let offset = gap + Double(index) * (step + gap)
            return switch axis {
                case .horizontal:
                    CGRect(x: bounds.minX + offset, y: bounds.minY + gap, width: step, height: max(0, bounds.height - gap * 2))
                case .vertical:
                    CGRect(x: bounds.minX + gap, y: bounds.minY + offset, width: max(0, bounds.width - gap * 2), height: step)
            }
        }
    }

    private func resolveGrid(_ model: GridZoneModel, in bounds: CGRect, gap: Double) -> [CGRect] {
        let colSpans = model.columnWeights.map { Double(bounds.width) * $0 }
        let rowSpans = model.rowWeights.map { Double(bounds.height) * $0 }
        let colOrigins = DisplayFrame.cumulativeOffsets(for: colSpans, start: bounds.minX)
        let rowOrigins = DisplayFrame.cumulativeOffsets(for: rowSpans, start: bounds.minY)
        let cellEntries: [(id: Int, row: Int, col: Int)] = model.cells.enumerated().flatMap { row, values in
            values.enumerated().compactMap { col, id in
                id < 0 ? nil : (id: id, row: row, col: col)
            }
        }
        let grouped = Dictionary(grouping: cellEntries, by: \.id)
        let regions = grouped.keys.sorted().compactMap { id -> (rect: CGRect, insets: PaddingInsets)? in
            guard let entries = grouped[id],
                let firstRow = entries.map(\.row).min(), let lastRow = entries.map(\.row).max(),
                let firstColumn = entries.map(\.col).min(), let lastColumn = entries.map(\.col).max()
            else { return nil }
            let left = colOrigins[firstColumn]
            let right = colOrigins[lastColumn] + colSpans[lastColumn]
            let top = rowOrigins[firstRow]
            let bottom = rowOrigins[lastRow] + rowSpans[lastRow]
            return (
                CGRect(x: left, y: top, width: right - left, height: bottom - top),
                PaddingInsets(
                    top: firstRow == 0 ? 1 : 0.5,
                    bottom: lastRow == rowSpans.count - 1 ? 1 : 0.5,
                    left: firstColumn == 0 ? 1 : 0.5,
                    right: lastColumn == colSpans.count - 1 ? 1 : 0.5,
                ),
            )
        }
        let gaps: [Double] = regions.map { rect, insets in
            let horizontal: Double = Double(rect.width) / (insets.left + insets.right)
            let vertical: Double = Double(rect.height) / (insets.top + insets.bottom)
            return min(horizontal, vertical)
        }
        let maximumGap = gaps.min() ?? 0
        let effectiveGap = min(gap, maximumGap)
        return regions.map { rect, insets in
            CGRect(
                x: rect.minX + effectiveGap * insets.left,
                y: rect.minY + effectiveGap * insets.top,
                width: max(0, rect.width - effectiveGap * (insets.left + insets.right)),
                height: max(0, rect.height - effectiveGap * (insets.top + insets.bottom)),
            )
        }
    }

    private func resolveCanvas(_ model: CanvasZoneModel, in bounds: CGRect, gap: Double) -> [CGRect] {
        guard model.referenceSize.width > 0, model.referenceSize.height > 0 else { return [] }
        let scaleX = bounds.width / model.referenceSize.width
        let scaleY = bounds.height / model.referenceSize.height
        return model.zones.map { zone in
            let width = zone.width * scaleX
            let height = zone.height * scaleY
            let gapX = min(width, gap)
            let gapY = min(height, gap)
            return CGRect(
                x: bounds.minX + zone.minX * scaleX + gapX / 2,
                y: bounds.minY + zone.minY * scaleY + gapY / 2,
                width: width - gapX,
                height: height - gapY,
            )
        }
    }
}

public struct ZoneSurfaceKey: Hashable, Codable, Sendable {
    public let displayUUID: DisplayUUID
    public let spaceID: SpaceID

    public init(displayUUID: DisplayUUID, spaceID: SpaceID) {
        self.displayUUID = displayUUID
        self.spaceID = spaceID
    }
}

public struct AppZoneKey: Hashable, Codable, Sendable {
    public let bundleID: String
    public let role: String?
    public let subrole: String?
    public let surface: ZoneSurfaceKey

    public init(bundleID: String, surface: ZoneSurfaceKey, role: String? = nil, subrole: String? = nil) {
        self.bundleID = bundleID
        self.role = role
        self.subrole = subrole
        self.surface = surface
    }
}

public struct ZoneStore: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public private(set) var layouts: [UUID: ZoneLayout]
    public private(set) var activeLayouts: [ZoneSurfaceKey: UUID]
    public private(set) var quickHotkeys: [Int: UUID]
    public private(set) var appMemory: [AppZoneKey: [Int]]

    public init(
        layouts: [UUID: ZoneLayout] = [:],
        activeLayouts: [ZoneSurfaceKey: UUID] = [:],
        quickHotkeys: [Int: UUID] = [:],
        appMemory: [AppZoneKey: [Int]] = [:],
    ) {
        self.layouts = layouts
        self.activeLayouts = activeLayouts
        self.quickHotkeys = quickHotkeys
        self.appMemory = appMemory
    }

    // --- [TRANSITIONS]

    public func registering(_ layout: ZoneLayout) -> Self {
        with { next in
            next.layouts[layout.id] = layout
            next.quickHotkeys = next.quickHotkeys.filter { binding in binding.value != layout.id }
            next.quickHotkeys = layout.quickHotkey.map { key in next.quickHotkeys.merging([key: layout.id]) { _, rhs in rhs } } ?? next.quickHotkeys
        }
    }

    public func assigning(_ layoutID: UUID, to surface: ZoneSurfaceKey) -> Self {
        with { next in next.activeLayouts[surface] = layoutID }
    }

    public func remembering(_ zones: [Int], for app: AppZoneKey) -> Self {
        let firstPositions = Dictionary(zones.enumerated().filter { _, id in id >= 0 }.map { index, id in (id, index) }, uniquingKeysWith: min)
        let ordered = firstPositions.sorted { lhs, rhs in lhs.value < rhs.value }.map(\.key)
        return with { next in next.appMemory[app] = ordered }
    }

    private consuming func with(_ edit: (inout Self) -> Void) -> Self {
        edit(&self)
        return self
    }

    public func layout(for surface: ZoneSurfaceKey) -> ZoneLayout? {
        activeLayouts[surface].flatMap { id in layouts[id] }
    }

    public func layout(forQuickHotkey hotkey: Int) -> ZoneLayout? {
        quickHotkeys[hotkey].flatMap { id in layouts[id] }
    }
}
