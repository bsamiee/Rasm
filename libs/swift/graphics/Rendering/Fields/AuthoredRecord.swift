internal import Encoding
public import Foundation
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol FieldNumber {}

public protocol FieldRows {
    associatedtype Row: BitwiseCopyable

    @unsafe var first: UnsafePointer<Row>? { get }
}

public struct RecordRows: Equatable, Sendable {
    public let bytes: Data
    package let refusals: [RenderingError.Refusal]

    private init(_ bytes: Data, _ refusals: [RenderingError.Refusal]) { (self.bytes, self.refusals) = (bytes, refusals) }

    public init(bytes: Data = Data()) { self.init(bytes, []) }

    public init<Row: BitwiseCopyable>(_ rows: [Row]) { self.init(rows.withUnsafeBytes { bytes in unsafe Data(bytes) }, of: RecordLayout(of: Row.self), named: String(describing: Row.self)) }

    internal init(_ rows: Data, of layout: RecordLayout, named name: String) {
        var held = rows
        let refusals = unsafe held.withUnsafeMutableBytes { rows in unsafe layout.hold(rows: rows, named: name) }
        self.init(held, refusals)
    }

    public static func + (left: Self, right: Self) -> Self { Self(left.bytes + right.bytes, left.refusals + right.refusals) }
}

public struct AuthoredRecord: Equatable, Sendable {
    package struct Member: Equatable, Sendable {
        package enum Content: Equatable, Sendable {
            case field(Field)
            case picture(FieldPicture)
            case rows(RecordRows, count: Int)
            case following(Following, lanes: Int, scalar: parameter_scalar)
        }

        package struct Row: Equatable, Sendable {
            package let list: Int
            package let index: Int
        }

        package let offset: Int
        package let content: Content
        package let row: Row?

        internal init(offset: Int, _ content: Content, in row: Row? = nil) { (self.offset, self.content, self.row) = (offset, content, row) }

        internal func moved(by start: Int) -> Self {
            Self(offset: row == nil ? offset + start : offset, content, in: row.map { row in Row(list: row.list + start, index: row.index) })
        }

        internal func placed(in row: Row?) -> Self { Self(offset: offset, content, in: row) }

        package var read: Field? {
            switch content {
            case .field(let field): field
            case .following(let following, _, _): following.field
            case .picture, .rows: nil
            }
        }

        package var isMoving: Bool {
            switch content {
            case .picture(let picture): picture.isMoving
            case .field, .following, .rows: read?.isMoving == true
            }
        }

        fileprivate var refusals: [RenderingError.Refusal] {
            switch content {
            case .rows(let rows, _): rows.refusals
            case .field, .following, .picture: read?.refusals ?? []
            }
        }
    }

    package let name: String
    package let layout: RecordLayout
    package let bytes: Data
    package let members: [Member]
    package let refusals: [RenderingError.Refusal]
    private let own: [RenderingError.Refusal]

    private init(_ name: String, _ layout: RecordLayout, _ bytes: Data, _ members: [Member], own: [RenderingError.Refusal]) {
        (self.name, self.layout, self.bytes, self.members, self.own) = (name, layout, bytes, members, own)
        refusals = own + members.flatMap(\.refusals)
    }

    internal init(name: String, layout: RecordLayout, stating bytes: Data, _ members: [Member], refusals: [RenderingError.Refusal] = []) {
        var held = bytes
        let own = unsafe held.withUnsafeMutableBytes { record in unsafe layout.hold(in: record, at: name) }
        self.init(name, layout, held, members, own: own + refusals)
    }

