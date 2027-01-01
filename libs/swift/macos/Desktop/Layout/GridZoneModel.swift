internal import Algorithms
public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct GridZoneModel: Hashable, Codable, Sendable {
    private struct Region: Sendable {
        let rows: Range<Int>
        let columns: Range<Int>
        let cells: Int

        var isFilled: Bool { cells == rows.count * columns.count }

        func union(_ other: Self) -> Self {
            Self(
                rows: min(rows.lowerBound, other.rows.lowerBound)..<max(rows.upperBound, other.rows.upperBound),
                columns: min(columns.lowerBound, other.columns.lowerBound)..<max(columns.upperBound, other.columns.upperBound), cells: cells + other.cells)
        }
    }

    public let rowWeights: [Double]
    public let columnWeights: [Double]
    public let cellZones: [[Int]]

    public init(rowWeights: [Double], columnWeights: [Double], cellZones: [[Int]]) {
        let cells = cellZones.prefix(rowWeights.count).lazy.map { row in row.prefix(columnWeights.count) }
        let zones = Set(cells.joined().lazy.filter { $0 >= 0 }).sorted()
        let ranks = Dictionary(uniqueKeysWithValues: zip(zones, zones.indices))
        self.init(
            rows: Self.valid(rowWeights), columns: Self.valid(columnWeights),
            cells: rowWeights.indices.map { row in
                let assigned = cellZones.element(at: row) ?? []
                return columnWeights.indices.map { column in assigned.element(at: column).flatMap { ranks[$0] } ?? -1 }
            })
    }

    public init?(zones: [CGRect], in bounds: CGRect) {
        let input = chain([bounds], zones)
        let regions = input.prefix { $0.isFiniteNonEmpty && $0.minX < $0.maxX && $0.minY < $0.maxY && bounds.contains($0) }
        let (x, y) = (regions.gridLines(along: .horizontal), regions.gridLines(along: .vertical))
        let runs = regions.dropFirst().enumerated().sorted { left, right in left.element.minX < right.element.minX }.lazy.flatMap { index, zone in
            let rows = y.partitioningIndex(where: { $0 >= zone.minY })..<y.partitioningIndex(where: { $0 >= zone.maxY })
            let columns = x.partitioningIndex(where: { $0 >= zone.minX })..<x.partitioningIndex(where: { $0 >= zone.maxX })
            return rows.lazy.map { row in (row: row, columns: columns, zone: index) }
        }
        let lines = Dictionary(grouping: runs, by: \.row)
        let overlap = lines.values.lazy.flatMap { $0.adjacentPairs() }.first { first, second in first.columns.overlaps(second.columns) }
        switch overlap {
        case nil where regions.count == input.count:
            rowWeights = y.adjacentPairs().map { top, bottom in max(.leastNonzeroMagnitude, Double((bottom - top) / bounds.height)) }
            columnWeights = x.adjacentPairs().map { left, right in max(.leastNonzeroMagnitude, Double((right - left) / bounds.width)) }
            cellZones = y.indices.dropLast().map { row in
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
        try self.init(rowWeights: fields.decode(forKey: .rowWeights), columnWeights: fields.decode(forKey: .columnWeights), cellZones: fields.decode(forKey: .cellZones))
    }

    private init(rows: Int, columns: Int, lastZone: Int = .max) {
        rowWeights = Array(repeating: 1 / Double(rows), count: rows)
        columnWeights = Array(repeating: 1 / Double(columns), count: columns)
        cellZones = (0..<rows).map { row in (0..<columns).map { column in min(row * columns + column, lastZone) } }
    }

    private init(rows: [Double], columns: [Double], cells: [[Int]]) { (rowWeights, columnWeights, cellZones) = (rows, columns, cells) }

    public var rows: Int { rowWeights.count }
    public var columns: Int { columnWeights.count }

    private var regions: [Int: Region] {
        let cells = cellZones.lazy.indexed().flatMap { row, line in
            line.lazy.indexed().filter { _, zone in zone >= 0 }.map { column, zone in (zone, Region(rows: row..<(row + 1), columns: column..<(column + 1), cells: 1)) }
        }
        return Dictionary(cells) { region, cell in region.union(cell) }
    }

    private static func valid(_ weights: [Double]) -> [Double] {
        switch weights {
        case _ where !weights.allSatisfy({ $0.isFinite && $0 > 0 }): return Array(repeating: 1 / Double(weights.count), count: weights.count)
        case _ where weights.reduce(0, +).isFinite: return weights
        default:
            let scale = weights.max() ?? 1
            return weights.map { max(.leastNonzeroMagnitude, $0 / scale) }
        }
    }

    private static func fractions(_ weights: [Double]) -> [Double] {
        let total = weights.reduce(0, +)
        return weights.map { weight in max(.leastNonzeroMagnitude, weight / total) }
    }

    private static func boundaries(_ weights: [Double], from origin: Double = 0, length: Double = 1) -> [Double] {
        let total = weights.reduce(0, +)
        return weights.isEmpty ? [origin] : weights.lazy.reductions(0, +).map { edge in origin + edge / total * length }
    }

    private func tracks(along axis: LayoutAxis) -> [Double] { axis == .horizontal ? columnWeights : rowWeights }

    private func replacing(_ axis: LayoutAxis, tracks: [Double], cells: [[Int]]) -> Self {
        switch axis {
        case .horizontal: Self(rows: rowWeights, columns: tracks, cells: cells)
        case .vertical: Self(rows: tracks, columns: columnWeights, cells: cells)
        }
    }

    // --- [TEMPLATES] -------------------------------------------------------------------

    public static func uniform(rows: Int, columns: Int) -> Self { Self(rows: max(1, rows), columns: max(1, columns)) }

    public static func priorityGrid(count: Int) -> Self {
        let centered = [1.0, 2.0, 1.0]
        let divided = Array(repeating: 1.0, count: centered.count + 1)
        switch count {
        case ...0: return Self(rows: [], columns: [], cells: [])
        case (centered.count * divided.count)...:
            let rows = Int(Double(count).squareRoot())
            let columns = (count - 1) / rows + 1
            return Self(rows: rows, columns: columns, lastZone: count - 1)
        default:
            let rows = min(centered.count, max(1, count / 2))
            let (widths, priority) = count > rows * 2 + 1 ? (divided, [1, 2]) : (Array(centered.suffix(count)), [1, 0])
            let extra = rows * widths.count - count
            let joined = widths.indices.map { column in priority.firstIndex(of: column).map { rank in max(0, extra - rank * (rows - 1)) } ?? 0 }
            let cells = (0..<rows).map { row in widths.indices.map { column in row <= joined[column] ? column : row * widths.count + column } }
            return Self(rowWeights: Array(repeating: 1 / Double(rows), count: rows), columnWeights: fractions(widths), cellZones: cells)
        }
    }

    // --- [EDITING] ---------------------------------------------------------------------

    public func splittingCell(_ zone: Int, along axis: LayoutAxis, fraction: Double, tolerance: Double = 1e-9) -> Self {
        let regions = regions
        switch regions[zone] {
        case let region? where region.isFilled && fraction > 0 && fraction < 1:
            let span = axis == .horizontal ? region.columns : region.rows
            let weights = tracks(along: axis)
            let edges = Self.boundaries(weights)
            let target = edges[span.lowerBound] + (edges[span.upperBound] - edges[span.lowerBound]) * fraction
            let tolerance = max(0, tolerance)
            let split = span.dropFirst().partitioningIndex { target - edges[$0] <= tolerance }
            func divided(with tracks: [Double]) -> Self {
                let inserted = tracks.count != weights.count
                let (rows, columns) = axis == .horizontal ? (rowWeights.indices, tracks.indices) : (tracks.indices, columnWeights.indices)
                func source(_ index: Int, along direction: LayoutAxis) -> Int { inserted && axis == direction && index >= split ? index - 1 : index }
                let cells = rows.map { row in
                    let line = cellZones[source(row, along: .vertical)]
                    return columns.map { column in
                        let cell = line[source(column, along: .horizontal)]
                        return cell == zone && (axis == .horizontal ? column : row) >= split ? regions.count : cell
                    }
                }
                return replacing(axis, tracks: tracks, cells: cells)
            }
            switch split {
            case span where edges[split] - target <= tolerance: return divided(with: weights)
            case _ where edges[split - 1] < target && target < edges[split]:
                var tracks = Self.fractions(weights)
                tracks.replaceSubrange((split - 1)..<split, with: [target - edges[split - 1], edges[split] - target])
                return divided(with: tracks)
            default: return self
            }
        default: return self
        }
    }

    public func mergingZones(_ zones: some Sequence<Int>) -> Self { mergingZones(zones, selection: []).grid }

    public func mergingZones(_ zones: some Sequence<Int>, selection: Set<Int>) -> (grid: Self, selection: Set<Int>) {
        let regions = regions
        let indices = 0..<regions.count
        let selected = Set(zones.lazy.filter(indices.contains))
        let joined = selected.lazy.compactMap { zone in regions[zone] }.reduce(nil) { (area: Region?, region: Region) in area?.union(region) ?? region }
        switch selected.min() {
        case let target? where selected.count > 1 && joined?.isFilled == true:
            let retained = indices.lazy.reductions(0) { count, zone in zone == target || !selected.contains(zone) ? count + 1 : count }
            let ranks = zip(indices, retained).map { zone, rank in selected.contains(zone) ? target : rank }
            return (relabeling { zone in ranks.element(at: zone) ?? -1 }, Set(selection.lazy.compactMap(ranks.element(at:))))
        default: return (self, selection)
        }
    }

    public func movingDivider(along axis: LayoutAxis, dividerIndex divider: Int, normalizedPosition position: Double, minimumTrackFraction: Double = 0.05) -> Self {
        let weights = tracks(along: axis)
        switch divider {
        case weights.indices.dropLast() where position.isFinite:
            var normalized = Self.fractions(weights)
            let pair = normalized[divider] + normalized[divider + 1]
            let minimum = min(pair / 2, max(.ulpOfOne, minimumTrackFraction))
            let leading = min(max(position - normalized[..<divider].reduce(0, +), minimum), pair - minimum)
            normalized[divider] = leading
            normalized[divider + 1] = pair - leading
            return replacing(axis, tracks: normalized, cells: cellZones)
        default: return self
        }
    }

    public func deletingZone(_ zone: Int) -> Self {
        zone < 0
            ? self
            : relabeling { cell in
                switch cell {
                case zone: -1
                case ..<zone: cell
                default: cell - 1
                }
            }
    }

    private func relabeling(_ relabel: (Int) -> Int) -> Self { Self(rows: rowWeights, columns: columnWeights, cells: cellZones.map { row in row.map(relabel) }) }

    // --- [GEOMETRY] --------------------------------------------------------------------

    public func dividers(along axis: LayoutAxis) -> [(index: Int, position: Double, crossPosition: Double)] {
        let (weights, cross) = (tracks(along: axis), tracks(along: axis.opposite))
        let (edges, crossEdges) = (Self.boundaries(weights), Self.boundaries(cross))
        func zone(_ index: Int, _ track: Int) -> Int { axis == .horizontal ? cellZones[track][index] : cellZones[index][track] }
        return weights.indices.dropLast().compactMap { index in
            cross.indices.lazy.filter { track in zone(index, track) != zone(index + 1, track) }.max { first, second in cross[first] < cross[second] }.map { track in
                (index, edges[index + 1], (crossEdges[track] + crossEdges[track + 1]) / 2)
            }
        }
    }

    func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        let x = Self.boundaries(columnWeights, from: bounds.minX, length: bounds.width)
        let y = Self.boundaries(rowWeights, from: bounds.minY, length: bounds.height)
        let regions = regions
        let tiles = (0..<regions.count).map { index -> (rect: CGRect, shares: PaddingInsets)? in
            switch regions[index] {
            case let region? where region.isFilled:
                let (left, right, top, bottom) = (region.columns.lowerBound, region.columns.upperBound, region.rows.lowerBound, region.rows.upperBound)
                let shares = PaddingInsets(top: top == 0 ? 1 : 0.5, bottom: bottom == rows ? 1 : 0.5, left: left == 0 ? 1 : 0.5, right: right == columns ? 1 : 0.5)
                return (CGRect(x: x[left], y: y[top], width: x[right] - x[left], height: y[bottom] - y[top]), shares)
            default: return nil
            }
        }
        let limits = tiles.lazy.compactMap(\.self).map { rect, shares -> Double in min(Double(rect.width) / (shares.left + shares.right), Double(rect.height) / (shares.top + shares.bottom)) }
        let gap = gap > 0 ? min(gap, limits.min() ?? 0) : 0
        func remaining(_ length: CGFloat, shares: Double) -> CGFloat { gap >= length / shares ? 0 : length - gap * shares }
        return tiles.map { tile in
            tile.map { rect, shares in
                CGRect(
                    x: rect.minX + shares.left * gap, y: rect.minY + shares.top * gap, width: remaining(rect.width, shares: shares.left + shares.right),
                    height: remaining(rect.height, shares: shares.top + shares.bottom))
            } ?? .zero
        }
    }
}
