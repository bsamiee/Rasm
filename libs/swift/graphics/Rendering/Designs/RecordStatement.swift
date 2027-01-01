internal import CasePathsCore
package import Encoding
package import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

private struct RecordPart {
    var numbers: [(field: RecordLayout.Field, value: JSONValue)] = []
    var members: [AuthoredRecord.Member] = []
    var refusals: [RenderingError.Refusal] = []

    static func joined(_ parts: [Self]) -> Self { Self(numbers: parts.flatMap(\.numbers), members: parts.flatMap(\.members), refusals: parts.flatMap(\.refusals)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

extension RecordLayout {
    package func name(at offset: Int) -> String? { field(at: offset)?.name }

    package func path(of member: AuthoredRecord.Member) -> String? {
        let list = member.row.flatMap { row in field(at: row.list).flatMap { list in list.rows.map { rows in (layout: rows.row, prefix: "\(list.name)[\(row.index)].") } } }
        let home = member.row == nil ? (layout: self, prefix: "") : list
        return home.flatMap { layout, prefix in
            let lanes = layout.field(at: member.offset).map { field in layout.fields.filter { lane in lane.name == field.name } } ?? []
            let isWhole = (member.lanes ?? lanes.count) == lanes.count
            return lanes.firstIndex { lane in lane.offset == member.offset }.map { index in prefix + lanes[index].name + (isWhole ? "" : "[\(index)]") }
        }
    }

    package func member(at path: String, following: Following) -> AuthoredRecord.Member? {
        let named = Dictionary(grouping: fields, by: \.name)
        let lane = path.wholeMatch(of: /(.*)\[(\d+)\]/).flatMap { match in Int(match.output.2).flatMap { index in named[String(match.output.1)]?.dropFirst(index).prefix(1) } }
        return (named[path]?[...] ?? lane).flatMap { lanes in member(over: lanes, following: following) }
    }

    package func numbers(in value: Data, at start: Int) throws(RenderingError) -> [(place: String, value: JSONValue)] {
        let named = OrderedDictionary(grouping: fields.filter(\.isFigure), by: \.name)
        let numbers = named.elements.flatMap { name, lanes -> [(place: String, value: JSONValue)] in
            let own = lanes.enumerated().filter { _, lane in lane.offset >= start && lane.place.upperBound - start <= value.count }.map { index, lane in
                (place: "\(name)[\(index)]", value: lane.stated(in: value.bytes, from: start))
            }
            return own.count == lanes.count ? [(place: name, value: .stated(own.map(\.value)))] : own
        }
        try RenderingError.require(!numbers.isEmpty, .absent, stating: "This member has no stored numbers")
        return numbers
    }
}

extension AuthoredRecord.Member {
    package func stated(by parts: DesignParts, beside numbers: [JSONValue] = [], includingDefaults: Bool = false) throws(RenderingError) -> JSONValue? {
        switch content {
        case .refused(let refusal): throw .refused(refusal)
        case .field(let field): try parts.stated(field)
        case .picture(let picture): try parts.stated(picture)
        case .following(let following, let lanes, _):
            JSONValue.object(try following.stated(by: parts, lanes: lanes, includingDefaults: includingDefaults)).stating(["value": numbers.isEmpty ? nil : JSONValue.stated(numbers)])
        case .rows: nil
        }
    }
}

// --- [WRITING]

extension AuthoredRecord {
    package func stated(by parts: DesignParts, at place: String = "") throws(RenderingError) -> [String: JSONValue] {
        try RenderingError.require(none: refusals)
        return try layout.stated(bytes, members, of: place.isEmpty ? name : place, by: parts).entries ?? [:]
    }
}

extension RecordLayout {
    func stated(_ bytes: Data, _ members: [AuthoredRecord.Member] = [], of record: String, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        try refusal.map { RenderingError.refused($0.under(record)) }?.raise()
        try RenderingError.require(bytes.count >= size, .unfit, at: record, stating: "\(record) needs \(size) bytes")
        let entries = Dictionary(grouping: members, by: \.row)
        let own = Dictionary((entries[nil] ?? []).map { member in (member.offset, member) }) { _, last in last }
        let fields = active(in: bytes.bytes).filter { field in field.isFigure || own[field.offset] != nil }
        let missing = entries.keys.compactMap(\.self).filter { row in own[row.list]?.content.rows.map { rows in !(0..<rows.count).contains(row.index) } ?? true }
        try RenderingError.require(none: members.compactMap(\.refusal) + missing.map { row in .init(.absent, at: record, row: row.index, stating: "\(record) has no row \(row.index) at \(row.list)") })
        try RenderingError.require(Set(own.keys).isSubset(of: fields.map(\.offset)), .unfit, at: record, stating: "\(record) reads an unstated member")
        func list(_ field: Field) -> Substring { field.name.prefix { letter in letter != "[" } }
        let shown = Set(fields.filter { field in own[field.offset] != nil || bytes[field.place].contains { byte in byte != 0 } }.map(list))
        let named = OrderedDictionary(grouping: fields.filter { field in shown.contains(list(field)) }, by: \.name)
        let unused = unused(in: bytes.bytes)
        let blank: JSONValue = named.keys.first?.hasPrefix("[") == true ? .array([]) : .object([:])
        return try named.elements.folded(from: blank) { whole, entry throws(RenderingError) in
            let omitted = entry.value.allSatisfy { lane in own[lane.offset] == nil && !unused.isDisjoint(with: lane.groups) }
            let place = Self.joined(record, entry.key)
            let value: JSONValue =
                try omitted ? .null : RenderingError.catching(stated(entry.value, in: bytes, reading: own, over: entries, of: place, by: parts), as: { (error: RenderingError) in error.under(place) })
            return try whole.setting(value, at: entry.key) ?? whole
        }
    }

    private func stated(
        _ lanes: [Field], in bytes: Data, reading own: [Int: AuthoredRecord.Member], over entries: [AuthoredRecord.Member.Row?: [AuthoredRecord.Member]], of place: String, by parts: DesignParts
    ) throws(RenderingError) -> JSONValue {
        let member = own[lanes[0].offset]
        let numbers = lanes.map { lane in lane.stated(in: bytes.bytes) }
        switch member?.content {
        case .rows(let rows, let count, let slot)?:
            let stride = slot.row.stride
            try RenderingError.require(stride > 0 && Int128(rows.bytes.count) == Int128(count) * Int128(stride), .unfit, at: place, stating: "\(place) needs rows of its declared size")
            return .array(
                try (0..<count).map { index throws(RenderingError) in
                    let members = entries[.init(list: lanes[0].offset, index: index)] ?? []
                    return try slot.row.stated(rows.bytes.subdata(in: (index * stride)..<((index + 1) * stride)), members.map { member in member.placed(in: nil) }, of: "\(place)[\(index)]", by: parts)
                })
        case .some where (member?.lanes ?? lanes.count) == lanes.count: return try member?.stated(by: parts, beside: lanes[0].isFigure ? numbers : []) ?? .null
        default: return .stated(try zip(lanes, numbers).map { lane, number throws(RenderingError) in try own[lane.offset]?.stated(by: parts, beside: [number]) ?? number })
        }
    }
}

// --- [READING]

extension AuthoredRecord: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (parts, stated) = try (DesignParts.of(decoder.userInfo), JSONValue(from: decoder))
        self = try parts.record(stated, at: DesignParts.path(for: decoder.codingPath))
    }

    package init(_ stated: [String: JSONValue], as record: any ListedRecord.Type, by parts: DesignParts, at place: String = "") throws(RenderingError) {
        let (name, layout) = (String(describing: record), record.layout)
        let read = try layout.read(.object(stated.filter { name, _ in name != "stage" }), as: place.isEmpty ? name : place, by: parts)
        self.init(name: name, layout: layout, stating: read.bytes, read.members, refusals: read.refusals, at: place)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let path = DesignParts.path(for: encoder.codingPath)
        let entries = try RenderingError.catching(stated(by: DesignParts.of(encoder.userInfo), at: path), as: { (error: RenderingError) in error.under(path) })
        try JSONValue.object(entries).stating(["stage": .string(name)]).encode(to: encoder)
    }
}

extension RecordLayout {
    func read(
        _ stated: JSONValue, as record: String, by parts: DesignParts, starting: Data? = nil, row: Int? = nil
    ) throws(RenderingError) -> (bytes: Data, members: [AuthoredRecord.Member], refusals: [RenderingError.Refusal]) {
        try refusal.map { RenderingError.refused($0.under(record, row: row)) }?.raise()
        var bytes = starting ?? Data(count: stride)
        try RenderingError.require(bytes.count >= size, .unfit, at: record, stating: "\(record) needs \(size) bytes")
        let tags = Set(fields.lazy.flatMap(\.conditions).map(\.name))
        let chosen = try fields.filter { field in tags.contains(field.name) }.map { tag throws(RenderingError) -> (String, Int128)? in
            switch try stated.value(along: DesignStep.steps(to: tag.name)[...]) {
            case nil, .null?: return nil
            case let value?:
                let place = Self.joined(record, tag.name)
                let word = try tag.value(of: value, at: place).whole(as: Int128.self)
                return (tag.name, try RenderingError.require(word, or: .refused(.init(.unfit, at: place, row: row, stating: "\(place) needs an integer selector"))))
            }
        }
        let choices = Dictionary(chosen.compactMap(\.self)) { first, _ in first }
        let named = Dictionary(grouping: active(in: bytes.bytes, selecting: choices), by: \.name)
        let leaves = stated.leaves { place, _ in named[place] != nil }.filter { place, value in named[place] != nil || value.entries == nil && value.list == nil }
        let pieces = try leaves.map { path, value throws(RenderingError) -> RecordPart in
            switch (named[path]?.first, choices[path]) {
            case (let tag?, let word?): RecordPart(numbers: [(tag, .integer(word))])
            default: try part(value, over: named[path] ?? [], at: path, of: record, by: parts)
            }
        }
        let read = RecordPart.joined(pieces)
        try read.numbers.forEach { field, value throws(RenderingError) in
            var destination = bytes.mutableBytes
            try field.store(value, in: &destination, at: Self.joined(record, field.name), row: row).map(RenderingError.refused)?.raise()
        }
        let unused = unused(in: bytes.bytes)
        let explicit = read.numbers.compactMap { lane, value -> RenderingError.Refusal? in
            unused.isDisjoint(with: lane.groups) ? nil : lane.parameter?.refusal(of: value, at: Self.joined(record, lane.name), row: row)
        }
        return (bytes, read.members, read.refusals + explicit)
    }

