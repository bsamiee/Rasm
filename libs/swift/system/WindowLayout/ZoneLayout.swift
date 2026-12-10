public import CoreGraphics
import Encoding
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

    // --- [INITIALIZATION]

    public init(
        name: String,
        kind: ZoneLayoutKind,
        id: UUID = UUID(),
        sensitivityRadius: Double = 20,
        showSpacing: Bool = true,
        spacing: Double = 16,
        quickHotkey: Int? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest,
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.sensitivityRadius = sensitivityRadius
        self.showSpacing = showSpacing
        self.spacing = spacing
        self.quickHotkey = quickHotkey.map { key in min(max(key, 0), 9) }
        self.overlappingAlgorithm = overlappingAlgorithm
    }

    // --- [OPERATIONS]

    public func resolvedZoneRects(in bounds: CGRect) -> [CGRect] {
        guard bounds.width > 0, bounds.height > 0 else { return [] }
        return switch kind {
            case .blank:
                []
            case .focus:
                (0..<3).map { index in
                    let inset = Double(index) * 32
                    return CGRect(
                        x: bounds.minX + inset,
                        y: bounds.minY + inset,
                        width: max(100, bounds.width - inset * 2 - 48),
                        height: max(100, bounds.height - inset * 2 - 48),
                    )
                }
            case .columns(let count, let localSpacing):
                linearDivisions(count: max(1, count), axis: .horizontal, in: bounds, spacing: showSpacing ? localSpacing : 0)
            case .rows(let count, let localSpacing):
                linearDivisions(count: max(1, count), axis: .vertical, in: bounds, spacing: showSpacing ? localSpacing : 0)
            case .grid(let model):
                resolveGrid(model, in: bounds)
            case .priorityGrid(let localSpacing):
                resolveGrid(
                    GridZoneModel(
                        rows: 1,
                        columns: 3,
                        rowsPercents: [1.0],
                        columnsPercents: [0.25, 0.5, 0.25],
                        cellChildMap: [[0, 1, 2]],
                        showSpacing: showSpacing,
                        spacing: localSpacing,
                        sensitivityRadius: sensitivityRadius,
                    ),
                    in: bounds,
                )
            case .canvas(let model):
                resolveCanvas(model, in: bounds)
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
                matching[abs(cursorCycle) % matching.count]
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
        let selected = indices.compactMap { index in rects.indices.contains(index) ? rects[index] : nil }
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
            rect.insetBy(dx: -radius, dy: -radius).contains(point) ? index : nil
        }
    }

    private func linearDivisions(count: Int, axis: LayoutAxis, in bounds: CGRect, spacing gap: Double) -> [CGRect] {
        let total = axis == .horizontal ? bounds.width : bounds.height
        let available = max(0, total - gap * Double(count + 1))
        let step = available / Double(count)
        return (0..<count).map { index in
            let offset = gap + Double(index) * (step + gap)
            return switch axis {
                case .horizontal:
                    CGRect(x: bounds.minX + offset, y: bounds.minY + gap, width: step, height: max(1, bounds.height - gap * 2))
                case .vertical:
                    CGRect(x: bounds.minX + gap, y: bounds.minY + offset, width: max(1, bounds.width - gap * 2), height: step)
            }
        }
    }

    private func resolveGrid(_ model: GridZoneModel, in bounds: CGRect) -> [CGRect] {
        let gap = model.showSpacing ? model.spacing : 0
        let colWeights = normalizedPercentages(model.columnsPercents, count: max(1, model.columns))
        let rowWeights = normalizedPercentages(model.rowsPercents, count: max(1, model.rows))
        let usableWidth = max(0, bounds.width - gap * Double(colWeights.count + 1))
        let usableHeight = max(0, bounds.height - gap * Double(rowWeights.count + 1))
        let colSpans = colWeights.map { weight in usableWidth * weight }
        let rowSpans = rowWeights.map { weight in usableHeight * weight }
        let colOrigins = DisplayFrame.cumulativeOffsets(for: colSpans, start: bounds.minX + gap, gap: gap)
        let rowOrigins = DisplayFrame.cumulativeOffsets(for: rowSpans, start: bounds.minY + gap, gap: gap)
        let cellEntries = (0..<min(model.rows, model.cellChildMap.count)).flatMap { row in
            (0..<min(model.columns, model.cellChildMap[row].count)).map { col in
                (zoneID: model.cellChildMap[row][col], rect: CGRect(x: colOrigins[col], y: rowOrigins[row], width: colSpans[col], height: rowSpans[row]))
            }
        }
        let grouped = Dictionary(grouping: cellEntries.filter { entry in entry.zoneID >= 0 }, by: \.zoneID)
        return grouped.keys.sorted().compactMap { zoneID in
            let rects = grouped[zoneID]?.map(\.rect) ?? []
            return rects.first.map { first in rects.dropFirst().reduce(first) { acc, next in acc.union(next) } }
        }
    }

    private func resolveCanvas(_ model: CanvasZoneModel, in bounds: CGRect) -> [CGRect] {
        guard model.referenceSize.width > 0, model.referenceSize.height > 0 else { return [] }
        let scaleX = bounds.width / model.referenceSize.width
        let scaleY = bounds.height / model.referenceSize.height
        let halfGap = model.showSpacing ? model.spacing / 2 : 0
        return model.zones.map { zone in
            CGRect(
                x: bounds.minX + zone.minX * scaleX + halfGap,
                y: bounds.minY + zone.minY * scaleY + halfGap,
                width: max(1, zone.width * scaleX - halfGap * 2),
                height: max(1, zone.height * scaleY - halfGap * 2),
            )
        }
    }

    private func normalizedPercentages(_ values: [Double], count: Int) -> [Double] {
        let base = values.count == count ? values : Array(repeating: 1.0 / Double(count), count: count)
        let sum = base.reduce(0, +)
        return sum > 0 ? base.map { value in value / sum } : Array(repeating: 1.0 / Double(count), count: count)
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

    public let layouts: [UUID: ZoneLayout]
    public let activeLayouts: [ZoneSurfaceKey: UUID]
    public let quickHotkeys: [Int: UUID]
    public let appMemory: [AppZoneKey: [Int]]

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
        var nextLayouts = layouts
        nextLayouts[layout.id] = layout
        var nextHotkeys = quickHotkeys
        if let hotkey = layout.quickHotkey {
            nextHotkeys[hotkey] = layout.id
        }
        return Self(layouts: nextLayouts, activeLayouts: activeLayouts, quickHotkeys: nextHotkeys, appMemory: appMemory)
    }

    public func assigning(_ layoutID: UUID, to surface: ZoneSurfaceKey) -> Self {
        var nextActive = activeLayouts
        nextActive[surface] = layoutID
        return Self(layouts: layouts, activeLayouts: nextActive, quickHotkeys: quickHotkeys, appMemory: appMemory)
    }

    public func remembering(_ zones: [Int], for app: AppZoneKey) -> Self {
        var nextMemory = appMemory
        nextMemory[app] = zones
        return Self(layouts: layouts, activeLayouts: activeLayouts, quickHotkeys: quickHotkeys, appMemory: nextMemory)
    }

    public func layout(for surface: ZoneSurfaceKey) -> ZoneLayout? {
        activeLayouts[surface].flatMap { id in layouts[id] }
    }

    public func layout(forQuickHotkey hotkey: Int) -> ZoneLayout? {
        quickHotkeys[hotkey].flatMap { id in layouts[id] }
    }
}
