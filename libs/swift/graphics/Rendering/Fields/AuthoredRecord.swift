package import CasePaths
public import Containers
internal import Encoding
public import Foundation
package import ParametersLayout
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol FieldNumber {}

public protocol FieldRows {
    associatedtype Row: ListedRecord

    @unsafe var first: UnsafePointer<Row>? { get }
    var count: UInt32 { get }
}

extension FieldRows {
    @unsafe package func preset(in presets: some Sequence<Self>) -> [Row]? {
        unsafe first.flatMap { address in
            let matching = presets.first { rows in unsafe rows.first == address && rows.count == count }
            return matching.map { rows in unsafe Array(UnsafeBufferPointer(start: rows.first, count: Int(rows.count))) }
        }
    }
}

public protocol FieldFollower: Editable {
    associatedtype Member

    var members: [Member] { get set }
}

extension FieldFollower {
    public func varying<Record: BitwiseCopyable>(_ member: KeyPath<Record, some FieldNumber>, following: Following, storage: RecordStorage<Record>? = nil) -> Self where Member == FieldMember<Record> {
        with { holder in holder.members.append(.varying(member, following: following, storage: storage)) }
    }
}

public struct AuthoredRecord: Equatable, Sendable {
    package struct Member: Editable, Equatable, Sendable {
        @CasePathable @dynamicMemberLookup package enum Content: Equatable, Sendable {
            case refused(RenderingError.Refusal)
            case field(Field)
            case picture(FieldPicture)
            case rows(RecordRows, count: Int, slot: RecordLayout.Rows)
            case following(Following, lanes: Int, scalar: parameter_scalar)
        }

        package struct Row: Hashable, Sendable {
            package let list: Int
            package let index: Int
        }

        package private(set) var offset: Int
        package private(set) var content: Content
        package private(set) var row: Row?

        init(offset: Int, _ content: Content) { (self.offset, self.content) = (offset, content) }

        package var refusal: RenderingError.Refusal? { content.refused }
        package var read: Field? { content.field ?? content.following?.0.field }
        package var picture: FieldPicture? { content.picture }
        package var lanes: Int? { content.following?.lanes }
        package var isMoving: Bool { picture?.isMoving ?? read?.isMoving ?? false }

        fileprivate var refusals: [RenderingError.Refusal] {
            switch content {
            case .refused(let refusal): [refusal]
            case .rows(let rows, _, _): rows.refusals
            case .field, .following, .picture: []
            }
        }

        fileprivate func hash(into hasher: inout Hasher) {
            hasher.combine(offset)
            hasher.combine(row)
            switch content {
            case .refused(let refusal):
                hasher.combine(refusal.place)
                hasher.combine(refusal.row)
                hasher.combine(refusal.value)
                hasher.combine(refusal.description)
            case .field(let field): hasher.combine(field)
            case .picture(let picture): hasher.combine(picture)
            case .rows(let rows, let count, let slot):
                hasher.combine(count)
                hasher.combine(slot.first)
                hasher.combine(slot.count)
                hasher.combine(slot.offset)
                hasher.combine(slot.row.stride)
                hasher.combine(bytes: rows.bytes.bytes)
            case .following(let following, let lanes, let scalar):
                hasher.combine(following)
                hasher.combine(lanes)
                hasher.combine(scalar)
            }
        }

        static func refused(_ place: String) -> Self { Self(offset: -1, .refused(.init(.unfit, at: place, stating: "\(place) has no compatible stored member"))) }

        func moved(by start: Int) -> Self {
            with { member in
                member.offset += row == nil ? start : 0
                member.row = row.map { row in Row(list: row.list + start, index: row.index) }
            }
        }

        func placed(in row: Row?) -> Self { with { member in member.row = row } }

        fileprivate func showing(_ content: FieldPicture) -> Self { with { member in member.content = picture?.source == .content ? .picture(content) : member.content } }
    }

    package let name: String
    package let layout: RecordLayout
    package let bytes: Data
    package let members: [Member]
    private let own: [RenderingError.Refusal]