    private func part(_ value: JSONValue, over lanes: [Field], at path: String, of record: String, by parts: DesignParts) throws(RenderingError) -> RecordPart {
        let place = Self.joined(record, path)
        let isNamed = lanes.count == 1 && lanes[0].isNamed
        switch (lanes.first, value, lanes.first?.rows) {
        case (_, .null, _): return RecordPart()
        case (nil, _, _): throw .refused(.init(.unknown, at: place, stating: "\(record) has nothing named \(path)"))
        case (let field?, .array(let list), let slot?):
            try RenderingError.require(slot.row.stride > 0 && list.count <= Int(UInt32.max) / slot.row.stride, .unfit, at: place, stating: "The row data at \(place) must fit the declared list")
            let read = try list.enumerated().map { index, row throws(RenderingError) in
                let path = "\(place)[\(index)]"
                return try RenderingError.catching(
                    slot.row.read(row, as: path, by: parts, row: index),
                    as: { (error: RenderingError) in
                        switch error {
                        case .refused(let refusal): .refused(refusal.under(path, row: index))
                        default: error
                        }
                    })
            }
            let held = RecordRows(Data(read.lazy.map(\.bytes).joined()), of: slot.row, named: place)
            let inner = read.enumerated().flatMap { index, row in
                let place = AuthoredRecord.Member.Row(list: field.offset, index: index)
                return row.members.map { member in member.placed(in: place) }
            }
            let own = AuthoredRecord.Member(offset: field.offset, .rows(held, count: list.count, slot: slot))
            return RecordPart(members: [own] + inner, refusals: read.flatMap(\.refusals))
        case (let field?, _, _) where field.parameter?.kind == .picture: return RecordPart(members: [.init(offset: field.offset, .picture(try parts.picture(value, at: place)))])
        case (_, .string(""), _) where isNamed: return RecordPart()
        case (let field?, .string, _) where isNamed, (let field?, .object, _) where isNamed && value["stage"] != nil:
            return RecordPart(members: [.init(offset: field.offset, .field(try parts.part(value, at: place)))])
        case (.some, .array(let list), _) where list.count == lanes.count && list.contains { entry in entry.entries != nil }:
            return RecordPart.joined(try zip(lanes, list).enumerated().map { index, entry throws(RenderingError) in try figure(entry.1, over: [entry.0], at: "\(place)[\(index)]", by: parts) })
        case (.some, _, _): return try figure(value, over: lanes, at: place, by: parts)
        }
    }

    private func figure(_ value: JSONValue, over lanes: [Field], at place: String, by parts: DesignParts) throws(RenderingError) -> RecordPart {
        let follows = value["field"] != nil
        let stated = follows ? value["value"] : value
        let path = follows ? Self.joined(place, "value") : place
        let numbers = try stated.map { source throws(RenderingError) in
            let listed = source.list.flatMap { list in lanes[0].cases.isEmpty && list.count == lanes.count ? list : nil }
            return try lanes.enumerated().map { index, lane throws(RenderingError) in (field: lane, value: try lane.value(of: listed?[index] ?? source, at: listed == nil ? path : "\(path)[\(index)]"))
            }
        }
        let member = follows ? member(over: lanes, following: try Following(value, by: parts, at: place)) : nil
        try RenderingError.require(!follows || member != nil, .unfit, at: place, stating: "\(place) cannot follow a field")
        return RecordPart(numbers: numbers ?? [], members: member.map { [$0] } ?? [])
    }
}
