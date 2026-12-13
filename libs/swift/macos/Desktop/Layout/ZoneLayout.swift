internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlappingZonesAlgorithm: String, Hashable, Codable, Sendable, CaseIterable {
    case smallest
    case largest
    case positional
    case closestCenter
}

public enum Space: Sendable {}

// --- [MODELS] --------------------------------------------------------------------------

public struct GridZoneModel: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let rowsPercents: [Double]
    public let columnsPercents: [Double]
    public let cellChildMap: [[Int]]

    public var rows: Int { rowsPercents.count }
    public var columns: Int { columnsPercents.count }

    // --- [INITIALIZATION]

    public init(rowsPercents: [Double], columnsPercents: [Double], cellChildMap: [[Int]]) {
        let cells: [ArraySlice<Int>] = (cellChildMap + repeatElement([Int](), count: rowsPercents.count)).prefix(rowsPercents.count).map { row in
            (row + repeatElement(-1, count: columnsPercents.count)).prefix(columnsPercents.count)
        }
        let zones = Set(cells.joined().filter { $0 >= 0 }).sorted()
        let ranks = Dictionary(uniqueKeysWithValues: zip(zones, zones.indices))
        (self.rowsPercents, self.columnsPercents) = (Self.valid(rowsPercents), Self.valid(columnsPercents))
        self.cellChildMap = cells.map { row in row.map { ranks[$0] ?? -1 } }
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        try self.init(
            rowsPercents: fields.decodeField(forKey: .rowsPercents), columnsPercents: fields.decodeField(forKey: .columnsPercents), cellChildMap: fields.decodeField(forKey: .cellChildMap))
    }

    // --- [TEMPLATES]

    public static func uniform(rows: Int, columns: Int) -> Self {
        let (rows, columns) = (max(1, rows), max(1, columns))
        return Self(
            rowsPercents: Array(repeating: 1 / Double(rows), count: rows), columnsPercents: Array(repeating: 1 / Double(columns), count: columns),
            cellChildMap: (0..<rows).map { row in Array(row * columns..<(row + 1) * columns) })
    }

    public static func priorityGrid(count: Int) -> Self {
        let (thirds, centered, quarters): ([Double], [Double], [Double]) = ([0.3333, 0.3334, 0.3333], [0.25, 0.5, 0.25], [0.25, 0.25, 0.25, 0.25])
        let side = Int(Double(max(1, count)).squareRoot())
        let span = (count - 1) / side + 1
        let template: (rows: [Double], columns: [Double], cells: [[Int]])? =
            switch count {
            case ...0: ([], [], [])
            case 1: ([1], [1], [[0]])
            case 2: ([1], [0.6667, 0.3333], [[0, 1]])
            case 3: ([1], centered, [[0, 1, 2]])
            case 4: ([0.5, 0.5], centered, [[0, 1, 2], [0, 1, 3]])
            case 5: ([0.5, 0.5], centered, [[0, 1, 2], [3, 1, 4]])
            case 6: (thirds, centered, [[0, 1, 2], [0, 1, 3], [4, 1, 5]])
            case 7: (thirds, centered, [[0, 1, 2], [3, 1, 4], [5, 1, 6]])
            case 8: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 2, 5], [6, 1, 2, 7]])
            case 9: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 2, 5], [6, 1, 7, 8]])
            case 10: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 5, 6], [7, 1, 8, 9]])
            case 11: (thirds, quarters, [[0, 1, 2, 3], [4, 1, 5, 6], [7, 8, 9, 10]])
            default: nil
            }
        return template.map { template in Self(rowsPercents: template.rows, columnsPercents: template.columns, cellChildMap: template.cells) }
            ?? uniform(rows: side, columns: span).mergingZones(count - 1..<side * span)
    }

    // --- [EDITING]

    public func splittingCell(_ zone: Int, along axis: LayoutAxis, fraction: Double) -> Self {
        editing(along: axis) { tracks, lines in
            let origins = tracks.stacked().map(\.start)
            let occupied = lines.indices.filter { lines[$0].contains(zone) }
            let cut = (fraction > 0 && fraction < 1 ? occupied.minAndMax() : nil).flatMap { span -> (tracks: [Double], lines: [[Int]], split: Int)? in
                let target = origins[span.min] + tracks[span.min...span.max].reduce(0, +) * fraction
                let boundary = occupied.dropFirst().first { abs(origins[$0] - target) <= 1e-9 }
                let track = (span.min...span.max).first { target < origins[$0] + tracks[$0] }
                return switch (boundary, track, track.map { target - origins[$0] }) {
                case (let boundary?, _, _): (tracks, lines, boundary)
                case (nil, let track?, let offset?) where offset > 0 && offset < tracks[track]:
                    (Array(tracks[..<track]) + [offset, tracks[track] - offset] + tracks[(track + 1)...], Array(lines[...track]) + lines[track...], track + 1)
                case (nil, _, _): nil
                }
            }
            return cut.map { cut in (cut.tracks, cut.lines.indexed().map { index, line in line.map { $0 == zone && index >= cut.split ? Int.max : $0 } }) }
        }
    }

    public func mergingZones(_ zones: some Sequence<Int>) -> Self {
        let extents = self.extents
        let selected = Set(zones).intersection(extents.keys)
        let span = selected.compactMap { extents[$0] }.reduce(CGRect.null) { span, box in span.union(box) }
        return switch selected.min() {
        case let target? where selected.count > 1 && CGFloat(cellChildMap.joined().count(where: { selected.contains($0) })) == span.width * span.height:
            relabeling { selected.contains($0) ? target : $0 }
        case .some, nil: self
        }
    }

    public func movingDivider(along axis: LayoutAxis, dividerIndex divider: Int, normalizedPosition position: Double, minimumTrackFraction: Double = 0.05) -> Self {
        editing(along: axis) { tracks, lines in
            (tracks.indices.dropLast().contains(divider) && position.isFinite ? divider : nil).map { divider in
                let pair = tracks[divider] + tracks[divider + 1]
                let minimum = min(pair / 2, max(.ulpOfOne, minimumTrackFraction))
                let leading = min(max(position - tracks[..<divider].reduce(0, +), minimum), pair - minimum)
                return (Array(tracks[..<divider]) + [leading, pair - leading] + tracks[(divider + 2)...], lines)
            }
        }
    }

    public func deletingZone(_ zone: Int) -> Self { relabeling { $0 == zone ? -1 : $0 } }

    private func editing(along axis: LayoutAxis, _ edit: (_ tracks: [Double], _ lines: [[Int]]) -> (tracks: [Double], lines: [[Int]])?) -> Self {
        switch axis {
        case .horizontal:
            edit(Self.fractions(columnsPercents), Self.transposing(cellChildMap)).map { edited in
                Self(rowsPercents: rowsPercents, columnsPercents: edited.tracks, cellChildMap: Self.transposing(edited.lines))
            } ?? self
        case .vertical: edit(Self.fractions(rowsPercents), cellChildMap).map { edited in Self(rowsPercents: edited.tracks, columnsPercents: columnsPercents, cellChildMap: edited.lines) } ?? self
        }
    }

    private func relabeling(_ relabel: (Int) -> Int) -> Self { Self(rowsPercents: rowsPercents, columnsPercents: columnsPercents, cellChildMap: cellChildMap.map { row in row.map(relabel) }) }

    // --- [GEOMETRY]

    private var extents: [Int: CGRect] {
        let cells: [(Int, CGRect)] = product(cellChildMap.indices, columnsPercents.indices).compactMap { row, column in
            cellChildMap[row][column] < 0 ? nil : (cellChildMap[row][column], CGRect(x: column, y: row, width: 1, height: 1))
        }
        return Dictionary(cells) { box, cell in box.union(cell) }
    }

    fileprivate func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        let x = Self.fractions(columnsPercents).reductions(Double(bounds.minX)) { edge, weight in edge + weight * bounds.width }
        let y = Self.fractions(rowsPercents).reductions(Double(bounds.minY)) { edge, weight in edge + weight * bounds.height }
        let extents = self.extents
        let regions = (0..<extents.count).compactMap { extents[$0] }.map { (box: CGRect) -> (rect: CGRect, left: Double, right: Double, top: Double, bottom: Double) in
            let (left, right, top, bottom) = (Int(box.minX), Int(box.maxX), Int(box.minY), Int(box.maxY))
            return (CGRect(x: x[left], y: y[top], width: x[right] - x[left], height: y[bottom] - y[top]), left == 0 ? 1 : 0.5, right == columns ? 1 : 0.5, top == 0 ? 1 : 0.5, bottom == rows ? 1 : 0.5)
        }
        let gap = min(gap, regions.map { region -> Double in min(Double(region.rect.width) / (region.left + region.right), Double(region.rect.height) / (region.top + region.bottom)) }.min() ?? 0)
        return regions.map { region in
            CGRect(
                x: region.rect.minX + gap * region.left, y: region.rect.minY + gap * region.top, width: max(0, region.rect.width - gap * (region.left + region.right)),
                height: max(0, region.rect.height - gap * (region.top + region.bottom)))
        }
    }

    private static func valid(_ weights: [Double]) -> [Double] {
        weights.allSatisfy { weight in weight.isFinite && weight > 0 } && weights.reduce(0, +).isFinite ? weights : Array(repeating: 1 / Double(weights.count), count: weights.count)
    }

    private static func fractions(_ weights: [Double]) -> [Double] {
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }

    private static func transposing(_ lines: [[Int]]) -> [[Int]] { lines.first.map { first in first.indices.map { index in lines.map { $0[index] } } } ?? [] }
}

