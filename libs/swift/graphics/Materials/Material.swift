internal import Encoding
internal import Foundation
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

    public convenience init<Record: BitwiseCopyable>(_ record: Record, named name: String? = nil, _ members: MaterialMember<Record>...) { self.init(MaterialRecord(record, named: name, members)) }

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

struct StatedRecord: Sendable {
    let type: String
    let name: String?
    let edits: @Sendable (MaterialStatement, _ place: String, _ inputs: [String: JSONValue]) throws(RenderingError) -> [MaterialDesign.Edit]
}

public struct MaterialRecord<Record: BitwiseCopyable>: Sendable {
    let stated: StatedRecord

    public init(_ record: Record, named name: String? = nil, _ members: [MaterialMember<Record>] = []) {
        let whole = AuthoredRecord(record)
        self.init(named: name, members) { statement throws(RenderingError) in try whole.stated(by: statement.parts) }
    }

    public init(_: Record.Type, preset: String, named name: String? = nil, _ members: [MaterialMember<Record>] = []) { self.init(named: name, members) { _ in ["base": .string(preset)] } }

    private init(named name: String?, _ members: [MaterialMember<Record>], from start: @escaping @Sendable (MaterialStatement) throws(RenderingError) -> [String: JSONValue]) {
        let type = String(describing: Record.self)
        stated = StatedRecord(type: type, name: name) { statement, place, inputs throws(RenderingError) in
            let own = ["stage": JSONValue.string(type), "name": name.map(JSONValue.string)].compactMapValues(\.self).merging(inputs) { own, _ in own }
            let begun = MaterialDesign.Edit.write(place, JSONValue.object(try start(statement).merging(own) { _, own in own }))
            let changes = try members.map { member throws(RenderingError) in try member.edits(statement, place) }
            return [begun] + changes.flatMap(\.self)
        }
    }
}

public struct MaterialMember<Record: BitwiseCopyable>: Sendable {
    let edits: @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [MaterialDesign.Edit]

    private init(edits: @escaping @Sendable (MaterialStatement, String) throws(RenderingError) -> [MaterialDesign.Edit]) { self.edits = edits }

