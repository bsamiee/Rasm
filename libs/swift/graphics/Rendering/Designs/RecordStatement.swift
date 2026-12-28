package import Encoding
package import Foundation
internal import OrderedCollections
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

internal struct RecordStatement {
    struct Answer {
        let name: String
        let lanes: Range<Int>
        let statement: [String: JSONValue]
    }

    struct Part {
        var numbers: [(number: RecordLayout.Number, value: Double)] = []
        var members: [AuthoredRecord.Member] = []
        var controls: [FieldControl] = []
        var refusals: [RenderingError.Refusal] = []
    }

    let bytes: Data
    let members: [AuthoredRecord.Member]
    let controls: [FieldControl]
    let refusals: [RenderingError.Refusal]

    init(_ parts: [Part], over plain: Data) {
        var bytes = plain
        let numbers = parts.flatMap(\.numbers)
        unsafe bytes.withUnsafeMutableBytes { record in numbers.forEach { number, value in unsafe number.store(value, in: record) } }
        (self.bytes, members, controls, refusals) = (bytes, parts.flatMap(\.members), parts.flatMap(\.controls), parts.flatMap(\.refusals))
    }

    func alone(as record: String) throws(RenderingError) -> Data {
        switch members.isEmpty && controls.isEmpty {
        case true: bytes
        case false: throw .refused(.init(.unfit, at: record, stating: "\(record) stands alone here, so none of its numbers can follow a field"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

extension JSONValue {
    package static func stated(_ number: Double) -> Self {
        switch (number.isFinite, Int64(exactly: number)) {
        case (false, _): .string(number.description)
        case (true, let whole?): .integer(Int128(whole))
        case (true, nil): .number(number)
        }
    }

    package static func stated(_ number: Float) -> Self { stated(Double(number.description) ?? Double(number)) }

    internal static func stated(_ lanes: [Self]) -> Self { lanes.count == 1 ? lanes[0] : .array(lanes) }

    package var stated: Double? {
        switch self {
        case .string(let text): Double(text)
        case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: double
        }
    }

    package var entries: [String: Self]? {
        switch self {
        case .object(let entries): entries
        case .null, .bool, .integer, .unsignedInteger, .number, .string, .array: nil
        }
    }

    package var list: [Self]? {
        switch self {
        case .array(let list): list
        case .null, .bool, .integer, .unsignedInteger, .number, .string, .object: nil
        }
    }

    package var text: String {
        switch self {
        case .string(let text): text
        case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: (try? JSONEncoder().encode(self)).map { data in String(decoding: data, as: UTF8.self) } ?? "null"
        }
    }
}

extension RecordLayout.Field {
    fileprivate var isFigure: Bool { number != nil && parameter?.kind != .picture }
    fileprivate var isNamed: Bool { number?.isReal == false && (parameter?.cases ?? []).isEmpty && parameter?.kind != .word }

    fileprivate func stated(in bytes: Data) -> JSONValue {
        let held: Double? = number.map { number in unsafe bytes.withUnsafeBytes { record in unsafe number.shown(number.value(in: record)) } }
        let (value, cases) = (held ?? 0, parameter?.cases ?? [])
        return cases.isEmpty ? JSONValue.stated(value) : cases.stated(Int64(value))
    }

    fileprivate func value(of stated: JSONValue) -> Double? {
        let cases = parameter?.cases ?? []
        let value = cases.isEmpty ? stated.stated : cases.number(stated).map { number in Double(number) } ?? stated.double
        return value.flatMap { value in number?.holds(value) == true ? value : nil }
    }
}

// --- [WRITING]

extension RecordLayout {
    private var figures: OrderedDictionary<String, [Field]> { OrderedDictionary(grouping: fields.filter(\.isFigure), by: \.name) }

    package func name(at offset: Int) -> String? { control(at: offset)?.name }

    package func offset(of name: String) -> Int? { fields.first { field in field.name == name }?.offset }

    package func place(of control: FieldControl) -> String? {
        let list = control.row.flatMap { row in fields.first { field in field.offset == row.list }.map { field in (layout: field.row.first, place: "\(field.name)[\(row.index)].") } }
        let layout = list?.layout ?? self
        return layout.control(at: control.offset).map { place in
            let count = layout.fields.count { field in field.name == place.name }
            return "\(list?.place ?? "")\(place.name)\(count == control.lanes ? "" : "[\(place.lane)]")"
        }
    }

    package func numbers(in value: Data, at start: Int) -> [(place: String, value: JSONValue)] {
        let record = Data(count: start) + value
        return figures.flatMap { name, lanes -> [(place: String, value: JSONValue)] in
            let own = lanes.enumerated().filter { _, lane in lane.offset >= start && lane.offset < record.count }
            return own.count == lanes.count
                ? [(place: name, value: .stated(own.map { _, lane in lane.stated(in: record) }))] : own.map { index, lane in (place: "\(name)[\(index)]", value: lane.stated(in: record)) }
        }
    }

    package func control(at place: String, following: Following) -> FieldControl? {
        let steps = place.split(separator: "[")
        let named = fields.filter { field in field.name == place && field.number != nil }
        let lane = named.isEmpty && steps.count > 1 ? steps.last.flatMap { step in Int(step.dropLast()) } : nil
        let whole = place.dropLast(steps.last.map { step in step.count + 1 } ?? 0)
        let lanes = lane.map { lane in Array(fields.filter { field in field.name == whole && field.number != nil }.dropFirst(lane).prefix(1)) } ?? named
        return lanes.first.map { first in FieldControl(lanes, following: following, limits: limits(at: first.offset)) }
    }

    internal func control(at offset: Int) -> (name: String, lane: Int)? {
        fields.first { field in field.offset == offset }.map { field in (field.name, fields.count(where: { other in other.name == field.name && other.offset < offset })) }
    }

    internal func stated(in bytes: Data, beside plain: Data? = nil, following answers: [RecordStatement.Answer] = [], with parts: [(name: String, value: JSONValue)] = []) -> JSONValue {
        let answers: [String: [RecordStatement.Answer]] = Dictionary(grouping: answers, by: \.name)
        let groups: [(name: String, lanes: [Field])] = figures.map { name, lanes in (name: name, lanes: lanes) }
        let changed: [String] = groups.filter { group in answers[group.name] != nil || group.lanes.contains { lane in Self.differs(bytes, plain, at: lane.place) } }.map(\.name)
        let (names, lists) = (Set(changed), Set(changed.compactMap { name in Self.list(of: name) }))
        let shown: [(name: String, lanes: [Field])] = groups.filter { group in names.contains(group.name) || Self.list(of: group.name).map { list in lists.contains(list) } == true }
        let numbers: [(name: String, value: JSONValue)] = shown.map { group in
            let lanes: [JSONValue] = group.lanes.map { lane in lane.stated(in: bytes) }
            return (name: group.name, value: Self.stated(lanes, following: answers[group.name] ?? []))
        }
        let all: [(name: String, value: JSONValue)] = numbers + parts
        return JSONValue(all.map { part in (steps: DesignPlace(part.name).steps[...], value: part.value) })
    }

    private static func list(of name: String) -> Substring? { name.firstIndex(of: "[").map { end in name[..<end] } }

    private static func differs(_ bytes: Data, _ plain: Data?, at place: Range<Int>) -> Bool { plain.map { plain in bytes[place] != plain[place] } ?? bytes[place].contains { byte in byte != 0 } }

    private static func stated(_ numbers: [JSONValue], following answers: [RecordStatement.Answer]) -> JSONValue {
        func answered(_ answer: RecordStatement.Answer) -> JSONValue { .object(answer.statement.merging(["value": .stated(Array(numbers[answer.lanes]))]) { stated, _ in stated }) }
        return switch answers.first {
        case nil: .stated(numbers)
        case let whole? where whole.lanes == numbers.indices: answered(whole)
        case .some:
            .array(
                numbers.indices.map { lane -> JSONValue in
                    let answer: RecordStatement.Answer? = answers.first { answer in answer.lanes.contains(lane) }
                    return answer.map { answer in answered(answer) } ?? numbers[lane]
                })
        }
    }
}

extension AuthoredRecord {
    package func stated(by parts: DesignParts) throws(RenderingError) -> [String: JSONValue] {
        let shown = try members.map { member throws(RenderingError) in (name: try name(at: member.offset), value: try stated(member, by: parts)) }
        let own = try controls.filter { control in control.row == nil }.map { control throws(RenderingError) in try Self.answer(control, in: layout, of: name, by: parts) }
        return layout.stated(in: bytes, following: own, with: shown).entries ?? [:]
    }

    private func name(at offset: Int) throws(RenderingError) -> String {
        switch layout.control(at: offset) {
        case let control?: return control.name
        case nil: throw .refused(.init(.unfit, at: name, stating: "\(name) reads something behind its own numbers, which a design states apart from it"))
        }
    }

    private func stated(_ member: Member, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        switch member.content {
        case .field(let field): return try parts.stated(field)
        case .picture(let picture): return try parts.stated(picture)
        case .rows(let rows, let count):
            let layout = layout.fields.first { field in field.offset == member.offset }?.row.first
            return .array(
                try (0..<count).map { index throws(RenderingError) in
                    let stride = rows.count / count
                    let answers = try controls.filter { control in control.row == FieldControl.Row(list: member.offset, index: index) }.map { control throws(RenderingError) in
                        try Self.answer(control, in: layout ?? self.layout, of: name, by: parts)
                    }
                    return layout?.stated(in: Data(rows.dropFirst(index * stride).prefix(stride)), following: answers) ?? .null
                })
        }
    }

    private static func answer(_ control: FieldControl, in layout: RecordLayout, of record: String, by parts: DesignParts) throws(RenderingError) -> RecordStatement.Answer {
        switch layout.control(at: control.offset) {
        case let place?: return .init(name: place.name, lanes: place.lane..<(place.lane + control.lanes), statement: try control.following.stated(by: parts, lanes: control.lanes))
        case nil: throw .refused(.init(.unknown, at: record, stating: "\(record) has no number at the place that follows a field"))
        }
    }
}

// --- [READING]

extension RecordLayout {
    internal func read(_ stated: JSONValue, over plain: Data? = nil, as record: String, by parts: DesignParts) throws(RenderingError) -> RecordStatement {
        let known = Set(fields.map(\.name))
        let leaves = Self.leaves(of: stated, at: "", among: known)
        return RecordStatement(try leaves.map { leaf throws(RenderingError) in try part(leaf.value, at: leaf.path, of: record, by: parts) }, over: plain ?? Data(count: stride))
    }

    private static func leaves(of value: JSONValue, at path: String, among known: Set<String>) -> [(path: String, value: JSONValue)] {
        switch value {
        case _ where known.contains(path): [(path, value)]
        case .object(let entries): entries.sorted { one, other in one.key < other.key }.flatMap { name, value in leaves(of: value, at: path.isEmpty ? name : "\(path).\(name)", among: known) }
        case .array(let list): list.enumerated().flatMap { index, value in leaves(of: value, at: "\(path)[\(index)]", among: known) }
        case .null, .bool, .integer, .unsignedInteger, .number, .string: [(path, value)]
        }
    }

    private func part(_ value: JSONValue, at path: String, of record: String, by parts: DesignParts) throws(RenderingError) -> RecordStatement.Part {
        let lanes = fields.filter { field in field.name == path }
        let place = path.isEmpty ? record : "\(record).\(path)"
        let isNumbered: Bool = lanes.count == 1 && lanes[0].isNamed
        switch (lanes.first, value) {
        case (_, .null): return .init()
        case (nil, _): throw .refused(.init(.unknown, at: place, stating: "\(record) has nothing named \(path)"))
        case (let field?, .array(let list)) where !field.row.isEmpty: return try rows(list, of: field, at: place, by: parts)
        case (let field?, _) where field.parameter?.kind == .picture: return .init(members: [.init(offset: field.offset, content: .picture(try parts.picture(value)))])
        case (_, .string("")) where isNumbered: return .init()
        case (let field?, .string) where isNumbered, (let field?, .object) where isNumbered && value["stage"] != nil: return .init(members: [.init(offset: field.offset, content: .field(try parts.field(value)))])
        case (.some, .array(let list)) where list.count == lanes.count && list.contains { entry in entry.entries != nil }:
            let each = try zip(lanes, list).map { lane, entry throws(RenderingError) in try figure(entry, over: [lane], at: place, by: parts) }
            return .init(numbers: each.flatMap(\.numbers), controls: each.flatMap(\.controls), refusals: each.flatMap(\.refusals))
        case (.some, _): return try figure(value, over: lanes, at: place, by: parts)
        }
    }

    private func rows(_ list: [JSONValue], of field: Field, at place: String, by parts: DesignParts) throws(RenderingError) -> RecordStatement.Part {
        let layout = field.row[0]
        let read = try list.enumerated().map { index, row throws(RenderingError) in try layout.read(row, as: "\(place)[\(index)]", by: parts) }
        let held = read.enumerated().map { index, row in
            var bytes = row.bytes
            let refusals = unsafe bytes.withUnsafeMutableBytes { row in unsafe layout.hold(in: row, at: "\(place)[\(index)]") }
            return (bytes: bytes, refusals: refusals)
        }
        let controls = read.enumerated().flatMap { index, row in row.controls.map { control in control.placed(in: FieldControl.Row(list: field.offset, index: index)) } }
        return .init(
            members: [.init(offset: field.offset, content: .rows(held.reduce(Data()) { rows, row in rows + row.bytes }, count: list.count))], controls: controls, refusals: held.flatMap(\.refusals))
    }

    private func figure(_ value: JSONValue, over lanes: [Field], at place: String, by parts: DesignParts) throws(RenderingError) -> RecordStatement.Part {
        let answer = value.entries.flatMap { entries in entries["field"] == nil ? nil : entries }
        let stated = answer == nil ? value : answer?["value"] ?? .integer(0)
        let isEach = lanes.first?.parameter?.cases.isEmpty != false && stated.list?.count == lanes.count
        let each: [JSONValue] = isEach ? stated.list ?? [] : lanes.map { _ in stated }
        let numbers: [(number: Number, value: Double)] = try zip(lanes, each).map { lane, stated throws(RenderingError) in
            switch (lane.number, lane.value(of: stated)) {
            case (let number?, let value?): return (number: number, value: value)
            case (_, _): throw .refused(.init(.unfit, at: place, stating: "\(place) takes \(Self.taken(by: lanes)), and \(stated.text) is none"))
            }
        }
        let following = try answer.map { answer throws(RenderingError) in try Following(answer, by: parts) }
        let zeros = zip(lanes, numbers).compactMap { lane, stated in stated.value == 0 ? lane.parameter?.refusal(of: 0, at: place) : nil }
        return .init(
            numbers: numbers, controls: following.map { following in [FieldControl(lanes, following: following, limits: limits(at: lanes[0].offset))] } ?? [], refusals: Array(zeros.prefix(1)))
    }

    private static func taken(by lanes: [Field]) -> String {
        let cases = lanes.first?.parameter?.cases ?? []
        return switch (cases.isEmpty, lanes.count) {
        case (false, _): "one of \(cases.map(\.name).joined(separator: ", "))"
        case (true, 1): "a number"
        case (true, let count): "\(count) numbers"
        }
    }
}

extension AuthoredRecord: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).record(JSONValue(from: decoder).entries ?? [:]) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try JSONValue.object(stated(by: DesignParts.of(encoder.userInfo)).merging(["stage": .string(name)]) { _, stage in stage }).encode(to: encoder)
    }

    package init(_ stated: [String: JSONValue], as record: any ListedRecord.Type, by parts: DesignParts) throws(RenderingError) {
        let (name, layout) = (String(describing: record), record.layout)
        let read = try layout.read(.object(stated), as: name, by: parts)
        var bytes = read.bytes
        let refusals = unsafe bytes.withUnsafeMutableBytes { record in unsafe layout.hold(in: record, at: name) }
        self.init(name: name, layout: layout, bytes: bytes, members: read.members, controls: read.controls, refusals: refusals + read.refusals + read.members.flatMap(\.content.refusals) + read.controls.flatMap(\.following.field.refusals))
    }
}
