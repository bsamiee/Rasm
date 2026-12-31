internal import Algorithms
public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct GridZoneModel: Hashable, Codable, Sendable {
    public let rowWeights: [Double]
    public let columnWeights: [Double]
    public let cellZones: [[Int]]

    public init(rowWeights: [Double], columnWeights: [Double], cellZones: [[Int]]) {
        let cells = rowWeights.indices.map { row in
            let assigned = cellZones.element(at: row) ?? []
            return columnWeights.indices.map { column in assigned.element(at: column) ?? -1 }
        }
        let zones = Set(cells.joined().filter { $0 >= 0 }).sorted()
        let ranks = Dictionary(uniqueKeysWithValues: zip(zones, zones.indices))
        (self.rowWeights, self.columnWeights) = (Self.valid(rowWeights), Self.valid(columnWeights))
        self.cellZones = cells.map { row in row.map { ranks[$0] ?? -1 } }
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
            rowWeights = y.adjacentPairs().map { top, bottom in (bottom - top) / bounds.height }
            columnWeights = x.adjacentPairs().map { left, right in (right - left) / bounds.width }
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

    private static func valid(_ weights: [Double]) -> [Double] {
        weights.allSatisfy { weight in weight.isFinite && weight > 0 } && weights.reduce(0, +).isFinite ? weights : Array(repeating: 1 / Double(weights.count), count: weights.count)
    }

    private static func fractions(_ weights: [Double]) -> [Double] {
        let total = weights.reduce(0, +)
        return weights.map { weight in weight / total }
    }

    public var rows: Int { rowWeights.count }
    public var columns: Int { columnWeights.count }

    // --- [TEMPLATES]

    private init(rows: Int, columns: Int, lastZone: Int = .max) {
        rowWeights = Array(repeating: 1 / Double(rows), count: rows)
        columnWeights = Array(repeating: 1 / Double(columns), count: columns)
        cellZones = (0..<rows).map { row in (0..<columns).map { column in min(row * columns + column, lastZone) } }
    }

    public static func uniform(rows: Int, columns: Int) -> Self { Self(rows: max(1, rows), columns: max(1, columns)) }

    public static func priorityGrid(count: Int) -> Self {
        let centered = [1.0, 2.0, 1.0]
        let divided = Array(repeating: 1.0, count: centered.count + 1)
        switch count {
        case ...0: return Self(rowWeights: [], columnWeights: [], cellZones: [])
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
            return Self(rowWeights: Array(repeating: 1 / Double(rows), count: rows), columnWeights: fractions(widths), cellZones: transposing(columns))
        }
    }

    // --- [EDITING]

    public func splittingCell(_ zone: Int, along axis: LayoutAxis, fraction: Double) -> Self {
        editing(along: axis) { tracks, lines in
            let edges = Self.boundaries(tracks)
            let occupied = lines.indices.filter { line in zone >= 0 && lines[line].contains(zone) }
            let cut = (fraction > 0 && fraction < 1 ? occupied.minAndMax() : nil).flatMap { span -> (tracks: [Double], lines: [[Int]], split: Int)? in
                let target = edges[span.min] + (edges[span.max + 1] - edges[span.min]) * fraction
                let boundary = occupied.dropFirst().first { line in abs(edges[line] - target) <= 1e-9 }
                let track = (span.min...span.max).first { line in target < edges[line + 1] }
                return switch (boundary, track, track.map { line in target - edges[line] }) {
                case (let boundary?, _, _): (tracks, lines, boundary)
                case (nil, let track?, let offset?) where offset > 0 && offset < tracks[track]:
                    (Array(tracks[..<track]) + [offset, tracks[track] - offset] + tracks[(track + 1)...], Array(lines[...track]) + lines[track...], track + 1)
                case (nil, _, _): nil
                }
            }
            return cut.map { cut in (cut.tracks, cut.lines.indexed().map { index, line in line.map { cell in cell == zone && index >= cut.split ? Int.max : cell } }) }
        }
    }

    public func mergingZones(_ zones: some Sequence<Int>) -> Self {
        let regions = regions
        let selected = Set(zones).intersection(regions.keys)
        let joined = selected.reduce((box: CGRect.null, cells: 0)) { joined, zone in (joined.box.union(regions[zone]?.box ?? .null), joined.cells + (regions[zone]?.cells ?? 0)) }
        let target = selected.min() ?? -1
        return Self.isFilled(joined) ? relabeling { zone in selected.contains(zone) ? target : zone } : self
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
        let (tracks, _, lines) = oriented(along: axis)
        return edit(Self.fractions(tracks), lines).map { edited in
            switch axis {
            case .horizontal: Self(rowWeights: rowWeights, columnWeights: edited.tracks, cellZones: Self.transposing(edited.lines))
            case .vertical: Self(rowWeights: edited.tracks, columnWeights: columnWeights, cellZones: edited.lines)
            }
        } ?? self
    }

    private func relabeling(_ relabel: (Int) -> Int) -> Self { Self(rowWeights: rowWeights, columnWeights: columnWeights, cellZones: cellZones.map { row in row.map(relabel) }) }

    private static func transposing(_ lines: [[Int]]) -> [[Int]] { lines.first.map { first in first.indices.map { index in lines.map { line in line[index] } } } ?? [] }

    // --- [GEOMETRY]

    private var regions: [Int: (box: CGRect, cells: Int)] {
        let cells = cellZones.lazy.indexed().flatMap { row, line in
            line.lazy.indexed().filter { _, zone in zone >= 0 }.map { column, zone -> (Int, (box: CGRect, cells: Int)) in (zone, (CGRect(x: column, y: row, width: 1, height: 1), 1)) }
        }
        return Dictionary(cells) { region, cell in (region.box.union(cell.box), region.cells + cell.cells) }
    }

    private static func isFilled(_ region: (box: CGRect, cells: Int)) -> Bool { CGFloat(region.cells) == region.box.width * region.box.height }

    private static func boundaries(_ weights: [Double]) -> [Double] {
        let total = weights.reduce(0, +)
        return weights.reductions(0, +).map { edge in edge / total }
    }

    private func oriented(along axis: LayoutAxis) -> (tracks: [Double], cross: [Double], lines: [[Int]]) {
        switch axis {
        case .horizontal: (columnWeights, rowWeights, Self.transposing(cellZones))
        case .vertical: (rowWeights, columnWeights, cellZones)
        }
    }

    public func dividers(along axis: LayoutAxis) -> [(index: Int, position: Double, crossPosition: Double)] {
        let (tracks, cross, lines) = oriented(along: axis)
        let (edges, crossEdges) = (Self.boundaries(tracks), Self.boundaries(cross))
        return zip(lines, lines.dropFirst()).enumerated().compactMap { index, sides in
            cross.indices.filter { track in sides.0[track] != sides.1[track] }.max { first, second in cross[first] < cross[second] }.map { track in
                (index, edges[index + 1], (crossEdges[track] + crossEdges[track + 1]) / 2)
            }
        }
    }

    func resolved(in bounds: CGRect, gap: Double) -> [CGRect] {
        let x = Self.boundaries(columnWeights).map { edge -> CGFloat in bounds.minX + CGFloat(edge) * bounds.width }
        let y = Self.boundaries(rowWeights).map { edge -> CGFloat in bounds.minY + CGFloat(edge) * bounds.height }
        let tiles = regions.sorted { first, second in first.key < second.key }.map { _, region -> (rect: CGRect, shares: PaddingInsets)? in
            let (left, right, top, bottom) = (Int(region.box.minX), Int(region.box.maxX), Int(region.box.minY), Int(region.box.maxY))
            let shares = PaddingInsets(top: top == 0 ? 1 : 0.5, bottom: bottom == rows ? 1 : 0.5, left: left == 0 ? 1 : 0.5, right: right == columns ? 1 : 0.5)
            return Self.isFilled(region) ? (CGRect(x: x[left], y: y[top], width: x[right] - x[left], height: y[bottom] - y[top]), shares) : nil
        }
        let limits = tiles.lazy.compactMap(\.self).map { rect, shares -> Double in min(Double(rect.width) / (shares.left + shares.right), Double(rect.height) / (shares.top + shares.bottom)) }
        let gap = min(gap, limits.min() ?? 0)
        return tiles.map { tile in
            tile.map { rect, shares in PaddingInsets(top: shares.top * gap, bottom: shares.bottom * gap, left: shares.left * gap, right: shares.right * gap).insetting(rect) } ?? .zero
        }
    }
}
