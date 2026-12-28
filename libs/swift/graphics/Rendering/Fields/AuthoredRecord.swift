internal import Encoding
public import Foundation
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol FieldRows {
    associatedtype Row: BitwiseCopyable

    @unsafe var first: UnsafePointer<Row>? { get }
}

public struct RecordRows: Equatable, Sendable {
    public let bytes: Data
    package let refusals: [RenderingError.Refusal]

    private init(_ bytes: Data, _ refusals: [RenderingError.Refusal]) { (self.bytes, self.refusals) = (bytes, refusals) }

    public init(bytes: Data = Data()) { self.init(bytes, []) }

    public init<Row: BitwiseCopyable>(_ rows: [Row]) {
        var held = rows
        let refusals = RecordLayout(of: Row.self).hold(&held)
        self.init(held.withUnsafeBytes { bytes in unsafe Data(bytes) }, refusals)
    }

    public static func + (left: Self, right: Self) -> Self { Self(left.bytes + right.bytes, left.refusals + right.refusals) }
}

public struct AuthoredRecord: Equatable, Sendable {
    package enum Content: Equatable, Sendable {
        case field(Field)
        case picture(FieldPicture)
        case rows(Data, count: Int)

        internal var refusals: [RenderingError.Refusal] {
            switch self {
            case .field(let field): field.refusals
            case .picture, .rows: []
            }
        }
    }

    package struct Member: Equatable, Sendable {
        package let offset: Int
        package let content: Content
    }

    package let name: String
    package let layout: RecordLayout
    package let bytes: Data
    package let members: [Member]
    package let controls: [FieldControl]
    package let refusals: [RenderingError.Refusal]

    public init<Record: BitwiseCopyable>(_ record: Record, _ members: [FieldMember<Record>] = []) {
        var held = record
        layout = RecordLayout(of: Record.self)
        refusals = layout.hold(&held) + members.flatMap(\.refusals)
        name = String(describing: Record.self)
        bytes = withUnsafeBytes(of: held) { bytes in unsafe Data(bytes) }
        self.members = members.compactMap(\.part.member)
        controls = members.compactMap(\.part.control)
    }

    internal init(name: String, layout: RecordLayout, bytes: Data, members: [Member], controls: [FieldControl], refusals: [RenderingError.Refusal]) {
        (self.name, self.layout, self.bytes, self.members, self.controls, self.refusals) = (name, layout, bytes, members, controls, refusals)
    }

    package func driven(by control: FieldControl) -> Self { Self(name: name, layout: layout, bytes: bytes, members: members, controls: controls + [control], refusals: refusals + control.following.field.refusals) }

    package func setting<Record: BitwiseCopyable, Value: BitwiseCopyable>(_ member: KeyPath<Record, Value>, to value: Value) -> Self {
        let place = MemoryLayout<Record>.place(of: member)
        let stated = withUnsafeBytes(of: value) { bytes in unsafe Data(bytes) }
        return Self(name: name, layout: layout, bytes: bytes.prefix(place) + stated + bytes.dropFirst(place + stated.count), members: members, controls: controls, refusals: refusals)
    }

    package func holding<Record: BitwiseCopyable>(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self {
        Self(name: name, layout: layout, bytes: bytes, members: members + [Member(offset: MemoryLayout<Record>.place(of: member), content: .field(field))], controls: controls, refusals: refusals + field.refusals)
    }

    package func followed(by rows: RecordRows) -> Self { rows.bytes.isEmpty ? self : followed(by: Self(name: name, layout: layout, bytes: rows.bytes, members: [], controls: [], refusals: rows.refusals)) }

    package func followed(by next: Self) -> Self {
        let start = RecordArena.aligned(bytes.count)
        return Self(
            name: name, layout: layout, bytes: bytes + Data(count: start - bytes.count) + next.bytes, members: members + next.members.map { member in Member(offset: member.offset + start, content: member.content) },
            controls: controls + next.controls.map { control in control.moved(by: start) }, refusals: refusals + next.refusals)
    }

    internal func showing(_ content: FieldPicture) -> Self {
        let shown = members.map { member in
            switch member.content {
            case .picture(let picture) where picture.source == .content: Member(offset: member.offset, content: .picture(content))
            case .field, .picture, .rows: member
            }
        }
        return Self(name: name, layout: layout, bytes: bytes, members: shown, controls: controls, refusals: refusals)
    }

    internal var reads: [Field] { fields + controls.map(\.following.field) }

    package var fields: [Field] {
        members.compactMap { member in
            switch member.content {
            case .field(let field): field
            case .picture, .rows: nil
            }
        }
    }

    package var pictures: [FieldPicture] {
        members.compactMap { member in
            switch member.content {
            case .picture(let picture): picture
            case .field, .rows: nil
            }
        }
    }
}

public protocol FieldFollower: Editable {
    associatedtype Record: BitwiseCopyable
    var members: [FieldMember<Record>] { get set }
}

public struct FieldMember<Record: BitwiseCopyable>: Equatable, Sendable {
    fileprivate enum Part: Equatable, Sendable {
        case member(AuthoredRecord.Member)
        case control(FieldControl)

        var member: AuthoredRecord.Member? {
            switch self {
            case .member(let member): member
            case .control: nil
            }
        }

        var control: FieldControl? {
            switch self {
            case .control(let control): control
            case .member: nil
            }
        }
    }

