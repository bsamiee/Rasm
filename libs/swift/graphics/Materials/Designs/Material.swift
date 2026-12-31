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
    let names: Set<String>

    public convenience init<Record: BitwiseCopyable>(_ record: MaterialRecord<Record>) { self.init(record.stated, before: nil, second: nil, isFormed: false) }
    public convenience init<Record: BitwiseCopyable>(_ record: Record, named name: String? = nil, _ members: MaterialMember<Record>...) { self.init(MaterialRecord(record, named: name, members)) }

    public convenience init<Record: BitwiseCopyable>(_ type: Record.Type, preset: String, named name: String? = nil, _ members: MaterialMember<Record>...) {
        self.init(MaterialRecord(type, preset: preset, named: name, members))
    }

    private init(_ record: StatedRecord, before: Material?, second: Material?, isFormed: Bool, number: UInt32? = nil) {
        (self.record, self.before, self.second, self.isFormed) = (record, before, second, isFormed)
        self.number = number ?? Self.made.wrappingAdd(1, ordering: .relaxed).newValue
        names = Set([record.name].compactMap(\.self)).union(before?.names ?? []).union(second?.names ?? [])
    }

    public func then(_ next: Material) -> Material { next.laid(on: self) }
    public func then<Record: BitwiseCopyable>(_ record: MaterialRecord<Record>) -> Material { then(Material(record)) }
    public func joined<Record: BitwiseCopyable>(with other: Material, by record: MaterialRecord<Record>) -> Material { Material(record.stated, before: self, second: other, isFormed: false) }
    public func weathered(by next: Material) -> Material { next.laid(on: Material(record, before: before, second: second, isFormed: true, number: number)) }

    private func laid(on body: Material) -> Material { Material(record, before: before?.laid(on: body) ?? body, second: second, isFormed: isFormed, number: number) }
}

public struct MaterialRecord<Record: BitwiseCopyable>: Sendable {
    let stated: StatedRecord

    public init(_ record: Record, named name: String? = nil, _ members: [MaterialMember<Record>] = [], stage: String? = nil, storage: RecordStorage<Record>? = nil) {
        let whole = AuthoredRecord(record, storage: storage)
        self.init(named: name, members, stage, storage) { statement throws(RenderingError) in try whole.stated(by: statement.parts) }
    }

    public init(_: Record.Type, preset: String, named name: String? = nil, _ members: [MaterialMember<Record>] = [], stage: String? = nil, storage: RecordStorage<Record>? = nil) {
        self.init(named: name, members, stage, storage) { _ in ["base": .string(preset)] }
    }

    private init(
        named name: String?, _ members: [MaterialMember<Record>], _ stage: String?, _ storage: RecordStorage<Record>?,
        from start: @escaping @Sendable (MaterialStatement) throws(RenderingError) -> [String: JSONValue]
    ) {
        let (type, layout) = (stage ?? String(describing: Record.self), storage?.layout ?? RecordLayout(of: Record.self))
        stated = StatedRecord(type: type, name: name) { statement, place, inputs throws(RenderingError) in
            let own = ["stage": JSONValue.string(type), "name": name.map(JSONValue.string)].compactMapValues(\.self).merging(inputs) { own, _ in own }
            let begun = MaterialDesign.Edit.write(place, JSONValue.object(try start(statement).merging(own) { _, own in own }))
            let changes = try members.map { member throws(RenderingError) in try member.edits(statement, place, layout) }
            return [begun] + changes.flatMap(\.self)
        }
    }
}

public struct MaterialMember<Record: BitwiseCopyable>: Sendable { let edits: @Sendable (MaterialStatement, _ place: String, RecordLayout) throws(RenderingError) -> [MaterialDesign.Edit] }

extension MaterialMember {
    private init(at member: PartialKeyPath<Record>, stating edits: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [MaterialDesign.Edit]) {
        let (offset, title) = (MemoryLayout<Record>.place(of: member), "\(member)")
        self.edits = { statement, place, layout throws(RenderingError) in
            let name = try RenderingError.require(offset.flatMap(layout.name(at:)), or: .refused(.init(.unfit, at: place, stating: "\(title) has no stored number")))
            return try edits(statement, "\(place).\(name)")
        }
    }

