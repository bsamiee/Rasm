internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlappingZonesAlgorithm: String, Hashable, Codable, Sendable, CaseIterable {
    case smallest
    case largest
    case positional
    case closestCenter
}

public enum Space: Sendable {}

public struct GridZoneModel: Hashable, Codable, Sendable {
    public let rowsPercents: [Double]
    public let columnsPercents: [Double]
    public let cellChildMap: [[Int]]

    public init(rowsPercents: [Double], columnsPercents: [Double], cellChildMap: [[Int]]) {
        let cells = rowsPercents.indices.map { row in
            let assigned = cellChildMap.element(at: row) ?? []
            return columnsPercents.indices.map { column in assigned.element(at: column) ?? -1 }
        }
        let zones = Set(cells.joined().filter { $0 >= 0 }).sorted()
        let ranks = Dictionary(uniqueKeysWithValues: zip(zones, zones.indices))
        (self.rowsPercents, self.columnsPercents) = (Self.valid(rowsPercents), Self.valid(columnsPercents))
        self.cellChildMap = cells.map { row in row.map { ranks[$0] ?? -1 } }
    }

    public init?(zones: [CGRect], in bounds: CGRect) {
        let input = [bounds] + zones
        let regions = input.prefix { $0.isFiniteNonEmpty && $0.minX < $0.maxX && $0.minY < $0.maxY && bounds.contains($0) }
        let x = Set(regions.flatMap { [$0.minX, $0.maxX] }).sorted()
        let y = Set(regions.flatMap { [$0.minY, $0.maxY] }).sorted()
        let runs = regions.dropFirst().enumerated().sorted { left, right in left.element.minX < right.element.minX }.flatMap { index, zone in
            let rows = y.partitioningIndex(where: { $0 >= zone.minY })..<y.partitioningIndex(where: { $0 >= zone.maxY })
            let columns = x.partitioningIndex(where: { $0 >= zone.minX })..<x.partitioningIndex(where: { $0 >= zone.maxX })
            return rows.map { row in (row: row, columns: columns, zone: index) }
        }
        let lines = Dictionary(grouping: runs, by: \.row)
        let overlap = lines.values.lazy.flatMap { $0.adjacentPairs() }.first { first, second in first.columns.overlaps(second.columns) }
        switch overlap {
        case nil where regions.count == input.count:
            rowsPercents = y.adjacentPairs().map { top, bottom in (bottom - top) / bounds.height }
            columnsPercents = x.adjacentPairs().map { left, right in (right - left) / bounds.width }
            cellChildMap = y.indices.dropLast().map { row in
                let spans = lines[row, default: []]
                let ends = chain([0], spans.lazy.map(\.columns.upperBound))
                let cells = zip(ends, spans).flatMap { end, span in chain(repeatElement(-1, count: span.columns.lowerBound - end), repeatElement(span.zone, count: span.columns.count)) }
                return cells + repeatElement(-1, count: x.count - 1 - cells.count)
            }
        default: return nil
        }
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(rowsPercents: fields.decode(forKey: .rowsPercents), columnsPercents: fields.decode(forKey: .columnsPercents), cellChildMap: fields.decode(forKey: .cellChildMap))
    }

    private static func valid(_ weights: [Double]) -> [Double] {
        weights.allSatisfy { weight in weight.isFinite && weight > 0 } && weights.reduce(0, +).isFinite ? weights : Array(repeating: 1 / Double(weights.count), count: weights.count)
    }

    private static func fractions(_ weights: [Double]) -> [Double] {
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }

    public var rows: Int { rowsPercents.count }
    public var columns: Int { columnsPercents.count }

    private var extents: [Int: CGRect] {
        let cells: [(Int, CGRect)] = product(cellChildMap.indices, columnsPercents.indices).compactMap { row, column in
            cellChildMap[row][column] < 0 ? nil : (cellChildMap[row][column], CGRect(x: column, y: row, width: 1, height: 1))
        }
        return Dictionary(cells) { box, cell in box.union(cell) }
    }

    // --- [TEMPLATES]

    private init(rows: Int, columns: Int, lastZone: Int = .max) {
        rowsPercents = Array(repeating: 1 / Double(rows), count: rows)
        columnsPercents = Array(repeating: 1 / Double(columns), count: columns)
        cellChildMap = (0..<rows).map { row in (0..<columns).map { column in min(row * columns + column, lastZone) } }
    }

    public static func uniform(rows: Int, columns: Int) -> Self { Self(rows: max(1, rows), columns: max(1, columns)) }

