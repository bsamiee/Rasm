package import Encoding
package import Foundation
internal import OrderedCollections
internal import ShadingLayout

// --- [NUMBERS] -------------------------------------------------------------------------

extension RecordLayout.Field {
    fileprivate var cases: [RecordParameter.Case] { parameter?.cases ?? [] }
    fileprivate var isFigure: Bool { isNumber && parameter?.kind != .picture }
    fileprivate var isNamed: Bool { isFigure && scalar == .integer && cases.isEmpty && parameter?.kind != .word }
    fileprivate var list: Substring { name.prefix { letter in letter != "[" } }

    fileprivate func stated(in bytes: Data) -> JSONValue {
        let value = unsafe bytes.withUnsafeBytes { record in unsafe shown(value(in: record)) }
        return cases.isEmpty ? JSONValue.stated(value) : cases.stated(Int64(value))
    }

    fileprivate func value(of stated: JSONValue) -> Double? {
        let number = cases.isEmpty ? stated.stated : cases.number(stated).map { number in Double(number) } ?? stated.double
        return number.flatMap { number in isNumber && holds(number) ? number : nil }
    }
}

// --- [PLACES] --------------------------------------------------------------------------

extension RecordLayout {
    package func name(at offset: Int) -> String? { lanes(in: offset..<(offset + 1)).first?.name }

    package func offset(of name: String) -> Int? { fields.first { field in field.name == name }?.offset }

    package func path(of member: AuthoredRecord.Member) -> String? {
        let list = member.row.flatMap { row in lanes(in: row.list..<(row.list + 1)).first.map { list in (layout: list.row.first ?? self, path: "\(list.name)[\(row.index)].") } }
        let layout = list?.layout ?? self
        return layout.name(at: member.offset).map { name in
            let lanes = layout.fields.filter { field in field.name == name }
            let lane = lanes.firstIndex { lane in lane.offset == member.offset } ?? 0
            return "\(list?.path ?? "")\(name)\((member.lanes ?? lanes.count) == lanes.count ? "" : "[\(lane)]")"
        }
    }

    package func member(at path: String, following: Following) -> AuthoredRecord.Member? {
        let start = path.lastIndex(of: "[") ?? path.endIndex
        let whole = fields.filter { field in field.isNumber && field.name == path }
        let lanes = fields.filter { field in field.isNumber && field.name == path[..<start] }
        let lane = Int(path[start...].dropFirst().dropLast()).flatMap { lane in lanes.indices.contains(lane) ? lanes[lane] : nil }
        let named = whole.isEmpty ? [lane].compactMap(\.self) : whole
        return named.first.map { first in member(over: first.offset..<named[named.count - 1].place.upperBound, following: following) }
    }

    package func numbers(in value: Data, at start: Int) -> [(place: String, value: JSONValue)] {
        let record = Data(count: start) + value
        return OrderedDictionary(grouping: fields.filter(\.isFigure), by: \.name).flatMap { name, lanes -> [(place: String, value: JSONValue)] in
            let own = lanes.enumerated().filter { _, lane in lane.offset >= start && lane.offset < record.count }
            return own.count == lanes.count
                ? [(place: name, value: .stated(own.map { _, lane in lane.stated(in: record) }))] : own.map { index, lane in (place: "\(name)[\(index)]", value: lane.stated(in: record)) }
        }
    }
}

extension AuthoredRecord.Member {
    package var lanes: Int? {
        switch content {
        case .following(_, let lanes, _): lanes
        case .field, .picture, .rows: nil
        }
    }

    package func stated(by parts: DesignParts, beside numbers: [JSONValue] = []) throws(RenderingError) -> JSONValue? {
        switch content {
        case .field(let field): return try parts.stated(field)
        case .picture(let picture): return try parts.stated(picture)
        case .following(let following, let lanes, _):
            let value: JSONValue? = numbers.isEmpty ? nil : JSONValue.stated(numbers)
            return JSONValue.object(try following.stated(by: parts, lanes: lanes)).stating(["value": value])
        case .rows: return nil
        }
    }
}

// --- [WRITING] -------------------------------------------------------------------------

