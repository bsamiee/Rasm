internal import Algorithms
internal import Encoding
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

extension MaterialDesign {
    public struct Drawing: Sendable {
        public struct Line: Identifiable, Sendable {
            public let parameter: MaterialLibrary.Parameter
            public let numbers: [Int]
            public let limit: Int
            public let isWarp: Bool
            public let isStated: Bool
            fileprivate let member: String

            public var id: String { parameter.name }

            fileprivate var stated: [Int] { numbers.isEmpty ? Array(1...max(limit, 1)) : numbers }
        }

        public struct Cloth: Equatable, Sendable {
            public let ends: Int
            public let picks: Int
            public let isWarpUp: [Bool]
        }

        public let place: String
        public let parameter: MaterialLibrary.Parameter
        public let across: MaterialLibrary.Parameter
        public let letters: [String?]
        public let columns: Int
        public let squares: [Int]
        public let threading: Line?
        public let treadling: Line?
        public let raised: Set<Int>
        public let isStated: Bool
        fileprivate let member: String

        public var rows: Int { squares.count / columns }
        public var lines: [Line] { [threading, treadling].compactMap(\.self) }

        public var cloth: Cloth? {
            switch (threading?.stated, treadling?.stated) {
            case (let ends?, let picks?) where !ends.count.multipliedReportingOverflow(by: picks.count).overflow:
                Cloth(ends: ends.count, picks: picks.count, isWarpUp: product(picks, ends).map { pick, end in raised.contains(letter(column: end - 1, row: pick - 1)) })
            default: nil
            }
        }

        // --- [READING]

        public func holds(_ control: Control) -> Bool {
            let name = control.parameter.name
            return (name == parameter.name || name == across.name || name == threading?.id || name == treadling?.id) && control.place == "\(place).\(name)"
        }
        public func letter(column: Int, row: Int) -> Int { (0..<columns).contains(column) && (0..<rows).contains(row) ? squares[row * columns + column] : 0 }

        // --- [EDITS]

        public var restored: Edit { restoring([across.name, parameter.name]) }

        public func painted(_ letter: Int, at places: [Int]) -> Edit {
            let selected = Set(places)
            return stated(columns: columns, rows: rows) { [squares] index in selected.contains(index) ? letter : squares[index] }
        }

        public func sized(columns wide: Int, rows high: Int) -> Edit {
            let width = max(1, wide)
            return stated(columns: width, rows: max(1, high)) { [self] index in letter(column: index % width, row: index / width) }
        }

        public func numbered(_ line: Line, _ numbers: [Int]) -> Edit { stated(line, count: numbers.count) { index in numbers[index] } }

        public func counted(_ line: Line, _ count: Int) -> Edit {
            let straight = line.numbers.isEmpty && count > 0 ? max(count, line.limit) : count
            return stated(line, count: max(0, straight)) { index in index < line.numbers.count ? line.numbers[index] : index % max(line.limit, 1) + 1 }
        }

        public func restored(_ line: Line) -> Edit { restoring([line.parameter.name]) }

        private func restoring(_ members: [String]) -> Edit { .stated(place) { statement, place throws(RenderingError) in try statement.restoring(members, at: place) } }

        private func stated(_ line: Line, count: Int, reading number: @escaping @Sendable (Int) -> Int) -> Edit {
            .stated("\(place).\(line.parameter.name)") { _, place throws(RenderingError) in
                let entries = try Self.indices(Int128(count), at: place).map { index in JSONValue.object([line.member: .integer(Int128(number(index)))]) }
                return [.write(place, entries)]
            }
        }

        private func stated(columns: Int, rows: Int, reading letter: @escaping @Sendable (Int) -> Int) -> Edit {
            .stated(place) { [self] _, place throws(RenderingError) in
                let list = "\(place).\(parameter.name)"
                let entries = try Self.indices(Int128(columns) * Int128(rows), at: list).map { index -> JSONValue in
                    let square = letter(index)
                    let name = square > 0 && square <= letters.count ? letters[square - 1] : nil
                    return .object([member: name.map(JSONValue.string) ?? .integer(Int128(square))])
                }
                let width: [Edit] = self.columns == columns ? [] : [.write("\(place).\(across.name)", columns)]
                return width + [.write(list, entries)]
            }
        }

