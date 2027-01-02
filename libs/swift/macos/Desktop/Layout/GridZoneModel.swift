internal import Algorithms
public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct GridCell: Hashable, Codable, Sendable {
    public enum Corner: String, Hashable, Codable, Sendable, CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight

        fileprivate var alignment: (offset: SIMD2<Int>, opposite: Self) {
            switch self {
            case .topLeft: (.zero, .bottomRight)
            case .topRight: (SIMD2(1, 0), .bottomLeft)
            case .bottomLeft: (SIMD2(0, 1), .topRight)
            case .bottomRight: (SIMD2(1, 1), .topLeft)
            }
        }

        public var opposite: Self { alignment.opposite }
    }

    public let columns: Int
    public let rows: Int
    public let column: Int
    public let row: Int
    public let columnSpan: Int
    public let rowSpan: Int

    public init(columns: Int = 1, rows: Int = 1, column: Int = 0, row: Int = 0, columnSpan: Int = 1, rowSpan: Int = 1) {
        self.init(dimensions: SIMD2(columns, rows), origin: SIMD2(column, row), span: SIMD2(columnSpan, rowSpan))
    }

    public init(dimensions: SIMD2<Int>, origin: SIMD2<Int> = .zero, span: SIMD2<Int> = .init(repeating: 1)) {
        let unit = SIMD2<Int>(repeating: 1)
        let counts = pointwiseMax(dimensions, unit)
        let start = origin.clamped(lowerBound: .zero, upperBound: counts &- unit)
        let extent = span.clamped(lowerBound: unit, upperBound: counts &- start)
        (columns, rows, column, row, columnSpan, rowSpan) = (counts.x, counts.y, start.x, start.y, extent.x, extent.y)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self()
        try self.init(
            columns: values.decode(forKey: .columns, default: defaults.columns), rows: values.decode(forKey: .rows, default: defaults.rows),
            column: values.decode(forKey: .column, default: defaults.column), row: values.decode(forKey: .row, default: defaults.row),
            columnSpan: values.decode(forKey: .columnSpan, default: defaults.columnSpan), rowSpan: values.decode(forKey: .rowSpan, default: defaults.rowSpan))
    }

    public var dimensions: SIMD2<Int> {
        get { SIMD2(columns, rows) }
        set { self = Self(dimensions: newValue, origin: origin, span: span) }
    }

    public var origin: SIMD2<Int> {
        get { SIMD2(column, row) }
        set { self = Self(dimensions: dimensions, origin: newValue, span: span) }
    }

    public var span: SIMD2<Int> {
        get { SIMD2(columnSpan, rowSpan) }
        set { self = Self(dimensions: dimensions, origin: origin, span: newValue) }
    }

    public var columnRange: Range<Int> { column..<(column + columnSpan) }
    public var rowRange: Range<Int> { row..<(row + rowSpan) }
    public var maximumSpan: SIMD2<Int> { dimensions &- origin }
    public var opposite: Self { Self(dimensions: dimensions, origin: maximumSpan &- span, span: span) }

    public var region: CGRect {
        let counts = SIMD2<Double>(dimensions)
        let (start, extent) = (SIMD2<Double>(origin) / counts, SIMD2<Double>(span) / counts)
        return CGRect(x: start.x, y: start.y, width: extent.x, height: extent.y)
    }

    public static func cells(dimensions: SIMD2<Int>, span: SIMD2<Int> = .init(repeating: 1), stride: SIMD2<Int> = .init(repeating: 1)) -> [Self] {
        let cell = Self(dimensions: dimensions, span: span)
        let starts = { (axis: Int) in Array(Swift.stride(from: 0, through: cell.maximumSpan[axis] - cell.span[axis], by: max(1, stride[axis]))) }
        return product(starts(1), starts(0)).map { row, column in Self(dimensions: cell.dimensions, origin: SIMD2(column, row), span: cell.span) }
    }

    public static func half(_ edge: Direction) -> Self {
        let (dx, dy) = edge.step
        return Self(columns: 1 + abs(dx), rows: 1 + abs(dy), column: max(0, dx), row: max(0, dy))
    }

    public func aligned(to corner: Corner) -> Self { Self(dimensions: dimensions, origin: corner.alignment.offset &* (dimensions &- span), span: span) }

    public func contains(_ point: SIMD2<Int>) -> Bool { columnRange.contains(point.x) && rowRange.contains(point.y) }

    public func moved(_ direction: Direction, by distance: Int = 1) -> Self? {
        let (dx, dy) = direction.step
        let start = origin &+ (SIMD2(dx, dy) &* distance)
        let destination = Self(dimensions: dimensions, origin: start, span: span)
        return destination.origin == start && destination.span == span ? destination : nil
    }

    public func adjacent(_ direction: Direction) -> Self? {
        let (dx, dy) = direction.step
        return moved(direction, by: abs(dx) * columnSpan + abs(dy) * rowSpan)
    }

    public func isAdjacent(to other: Self) -> Bool {
        func touch(_ first: Range<Int>, _ second: Range<Int>) -> Bool { first.upperBound == second.lowerBound || second.upperBound == first.lowerBound }
        return dimensions == other.dimensions
            && (touch(columnRange, other.columnRange) && rowRange.overlaps(other.rowRange) || touch(rowRange, other.rowRange) && columnRange.overlaps(other.columnRange))
    }

    public func zones(in grid: GridZoneModel) -> [Int]? {
        let isMatching = grid.columns == columns && grid.rows == rows
        let covered: [Int]? = isMatching ? grid.cellZones[rowRange].flatMap { line in line[columnRange] } : nil
        return covered.map { zones in Array(zones.filter { zone in zone >= 0 }.uniqued()) }
    }
}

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

    private func oriented(along axis: LayoutAxis) -> Self {
        axis == .horizontal ? self : Self(rows: columnWeights, columns: rowWeights, cells: columnWeights.indices.map { column in cellZones.map { row in row[column] } })
    }

    // --- [TEMPLATES]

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

    // --- [EDITING]

    public func splittingCell(_ zone: Int, along axis: LayoutAxis, fraction: Double, tolerance: Double = 1e-9) -> Self {
        let grid = oriented(along: axis)
        let regions = grid.regions
        return regions[zone].flatMap { region -> Self? in
            let (edges, fractions) = (Self.boundaries(grid.columnWeights), Self.fractions(grid.columnWeights))
            let (start, end) = (edges[region.columns.lowerBound], edges[region.columns.upperBound])
            let target = start + (end - start) * fraction
            let split = region.columns.dropFirst().partitioningIndex { target - edges[$0] <= max(0, tolerance) }
            let isAligned = split < region.columns.upperBound && edges[split] - target <= max(0, tolerance)
            let halves = [target - edges[split - 1], edges[split] - target]
            let tracks = isAligned ? grid.columnWeights : Array(fractions[..<(split - 1)]) + halves + fractions[split...]
            let cells = grid.cellZones.map { row in
                tracks.indices.map { column in
                    let cell = row[isAligned || column < split ? column : column - 1]
                    return cell == zone && column >= split ? regions.count : cell
                }
            }
            let isDivided = region.isFilled && fraction > 0 && fraction < 1 && (isAligned || halves.allSatisfy { $0 > 0 })
            return isDivided ? Self(rows: grid.rowWeights, columns: tracks, cells: cells).oriented(along: axis) : nil
        } ?? self
    }

    public func mergingZones(_ zones: some Sequence<Int>, selection: Set<Int> = []) -> (grid: Self, selection: Set<Int>) {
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
        let grid = oriented(along: axis)
        var tracks = Self.fractions(grid.columnWeights)
        switch divider {
        case tracks.indices.dropLast() where position.isFinite:
            let pair = tracks[divider] + tracks[divider + 1]
            let minimum = min(pair / 2, max(.ulpOfOne, minimumTrackFraction))
            let leading = min(max(position - tracks[..<divider].reduce(0, +), minimum), pair - minimum)
            (tracks[divider], tracks[divider + 1]) = (leading, pair - leading)
            return Self(rows: grid.rowWeights, columns: tracks, cells: grid.cellZones).oriented(along: axis)
        default: return self
        }
    }

    public func deletingZone(_ zone: Int) -> Self { zone < 0 ? self : relabeling { cell in cell == zone ? -1 : cell < zone ? cell : cell - 1 } }

    private func relabeling(_ relabel: (Int) -> Int) -> Self { Self(rows: rowWeights, columns: columnWeights, cells: cellZones.map { row in row.map(relabel) }) }

    // --- [GEOMETRY]

    public func dividers(along axis: LayoutAxis) -> [(index: Int, position: Double, crossPosition: Double)] {
        let grid = oriented(along: axis)
        let (edges, crossEdges) = (Self.boundaries(grid.columnWeights), Self.boundaries(grid.rowWeights))
        return grid.columnWeights.indices.dropLast().compactMap { index in
            grid.cellZones.indices.lazy.filter { row in grid.cellZones[row][index] != grid.cellZones[row][index + 1] }.max { lhs, rhs in grid.rowWeights[lhs] < grid.rowWeights[rhs] }.map { row in
                (index, edges[index + 1], (crossEdges[row] + crossEdges[row + 1]) / 2)
            }
        }
    }

    func resolved(in bounds: CGRect, gap: CGSize) -> [CGRect] {
        let x = Self.boundaries(columnWeights, from: bounds.minX, length: bounds.width)
        let y = Self.boundaries(rowWeights, from: bounds.minY, length: bounds.height)
        let regions = regions
        let tiles = (0..<regions.count).map { index -> (rect: CGRect, shares: PaddingInsets)? in
            regions[index].flatMap { region -> (rect: CGRect, shares: PaddingInsets)? in
                let (left, right, top, bottom) = (region.columns.lowerBound, region.columns.upperBound, region.rows.lowerBound, region.rows.upperBound)
                let shares = PaddingInsets(top: top == 0 ? 1 : 0.5, bottom: bottom == rows ? 1 : 0.5, left: left == 0 ? 1 : 0.5, right: right == columns ? 1 : 0.5)
                return region.isFilled ? (CGRect(x: x[left], y: y[top], width: x[right] - x[left], height: y[bottom] - y[top]), shares) : nil
            }
        }
        let fitted = tiles.lazy.compactMap(\.self).reduce(gap.nonnegative) { limit, tile in
            let inset = tile.shares
            return limit.capped(to: CGSize(width: tile.rect.width / (inset.left + inset.right), height: tile.rect.height / (inset.top + inset.bottom)))
        }
        func remaining(_ length: CGFloat, shares: Double, gap: CGFloat) -> CGFloat { gap >= length / shares ? 0 : length - gap * shares }
        return tiles.map { tile in
            tile.map { rect, shares in
                CGRect(
                    x: rect.minX + shares.left * fitted.width, y: rect.minY + shares.top * fitted.height, width: remaining(rect.width, shares: shares.left + shares.right, gap: fitted.width),
                    height: remaining(rect.height, shares: shares.top + shares.bottom, gap: fitted.height))
            } ?? .zero
        }
    }
}