extension RecordLayout {
    internal func stated(_ bytes: Data, _ members: [AuthoredRecord.Member] = [], of record: String, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        let own = members.filter { member in member.row == nil }
        try RenderingError.require(
            own.allSatisfy { member in name(at: member.offset) != nil }, .unfit, at: record, stating: "\(record) reads something behind its own numbers, which a design states apart from it")
        let starts = Set(own.map(\.offset))
        let stateable: [Field] = fields.filter { field -> Bool in field.isFigure || starts.contains(field.offset) }
        let shown: Set<Substring> = Set(stateable.filter { field -> Bool in starts.contains(field.offset) || bytes[field.place].contains { byte in byte != 0 } }.map(\.list))
        let named = OrderedDictionary(grouping: stateable.filter { field in shown.contains(field.list) }, by: \.name)
        let stated = try named.elements.map { name, lanes throws(RenderingError) -> (name: String, value: JSONValue) in
            (name: name, value: try value(of: lanes, in: bytes, own, rows: members, of: record, by: parts))
        }
        let blank: JSONValue = stated.first?.name.hasPrefix("[") == true ? .array([]) : .object([:])
        return stated.reduce(blank) { whole, part in (try? whole.setting(part.value, at: part.name)) ?? whole }
    }

    private func value(
        of lanes: [Field], in bytes: Data, _ own: [AuthoredRecord.Member], rows members: [AuthoredRecord.Member], of record: String, by parts: DesignParts
    ) throws(RenderingError) -> JSONValue {
        let answers = lanes.map { lane in own.last { member in member.offset == lane.offset } }
        let first = answers.first.flatMap(\.self)
        switch first?.content {
        case .rows(let rows, let count)?: return .array(try self.rows(rows, count: count, of: lanes[0], members, named: record, by: parts))
        case .some where (first?.lanes ?? lanes.count) == lanes.count:
            return try first?.stated(by: parts, beside: lanes.filter(\.isFigure).map { lane in lane.stated(in: bytes) }) ?? .null
        case .some, nil:
            let each = try zip(lanes, answers).map { lane, answer throws(RenderingError) -> JSONValue in
                let number = lane.stated(in: bytes)
                return try answer?.stated(by: parts, beside: [number]) ?? number
            }
            return .stated(each)
        }
    }

    private func rows(
        _ rows: RecordRows, count: Int, of list: Field, _ members: [AuthoredRecord.Member], named record: String, by parts: DesignParts
    ) throws(RenderingError) -> [JSONValue] {
        let (layout, stride) = (list.row.first ?? self, rows.bytes.count / max(count, 1))
        return try (0..<count).map { index throws(RenderingError) -> JSONValue in
            let own = members.filter { member in member.row == AuthoredRecord.Member.Row(list: list.offset, index: index) }.map { member in member.placed(in: nil) }
            return try layout.stated(Data(rows.bytes.dropFirst(index * stride).prefix(stride)), own, of: "\(record).\(list.name)[\(index)]", by: parts)
        }
    }
}

extension AuthoredRecord {
    package func stated(by parts: DesignParts) throws(RenderingError) -> [String: JSONValue] { try layout.stated(bytes, members, of: name, by: parts).entries ?? [:] }
}

// --- [READING] -------------------------------------------------------------------------

private struct RecordPart {
    var numbers: [(field: RecordLayout.Field, value: Double)] = []
    var members: [AuthoredRecord.Member] = []
    var refusals: [RenderingError.Refusal] = []
}

extension RecordLayout {
    internal func read(
        _ stated: JSONValue, as record: String, by parts: DesignParts
    ) throws(RenderingError) -> (bytes: Data, members: [AuthoredRecord.Member], refusals: [RenderingError.Refusal]) {
        let names = Set(fields.map(\.name))
        let leaves = stated.leaves { place, _ in names.contains(place) }.filter { place, value in names.contains(place) || value.entries == nil && value.list == nil }
        let read = try leaves.map { place, value throws(RenderingError) in try part(value, at: place, of: record, by: parts) }
        let numbers = read.flatMap(\.numbers)
        var bytes = Data(count: stride)
        unsafe bytes.withUnsafeMutableBytes { record in numbers.forEach { field, value in unsafe field.store(value, in: record) } }
        return (bytes, read.flatMap(\.members), read.flatMap(\.refusals))
    }