public struct CanvasZoneModel: Hashable, Codable, Sendable {
    public let referenceSize: CGSize
    public let zones: [CGRect]

    public init(referenceSize: CGSize, zones: [CGRect]) { (self.referenceSize, self.zones) = (referenceSize, zones) }

    fileprivate func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        let scale = CGSize(width: bounds.width / referenceSize.width, height: bounds.height / referenceSize.height)
        return referenceSize.isPositiveFinite
            ? zones.map { zone in
                let scaled = CGRect(x: bounds.minX + zone.minX * scale.width, y: bounds.minY + zone.minY * scale.height, width: zone.width * scale.width, height: zone.height * scale.height)
                return scaled.insetBy(dx: min(scaled.width, gap) / 2, dy: min(scaled.height, gap) / 2)
            } : []
    }
}

@TaggedCodable public enum ZoneLayoutKind: Hashable, Sendable {
    // --- [CASES]

    case blank
    case focus(count: Int, offset: Double)
    case columns(count: Int)
    case rows(count: Int)
    case grid(GridZoneModel)
    case priorityGrid(count: Int)
    case canvas(CanvasZoneModel)

    public struct FocusMetrics: Hashable, Sendable {
        public static let standard = Self()

        public let sizeRatio: CGFloat
        public let maximumInset: CGFloat

