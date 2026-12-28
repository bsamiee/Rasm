public import Foundation
public import MaterialsLayout
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Material: Sendable {
    private static let made = Atomic<UInt32>(0)

    let record: StatedRecord
    let before: Material?
    let second: Material?
    let isFormed: Bool
    let number: UInt32

    private init(_ record: StatedRecord, before: Material?, second: Material?, isFormed: Bool, number: UInt32? = nil) {
        (self.record, self.before, self.second, self.isFormed) = (record, before, second, isFormed)
        self.number = number ?? Self.made.wrappingAdd(1, ordering: .relaxed).newValue
    }

    public convenience init<Record: BitwiseCopyable>(_ record: MaterialRecord<Record>) { self.init(record.stated, before: nil, second: nil, isFormed: false) }

    public convenience init<Record: BitwiseCopyable>(_ record: Record, named name: String? = nil, _ members: MaterialMember<Record>...) {
        self.init(MaterialRecord(record, named: name, members))
    }

    public convenience init<Record: BitwiseCopyable>(_ type: Record.Type, preset: String, named name: String? = nil, _ members: MaterialMember<Record>...) {
        self.init(MaterialRecord(type, preset: preset, named: name, members))
    }

    // --- [COMPOSING]

    public func then(_ next: Material) -> Material { next.laid(on: self) }

    public func then<Record: BitwiseCopyable>(_ record: MaterialRecord<Record>) -> Material { then(Material(record)) }

    public func joined<Record: BitwiseCopyable>(with other: Material, by record: MaterialRecord<Record>) -> Material { Material(record.stated, before: self, second: other, isFormed: false) }

    public func weathered(by next: Material) -> Material { next.laid(on: Material(record, before: before, second: second, isFormed: true, number: number)) }

    private func laid(on body: Material) -> Material { Material(record, before: before?.laid(on: body) ?? body, second: second, isFormed: isFormed, number: number) }
}

public struct MaterialRecord<Record: BitwiseCopyable>: Sendable {
    let stated: StatedRecord

    public init(_ record: Record, named name: String? = nil, _ members: [MaterialMember<Record>] = []) {
        self.init(.bytes(withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }), named: name, members)
    }

    public init(_: Record.Type, preset: String, named name: String? = nil, _ members: [MaterialMember<Record>] = []) { self.init(.preset(preset), named: name, members) }

    private init(_ start: StatedRecord.Start, named name: String?, _ members: [MaterialMember<Record>]) {
        stated = StatedRecord(type: String(describing: Record.self), start: start, name: name, parts: members.map(\.part))
    }
}

public struct MaterialMember<Record: BitwiseCopyable>: Sendable {
    let part: StatedRecord.Part

    private init<Value>(_ content: StatedRecord.Content, at member: KeyPath<Record, Value>) {
        switch MemoryLayout<Record>.offset(of: member) {
        case let offset?: part = .member(.init(offset: offset, type: String(describing: Value.self), content: content))
        case nil: preconditionFailure("A record keeps no bytes of its own for \(member)")
        }
    }

    private init(_ control: FieldControl) { part = .control(control) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialMember {
    public static func set<Value: BitwiseCopyable>(_ value: Value, at member: KeyPath<Record, Value>) -> Self { Self(.bytes(withUnsafeBytes(of: value) { bytes in unsafe Data(bytes) }), at: member) }

    public static func part<Part: BitwiseCopyable>(_ part: MaterialRecord<Part>, at member: KeyPath<Record, Part>) -> Self { Self(.part(part.stated), at: member) }

    @safe public static func rows<Row: BitwiseCopyable>(_ rows: [MaterialRecord<Row>], at member: KeyPath<Record, UnsafePointer<Row>?>) -> Self { unsafe Self(.rows(rows.map(\.stated)), at: member) }

    @safe public static func rows<Row: BitwiseCopyable>(_ rows: [Row], at member: KeyPath<Record, UnsafePointer<Row>?>) -> Self {
        unsafe Self(.list(rows.withUnsafeBytes { bytes in unsafe Data(bytes) }, count: rows.count), at: member)
    }

    @safe public static func picture(_ picture: FieldPicture, at member: KeyPath<Record, field_picture_slot>) -> Self { unsafe Self(.picture(picture), at: member) }

    public static func field(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self { Self(.field(field), at: member) }

    public static func field(_ field: SurfaceField, at member: KeyPath<Record, UInt32>) -> Self { Self(.field(field.field), at: member) }

    public static func surface(_ surface: Material, at member: KeyPath<Record, UInt32>) -> Self { Self(.surface(surface.number), at: member) }

    @safe public static func response(_ response: FieldResponse, at member: KeyPath<Record, field_response>) -> Self { unsafe Self(.response(response), at: member) }

    @safe public static func guide(_ following: Following, over extent: SIMD2<Float> = .zero, at member: KeyPath<Record, material_guide>) -> Self {
        unsafe Self(.guide(following, extent: extent), at: member)
    }

    // --- [VARYING]

    public static func control(_ control: FieldControl) -> Self { Self(control) }

    public static func varying(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> Self { Self(FieldControl(member, following: following)) }

    public static func varying(
        _ member: KeyPath<Record, some FieldNumber>, following field: Field, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value, lane: field_lane = .x,
        reach: field_reach = .texel
    ) -> Self { varying(member, following: Following(field, at: knots, blend: blend, measure: measure, lane: lane, reach: reach)) }

    public static func varying(
        _ member: KeyPath<Record, some FieldNumber>, following field: SurfaceField, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value,
        lane: field_lane = .x, reach: field_reach = .texel
    ) -> Self { varying(member, following: field.field, at: knots, blend: blend, measure: measure, lane: lane, reach: reach) }
}

// --- [RECORDS]

struct StatedRecord: Sendable {
    enum Start: Sendable {
        case bytes(Data)
        case preset(String)
        case standing
    }

    indirect enum Content: Sendable {
        case bytes(Data)
        case field(Field)
        case surface(UInt32)
        case response(FieldResponse)
        case guide(Following, extent: SIMD2<Float>)
        case picture(FieldPicture)
        case list(Data, count: Int)
        case rows([StatedRecord])
        case part(StatedRecord)
    }

    struct Member: Sendable {
        let offset: Int
        let type: String
        let content: Content
    }

    enum Part: Sendable {
        case member(Member)
        case control(FieldControl)
    }

    let type: String
    let start: Start
    let name: String?
    let parts: [Part]
}

extension StatedRecord {
    init(_ record: AuthoredRecord) {
        let members = record.members.map { member in
            let content: Content =
                switch member.content {
                case .field(let field): .field(field)
                case .picture(let picture): .picture(picture)
                case .rows(let rows, let count): .list(rows, count: count)
                }
            return Part.member(Member(offset: member.offset, type: "", content: content))
        }
        self.init(type: record.name, start: .bytes(record.bytes), name: nil, parts: members + record.controls.map(Part.control))
    }
}
