internal import Algorithms
internal import Color
internal import ColorUI
internal import CoreGraphics
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CommitGraphLayout<ID: Hashable & Sendable>: Equatable, Sendable {
    public struct Track: Hashable, Sendable {
        public let column: Int
        public let color: Int
    }

    public struct Row: Equatable, Sendable {
        public let track: Track
        public let isContinued: Bool
        public let ending: [Track]
        public let passing: [Track]
        public let parents: [Track]
        public let hiddenParentCount: Int

        public var columnCount: Int { [ending, passing, parents].joined().reduce(track.column) { highest, branch in max(highest, branch.column) } + 1 }
    }

    private struct Frontier {
        private let limit: Int
        private var waiting: [(id: ID, color: Int)?] = []
        private var colorCount = 0

        init(limit: Int) { self.limit = limit }

        mutating func row(_ id: ID, parents: [ID]) -> Row {
            let active = waiting.enumerated().compactMap { column, held in held.map { Track(column: column, color: $0.color) } }
            let (passing, reached) = active.partitioned { waiting[$0.column]?.id == id }
            let track = reached.first ?? open(id) ?? Track(column: limit, color: takeColor())
            let continued = track.column < limit && !parents.isEmpty ? [track] : []
            let ending = Array(reached.dropFirst())
            waiting = waiting.enumerated().map { column, held in column == track.column ? parents.first.map { (id: $0, color: track.color) } : held?.id == id ? nil : held }
            let merged = parents.uniqued().dropFirst(continued.count).map { parent in waiting.firstIndex { $0?.id == parent }.map { Track(column: $0, color: track.color) } ?? open(parent) }
            waiting.trimSuffix { $0 == nil }
            return Row(track: track, isContinued: !reached.isEmpty, ending: ending, passing: passing, parents: continued + merged.compacted(), hiddenParentCount: merged.count { $0 == nil })
        }

        private mutating func takeColor() -> Int {
            defer { colorCount += 1 }
            return colorCount
        }

        private mutating func open(_ id: ID) -> Track? {
            switch waiting.firstIndex(where: { $0 == nil }) ?? waiting.endIndex {
            case let column where column < limit:
                let track = Track(column: column, color: takeColor())
                waiting.replaceSubrange(column..<min(column + 1, waiting.endIndex), with: CollectionOfOne((id: id, color: track.color)))
                return track
            default: return nil
            }
        }
    }

    public let rows: [Row]

    public init<Node>(_ nodes: some Sequence<Node>, id: (Node) -> ID, parents: (Node) -> [ID], maximumColumns: Int = 64) {
        var frontier = Frontier(limit: max(1, maximumColumns))
        rows = nodes.map { node in frontier.row(id(node), parents: parents(node)) }
    }

    public var columnCount: Int { rows.lazy.map(\.columnCount).max() ?? 0 }
}

public struct CommitGraph<ID: Hashable & Sendable>: View {
    @Environment(\.graphStyle.track) private var style
    @Environment(\.resolvedPalette) private var palette

    private let row: CommitGraphLayout<ID>.Row

    public init(_ row: CommitGraphLayout<ID>.Row) { self.row = row }

    public var body: some View {
        SwiftUI.Canvas { graphics, size in draw(in: graphics, size: size) }.frame(width: CGFloat(row.columnCount) * style.width).frame(maxHeight: .infinity).flipsForRightToLeftLayoutDirection(true)
            .accessibilityHidden(true)
    }

    private func draw(in graphics: GraphicsContext, size: CGSize) {
        let colors = palette.chartSeries
        let x = { (track: CommitGraphLayout<ID>.Track) in (CGFloat(track.column) + 0.5) * style.width }
        func shading(_ track: CommitGraphLayout<ID>.Track) -> GraphicsContext.Shading { .color((colors.isEmpty ? palette[.accent] : colors[track.color % colors.count]).swiftUIColor) }
        let dot = CGPoint(x: x(row.track), y: size.height / 2)
        let mark = Path(ellipseIn: CGRect(origin: dot, size: .zero).insetBy(dx: -style.dotDiameter / 2, dy: -style.dotDiameter / 2))
        let isMerge = row.parents.count + row.hiddenParentCount > 1
        let radius = min(style.width, size.height) / 2

        var lines = graphics
        lines.clip(to: Path(CGRect(origin: .zero, size: size)))
        lines.clip(to: isMerge ? mark : Path(), options: .inverse)
        func stroke(_ vertices: [CGPoint], _ track: CommitGraphLayout<ID>.Track) {
            lines.stroke(Path { path in path.addLines(vertices, cornerRadius: radius) }, with: shading(track), lineWidth: style.lineWidth)
        }
        row.passing.forEach { stroke([CGPoint(x: x($0), y: 0), CGPoint(x: x($0), y: size.height)], $0) }
        let incoming = row.isContinued ? [row.track] + row.ending : row.ending
        incoming.forEach { stroke([CGPoint(x: x($0), y: 0), CGPoint(x: x($0), y: dot.y), dot], $0) }
        row.parents.forEach { stroke([dot, CGPoint(x: x($0), y: dot.y), CGPoint(x: x($0), y: size.height)], $0) }
        isMerge ? graphics.stroke(mark, with: shading(row.track), lineWidth: style.lineWidth) : graphics.fill(mark, with: shading(row.track))
    }
}