        public init(sizeRatio: CGFloat = 0.4, maximumInset: CGFloat = 100) {
            self.sizeRatio = min(max(0.1, sizeRatio), 1)
            self.maximumInset = max(0, maximumInset)
        }
    }

    // --- [GEOMETRY]

    fileprivate func resolved(in bounds: CGRect, gap: Double, focusMetrics: FocusMetrics = .standard) -> [CGRect] {
        switch self {
        case .blank: []
        case .focus(let count, let offset): Self.cascade(count, offset: offset, in: bounds, metrics: focusMetrics)
        case .columns(let count): Self.divisions(max(1, count), in: bounds, gap: gap)
        case .rows(let count): Self.divisions(max(1, count), in: bounds.facing(.down), gap: gap).map { rect in rect.facing(.down) }
        case .grid(let grid): grid.resolved(in: bounds, gap: gap)
        case .priorityGrid(let count): GridZoneModel.priorityGrid(count: count).resolved(in: bounds, gap: gap)
        case .canvas(let canvas): canvas.resolved(in: bounds, gap: gap)
        }
    }

    private static func cascade(_ count: Int, offset: Double, in bounds: CGRect, metrics: FocusMetrics) -> [CGRect] {
        let size = CGSize(width: bounds.width * metrics.sizeRatio, height: bounds.height * metrics.sizeRatio)
        let inset = CGSize(width: min(metrics.maximumInset, bounds.width - size.width), height: min(metrics.maximumInset, bounds.height - size.height))
        let steps = Double(max(1, count - 1))
        let step = min(max(0, offset), (bounds.width - size.width - inset.width) / steps, (bounds.height - size.height - inset.height) / steps)
        return (0..<max(0, count)).map { index in
            CGRect(x: bounds.minX + inset.width, y: bounds.minY + inset.height, width: size.width, height: size.height).offsetBy(dx: Double(index) * step, dy: Double(index) * step)
        }
    }