    public static func priorityGrid(count: Int) -> Self {
        let centered = [1.0, 2.0, 1.0]
        let divided = Array(repeating: 1.0, count: centered.count + 1)
        switch count {
        case ...0: return Self(rowsPercents: [], columnsPercents: [], cellChildMap: [])
        case (centered.count * divided.count)...:
            let rows = Int(Double(count).squareRoot())
            let columns = (count - 1) / rows + 1
            return Self(rows: rows, columns: columns, lastZone: count - 1)
        default:
            let rows = min(centered.count, max(1, count / 2))
            let (widths, priority) = count > rows * 2 + 1 ? (divided, [1, 2]) : (Array(centered.suffix(count)), [1, 0])
            let extra = rows * widths.count - count
            let columns = widths.indices.map { column in
                let joined = priority.firstIndex(of: column).map { rank in min(rows, max(1, extra - rank * (rows - 1) + 1)) } ?? 1
                return Array(repeating: column, count: joined) + (joined..<rows).map { row in row * widths.count + column }
            }
            return Self(rowsPercents: Array(repeating: 1 / Double(rows), count: rows), columnsPercents: fractions(widths), cellChildMap: transposing(columns))
        }
    }

    // --- [EDITING]

    public func splittingCell(_ zone: Int, along axis: LayoutAxis, fraction: Double) -> Self {
        editing(along: axis) { tracks, lines in
            let origins = tracks.stacked().map(\.start)
            let occupied = lines.indices.filter { zone >= 0 && lines[$0].contains(zone) }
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

    private static func transposing(_ lines: [[Int]]) -> [[Int]] { lines.first.map { first in first.indices.map { index in lines.map { $0[index] } } } ?? [] }

    // --- [GEOMETRY]

    fileprivate func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        let edges = { (tracks: [Double], origin: Double, length: Double) in
            let total = tracks.reduce(0, +)
            return [origin] + tracks.reductions(+).map { origin + $0 / total * length }
        }
        let x = edges(columnsPercents, bounds.minX, bounds.width)
        let y = edges(rowsPercents, bounds.minY, bounds.height)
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
}

@MemberwiseInit(.public) public struct CanvasZoneModel: Hashable, Codable, Sendable {
    public let referenceSize: CGSize
    public let zones: [CGRect]

    fileprivate func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        let transform = CGAffineTransform(translationX: bounds.minX, y: bounds.minY).scaledBy(x: bounds.width / referenceSize.width, y: bounds.height / referenceSize.height)
        return referenceSize.isPositiveFinite
            ? zones.map { zone in
                let scaled = zone.applying(transform)
                return scaled.insetBy(dx: min(scaled.width, gap) / 2, dy: min(scaled.height, gap) / 2)
            } : []
    }
}

@TaggedCodable public enum ZoneLayoutKind: Hashable, Sendable {
    case blank
    case focus(count: Int, offset: Double, metrics: FocusMetrics = .standard)
    case columns(count: Int)
    case rows(count: Int)
    case grid(GridZoneModel)
    case priorityGrid(count: Int)
    case canvas(CanvasZoneModel)

    public struct FocusMetrics: Hashable, Codable, Sendable {
        public static let standard = Self()

        public let sizeRatio: CGFloat
        public let maximumInset: CGFloat

        public init(sizeRatio: CGFloat = 0.4, maximumInset: CGFloat = 100) {
            self.sizeRatio = min(max(0.1, sizeRatio), 1)
            self.maximumInset = max(0, maximumInset)
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(sizeRatio: fields.decode(forKey: .sizeRatio, default: Self.standard.sizeRatio), maximumInset: fields.decode(forKey: .maximumInset, default: Self.standard.maximumInset))
        }
    }

    fileprivate func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        switch self {
        case .blank: []
        case .focus(let count, let offset, let metrics): Self.cascade(count, offset: offset, in: bounds, metrics: metrics)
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
        let steps = Double(max(2, count) - 1)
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
    public struct Defaults: Hashable, Sendable {
        public static let standard = Self()

        public let sensitivityRadius: Double
        public let spacing: Double

        public init(sensitivityRadius: Double = 20, spacing: Double = 16) {
            self.sensitivityRadius = max(0, sensitivityRadius)
            self.spacing = max(0, spacing)
        }
    }

    public let id: UUID
    public let name: String
    public let kind: ZoneLayoutKind
    public let sensitivityRadius: Double
    public let showSpacing: Bool
    public let spacing: Double
    public let quickHotkey: Int?
    public let overlappingAlgorithm: OverlappingZonesAlgorithm

    public init(
        name: String, kind: ZoneLayoutKind, id: UUID = UUID(), sensitivityRadius: Double = Defaults.standard.sensitivityRadius, showSpacing: Bool? = nil, spacing: Double? = nil,
        quickHotkey: Int? = nil, overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest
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

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            name: fields.decode(forKey: .name), kind: fields.decode(forKey: .kind), id: fields.decode(forKey: .id), sensitivityRadius: fields.decode(forKey: .sensitivityRadius),
            showSpacing: fields.decode(Bool.self, forKey: .showSpacing), spacing: fields.decode(Double.self, forKey: .spacing), quickHotkey: fields.decode(forKey: .quickHotkey),
            overlappingAlgorithm: fields.decode(forKey: .overlappingAlgorithm))
    }