    private func part(_ value: JSONValue, at path: String, of record: String, by parts: DesignParts) throws(RenderingError) -> RecordPart {
        let lanes = fields.filter { field in field.name == path }
        let place = path.isEmpty ? record : "\(record).\(path)"
        let isNamed: Bool = lanes.count == 1 && lanes[0].isNamed
        switch (lanes.first, value) {
        case (_, .null): return RecordPart()
        case (nil, _): throw .refused(.init(.unknown, at: place, stating: "\(record) has nothing named \(path)"))
        case (let field?, .array(let list)) where !field.row.isEmpty: return try rows(list, of: field, at: place, by: parts)
        case (let field?, _) where field.parameter?.kind == .picture: return RecordPart(members: [.init(offset: field.offset, .picture(try parts.picture(value)))])
        case (_, .string("")) where isNamed: return RecordPart()
        case (let field?, .string) where isNamed, (let field?, .object) where isNamed && value["stage"] != nil:
            return RecordPart(members: [.init(offset: field.offset, .field(try parts.part(value)))])
        case (.some, .array(let list)) where list.count == lanes.count && list.contains { entry in entry.entries != nil }:
            let each = try zip(lanes, list).map { lane, entry throws(RenderingError) in try figure(entry, over: [lane], at: place, by: parts) }
            return RecordPart(numbers: each.flatMap(\.numbers), members: each.flatMap(\.members), refusals: each.flatMap(\.refusals))
        case (.some, _): return try figure(value, over: lanes, at: place, by: parts)
        }
    }

    private func rows(_ list: [JSONValue], of field: Field, at place: String, by parts: DesignParts) throws(RenderingError) -> RecordPart {
        let layout = field.row[0]
        let read = try list.enumerated().map { index, row throws(RenderingError) in try layout.read(row, as: "\(place)[\(index)]", by: parts) }
        let held = RecordRows(read.reduce(Data()) { rows, row in rows + row.bytes }, of: layout, named: place)
        let inner = read.enumerated().flatMap { index, row in row.members.map { member in member.placed(in: AuthoredRecord.Member.Row(list: field.offset, index: index)) } }
        return RecordPart(members: [.init(offset: field.offset, .rows(held, count: list.count))] + inner, refusals: read.flatMap(\.refusals))
    }

    private func figure(_ value: JSONValue, over lanes: [Field], at place: String, by parts: DesignParts) throws(RenderingError) -> RecordPart {
        let first = lanes[0]
        let isFollowing: Bool = value["field"] != nil
        let stated: JSONValue = isFollowing ? value["value"] ?? .integer(0) : value
        let isEach: Bool = first.cases.isEmpty && stated.list?.count == lanes.count
        let each: [JSONValue] = isEach ? stated.list ?? [] : lanes.map { _ in stated }
        let numbers = try zip(lanes, each).map { lane, stated throws(RenderingError) -> (field: Field, value: Double) in
            switch lane.value(of: stated) {
            case let value?: return (field: lane, value: value)
            case nil:
                let taken = first.cases.isEmpty ? lanes.count == 1 ? "a number" : "\(lanes.count) numbers" : "one of \(first.cases.map(\.name).joined(separator: ", "))"
                throw .refused(.init(.unfit, at: place, stating: "\(place) takes \(taken), and \(stated.text) is none"))
            }
        }
        let zeros = numbers.compactMap { lane, value in value == 0 ? lane.parameter?.refusal(of: 0, at: place) : nil }
        let members: [AuthoredRecord.Member] = try isFollowing ? [member(over: first.offset..<lanes[lanes.count - 1].place.upperBound, following: Following(value, by: parts))] : []
        return RecordPart(numbers: numbers, members: members, refusals: Array(zeros.prefix(1)))
    }
}

extension AuthoredRecord: Codable {
    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).record(JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        try JSONValue.object(stated(by: DesignParts.of(encoder.userInfo))).stating(["stage": .string(name)]).encode(to: encoder)
    }

    package init(_ stated: [String: JSONValue], as record: any ListedRecord.Type, by parts: DesignParts) throws(RenderingError) {
        let (name, layout) = (String(describing: record), record.layout)
        let read = try layout.read(.object(stated.filter { name, _ in name != "stage" }), as: name, by: parts)
        self.init(name: name, layout: layout, stating: read.bytes, read.members, refusals: read.refusals)
    }
}