        private static func indices(_ count: Int128, at place: String) throws(RenderingError) -> Range<Int> {
            let most = Int128(field_rows_limit)
            try RenderingError.require(count <= most, .refused(.init(.outside(0...Double(most)), at: place, value: Double(count), stating: "\(place) has \(count) entries and \(most) fit")))
            return 0..<Int(count)
        }
    }
}

private struct DrawingMembers: Sendable {
    static let known: [String: Self] = unsafe [
        String(describing: material_draft.self): Self(
            letters: place(\material_draft.letters), squares: place(\material_draft.squares), columns: place(\material_draft.columns), threading: place(\material_draft.threading),
            treadling: place(\material_draft.treadling)),
        String(describing: material_bond_drawing.self): Self(
            letters: place(\material_bond_drawing.letters), squares: place(\material_bond_drawing.marks), columns: place(\material_bond_drawing.columns)),
        String(describing: material_chart.self): Self(letters: place(\material_chart.stitches), squares: place(\material_chart.squares), columns: place(\material_chart.wales))
    ]

    let letters: Int?
    let squares: Int?
    let columns: Int?
    var threading: Int?
    var treadling: Int?

    private static func place<Record>(_ member: PartialKeyPath<Record>) -> Int? { MemoryLayout<Record>.offset(of: member) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialDesign.Step {
    public func drawing(of controls: [MaterialDesign.Control], in part: MaterialLibrary.Stage, at place: String) -> MaterialDesign.Drawing? {
        DrawingMembers.known[part.name].flatMap { members -> MaterialDesign.Drawing? in
            func control(_ offset: Int?) -> MaterialDesign.Control? { offset.flatMap { offset in controls.first { control in control.parameter.offset == offset } } }
            func member(_ control: MaterialDesign.Control) -> String? { control.parameter.part.flatMap { part in graph.storage.declarations[part]?.parameters.keys.first } }
            func line(_ limit: Int, _ isWarp: Bool) -> MaterialDesign.Drawing.Line? {
                control(isWarp ? members.threading : members.treadling).flatMap { control in
                    member(control).map { name in
                        .init(
                            parameter: control.parameter, numbers: control.value.rows.map { row in row.first?.value.whole ?? 0 }, limit: limit, isWarp: isWarp, isStated: control.isStated, member: name
                        )
                    }
                }
            }
            return switch (control(members.letters), control(members.squares), control(members.columns)) {
            case (let letters?, let squares?, let columns?): member(squares).map { name in drawing(squares, letters, columns, name, at: place, line) }
            case (nil, _, _), (_, nil, _), (_, _, nil): nil
            }
        }
    }

    private func drawing(
        _ squares: MaterialDesign.Control, _ letters: MaterialDesign.Control, _ columns: MaterialDesign.Control, _ member: String, at place: String,
        _ line: (_ limit: Int, _ isWarp: Bool) -> MaterialDesign.Drawing.Line?
    ) -> MaterialDesign.Drawing {
        let (wide, marks) = (max(1, columns.value.whole), squares.value.rows.map { row in row.first?.value.whole ?? 0 })
        let high = max(1, (marks.count + wide - 1) / wide)
        let named = self.names(in: String(letters.place.dropFirst(self.place.count + 1)))
        let names = letters.value.rows.indices.map { index in named[index, default: nil] }
        let (threading, treadling) = (line(wide, true), line(high, false))
        let raised: Set<Int> = threading == nil ? [] : Set(letters.value.rows.enumerated().lazy.compactMap { index, row in (row.first?.value.whole ?? 0) > 0 ? index + 1 : nil })
        return MaterialDesign.Drawing(
            place: place, parameter: squares.parameter, across: columns.parameter, letters: names, columns: wide, squares: marks + repeatElement(0, count: high * wide - marks.count),
            threading: threading, treadling: treadling, raised: raised, isStated: squares.isStated || columns.isStated, member: member)
    }
}

extension MaterialDesign.Value {
    fileprivate var rows: [[MaterialDesign.Control]] {
        switch self {
        case .rows(let rows): rows
        case .numbers, .choice, .reference, .picture, .word, .part, .response, .guide: []
        }
    }

    fileprivate var whole: Int {
        switch self {
        case .numbers(let numbers): numbers.first.flatMap(Int.init(exactly:)) ?? 0
        case .reference(let number): number
        case .choice, .picture, .word, .part, .rows, .response, .guide: 0
        }
    }
}