    private init(at member: PartialKeyPath<Record>, _ value: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> any Encodable & Sendable) {
        self.init(at: member, stating: { statement, place throws(RenderingError) in [.write(place, try value(statement, place))] })
    }

    // --- [FIXED]

    public static func set<Value: BitwiseCopyable>(_ value: Value, at member: KeyPath<Record, Value>) -> Self {
        let (offset, title) = (MemoryLayout<Record>.place(of: member), "\(member)")
        let bytes = withUnsafeBytes(of: value) { bytes in unsafe Data(bytes) }
        return Self { _, place, layout throws(RenderingError) in
            let start = try RenderingError.require(offset, or: .refused(.init(.unfit, at: place, stating: "\(title) has no stored number")))
            return try layout.numbers(in: bytes, at: start).map { number in .write("\(place).\(number.place)", number.value) }
        }
    }

    public static func part<Part: BitwiseCopyable>(_ part: MaterialRecord<Part>, at member: KeyPath<Record, Part>) -> Self {
        Self(at: member, stating: { [record = part.stated] statement, place throws(RenderingError) in try record.edits(statement, place, [:]) })
    }

    @safe public static func rows<Row: BitwiseCopyable>(_ rows: [MaterialRecord<Row>], at member: KeyPath<Record, UnsafePointer<Row>?>) -> Self {
        unsafe Self(
            at: member,
            stating: { [records = rows.map(\.stated)] statement, place throws(RenderingError) in
                let written = try records.enumerated().map { index, record throws(RenderingError) in try record.edits(statement, "\(place)[\(index)]", [:]) }
                return [.write(place, [String]())] + written.flatMap(\.self)
            })
    }

    @safe public static func rows<Row: BitwiseCopyable>(_ rows: [Row], at member: KeyPath<Record, UnsafePointer<Row>?>) -> Self { self.rows(rows.map { row in MaterialRecord(row) }, at: member) }

    @safe public static func picture(_ picture: FieldPicture, at member: KeyPath<Record, field_picture_slot>) -> Self {
        unsafe Self(at: member) { statement, place throws(RenderingError) in
            try RenderingError.require(picture.fileURL == nil || picture.region == nil, .unfit, at: place, stating: "A design links whole pages, and \(place) shows a part")
            return JSONValue.object(["path": .string(try statement.link(picture)), "page": .stated(Double(picture.page)), "content": picture.holds.stated])
        }
    }