    public init<Record: BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>] = [], storage: RecordStorage<Record>? = nil) {
        let (layout, values) = (storage?.layout ?? RecordLayout(of: Record.self), Span(ofOne: record))
        let parts = members.map(\.part)
        self.init(name: String(describing: Record.self), layout: layout, stating: layout.owned(values), parts, refusals: layout.unowned(in: values, supplying: parts.supplied))
    }

    init(name: String, layout: RecordLayout, stating bytes: Data, _ members: [Member], refusals: [RenderingError.Refusal] = [], at place: String = "") {
        var held = bytes
        let own = unsafe held.withUnsafeMutableBytes { record in unsafe layout.hold(in: record, at: place.isEmpty ? name : place) }
        self.init(name, layout, held, members, own: own + refusals)
    }

    private init(_ name: String, _ layout: RecordLayout, _ bytes: Data, _ members: [Member], own: [RenderingError.Refusal]) {
        (self.name, self.layout, self.bytes, self.members, self.own) = (name, layout, bytes, members, own)
    }

    package var refusals: [RenderingError.Refusal] {
        var result = own
        var visited: Set<ObjectIdentifier> = []
        var pending = Array(members.reversed())
        while let member = pending.popLast() {
            switch member.read {
            case let field? where visited.insert(field.identity).inserted:
                result.append(contentsOf: field.record.own)
                pending.append(contentsOf: field.record.members.reversed())
            default: result.append(contentsOf: member.refusals)
            }
        }
        return result
    }

    var refusal: RenderingError.Refusal? {
        func preventsDrawing(_ refusal: RenderingError.Refusal) -> Bool {
            switch refusal.reason {
            case .outside: false
            default: true
            }
        }
        return own.first(where: preventsDrawing) ?? members.lazy.flatMap(\.refusals).first(where: preventsDrawing)
    }

    package var reads: [Field] { members.compactMap(\.read) }
    package var pictures: [FieldPicture] { members.compactMap(\.picture) }

    func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(bytes.count)
        hasher.combine(bytes: bytes.bytes)
        hasher.combine(own.count)
        own.forEach { refusal in hasher.combine(refusal.description) }
        hasher.combine(members.count)
        members.forEach { member in member.hash(into: &hasher) }
    }

    func matches(_ other: Self, reading pair: (Field, Field) -> Void) -> Bool {
        func matches(_ left: Member, _ right: Member) -> Bool {
            switch (left.content, right.content) {
            case (.field(let first), .field(let second)):
                pair(first, second)
                return left.offset == right.offset && left.row == right.row
            case (.following(let first, let lanes, let scalar), .following(let second, let count, let type)):
                pair(first.field, second.field)
                return left.offset == right.offset && left.row == right.row && lanes == count && scalar == type && first.lane == second.lane && first.reach == second.reach
                    && first.response == second.response
            default: return left == right
            }
        }
        return name == other.name && bytes == other.bytes && own == other.own && layout == other.layout
            && (members.isTriviallyIdentical(to: other.members) || members.count == other.members.count && members.elementsEqual(other.members, by: matches))
    }

    package func adding(_ member: Member) -> Self { Self(name, layout, bytes, members + [member], own: own) }
    package func adding<Record: BitwiseCopyable>(_ member: FieldMember<Record>) -> Self { adding(member.part) }

    package func setting<Record: BitwiseCopyable, Value: BitwiseCopyable>(_ member: KeyPath<Record, Value>, to value: Value) -> Self {
        let place = MemoryLayout<Record>.place(of: member).flatMap { offset in offset <= bytes.count - MemoryLayout<Value>.size ? offset : nil }
        return place.map { offset in
            var bytes = bytes
            bytes.store(value, at: offset)
            let refused = layout.clearAddresses(in: &bytes, named: name, supplying: members.supplied)
            return Self(name, layout, bytes, members, own: own + refused)
        } ?? adding(.refused(String(describing: member)))
    }

    package func followed(by rows: RecordRows) -> Self { rows == RecordRows() ? self : followed(by: Self(name, layout, rows.bytes, [], own: rows.refusals)) }

    package func followed(by next: Self, alignment: Int = RecordArena.alignment) -> Self { followed(by: CollectionOfOne(next), alignment: alignment) }

    package func followed(by parts: some Collection<Self>, alignment: Int = RecordArena.alignment) -> Self {
        let length = parts.reduce(bytes.count) { size, part in RecordArena.aligned(size, alignment: alignment) + part.bytes.count }
        return parts.isEmpty ? self : joined(with: parts, alignment: alignment, length: length)
    }

    package static func step(_ parts: some Collection<Self>) throws(RenderingError) -> Self {
        let length = parts.reduce(MemoryLayout<parameter_step>.stride) { length, part in length + RecordArena.aligned(part.bytes.count) }
        let header = Self(parameter_step(stride: try UInt32(whole: length, at: "steps"), reserved: (0, 0, 0)))
        return header.joined(with: parts, alignment: RecordArena.alignment, length: length)
    }

    private func joined(with parts: some Collection<Self>, alignment: Int, length: Int) -> Self {
        var bytes = bytes
        var members = members
        var own = own
        bytes.reserveCapacity(length)
        parts.forEach { part in
            let offset = RecordArena.aligned(bytes.count, alignment: alignment)
            bytes.count = offset
            bytes.append(part.bytes)
            members.append(contentsOf: part.members.lazy.map { member in member.moved(by: offset) })
            own.append(contentsOf: part.own)
        }
        bytes.count = length
        return Self(name, layout, bytes, members, own: own)
    }

    func showing(_ content: FieldPicture) -> Self { Self(name, layout, bytes, members.map { member in member.showing(content) }, own: own) }
}