    private static func divisions(_ count: Int, in bounds: CGRect, gap: Double) -> [CGRect] {
        let gap = min(gap, bounds.width / Double(count + 1), bounds.height / 2)
        let width = max(0, bounds.width - gap * Double(count + 1)) / Double(count)
        return (0..<count).map { index in CGRect(x: bounds.minX + (gap + Double(index) * (width + gap)), y: bounds.minY + gap, width: width, height: max(0, bounds.height - gap * 2)) }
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

    // --- [INITIALIZATION]

    public struct Defaults: Hashable, Sendable {
        public static let standard = Self()

        public let sensitivityRadius: Double
        public let spacing: Double

        public init(sensitivityRadius: Double = 20, spacing: Double = 16) {
            self.sensitivityRadius = max(0, sensitivityRadius)
            self.spacing = max(0, spacing)
        }
    }

    public init(
        name: String, kind: ZoneLayoutKind, id: UUID = UUID(), sensitivityRadius: Double = Defaults.standard.sensitivityRadius, showSpacing: Bool? = nil, spacing: Double? = nil, quickHotkey: Int? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest
    ) {
        let standard: Double =
            switch kind {
            case .canvas: 0
            case .blank, .focus, .columns, .rows, .grid, .priorityGrid: Defaults.standard.spacing
            }
        let spacing = max(0, spacing ?? standard)
        (self.id, self.name, self.kind, self.sensitivityRadius, self.showSpacing, self.spacing) = (id, name, kind, max(0, sensitivityRadius), showSpacing ?? (spacing > 0), spacing)
        (self.quickHotkey, self.overlappingAlgorithm) = (quickHotkey.map { key in min(max(key, 0), 9) }, overlappingAlgorithm)
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        try self.init(
            name: fields.decodeField(forKey: .name), kind: fields.decodeField(forKey: .kind), id: fields.decodeField(forKey: .id), sensitivityRadius: fields.decodeField(forKey: .sensitivityRadius),
            showSpacing: fields.decodeField(forKey: .showSpacing, as: Bool.self), spacing: fields.decodeField(forKey: .spacing, as: Double.self), quickHotkey: fields.decodeField(forKey: .quickHotkey),
            overlappingAlgorithm: fields.decodeField(forKey: .overlappingAlgorithm))
    }

    // --- [OPERATIONS]

    public func resolvedZoneRects(in bounds: CGRect) -> [CGRect] { bounds.size.isPositiveFinite ? kind.resolved(in: bounds, gap: showSpacing ? spacing : 0) : [] }

    public func zones(at point: CGPoint, in bounds: CGRect, sensitivityRadius radius: Double? = nil) -> [Int] {
        Self.hits(at: point, among: resolvedZoneRects(in: bounds), reach: radius ?? sensitivityRadius)
    }

    public func selectZone(at point: CGPoint, in bounds: CGRect, cursorCycle: Int = 0) -> Int? {
        let rects = resolvedZoneRects(in: bounds)
        let matching = Self.hits(at: point, among: rects, reach: sensitivityRadius)
        let nearest = { (score: (Int) -> CGFloat) -> Int? in matching.min { lhs, rhs in abs(score(lhs) - score(rhs)) > 0.5 ? score(lhs) < score(rhs) : lhs < rhs } }
        return switch overlappingAlgorithm {
        case .smallest: nearest { rects[$0].width * rects[$0].height }
        case .largest: nearest { -rects[$0].width * rects[$0].height }
        case .positional: matching.isEmpty ? nil : matching[Int(cursorCycle.magnitude % UInt(matching.count))]
        case .closestCenter: nearest { hypot(rects[$0].midX - point.x, rects[$0].midY - point.y) }
        }
    }

    public func combinedZoneRange(from start: Int, to end: Int, in bounds: CGRect) -> [Int] {
        let rects = resolvedZoneRects(in: bounds)
        let span = [start, end].allSatisfy { rects.indices.contains($0) } ? rects[start].union(rects[end]) : .null
        return rects.indices.filter { index in
            let overlap = rects[index].intersection(span)
            return overlap.width > 1 && overlap.height > 1
        }
    }

    public func combinedZonesRect(_ indices: some Sequence<Int>, in bounds: CGRect) -> CGRect? { Self.combinedZonesRect(across: [(self, bounds, Array(indices))]) }

    public static func combinedZonesRect(across selections: [(layout: Self, bounds: CGRect, indices: [Int])]) -> CGRect? {
        let rects = selections.flatMap { selection -> [CGRect] in
            let zones = selection.layout.resolvedZoneRects(in: selection.bounds)
            return selection.indices.compactMap { zones.indices.contains($0) && !zones[$0].isEmpty ? zones[$0] : nil }
        }
        return rects.first.map { first in rects.dropFirst().reduce(first) { union, rect in union.union(rect) } }
    }

    private static func hits(at point: CGPoint, among rects: [CGRect], reach: Double) -> [Int] {
        rects.indices.filter { !rects[$0].isEmpty && rects[$0].insetBy(dx: -reach, dy: -reach).contains(point) }
    }
}

public struct ZoneSurfaceKey: Hashable, Codable, Sendable {
    public let displayUUID: UUID
    public let spaceID: Tagged<Space, UInt64>