    private init<Value>(at member: KeyPath<Record, Value>, _ edits: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [MaterialDesign.Edit]) {
        switch RecordLayout(of: Record.self).name(at: MemoryLayout<Record>.place(of: member)) {
        case let name?: self.edits = { statement, place throws(RenderingError) in try edits(statement, "\(place).\(name)") }
        case nil: preconditionFailure("A design has no name for \(member)")
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialMember {
    public static func set<Value: BitwiseCopyable>(_ value: Value, at member: KeyPath<Record, Value>) -> Self {
        let bytes = withUnsafeBytes(of: value) { bytes in unsafe Data(bytes) }
        let numbers = RecordLayout(of: Record.self).numbers(in: bytes, at: MemoryLayout<Record>.place(of: member))
        return Self { _, place in numbers.map { number in .write("\(place).\(number.place)", number.value) } }
    }

    public static func part<Part: BitwiseCopyable>(_ part: MaterialRecord<Part>, at member: KeyPath<Record, Part>) -> Self {
        Self(at: member) { statement, place throws(RenderingError) in try part.stated.edits(statement, place, [:]) }
    }

    @safe public static func rows<Row: BitwiseCopyable>(_ rows: [MaterialRecord<Row>], at member: KeyPath<Record, UnsafePointer<Row>?>) -> Self {
        unsafe Self(at: member) { statement, place throws(RenderingError) in
            let written = try rows.enumerated().map { index, row throws(RenderingError) in try row.stated.edits(statement, "\(place)[\(index)]", [:]) }
            return [.write(place, [String]())] + written.flatMap(\.self)
        }
    }

    @safe public static func rows<Row: BitwiseCopyable>(_ rows: [Row], at member: KeyPath<Record, UnsafePointer<Row>?>) -> Self { self.rows(rows.map { row in MaterialRecord(row) }, at: member) }

    @safe public static func picture(_ picture: FieldPicture, at member: KeyPath<Record, field_picture_slot>) -> Self {
        unsafe Self(at: member) { statement, place throws(RenderingError) in [.write(place, try statement.parts.stated(picture))] }
    }

    public static func field(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self {
        Self(at: member) { statement, place throws(RenderingError) in [.write(place, try statement.parts.stated(field))] }
    }

    public static func field(_ field: SurfaceField, at member: KeyPath<Record, UInt32>) -> Self { self.field(field.field, at: member) }

    public static func surface(_ surface: Material, at member: KeyPath<Record, UInt32>) -> Self {
        Self(at: member) { [number = surface.number] statement, place throws(RenderingError) in [.write(place, try statement.name(of: number, at: place))] }
    }

    @safe public static func response(_ response: FieldResponse, at member: KeyPath<Record, field_response>) -> Self {
        unsafe Self(at: member) { statement, place in [.write(place, JSONValue.object(response.stated(lanes: statement.lanes(at: place))))] }
    }

    @safe public static func guide(_ following: Following, over extent: SIMD2<Float> = .zero, at member: KeyPath<Record, material_guide>) -> Self {
        unsafe Self(at: member) { statement, place throws(RenderingError) in
            let stated = try following.stated(by: statement.parts, lanes: statement.lanes(at: place)).filter { key, _ in key != "reach" }
            return [.write(place, JSONValue.object(stated.merging(["extent": .array([.stated(extent.x), .stated(extent.y)])]) { _, extent in extent }))]
        }
    }

    // --- [VARYING]

    private static func followed(_ member: FieldMember<Record>) -> Self {
        let path = RecordLayout(of: Record.self).path(of: member.part) ?? ""
        return Self { statement, place throws(RenderingError) in [.write("\(place).\(path)", try member.part.stated(by: statement.parts) ?? JSONValue.null)] }
    }

    public static func varying(_ member: KeyPath<Record, some FieldNumber>, following: Following) -> Self { followed(.varying(member, following: following)) }

    public static func varying<Rows: FieldRows>(_ member: KeyPath<Rows.Row, some FieldNumber>, ofRow index: Int, in rows: KeyPath<Record, Rows>, following: Following) -> Self {
        followed(.varying(member, ofRow: index, in: rows, following: following))
    }

    public static func varying(
        _ member: KeyPath<Record, some FieldNumber>, following field: Field, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value, lane: field_lane = .x,
        reach: field_reach = .texel
    ) -> Self { varying(member, following: Following(field, at: knots, blend: blend, measure: measure, lane: lane, reach: reach)) }

    public static func varying(
        _ member: KeyPath<Record, some FieldNumber>, following field: SurfaceField, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value,
        lane: field_lane = .x, reach: field_reach = .texel
    ) -> Self { varying(member, following: field.field, at: knots, blend: blend, measure: measure, lane: lane, reach: reach) }
}

// --- [STATING] -------------------------------------------------------------------------

final class MaterialStatement {
    private struct Stage {
        let place: String
        let type: String
        var name: String?
    }

    let design: MaterialDesign
    private lazy var taken = Set((design.steps + design.fields).compactMap(\.name))
    private var opened: DesignParts?
    private var laid: [ObjectIdentifier: Stage] = [:]
    private var latest: [UInt32: ObjectIdentifier] = [:]
    private var named: [MaterialDesign.Edit] = []

    init(on design: MaterialDesign) { self.design = design }

    var parts: DesignParts {
        let content = opened == nil ? try? JSONDecoder().decode(JSONValue.self, from: Data(design.text.utf8)) : nil
        let parts = opened ?? DesignParts(relativeTo: design.directory, within: content ?? .object([:]), holding: design.held)
        opened = parts
        return parts
    }

    func lanes(at place: String) -> Int {
        let bare = place.hasPrefix("variants.") ? place.split(separator: ".", maxSplits: 2).last.map(String.init) ?? place : place
        let standing = (design.steps + design.fields).flatMap { step -> [(start: String, stage: String)] in
            [step.place, step.name].compactMap(\.self).map { start in (start: start, stage: step.stage.name) }
        }
        let stated: [(start: String, stage: String)] = laid.values.map { stage in (start: stage.place, stage: stage.type) }
        let stage = (stated + standing).filter { stage in bare.hasPrefix("\(stage.start).") }.max { one, other in one.start.count < other.start.count }
        return max(1, stage.flatMap { stage in design.library.parameters(along: bare.dropFirst(stage.start.count), of: stage.stage).last?.parameter.lanes } ?? 1)
    }

    func resolved(_ field: JSONValue, at place: String) throws(RenderingError) -> JSONValue {
        switch (field.entries, field["surface"]?.stated) {
        case (let entries?, let number?): .object(entries.merging(["surface": .string(try name(of: UInt32(number), at: place))]) { _, name in name })
        case (_, _): field
        }
    }

    func settled(_ own: [MaterialDesign.Edit]) throws(RenderingError) -> (edits: [MaterialDesign.Edit], pictures: [String: FieldPicture]) {
        let added = (opened?.added[Field.section] ?? [:]).sorted { one, other in one.key < other.key }
        let fields = try added.map { name, field throws(RenderingError) in MaterialDesign.Edit.write("fields.\(name)", try resolved(field, at: "fields.\(name)")) }
        return (own + fields + named, opened?.held ?? design.held)
    }

    // --- [STAGES]

    func edits(of material: Material) throws(RenderingError) -> [MaterialDesign.Edit] {
        let bodies = bodies(of: material)
        let formed = bodies.firstIndex(where: \.isFormed).map { index in index + 1 } ?? bodies.count
        return try stages(bodies) { index in index < formed ? "formed[\(index)]" : "weathered[\(index - formed)]" }
    }

    private func bodies(of material: Material) -> [Material] { sequence(first: material, next: \.before).prefix { body in laid[ObjectIdentifier(body)] == nil }.reversed() }

    private func stages(_ bodies: [Material], at place: (Int) -> String) throws(RenderingError) -> [MaterialDesign.Edit] {
        try bodies.enumerated().map { index, body throws(RenderingError) in try stage(body, at: place(index), on: index == 0 ? body.before : nil) }.flatMap(\.self)
    }

    private func stage(_ material: Material, at place: String, on start: Material?) throws(RenderingError) -> [MaterialDesign.Edit] {
        let added = material.second.map(bodies(of:)) ?? []
        let on = try start.map { start throws(RenderingError) in JSONValue.string(try name(of: ObjectIdentifier(start), at: place)) }
        let with = try material.second.map { second throws(RenderingError) in added.isEmpty ? JSONValue.string(try name(of: ObjectIdentifier(second), at: place)) : .array([]) }
        laid[ObjectIdentifier(material)] = Stage(place: place, type: material.record.type, name: material.record.name)
        let joined = try stages(added) { index in "\(place).with[\(index)]" }
        let own = try material.record.edits(self, place, ["on": on, "with": with].compactMapValues(\.self))
        latest[material.number] = ObjectIdentifier(material)
        return own + joined
    }

    func name(of number: UInt32, at place: String) throws(RenderingError) -> String {
        switch latest[number] {
        case let body?: return try name(of: body, at: place)
        case nil: throw .refused(RenderingError.Refusal(.unknown, at: place, stating: "\(place) names a surface its stage does not stand on"))
        }
    }

    private func name(of body: ObjectIdentifier, at place: String) throws(RenderingError) -> String {
        switch (laid[body], laid[body]?.name) {
        case (nil, _): throw .refused(RenderingError.Refusal(.unknown, at: place, stating: "\(place) names a surface its stage does not stand on"))
        case (_, let name?): return name
        case (let stage?, nil):
            let stem = stage.type.split(separator: "_", maxSplits: 1).last.map(String.init) ?? stage.type
            let name = (1...).lazy.map { count in "\(stem)_\(count)" }.first { [taken] name in !taken.contains(name) } ?? stem
            taken.insert(name)
            laid[body]?.name = name
            named.append(.write("\(stage.place).name", name))
            return name
        }
    }
}
