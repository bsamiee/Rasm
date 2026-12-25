internal import Algorithms
internal import CoreGraphics
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct LaneLayout<ID: Hashable & Sendable>: Equatable, Sendable {
    public struct Lane: Hashable, Sendable {
        public let column: Int
        public let color: Int
    }

    public struct Row: Equatable, Sendable {
        public let lane: Lane
        public let isContinued: Bool
        public let ending: [Lane]
        public let passing: [Lane]
        public let parents: [Lane]
        public let hiddenParentCount: Int

        public var columnCount: Int { (([lane] + ending + passing + parents).lazy.map(\.column).max() ?? 0) + 1 }
    }

    private struct Frontier {
        private let limit: Int
        private var waiting: [(id: ID, color: Int)?] = []
        private var colorCount = 0

        init(limit: Int) { self.limit = limit }

        private func lanes(where holds: (ID) -> Bool) -> [Lane] { waiting.enumerated().compactMap { column, held in held.flatMap { holds($0.id) ? Lane(column: column, color: $0.color) : nil } } }

        private mutating func takeColor() -> Int {
            defer { colorCount += 1 }
            return colorCount
        }

        private mutating func open(_ id: ID) -> Lane? {
            let column = waiting.firstIndex { $0 == nil } ?? waiting.endIndex
            switch column < limit {
            case true:
                let lane = Lane(column: column, color: takeColor())
                waiting.replaceSubrange(column..<min(column + 1, waiting.endIndex), with: CollectionOfOne((id: id, color: lane.color)))
                return lane
            case false: return nil
            }
        }

        mutating func row(_ id: ID, parents: [ID]) -> Row {
            let reached = lanes { $0 == id }
            let passing = lanes { $0 != id }
            let lane = reached.first ?? open(id) ?? Lane(column: limit, color: takeColor())
            let ancestry = Array(parents.uniqued())
            let heir = waiting.indices.contains(lane.column) ? ancestry.first : nil
            reached.dropFirst().forEach { waiting[$0.column] = nil }
            waiting.indices.filter { $0 == lane.column }.forEach { waiting[$0] = heir.map { (id: $0, color: lane.color) } }
            let merged = ancestry.dropFirst(heir == nil ? 0 : 1).map { parent -> Lane? in lanes { $0 == parent }.first.map { Lane(column: $0.column, color: lane.color) } ?? open(parent) }
            waiting.removeLast(waiting.reversed().prefix { $0 == nil }.count)
            return Row(
                lane: lane, isContinued: !reached.isEmpty, ending: Array(reached.dropFirst()), passing: passing, parents: (heir == nil ? [] : [lane]) + merged.compacted(),
                hiddenParentCount: merged.count { $0 == nil })
        }
    }

    public let rows: [Row]

    public init<Node>(_ nodes: some Sequence<Node>, id: (Node) -> ID, parents: (Node) -> [ID], maximumColumns: Int = 64) {
        var frontier = Frontier(limit: max(1, maximumColumns))
        rows = nodes.map { node in frontier.row(id(node), parents: parents(node)) }
    }

    public var columnCount: Int { rows.lazy.map(\.columnCount).max() ?? 0 }
}

public struct LaneRail<ID: Hashable & Sendable>: View {
    @Environment(\.graphStyle.lane) private var style
    @Environment(\.theme) private var theme
    private let row: LaneLayout<ID>.Row

    public init(_ row: LaneLayout<ID>.Row) { self.row = row }

    public var body: some View {
        let palette = theme.colors.chartSeries.isEmpty ? [theme.colors.accent] : theme.colors.chartSeries
        SwiftUI.Canvas { graphics, size in draw(in: graphics, size: size, palette: palette) }.frame(width: CGFloat(row.columnCount) * style.width).frame(maxHeight: .infinity)
            .flipsForRightToLeftLayoutDirection(true).accessibilityHidden(true)
    }

    private func draw(in graphics: GraphicsContext, size: CGSize, palette: [AdaptiveColor]) {
        let x = { (lane: LaneLayout<ID>.Lane) in (CGFloat(lane.column) + 0.5) * style.width }
        let shading = { (lane: LaneLayout<ID>.Lane) in GraphicsContext.Shading.style(palette[lane.color % palette.count]) }
        let dot = CGPoint(x: x(row.lane), y: size.height / 2)
        let mark = Path(ellipseIn: CGRect(origin: dot, size: .zero).insetBy(dx: -style.dotDiameter / 2, dy: -style.dotDiameter / 2))
        let isMerge = row.parents.count + row.hiddenParentCount > 1
        let radius = min(style.width, size.height) / 2

        var lines = graphics
        lines.clip(to: isMerge ? Path(CGRect(origin: .zero, size: size)).subtracting(mark) : Path(CGRect(origin: .zero, size: size)))
        func stroke(_ vertices: [CGPoint], _ lane: LaneLayout<ID>.Lane) {
            let path = Path { path in
                path.move(to: vertices[0])
                path.addLines(vertices, cornerRadius: radius)
            }
            lines.stroke(path, with: shading(lane), lineWidth: style.lineWidth)
        }
        row.passing.forEach { stroke([CGPoint(x: x($0), y: 0), CGPoint(x: x($0), y: size.height)], $0) }
        (row.isContinued ? [row.lane] : []).forEach { stroke([CGPoint(x: dot.x, y: 0), dot], $0) }
        row.ending.forEach { stroke([CGPoint(x: x($0), y: 0), CGPoint(x: x($0), y: dot.y), dot], $0) }
        row.parents.forEach { stroke([dot, CGPoint(x: x($0), y: dot.y), CGPoint(x: x($0), y: size.height)], $0) }
        switch isMerge {
        case true: graphics.stroke(mark, with: shading(row.lane), lineWidth: style.lineWidth)
        case false: graphics.fill(mark, with: shading(row.lane))
        }
    }
}
