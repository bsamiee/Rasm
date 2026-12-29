internal import Algorithms
package import Encoding
package import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

private struct RecordPart {
    var numbers: [(field: RecordLayout.Field, value: Double)] = []
    var members: [AuthoredRecord.Member] = []
    var refusals: [RenderingError.Refusal] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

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

// --- [PLACES]

extension RecordLayout {
    package func name(at offset: Int) -> String? { lanes(in: offset..<(offset + 1)).first?.name }

    package func offset(of name: String) -> Int? { fields.first { field in field.name == name }?.offset }

    package func path(of member: AuthoredRecord.Member) -> String? {
        let list = member.row.flatMap { row in lanes(in: row.list..<(row.list + 1)).first.map { list in (layout: list.row, path: "\(list.name)[\(row.index)].") } }
        let layout = list?.layout ?? self
        return layout.name(at: member.offset).map { name in
            let lanes = layout.fields.filter { field in field.name == name }
            let lane = lanes.firstIndex { lane in lane.offset == member.offset } ?? 0
            return "\(list?.path ?? "")\(name)\((member.lanes ?? lanes.count) == lanes.count ? "" : "[\(lane)]")"
        }
    }

    package func member(at path: String, following: Following) -> AuthoredRecord.Member? {
        let named = fields.filter { field in field.isNumber && field.name == path }
        switch (named.first, named.last) {
        case (let first?, let last?): return member(over: first.offset..<last.place.upperBound, following: following)
        default:
            return path.last == "]"
                ? path.lastIndex(of: "[").flatMap { start in
                    let lanes = fields.filter { field in field.isNumber && field.name == path[..<start] }
                    return Int(path[start...].dropFirst().dropLast()).flatMap { lane in lanes.indices.contains(lane) ? member(over: lanes[lane].place, following: following) : nil }
                } : nil
        }
    }