    public init(displayUUID: UUID, spaceID: Tagged<Space, UInt64>) { (self.displayUUID, self.spaceID) = (displayUUID, spaceID) }
}

public struct AppZoneKey: Hashable, Codable, Sendable {
    public let bundleID: String
    public let role: String?
    public let subrole: String?
    public let surface: ZoneSurfaceKey

    public init(bundleID: String, surface: ZoneSurfaceKey, role: String? = nil, subrole: String? = nil) { (self.bundleID, self.role, self.subrole, self.surface) = (bundleID, role, subrole, surface) }
}

public struct ZoneStore: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public private(set) var layouts: [UUID: ZoneLayout] = [:]
    public private(set) var activeLayouts: [ZoneSurfaceKey: UUID] = [:]
    public private(set) var quickHotkeys: [Int: UUID] = [:]
    public private(set) var appMemory: [AppZoneKey: [Int]] = [:]

    public init() {}

    // --- [TRANSITIONS]

    public func registering(_ layout: ZoneLayout) -> Self {
        with { next in
            next.layouts[layout.id] = layout
            next.quickHotkeys = next.quickHotkeys.filter { binding in binding.value != layout.id }.merging(layout.quickHotkey.map { [$0: layout.id] } ?? [:]) { $1 }
        }
    }

    public func assigning(_ layoutID: UUID, to surface: ZoneSurfaceKey) -> Self { with { next in next.activeLayouts[surface] = layoutID } }

    public func remembering(_ zones: [Int], for app: AppZoneKey) -> Self { with { next in next.appMemory[app] = Array(zones.filter { $0 >= 0 }.uniqued()) } }

    private consuming func with(_ edit: (inout Self) -> Void) -> Self {
        edit(&self)
        return self
    }

    // --- [QUERIES]

    public func layout(for surface: ZoneSurfaceKey) -> ZoneLayout? { activeLayouts[surface].flatMap { layouts[$0] } }

    public func layout(forQuickHotkey hotkey: Int) -> ZoneLayout? { quickHotkeys[hotkey].flatMap { layouts[$0] } }
}