    public static func field(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self { Self(at: member) { statement, _ throws(RenderingError) in try statement.parts.stated(field) } }
    public static func field(_ field: SurfaceField, at member: KeyPath<Record, UInt32>) -> Self { self.field(field.field, at: member) }

    public static func surface(_ surface: Material, at member: KeyPath<Record, UInt32>) -> Self {
        Self(at: member) { [number = surface.number] statement, place throws(RenderingError) in try statement.name(of: number, at: place) }
    }

    @safe public static func response(_ response: FieldResponse, at member: KeyPath<Record, field_response>) -> Self {
        unsafe Self(at: member) { statement, place throws(RenderingError) in JSONValue.object(response.stated(lanes: try statement.lanes(at: place), includingDefaults: true)) }
    }

    @safe public static func guide(_ following: Following, over extent: SIMD2<Float> = .zero, at member: KeyPath<Record, material_guide>) -> Self {
        unsafe Self(at: member) { statement, place throws(RenderingError) in
            let stated = try following.stated(by: statement.parts, lanes: statement.lanes(at: place), includingDefaults: true).filter { key, _ in !["reach", "follows"].contains(key) }
            return JSONValue.object(stated.merging(["extent": .array([.stated(extent.x), .stated(extent.y)])]) { _, extent in extent })
        }
    }

    // --- [VARYING]

    public static func varying(_ member: KeyPath<Record, some FieldNumber>, following: Following, storage: RecordStorage<Record>? = nil) -> Self {
        followed(.varying(member, following: following, storage: storage))
    }

    public static func varying<Rows: FieldRows>(
        _ member: KeyPath<Rows.Row, some FieldNumber>, ofRow index: Int, in rows: KeyPath<Record, Rows>, following: Following, storage: RecordStorage<Record>? = nil
    ) -> Self where Rows.Row: BitwiseCopyable { followed(.varying(member, ofRow: index, in: rows, following: following, storage: storage)) }

    public static func varying(
        _ member: KeyPath<Record, some FieldNumber>, following field: Field, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value, lane: field_lane = .x,
        reach: field_reach = .texel
    ) -> Self { varying(member, following: Following(field, at: knots, blend: blend, measure: measure, lane: lane, reach: reach)) }

    public static func varying(
        _ member: KeyPath<Record, some FieldNumber>, following field: SurfaceField, at knots: [FieldResponse.Knot], blend: field_blend = .smooth, measure: field_measure = .value,
        lane: field_lane = .x, reach: field_reach = .texel
    ) -> Self { varying(member, following: field.field, at: knots, blend: blend, measure: measure, lane: lane, reach: reach) }

    private static func followed(_ member: FieldMember<Record>) -> Self {
        Self { statement, place, layout throws(RenderingError) in
            let stated = try member.part.stated(by: statement.parts, includingDefaults: true)
            let path = try RenderingError.require(layout.path(of: member.part), or: .refused(.init(.unfit, at: place, stating: "\(place) has no such number to follow a field")))
            return [.write("\(place).\(path)", stated ?? JSONValue.null)]
        }
    }
}

struct StatedRecord: Sendable {
    let type: String
    let name: String?
    let edits: @Sendable (MaterialStatement, _ place: String, _ inputs: [String: JSONValue]) throws(RenderingError) -> [MaterialDesign.Edit]
}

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
    private var edits: [MaterialDesign.Edit] = []
    private var named: [MaterialDesign.Edit] = []
    private var standing: MaterialDesign?
    private var selection: (variant: String, design: MaterialDesign)?

    init(on design: MaterialDesign) { self.design = design }

    var parts: DesignParts {
        get throws(RenderingError) {
            switch opened {
            case let parts?: return parts
            case nil:
                let parts = try DesignParts(relativeTo: design.directory, within: design.content, holding: design.held)
                opened = parts
                return parts
            }
        }
    }

    // --- [REFERENCES]

    func link(_ picture: FieldPicture) throws(RenderingError) -> String {
        switch try parts.stated(picture)["path"] {
        case .string(let path)?: path
        default: throw .refused(.init(.unfit, stating: "A material design shows files, images and textures"))
        }
    }

    func resolved(_ field: JSONValue, at place: String) throws(RenderingError) -> JSONValue {
        switch field["surface"]?.stated.flatMap(UInt32.init(exactly:)) {
        case let number? where number > 0: field.stating(["surface": .string(try name(of: number, at: place))])
        default: field
        }
    }

    // --- [EDITS]

    func add(_ more: [MaterialDesign.Edit]) {
        (standing, selection) = (nil, nil)
        edits += more
    }

    func settled() throws(RenderingError) -> (edits: [MaterialDesign.Edit], pictures: [String: FieldPicture]) {
        let added = (opened?.added[Field.section] ?? [:]).sorted { one, other in one.key < other.key }
        let fields = try added.map { name, field throws(RenderingError) in MaterialDesign.Edit.write("fields.\(name)", try resolved(field, at: "fields.\(name)")) }
        return (edits + fields + named, opened?.held ?? design.held)
    }

    func made() throws(RenderingError) -> MaterialDesign {
        switch standing {
        case let held?: return held
        case nil:
            let (edits, pictures) = try settled()
            let made = try edits.isEmpty ? design : design.made(by: edits, holding: pictures)
            standing = made
            return made
        }
    }

