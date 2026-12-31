internal import Encoding
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering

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
            case (let ends?, let picks?): Cloth(ends: ends.count, picks: picks.count, isWarpUp: picks.flatMap { pick in ends.map { end in raised.contains(letter(column: end - 1, row: pick - 1)) } })
            case (nil, _), (_, nil): nil
            }
        }

        // --- [READING]

        public func holds(_ control: Control) -> Bool { ([parameter, across] + lines.map(\.parameter)).contains { held in "\(place).\(held.name)" == control.place } }
        public func letter(column: Int, row: Int) -> Int { (0..<columns).contains(column) && (0..<rows).contains(row) ? squares[row * columns + column] : 0 }

        // --- [EDITS]

        public var restored: Edit { .stated(place) { [names = [across.name, parameter.name]] _, place in names.map { name in .restore("\(place).\(name)") } } }

        public func painted(_ letter: Int, at places: [Int]) -> Edit {
            let selected = Set(places)
            return stated(squares.indices.map { square in selected.contains(square) ? letter : squares[square] }, across: columns)
        }

        public func sized(columns wide: Int, rows high: Int) -> Edit {
            stated((0..<max(1, high)).flatMap { row in (0..<max(1, wide)).map { column in letter(column: column, row: row) } }, across: max(1, wide))
        }

        public func numbered(_ line: Line, _ numbers: [Int]) -> Edit {
            .write("\(place).\(line.parameter.name)", JSONValue.array(numbers.map { number in .object([line.member: .integer(Int128(number))]) }))
        }

        public func counted(_ line: Line, _ count: Int) -> Edit {
            let straight = line.numbers.isEmpty && count > 0 ? max(count, line.limit) : count
            return numbered(line, (0..<max(0, straight)).map { index in index < line.numbers.count ? line.numbers[index] : index % max(line.limit, 1) + 1 })
        }

        public func restored(_ line: Line) -> Edit { .restore("\(place).\(line.parameter.name)") }

        private func stated(_ squares: [Int], across columns: Int) -> Edit {
            let entries = squares.map { square -> JSONValue in
                let name = square > 0 && square <= letters.count ? letters[square - 1] : nil
                return .object([member: name.map(JSONValue.string) ?? .integer(Int128(square))])
            }
            return .write(place, JSONValue.object([across.name: .integer(Int128(columns)), parameter.name: .array(entries)]))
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
            func member(_ control: MaterialDesign.Control) -> String { control.parameter.part.flatMap { part in graph.storage.declarations[part]?.parameters.keys.first } ?? "" }
            func line(_ limit: Int, _ isWarp: Bool) -> MaterialDesign.Drawing.Line? {
                control(isWarp ? members.threading : members.treadling).map { control in
                    .init(
                        parameter: control.parameter, numbers: control.value.rows.map { row in row.first?.value.whole ?? 0 }, limit: limit, isWarp: isWarp, isStated: control.isStated,
                        member: member(control))
                }
            }
            return switch (control(members.letters), control(members.squares), control(members.columns)) {
            case (let letters?, let squares?, let columns?): drawing(squares, letters, columns, member(squares), at: place, line)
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
        let list = letters.place.dropFirst(self.place.count + 1)
        let names = letters.value.rows.indices.map { index in entries.first { entry in entry.place == "\(list)[\(index)]" }?.name }
        let (threading, treadling) = (line(wide, true), line(high, false))
        let raised = letters.value.rows.enumerated().filter { _, row in threading != nil && (row.first?.value.whole ?? 0) > 0 }.map { index, _ in index + 1 }
        return MaterialDesign.Drawing(
            place: place, parameter: squares.parameter, across: columns.parameter, letters: names, columns: wide, squares: marks + repeatElement(0, count: high * wide - marks.count),
            threading: threading, treadling: treadling, raised: Set(raised), isStated: squares.isStated || columns.isStated, member: member)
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
        case .numbers(let numbers): Int(numbers.first ?? 0)
        case .reference(let number): number
        case .choice, .picture, .word, .part, .rows, .response, .guide: 0
        }
    }
}