public struct RecordRows: Equatable, Sendable {
    public let bytes: Data
    package let refusals: [RenderingError.Refusal]

    public init(bytes: Data = Data()) { self.init(bytes, refusals: []) }

    public init<Row: BitwiseCopyable>(_ rows: [Row], storage: RecordStorage<Row>? = nil) {
        let layout = storage?.layout ?? RecordLayout(of: Row.self)
        self.init(layout.owned(rows.span), of: layout, named: String(describing: Row.self), refusals: layout.unowned(in: rows.span))
    }

    init(_ rows: Data, of layout: RecordLayout, named name: String, refusals: [RenderingError.Refusal] = []) {
        var held = rows
        let own = unsafe held.withUnsafeMutableBytes { rows in unsafe layout.hold(rows: rows, named: name) }
        self.init(held, refusals: refusals + own)
    }

    private init(_ bytes: Data, refusals: [RenderingError.Refusal]) { (self.bytes, self.refusals) = (bytes, refusals) }

    public static func + (left: Self, right: Self) -> Self { Self(left.bytes + right.bytes, refusals: left.refusals + right.refusals) }
}

public struct FieldMember<Record: BitwiseCopyable>: Equatable, Sendable { package let part: AuthoredRecord.Member }

extension FieldMember {
    public static func field(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self { Self(.field(field), at: member) }
    @safe public static func picture(_ picture: FieldPicture, at member: KeyPath<Record, field_picture_slot>) -> Self { unsafe Self(.picture(picture), at: member) }

    public static func rows<Rows: FieldRows>(_ rows: [Rows.Row], at member: KeyPath<Record, Rows>) -> Self where Rows.Row: BitwiseCopyable {
        let list = MemoryLayout<Record>.place(of: member).flatMap { place in RecordLayout(of: Record.self).rows(at: place, of: Rows.Row.storage) }
        return Self(part: list.map { offset, slot in .init(offset: offset, .rows(RecordRows(rows, storage: Rows.Row.storage), count: rows.count, slot: slot)) } ?? .refused(String(describing: member)))
    }

    public static func varying<Number: FieldNumber>(_ member: KeyPath<Record, Number>, following: Following, storage: RecordStorage<Record>? = nil) -> Self {
        let layout = storage?.layout ?? RecordLayout(of: Record.self)
        return Self(part: layout.member(over: layout.lanes(at: member), following: following) ?? .refused(String(describing: member)))
    }

    public static func varying<Rows: FieldRows, Number: FieldNumber>(
        _ member: KeyPath<Rows.Row, Number>, ofRow index: Int, in rows: KeyPath<Record, Rows>, following: Following, storage: RecordStorage<Record>? = nil
    ) -> Self where Rows.Row: BitwiseCopyable {
        let list = MemoryLayout<Record>.place(of: rows).flatMap { place in (storage?.layout ?? RecordLayout(of: Record.self)).rows(at: place, of: Rows.Row.storage) }
        let part = list.flatMap { offset, slot in slot.row.member(over: slot.row.lanes(at: member), following: following)?.placed(in: .init(list: offset, index: index)) }
        return Self(part: part ?? .refused("\(rows)[\(index)].\(member)"))
    }

    private init(_ content: AuthoredRecord.Member.Content, at member: PartialKeyPath<Record>) {
        part = MemoryLayout<Record>.place(of: member).map { offset in .init(offset: offset, content) } ?? .refused(String(describing: member))
    }
}

extension FieldMember: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let path = DesignParts.path(for: decoder.codingPath)
        let name = path.isEmpty ? String(describing: Record.self) : path
        let read = try RecordLayout(of: Record.self).read(JSONValue(from: decoder), as: name, by: DesignParts.of(decoder.userInfo))
        try RenderingError.require(none: read.refusals)
        try RenderingError.require(read.members.count == 1, .unfit, at: name, stating: "\(name) needs exactly one stated field, picture, list or follower")
        part = read.members[0]
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let path = DesignParts.path(for: encoder.codingPath)
        let name = path.isEmpty ? String(describing: Record.self) : path
        let layout = RecordLayout(of: Record.self)
        let stated = try layout.stated(Data(count: layout.stride), [part], of: name, by: DesignParts.of(encoder.userInfo))
        try RenderingError.require(stated.entries?.isEmpty == false, .unfit, at: name, stating: "A number in a row of \(name) is stated with its list, and not alone")
        try stated.encode(to: encoder)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [AuthoredRecord.Member] { package var supplied: Set<Int> { Set(compactMap { part in part.row == nil && (part.content.rows != nil || part.picture != nil) ? part.offset : nil }) } }

extension RecordLayout {
    func lanes<Record, Value>(at member: KeyPath<Record, Value>) -> ArraySlice<Field> {
        let value = RecordLayout(measuring: Value.self)
        return MemoryLayout<Record>.place(of: member).map { start in
            let lanes = self.lanes(in: start..<(start + MemoryLayout<Value>.size))
            let matches =
                !value.isRecord && value.refusal == nil && lanes.count == value.fields.count && zip(lanes, value.fields).allSatisfy { lane, member in lane.holds(member, at: start + member.offset) }
            return matches ? lanes : []
        } ?? []
    }

