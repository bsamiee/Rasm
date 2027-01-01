internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct GridCell: Hashable, Sendable {
    public let columns: Int
    public let rows: Int
    public var column: Int = 0
    public var row: Int = 0
    public var columnSpan: Int = 1
    public var rowSpan: Int = 1

    public var region: CGRect { WindowPlacement.gridRegion(columns: columns, rows: rows, column: column, row: row, columnSpan: columnSpan, rowSpan: rowSpan) }

    public var opposite: Self {
        func reflected(_ count: Int, _ index: Int, _ span: Int) -> Int { Int(clamping: Int128(count) - Int128(index) - Int128(span)) }
        return Self(columns: columns, rows: rows, column: reflected(columns, column, columnSpan), row: reflected(rows, row, rowSpan), columnSpan: columnSpan, rowSpan: rowSpan)
    }
}

@TaggedCodable public enum PlacementPreset: Hashable, Sendable {
    @MemberwiseInit(.public) public struct CatalogEntry: Hashable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let preset: PlacementPreset
    }

    case grid(cell: GridCell)
    case maximize
    case inset(margin: Double)
    case maximizeAxis(axis: LayoutAxis)
    case edgeBand(edge: Direction, fraction: Double)
    case anchor(anchor: CustomPlacement.Anchor)
    case reasonableSize
    case fill
    case scale(axis: LayoutAxis, factor: Double)

    public static let catalog: [CatalogEntry] = {
        struct Band {
            var name: String?
            var count = 1
            var start = 0
            var span = 1
        }
        func bands(_ names: [String], parts: Int? = nil, span: Int = 1) -> [Band] {
            let (count, intervals) = (parts ?? names.count, max(1, names.count - 1))
            return names.indexed().map { index, name in
                let travel = index * (count - span)
                let scale = travel.isMultiple(of: intervals) ? 1 : intervals
                return Band(name: name, count: count * scale, start: travel * scale / intervals, span: span * scale)
            }
        }
        func entry(_ id: String, _ preset: Self, title: String? = nil) -> CatalogEntry { CatalogEntry(id: id, title: title ?? id.replacingOccurrences(of: "-", with: " ").capitalized, preset: preset) }
        func grid(_ suffix: String?, rows: [Band] = [Band()], columns: [Band] = [Band()]) -> [CatalogEntry] {
            product(rows, columns).map { row, column in
                let cell = GridCell(columns: column.count, rows: row.count, column: column.start, row: row.start, columnSpan: column.span, rowSpan: row.span)
                let id = [row.name, column.name, suffix].compacted().joined(separator: "-")
                let title = [row.name, column.name, "quarter"].compacted().joined(separator: " ").capitalized
                return entry(id, .grid(cell: cell), title: suffix == nil ? title : nil)
            }
        }
        let (twoRows, threeRows, fourRows) = (["top", "bottom"], ["top", "middle", "bottom"], ["top", "upper-middle", "lower-middle", "bottom"])
        let (twoColumns, threeColumns, fourColumns) = (["left", "right"], ["left", "center", "right"], ["left", "center-left", "center-right", "right"])
        let halves =
            grid("half", columns: bands(twoColumns)) + grid("half", rows: bands(twoRows)) + grid("half", columns: [Band(name: "center", count: 4, start: 1, span: 2)])
            + grid("half", rows: [Band(name: "vertical-center", count: 4, start: 1, span: 2)])
        let thirds =
            grid("third", columns: bands(threeColumns)) + grid("two-thirds", columns: bands(threeColumns, span: 2)) + grid("third", rows: bands(threeRows))
            + grid("two-thirds", rows: bands(twoRows, parts: 3, span: 2))
        let fourths = grid("fourth", columns: bands(["first", "second", "third", "last"])) + grid("three-fourths", columns: bands(threeColumns, parts: 4, span: 3))
        let tiles =
            grid("third", rows: bands(twoRows), columns: bands(twoColumns, parts: 3, span: 2)) + grid("sixth", rows: bands(twoRows), columns: bands(threeColumns))
            + grid("eighth", rows: bands(twoRows), columns: bands(fourColumns)) + grid("ninth", rows: bands(threeRows), columns: bands(threeColumns))
            + grid("twelfth", rows: bands(threeRows), columns: bands(fourColumns)) + grid("sixteenth", rows: bands(fourRows), columns: bands(fourColumns))
        let strips = [("vertical-sixth", ["fifth"]), ("vertical-eighth", ["fifth", "sixth", "seventh"])].flatMap { suffix, later in
            grid(suffix, columns: bands(["first", "second", "third", "fourth"] + later + ["last"]))
        }
        let quarters = grid(nil, rows: bands(twoRows), columns: bands(twoColumns))
        let sizes: [CatalogEntry] = [
            entry("maximize", .maximize), entry("almost-maximize", .inset(margin: 0.05)), entry("maximize-width", .maximizeAxis(axis: .horizontal)),
            entry("maximize-height", .maximizeAxis(axis: .vertical)), entry("right-sidebar", .edgeBand(edge: .right, fraction: 0.22)), entry("center", .anchor(anchor: .center)),
            entry("macos-center", .anchor(anchor: .macOSCenter), title: "macOS Center"), entry("reasonable-size", .reasonableSize), entry("fill", .fill, title: "Fill Empty Space"),
            entry("double-width", .scale(axis: .horizontal, factor: 2)), entry("double-height", .scale(axis: .vertical, factor: 2)), entry("halve-width", .scale(axis: .horizontal, factor: 0.5)),
            entry("halve-height", .scale(axis: .vertical, factor: 0.5))
        ]
        return [halves, quarters, thirds, fourths, tiles, strips, sizes].flatMap(\.self)
    }()

    public var action: WindowAction {
        switch self {
        case .grid(let cell): return .region(rect: cell.region)
        case .maximize: return .region(rect: WindowPlacement.gridRegion())
        case .inset(let margin):
            let inset = min(max(margin, 0), 0.45)
            return .region(rect: WindowPlacement.gridRegion().insetBy(dx: inset, dy: inset))
        case .maximizeAxis(let axis): return .maximizeAxis(axis: axis)
        case .edgeBand(let edge, let fraction): return .region(rect: WindowPlacement.gridRegion().divided(atDistance: min(max(fraction, 0), 1), from: edge.rectEdge).slice)
        case .anchor(let anchor): return .custom(placement: CustomPlacement(position: .anchor(anchor: anchor)))
        case .reasonableSize: return .reasonableSize()
        case .fill: return .fill(avoiding: [])
        case .scale(let axis, let factor): return .scale(axes: [axis], factor: factor)
        }
    }
}