    public init<Record: BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>] = []) {
        let bytes = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }
        self.init(name: String(describing: Record.self), layout: RecordLayout(of: Record.self), stating: bytes, members.map(\.part))
    }

    private func with(bytes: Data? = nil, members: [Member]? = nil) -> Self { Self(name, layout, bytes ?? self.bytes, members ?? self.members, own: own) }

    package func adding(_ member: Member) -> Self { with(members: members + [member]) }

    package func adding<Record: BitwiseCopyable>(_ member: FieldMember<Record>) -> Self { adding(member.part) }

    package func setting<Record: BitwiseCopyable, Value: BitwiseCopyable>(_ member: KeyPath<Record, Value>, to value: Value) -> Self {
        var bytes = bytes
        bytes.store(value, at: MemoryLayout<Record>.place(of: member))
        return with(bytes: bytes)
    }

    package func followed(by rows: RecordRows) -> Self { rows.bytes.isEmpty ? self : followed(by: Self(name, layout, rows.bytes, [], own: rows.refusals)) }

    package func followed(by next: Self) -> Self {
        let start = RecordArena.aligned(bytes.count)
        return Self(name, layout, bytes + Data(count: start - bytes.count) + next.bytes, members + next.members.map { member in member.moved(by: start) }, own: own + next.own)
    }

    internal func showing(_ content: FieldPicture) -> Self {
        with(
            members: members.map { member in
                switch member.content {
                case .picture(let picture) where picture.source == .content: Member(offset: member.offset, .picture(content), in: member.row)
                case .field, .following, .picture, .rows: member
                }
            })
    }

    package var reads: [Field] { members.compactMap(\.read) }

    package var controls: [Member] {
        members.filter { member in
            switch member.content {
            case .following: true
            case .field, .picture, .rows: false
            }
        }
    }

    package var pictures: [FieldPicture] {
        members.compactMap { member in
            switch member.content {
            case .picture(let picture): picture
            case .field, .following, .rows: nil
            }
        }
    }
}

public protocol FieldFollower: Editable {
    associatedtype Record: BitwiseCopyable
    var members: [FieldMember<Record>] { get set }
}

public struct FieldMember<Record: BitwiseCopyable>: Equatable, Sendable { package let part: AuthoredRecord.Member }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldMember {
    private init(_ content: AuthoredRecord.Member.Content, at member: PartialKeyPath<Record>) { part = AuthoredRecord.Member(offset: MemoryLayout<Record>.place(of: member), content) }

    public static func field(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self { Self(.field(field), at: member) }

    @safe public static func picture(_ picture: FieldPicture, at member: KeyPath<Record, field_picture_slot>) -> Self { unsafe Self(.picture(picture), at: member) }

    public static func rows<Rows: FieldRows>(_ rows: [Rows.Row], at member: KeyPath<Record, Rows>) -> Self { Self(.rows(RecordRows(rows), count: rows.count), at: member) }

    public static func varying<Number: FieldNumber>(_ member: KeyPath<Record, Number>, following: Following) -> Self {
        let start = MemoryLayout<Record>.place(of: member)
        return Self(part: RecordLayout(of: Record.self).member(over: start..<(start + MemoryLayout<Number>.size), following: following))
    }

    public static func varying<Rows: FieldRows, Number: FieldNumber>(_ member: KeyPath<Rows.Row, Number>, ofRow index: Int, in rows: KeyPath<Record, Rows>, following: Following) -> Self {
        Self(part: FieldMember<Rows.Row>.varying(member, following: following).part.placed(in: AuthoredRecord.Member.Row(list: MemoryLayout<Record>.place(of: rows), index: index)))
    }
}

extension RecordLayout {
    internal func member(over place: Range<Int>, following: Following) -> AuthoredRecord.Member {
        let lanes = lanes(in: place)
        let limits = lanes.first?.limits ?? -.infinity ... .infinity
        return AuthoredRecord.Member(offset: place.lowerBound, .following(following.held(to: limits), lanes: lanes.count, scalar: lanes.first?.number ?? parameter_scalar_float32))
    }
}

extension FieldMember: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let name = String(describing: Record.self)
        switch try RecordLayout(of: Record.self).read(JSONValue(from: decoder), as: name, by: DesignParts.of(decoder.userInfo)).members.first {
        case let member?: part = member
        case nil: throw RenderingError.refused(.init(.missing, at: name, stating: "This member of \(name) states no field, picture or list, and no number that follows one"))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let name = String(describing: Record.self)
        let stated = try RecordLayout(of: Record.self).stated(Data(count: MemoryLayout<Record>.size), [part], of: name, by: DesignParts.of(encoder.userInfo))
        try RenderingError.require(stated.entries?.isEmpty == false, .unfit, at: name, stating: "A number in a row of \(name) is stated with its list, and not alone")
        try stated.encode(to: encoder)
    }
}

extension FieldFollower {
    public func varying(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> Self { with { holder in holder.members.append(.varying(member, following: following)) } }
}

extension MemoryLayout where T: BitwiseCopyable {
    package static func place(of member: PartialKeyPath<T>) -> Int {
        switch offset(of: member) {
        case let offset?: offset
        case nil: preconditionFailure("A record keeps no bytes of its own for \(member)")
        }
    }
}

extension Data {
    internal mutating func store(_ value: some BitwiseCopyable, at offset: Int) { Swift.withUnsafeBytes(of: value) { bytes in unsafe replaceSubrange(offset..<(offset + bytes.count), with: bytes) } }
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