    fileprivate let part: Part
    fileprivate let refusals: [RenderingError.Refusal]

    package var offset: Int {
        switch part {
        case .member(let member): member.offset
        case .control(let control): control.offset
        }
    }

    package var isMoving: Bool {
        switch (part.member?.content, part.control) {
        case (.field(let field)?, _): field.isMoving
        case (.picture(let picture)?, _): picture.isMoving
        case (.rows?, _), (nil, nil): false
        case (nil, let control?): control.following.field.isMoving
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldMember {
    public static func field(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self {
        Self(part: .member(.init(offset: MemoryLayout<Record>.place(of: member), content: .field(field))), refusals: field.refusals)
    }

    @safe public static func picture(_ picture: FieldPicture, at member: KeyPath<Record, field_picture_slot>) -> Self {
        unsafe Self(part: .member(.init(offset: MemoryLayout<Record>.place(of: member), content: .picture(picture))), refusals: [])
    }

    public static func rows<Rows: FieldRows>(_ rows: [Rows.Row], at member: KeyPath<Record, Rows>) -> Self {
        let held = RecordRows(rows)
        return Self(part: .member(.init(offset: MemoryLayout<Record>.place(of: member), content: .rows(held.bytes, count: rows.count))), refusals: held.refusals)
    }

    public static func control(_ control: FieldControl) -> Self { Self(part: .control(control), refusals: control.following.field.refusals) }

    public static func varying(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> Self { control(FieldControl(member, following: following)) }
}

extension FieldMember: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let (name, layout) = (String(describing: Record.self), RecordLayout(of: Record.self))
        let read = try layout.read(JSONValue(from: decoder), as: name, by: DesignParts.of(decoder.userInfo))
        switch (read.members.first, read.controls.first) {
        case (let member?, _): self.init(part: .member(member), refusals: read.refusals)
        case (nil, let control?): self.init(part: .control(control), refusals: read.refusals + control.following.field.refusals)
        case (nil, nil): throw RenderingError.refused(.init(.missing, at: name, stating: "This member of \(name) states no field, picture or list, and no number that follows one"))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let alone = AuthoredRecord(
            name: String(describing: Record.self), layout: RecordLayout(of: Record.self), bytes: Data(count: MemoryLayout<Record>.size), members: [part.member].compactMap(\.self),
            controls: [part.control].compactMap(\.self), refusals: refusals)
        switch try alone.stated(by: DesignParts.of(encoder.userInfo)) {
        case let stated where stated.isEmpty: throw RenderingError.refused(.init(.unfit, at: alone.name, stating: "A number in a row of \(alone.name) is stated with its list, and not alone"))
        case let stated: try JSONValue.object(stated).encode(to: encoder)
        }
    }
}

extension FieldFollower {
    public func varying(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> Self { with { holder in holder.members.append(.varying(member, following: following)) } }
}

extension MemoryLayout where T: BitwiseCopyable {
    internal static func place(of member: PartialKeyPath<T>) -> Int {
        switch offset(of: member) {
        case let offset?: offset
        case nil: preconditionFailure("A record keeps no bytes of its own for \(member)")
        }
    }
}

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