    public func resolvedZoneRects(in bounds: CGRect) -> [CGRect] { bounds.size.isPositiveFinite ? kind.resolved(in: bounds, gap: showSpacing ? spacing : 0) : [] }

    public func zones(at point: CGPoint, in bounds: CGRect, sensitivityRadius radius: Double? = nil) -> [Int] {
        Self.hits(at: point, among: resolvedZoneRects(in: bounds), reach: radius ?? sensitivityRadius)
    }

    public func selectZone(at point: CGPoint, in bounds: CGRect, cursorCycle: Int = 0, tieTolerance: CGFloat = 0.5) -> Int? {
        let rects = resolvedZoneRects(in: bounds)
        let matching = Self.hits(at: point, among: rects, reach: sensitivityRadius)
        func nearest(_ score: @escaping (CGRect) -> CGFloat) -> Int? {
            let candidates = matching.lazy.map { (index: Int) -> (index: Int, score: CGFloat) in (index, score(rects[index])) }
            return candidates.min { lhs, rhs in
                let difference = abs(lhs.score - rhs.score)
                return difference > tieTolerance ? lhs.score < rhs.score : lhs.index < rhs.index
            }?.index
        }
        return switch overlappingAlgorithm {
        case .smallest: nearest { $0.width * $0.height }
        case .largest: nearest { -$0.width * $0.height }
        case .positional: matching.isEmpty ? nil : matching[Int(cursorCycle.magnitude % UInt(matching.count))]
        case .closestCenter: nearest { hypot($0.midX - point.x, $0.midY - point.y) }
        }
    }

    private static func hits(at point: CGPoint, among rects: [CGRect], reach: Double) -> [Int] {
        rects.indices.filter { !rects[$0].isEmpty && rects[$0].insetBy(dx: -reach, dy: -reach).contains(point) }
    }

    public func combinedZoneRange(from start: Int, to end: Int, in bounds: CGRect, minimumOverlap: CGFloat = 1) -> [Int] {
        let rects = resolvedZoneRects(in: bounds)
        let span = rects.element(at: start).flatMap { first in rects.element(at: end).map(first.union) } ?? .null
        return rects.indices.filter { index in
            let overlap = rects[index].intersection(span)
            return min(overlap.width, overlap.height) > max(0, minimumOverlap)
        }
    }

    public func combinedZonesRect(_ indices: some Sequence<Int>, in bounds: CGRect) -> CGRect? { Self.combinedZonesRect(across: [(self, bounds, Array(indices))]) }

    public static func combinedZonesRect(across selections: [(layout: Self, bounds: CGRect, indices: [Int])]) -> CGRect? {
        let rects = selections.flatMap { selection -> [CGRect] in
            let zones = selection.layout.resolvedZoneRects(in: selection.bounds)
            return selection.indices.lazy.compactMap(zones.element(at:)).filter { !$0.isEmpty }
        }
        return rects.first.map { first in rects.dropFirst().reduce(first) { union, rect in union.union(rect) } }
    }
}

@MemberwiseInit(.public) public struct ZoneSurfaceKey: Hashable, Codable, Sendable {
    public let displayUUID: UUID
    public let spaceID: Tagged<Space, UInt64>
}

@MemberwiseInit(.public) public struct AppZoneKey: Hashable, Codable, Sendable {
    public let bundleID: String
    public let surface: ZoneSurfaceKey
    @Init(default: nil) public let role: String?
    @Init(default: nil) public let subrole: String?
}

public struct ZoneStore: Hashable, Codable, Sendable {
    public private(set) var layouts: [UUID: ZoneLayout] = [:]
    public private(set) var activeLayouts: [ZoneSurfaceKey: UUID] = [:]
    public private(set) var quickHotkeys: [Int: UUID] = [:]
    public private(set) var appMemory: [AppZoneKey: [Int]] = [:]

    public init() {}

    public consuming func registering(_ layout: ZoneLayout) -> Self {
        switch layouts.updateValue(layout, forKey: layout.id)?.quickHotkey {
        case let previous? where quickHotkeys[previous] == layout.id: quickHotkeys[previous] = nil
        default: ()
        }
        switch layout.quickHotkey {
        case let key?: quickHotkeys[key] = layout.id
        case nil: ()
        }
        return self
    }

    public consuming func assigning(_ layoutID: UUID, to surface: ZoneSurfaceKey) -> Self {
        activeLayouts[surface] = layoutID
        return self
    }

    public consuming func remembering(_ zones: [Int], for app: AppZoneKey) -> Self {
        appMemory[app] = Array(zones.lazy.filter { $0 >= 0 }.uniqued())
        return self
    }

    public func layout(for surface: ZoneSurfaceKey) -> ZoneLayout? { activeLayouts[surface].flatMap { layouts[$0] } }

    public func layout(forQuickHotkey hotkey: Int) -> ZoneLayout? { quickHotkeys[hotkey].flatMap { layouts[$0] } }
}
