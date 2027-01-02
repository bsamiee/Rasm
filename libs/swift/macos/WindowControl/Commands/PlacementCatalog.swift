internal import Algorithms
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections

// --- [TYPES] ---------------------------------------------------------------------------

struct PlacementCatalogEntry: Identifiable, Sendable {
    let id: String
    let title: LocalizedStringResource
    let action: WindowAction

    init(_ id: String, _ action: WindowAction, title: String? = nil) {
        (self.id, self.action) = (id, action)
        self.title = LocalizedStringResource(String.LocalizationValue(title ?? id.replacing("-", with: " ").capitalized), bundle: .module)
    }

    fileprivate static func grid(_ suffix: String?, rows: [String] = [], columns: [String] = [], dimensions: SIMD2<Int>, span: SIMD2<Int> = .init(repeating: 1)) -> [Self] {
        let names = product(rows.isEmpty ? [nil] : rows.map(Optional.some), columns.isEmpty ? [nil] : columns.map(Optional.some))
        return zip(names, GridCell.cells(dimensions: dimensions, span: span)).map { name, cell in
            let position = [name.0, name.1].compacted()
            let title = suffix == nil ? chain(position, ["quarter"]).joined(separator: " ").capitalized : nil
            return Self(chain(position, [suffix].compacted()).joined(separator: "-"), .grid(cell: cell), title: title)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowAction {
    static let presets = catalog()

    static func catalog(inset: PaddingInsets = .uniform(0.05), sidebar: Double = 0.22) -> IdentifiedArray<Self, PlacementCatalogEntry> {
        let (ends, thirds) = (["top", "bottom"], ["top", "middle", "bottom"])
        let (sides, columns) = (["left", "right"], ["left", "center", "right"])
        let fourths = ["left", "center-left", "center-right", "right"]
        let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh"]
        let grids = [
            PlacementCatalogEntry.grid("half", columns: sides, dimensions: SIMD2(2, 1)), PlacementCatalogEntry.grid("half", rows: ends, dimensions: SIMD2(1, 2)),
            [PlacementCatalogEntry("center-half", .grid(cell: GridCell(columns: 4, column: 1, columnSpan: 2)))],
            [PlacementCatalogEntry("vertical-center-half", .grid(cell: GridCell(rows: 4, row: 1, rowSpan: 2)))], PlacementCatalogEntry.grid(nil, rows: ends, columns: sides, dimensions: SIMD2(2, 2)),
            PlacementCatalogEntry.grid("third", columns: columns, dimensions: SIMD2(3, 1)), PlacementCatalogEntry.grid("two-thirds", columns: columns, dimensions: SIMD2(6, 1), span: SIMD2(4, 1)),
            PlacementCatalogEntry.grid("third", rows: thirds, dimensions: SIMD2(1, 3)), PlacementCatalogEntry.grid("two-thirds", rows: ends, dimensions: SIMD2(1, 3), span: SIMD2(1, 2)),
            PlacementCatalogEntry.grid("fourth", columns: ordinals.prefix(3) + ["last"], dimensions: SIMD2(4, 1)),
            PlacementCatalogEntry.grid("three-fourths", columns: columns, dimensions: SIMD2(8, 1), span: SIMD2(6, 1)),
            PlacementCatalogEntry.grid("third", rows: ends, columns: sides, dimensions: SIMD2(3, 2), span: SIMD2(2, 1)),
            PlacementCatalogEntry.grid("sixth", rows: ends, columns: columns, dimensions: SIMD2(3, 2)), PlacementCatalogEntry.grid("eighth", rows: ends, columns: fourths, dimensions: SIMD2(4, 2)),
            PlacementCatalogEntry.grid("ninth", rows: thirds, columns: columns, dimensions: SIMD2(3, 3)),
            PlacementCatalogEntry.grid("twelfth", rows: thirds, columns: fourths, dimensions: SIMD2(4, 3)),
            PlacementCatalogEntry.grid("sixteenth", rows: ["top", "upper-middle", "lower-middle", "bottom"], columns: fourths, dimensions: SIMD2(4, 4)),
            PlacementCatalogEntry.grid("vertical-sixth", columns: ordinals.prefix(5) + ["last"], dimensions: SIMD2(6, 1)),
            PlacementCatalogEntry.grid("vertical-eighth", columns: ordinals + ["last"], dimensions: SIMD2(8, 1))
        ].flatMap(\.self)
        let opticalCenter = CustomPlacement(position: .coordinates(point: CGPoint(x: 50, y: 25), alignment: CGPoint(x: 0.5, y: 0.25)), unit: .percentage)
        let sizes: [PlacementCatalogEntry] = [
            .init("maximize", .grid(cell: GridCell())), .init("almost-maximize", .inset(margins: inset)), .init("maximize-width", .maximize(axes: [.horizontal])),
            .init("maximize-height", .maximize(axes: [.vertical])), .init("right-sidebar", .edgeStrip(edge: .right, fraction: sidebar)), .init("center", .anchor(anchor: .center)),
            .init("macos-center", .custom(placement: opticalCenter), title: "macOS Center"),
            .init("default-size", .defaultSize(ratio: CGSize(width: 0.6, height: 0.6), maximum: CGSize(width: 1025, height: 900))), .init("fill", .fill(avoiding: []), title: "Fill Empty Space"),
            .init("double-width", .scale(factors: CGSize(width: 2, height: 1))), .init("double-height", .scale(factors: CGSize(width: 1, height: 2))),
            .init("halve-width", .scale(factors: CGSize(width: 0.5, height: 1))), .init("halve-height", .scale(factors: CGSize(width: 1, height: 0.5)))
        ]
        return IdentifiedArray(grids + sizes, id: \.action) { first, _ in first }
    }

    var catalogEntry: PlacementCatalogEntry? { Self.presets[id: self] }

    var half: Direction? { Direction.allCases.first { edge in self == .grid(cell: .half(edge)) } }
}