    // --- [VARIANTS]

    func merged(_ keys: [String: JSONValue], at place: String) throws(RenderingError) -> MaterialDesign.Edit {
        switch MaterialDesign.scope(of: place) {
        case nil: return .write(place, JSONValue.object(keys))
        case (let variant, let path)?:
            let made = try made()
            let shown = try showing(variant, on: made)
            let edits = try made.content["variants"]?[variant]?["edits"]?.entries ?? [:]
            let own = shown.addresses(of: path).lazy.compactMap { key in edits[key].map { value in (key: key, value: value) } }.first
            let held: [String: JSONValue] =
                switch (own?.value, shown.members(at: path).last?.parameter.kind) {
                case (nil, _): [:]
                case (.object(let held)?, _): held
                case (let path?, .picture?): ["path": path]
                case (let knots?, .response?): ["knots": knots]
                case (.string(let field)?, _): ["field": .string(field)]
                case (let value?, .guide?): ["field": .null, "knots": .array([.array([.number(0), value])])]
                case (let value?, _): ["value": value]
                }
            return .write("variants.\(variant).\(own?.key ?? path)", JSONValue.object(held.merging(keys) { _, key in key }))
        }
    }

    private func shown(at place: String) throws(RenderingError) -> (design: MaterialDesign, path: String) {
        let made = try made()
        return switch MaterialDesign.scope(of: place) {
        case (let name, let path)?: (try showing(name, on: made), path)
        case nil: (made, place)
        }
    }

    private func showing(_ name: String, on root: MaterialDesign) throws(RenderingError) -> MaterialDesign {
        switch selection {
        case let held? where held.variant == name: return held.design
        default:
            let shown = try root.variants.contains { variant in variant.name == name } ? root.showing(variant: name) : root
            selection = (name, shown)
            return shown
        }
    }

    // --- [CONTROLS]

    func lanes(at place: String) throws(RenderingError) -> Int {
        let own = laid.values.filter { stage in place.hasPrefix("\(stage.place).") }.max { one, other in one.place.count < other.place.count }
        func current() throws(RenderingError) -> (parameter: MaterialLibrary.Parameter, indices: [Int])? {
            let (design, path) = try shown(at: place)
            return design.members(at: path).last
        }
        let member =
            switch own {
            case let stage?: design.library.storage.members(along: place.dropFirst(stage.place.count + 1), of: stage.type)?.last
            case nil: try current()
            }
        return member.map { parameter, indices in indices.count > (parameter.count > 0 ? 1 : 0) ? 1 : max(1, parameter.lanes) } ?? 1
    }

    func holdsFollower(at place: String) throws(RenderingError) -> Bool {
        let (shown, path) = try shown(at: place)
        switch shown.control(at: path) {
        case let whole?: return whole.following.contains { source in source.isHeld && source.lanes == 0..<max(1, whole.parameter.lanes) }
        case nil:
            return path.lastIndex(of: "[").flatMap { start in
                Int(path[start...].dropFirst().dropLast()).flatMap { lane in
                    shown.control(at: String(path[..<start]))?.following.contains { source in source.isHeld && source.lanes.count == 1 && source.lanes.lowerBound == lane }
                }
            } ?? false
        }
    }

    // --- [STAGES]

    func edits(of material: Material) throws(RenderingError) -> [MaterialDesign.Edit] {
        let bodies = bodies(of: material)
        let formed = bodies.firstIndex(where: \.isFormed).map { index in index + 1 } ?? bodies.count
        taken.formUnion(material.names)
        return try stages(bodies) { index in index < formed ? "formed[\(index)]" : "weathered[\(index - formed)]" }
    }

    func name(of number: UInt32, at place: String) throws(RenderingError) -> String {
        switch latest[number] {
        case let body?: return try name(of: body, at: place)
        case nil: throw .refused(RenderingError.Refusal(.unknown, at: place, stating: "\(place) names a surface its stage does not stand on"))
        }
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