    package func numbers(in value: Data, at start: Int) -> [(place: String, value: JSONValue)] {
        let record = Data(count: start) + value
        return OrderedDictionary(grouping: fields.filter(\.isFigure), by: \.name).flatMap { name, lanes -> [(place: String, value: JSONValue)] in
            let own = lanes.enumerated().filter { _, lane in lane.offset >= start && lane.place.upperBound <= record.count }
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

// --- [WRITING]

extension RecordLayout {
    func stated(_ bytes: Data, _ members: [AuthoredRecord.Member] = [], of record: String, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        let entries = Dictionary(grouping: members, by: \.row)
        let own = (entries[nil] ?? []).keyed(by: \.offset) { _, _, last in last }
        try RenderingError.require(own.keys.allSatisfy { name(at: $0) != nil }, .unfit, at: record, stating: "\(record) reads something behind its own numbers, which a design states apart from it")
        let stateable = fields.filter { field in field.isFigure || own[field.offset] != nil }
        let shown = Set(stateable.filter { field in own[field.offset] != nil || bytes[field.place].contains { byte in byte != 0 } }.map(\.list))
        let named = OrderedDictionary(grouping: stateable.filter { field in shown.contains(field.list) }, by: \.name)
        let stated = try named.elements.map { name, lanes throws(RenderingError) -> (name: String, value: JSONValue) in
            let field = lanes[0]
            let first = own[field.offset]
            switch first?.content {
            case .rows(let rows, let count)?:
                let layout = field.row ?? self
                let stride = rows.bytes.count / max(count, 1)
                let list = try (0..<count).map { index throws(RenderingError) in
                    let row = entries[AuthoredRecord.Member.Row(list: field.offset, index: index)]?.map { $0.placed(in: nil) } ?? []
                    return try layout.stated(Data(rows.bytes.dropFirst(index * stride).prefix(stride)), row, of: "\(record).\(name)[\(index)]", by: parts)
                }
                return (name, .array(list))
            case .some where (first?.lanes ?? lanes.count) == lanes.count: return (name, try first?.stated(by: parts, beside: lanes.filter(\.isFigure).map { lane in lane.stated(in: bytes) }) ?? .null)
            case .some, nil:
                let each = try lanes.map { lane throws(RenderingError) -> JSONValue in
                    let number = lane.stated(in: bytes)
                    return try own[lane.offset]?.stated(by: parts, beside: [number]) ?? number
                }
                return (name, .stated(each))
            }
        }
        let blank: JSONValue = stated.first?.name.hasPrefix("[") == true ? .array([]) : .object([:])
        return stated.reduce(blank) { whole, part in (try? whole.setting(part.value, at: part.name)) ?? whole }
    }
}

extension AuthoredRecord { package func stated(by parts: DesignParts) throws(RenderingError) -> [String: JSONValue] { try layout.stated(bytes, members, of: name, by: parts).entries ?? [:] } }

// --- [READING]

extension RecordLayout {
    func read(_ stated: JSONValue, as record: String, by parts: DesignParts) throws(RenderingError) -> (bytes: Data, members: [AuthoredRecord.Member], refusals: [RenderingError.Refusal]) {
        let named = Dictionary(grouping: fields, by: \.name)
        let leaves = stated.leaves { place, _ in named[place] != nil }.filter { place, value in named[place] != nil || value.entries == nil && value.list == nil }
        let read = try leaves.map { place, value throws(RenderingError) in try part(value, over: named[place] ?? [], at: place, of: record, by: parts) }
        let numbers = read.flatMap(\.numbers)
        var bytes = Data(count: stride)
        unsafe bytes.withUnsafeMutableBytes { record in numbers.forEach { field, value in unsafe field.store(value, in: record) } }
        return (bytes, read.flatMap(\.members), read.flatMap(\.refusals))
    }

    private func part(_ value: JSONValue, over lanes: [Field], at path: String, of record: String, by parts: DesignParts) throws(RenderingError) -> RecordPart {
        let place = path.isEmpty ? record : "\(record).\(path)"
        let isNamed: Bool = lanes.count == 1 && lanes[0].isNamed
        switch (lanes.first, value, lanes.first?.row) {
        case (_, .null, _): return RecordPart()
        case (nil, _, _): throw .refused(.init(.unknown, at: place, stating: "\(record) has nothing named \(path)"))
        case (let field?, .array(let list), let layout?):
            let read = try list.enumerated().map { index, row throws(RenderingError) in try layout.read(row, as: "\(place)[\(index)]", by: parts) }
            let held = RecordRows(Data(read.lazy.map(\.bytes).joined()), of: layout, named: place)
            let inner = read.enumerated().flatMap { index, row in row.members.map { member in member.placed(in: AuthoredRecord.Member.Row(list: field.offset, index: index)) } }
            return RecordPart(members: [.init(offset: field.offset, .rows(held, count: list.count))] + inner, refusals: read.flatMap(\.refusals))
        case (let field?, _, _) where field.parameter?.kind == .picture: return RecordPart(members: [.init(offset: field.offset, .picture(try parts.picture(value)))])
        case (_, .string(""), _) where isNamed: return RecordPart()
        case (let field?, .string, _) where isNamed, (let field?, .object, _) where isNamed && value["stage"] != nil:
            return RecordPart(members: [.init(offset: field.offset, .field(try parts.part(value)))])
        case (.some, .array(let list), _) where list.count == lanes.count && list.contains { entry in entry.entries != nil }:
            let each = try zip(lanes, list).map { lane, entry throws(RenderingError) in try figure(entry, over: [lane], at: place, by: parts) }
            return RecordPart(numbers: each.flatMap(\.numbers), members: each.flatMap(\.members), refusals: each.flatMap(\.refusals))
        case (.some, _, _): return try figure(value, over: lanes, at: place, by: parts)
        }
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

    public func encode(to encoder: any Encoder) throws(any Error) { try JSONValue.object(stated(by: DesignParts.of(encoder.userInfo))).stating(["stage": .string(name)]).encode(to: encoder) }

    package init(_ stated: [String: JSONValue], as record: any ListedRecord.Type, by parts: DesignParts) throws(RenderingError) {
        let (name, layout) = (String(describing: record), record.layout)
        let read = try layout.read(.object(stated.filter { name, _ in name != "stage" }), as: name, by: parts)
        self.init(name: name, layout: layout, stating: read.bytes, read.members, refusals: read.refusals)
    }
}