    func member(over lanes: some Collection<Field>, following: Following) -> AuthoredRecord.Member? {
        let first = lanes.first.flatMap { lane in lane.isFigure ? lane.number.map { scalar in (lane: lane, scalar: scalar) } : nil }
        return first.flatMap { first, scalar in
            let isUniform = lanes.enumerated().allSatisfy { index, lane in
                lane.name == first.name && lane.number == scalar && lane.limits == first.limits && lane.offset == first.offset + index * first.length
            }
            return isUniform && lanes.count <= SIMD4<Float>.scalarCount ? .init(offset: first.offset, .following(following.held(to: first.limits), lanes: lanes.count, scalar: scalar)) : nil
        }
    }

    fileprivate func rows<Row>(at offset: Int, of row: RecordStorage<Row>) -> (offset: Int, slot: Rows)? { field(at: offset)?.rows.flatMap { slot in slot.row == row.layout ? (offset, slot) : nil } }
}

extension MemoryLayout { package static func place(of member: PartialKeyPath<T>) -> Int? { member == \T.self ? 0 : offset(of: member) } }

extension Data {
    package mutating func store<Value: BitwiseCopyable>(_ value: Value, at offset: Int) {
        var destination = mutableBytes
        unsafe destination.storeBytes(of: value, toByteOffset: offset, as: Value.self)
    }
}

// --- [NUMBERS]

extension Float: FieldNumber {}
extension Float16: FieldNumber {}
extension Int32: FieldNumber {}
extension UInt8: FieldNumber {}
extension UInt16: FieldNumber {}
extension UInt32: FieldNumber {}
extension SIMD2: FieldNumber where Scalar: FieldNumber {}
extension SIMD3: FieldNumber where Scalar: FieldNumber {}
extension SIMD4: FieldNumber where Scalar: FieldNumber {}
extension packed_float3: FieldNumber {}

// --- [ROWS]

extension field_figure_rows: @unsafe FieldRows {}
extension field_knot_rows: @unsafe FieldRows {}
extension field_section_corner_rows: @unsafe FieldRows {}
extension field_touch_rows: @unsafe FieldRows {}
extension field_waypoint_rows: @unsafe FieldRows {}
extension shading_ornament_arc_rows: @unsafe FieldRows {}
extension shading_ornament_choice_rows: @unsafe FieldRows {}
extension shading_ornament_corner_rows: @unsafe FieldRows {}
extension shading_ornament_join_rows: @unsafe FieldRows {}
extension shading_ornament_tile_rows: @unsafe FieldRows {}
