internal import Algorithms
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

    public convenience init<Record: BitwiseCopyable>(_ record: MaterialRecord<Record>) { self.init(record.stated, before: nil, second: nil, isFormed: false) }
    public convenience init<Record: BitwiseCopyable>(_ record: Record, named name: String? = nil, _ members: MaterialMember<Record>...) { self.init(MaterialRecord(record, named: name, members)) }

    public convenience init<Record: BitwiseCopyable>(_ type: Record.Type, preset: String, named name: String? = nil, _ members: MaterialMember<Record>...) {
        self.init(MaterialRecord(type, preset: preset, named: name, members))
    }

    private init(_ record: StatedRecord, before: Material?, second: Material?, isFormed: Bool, number: UInt32? = nil) {
        (self.record, self.before, self.second, self.isFormed) = (record, before, second, isFormed)
        self.number = number ?? Self.made.wrappingAdd(1, ordering: .relaxed).newValue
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
        return Self { statement, place, layout throws(RenderingError) in
            let start = try RenderingError.require(offset, or: .refused(.init(.unfit, at: place, stating: "\(title) has no stored number")))
            return try layout.numbers(in: bytes, at: start).map { number throws(RenderingError) in
                try statement.merged(["value": number.value, "follows": .bool(false)], at: "\(place).\(number.place)")
            }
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

    @safe public static func picture(_ picture: FieldPicture, at member: KeyPath<Record, field_picture_slot>) -> Self { Self.picture(picture, layer: nil, at: member) }

    @safe public static func picture(_ picture: FieldPicture, layer: String?, at member: KeyPath<Record, field_picture_slot>) -> Self {
        unsafe Self(at: member, stating: { statement, place throws(RenderingError) in [try statement.merged(statement.picture(picture, layer: layer, at: place), at: place)] })
    }

    public static func field(_ field: Field, at member: KeyPath<Record, UInt32>) -> Self { Self(at: member) { statement, _ throws(RenderingError) in try statement.parts.stated(field) } }

    public static func surface(_ surface: Material, at member: KeyPath<Record, UInt32>) -> Self {
        Self(at: member) { [number = surface.number] statement, place throws(RenderingError) in try statement.name(of: number, at: place) }
    }

    @safe public static func response(_ response: FieldResponse, at member: KeyPath<Record, field_response>) -> Self {
        unsafe Self(at: member, stating: { statement, place throws(RenderingError) in [try statement.merged(response.stated(lanes: statement.lanes(at: place), includingDefaults: true), at: place)] })
    }

    @safe public static func guide(_ following: Following, over extent: SIMD2<Float> = .zero, at member: KeyPath<Record, material_guide>) -> Self {
        unsafe Self(
            at: member,
            stating: { statement, place throws(RenderingError) in
                let stated = try following.stated(by: statement.parts, lanes: statement.lanes(at: place), includingDefaults: true).filter { key, _ in !["reach", "follows"].contains(key) }
                return [try statement.merged(stated.merging(["extent": .array([.stated(extent.x), .stated(extent.y)])]) { _, extent in extent }, at: place)]
            })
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

    private static func followed(_ member: FieldMember<Record>) -> Self {
        Self { statement, place, layout throws(RenderingError) in
            let stated = try member.part.stated(by: statement.parts, includingDefaults: true)
            let path = try RenderingError.require(layout.path(of: member.part), or: .refused(.init(.unfit, at: place, stating: "\(place) has no such number to follow a field")))
            let address = "\(place).\(path)"
            return switch stated?.entries {
            case let keys?: [try statement.merged(keys, at: address)]
            case nil: [.write(address, stated ?? JSONValue.null)]
            }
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

    private(set) var design: MaterialDesign
    private lazy var taken = Set((design.steps + design.fields).compactMap(\.name))
    private var opened: DesignParts?
    private var laid: [ObjectIdentifier: Stage] = [:]
    private var latest: [UInt32: ObjectIdentifier] = [:]
    private var edits: [MaterialDesign.Edit] = []
    private var named: [MaterialDesign.Edit] = []
    private var written: Set<String> = []
    private var selection: (variant: String, design: MaterialDesign)?

    init(on design: MaterialDesign) { self.design = design }

    var parts: DesignParts {
        get throws(RenderingError) { try opened.cached { () throws(RenderingError) in try DesignParts(relativeTo: design.directory, within: design.content, holding: design.held) } }
    }

    // --- [REFERENCES]

    static func page(_ page: Int, at place: String) throws(RenderingError) -> JSONValue {
        try RenderingError.require(page >= 0 && Int32(exactly: page) != nil, .unfit, at: "\(place).page", stating: "\(page) is no page number")
        return .integer(Int128(page))
    }

    func picture(_ picture: FieldPicture, layer: String?, at place: String) throws(RenderingError) -> [String: JSONValue] {
        try RenderingError.require(picture.fileURL == nil || picture.region == nil, .unfit, at: place, stating: "A design links whole pages, and \(place) shows a part")
        let page = try Self.page(picture.page, at: place)
        let stated: [String: JSONValue?] = ["path": .string(try link(picture)), "page": page, "content": picture.holds.stated, "layer": layer.map(JSONValue.string)]
        return stated.compactMapValues(\.self)
    }

    func link(_ picture: FieldPicture) throws(RenderingError) -> String {
        switch try parts.stated(picture)["path"] {
        case .string(let path)?: path
        default: throw .refused(.init(.unfit, stating: "A material design shows files, images and textures"))
        }
    }

    func resolved(_ field: JSONValue, at place: String) throws(RenderingError) -> JSONValue {
        let pages = field.entries?.compactMapKeyedValues { _, member in member["path"] == nil ? nil : member["page"] }
        try pages?.forEach { key, page throws(RenderingError) in
            let number = try RenderingError.require(page.whole(as: Int.self), or: .refused(.init(.unfit, at: "\(place).\(key).page", stating: "\(page.text) is no page number")))
            _ = try Self.page(number, at: "\(place).\(key)")
        }
        switch field["surface"] {
        case nil, .string?, .null?: return field
        case let surface?:
            let number = try RenderingError.require(surface.whole(as: UInt32.self), or: .refused(.init(.unfit, at: "\(place).surface", stating: "\(surface.text) is no surface number")))
            return try number == 0 ? field : field.stating(["surface": .string(name(of: number, at: place))])
        }
    }

    // --- [EDITS]

    func add(_ more: [MaterialDesign.Edit]) {
        selection = nil
        edits += more
    }

    func settled() throws(RenderingError) -> (edits: [MaterialDesign.Edit], pictures: [String: FieldPicture]) {
        let added = (opened?.added[Field.section] ?? [:]).filter { name, _ in !written.contains(name) }.sorted { one, other in one.key < other.key }
        let fields = try added.map { name, field throws(RenderingError) in MaterialDesign.Edit.write("fields.\(name)", try resolved(field, at: "fields.\(name)")) }
        return (edits + fields + named, opened?.held ?? design.held)
    }

    func made() throws(RenderingError) -> MaterialDesign {
        switch edits.first {
        case nil: return design
        case .some:
            let (changes, pictures) = try settled()
            design = try design.made(by: changes, holding: pictures)
            edits.removeAll(keepingCapacity: true)
            named.removeAll(keepingCapacity: true)
            written.formUnion((opened?.added[Field.section] ?? [:]).keys)
            return design
        }
    }

    // --- [VARIANTS]

    func restoring(_ members: [String], at place: String) throws(RenderingError) -> [MaterialDesign.Edit] {
        switch MaterialDesign.scope(of: place) {
        case nil: return members.map { member in .restore("\(place).\(member)") }
        case (let variant, let path)?:
            let made = try made()
            let keys = try made.content["variants"]?[variant]?["edits"]?.entries ?? [:]
            let aliases = try showing(variant, on: made).addresses(of: path)
            return aliases.flatMap { alias in
                let root = "variants.\(variant).\(alias)"
                let stated = members.compactMap { member in keys["\(alias).\(member)"].map { _ in MaterialDesign.Edit.restore("\(root).\(member)") } }
                let nested = keys[alias]?.entries ?? [:]
                let kept = nested.filter { name, _ in !members.contains(name) }
                return nested.count == kept.count ? stated : stated + [kept.isEmpty ? .restore(root) : .write(root, kept)]
            }
        }
    }

    func merged(_ keys: [String: JSONValue], at place: String) throws(RenderingError) -> MaterialDesign.Edit {
        switch MaterialDesign.scope(of: place) {
        case nil: return .write(place, JSONValue.object(keys))
        case (let variant, let path)?:
            let made = try made()
            let shown = try showing(variant, on: made)
            let edits = try made.content["variants"]?[variant]?["edits"]?.entries ?? [:]
            let addresses = shown.addresses(of: path)
            let own = edits[path].map { value in (key: path, value: value) } ?? addresses.firstNonNil { key in edits[key].map { value in (key: key, value: value) } }
            let held: [String: JSONValue] =
                switch (own?.value, shown.members(at: path).last?.parameter.kind) {
                case (nil, _): [:]
                case (.object(let held)?, _): held
                case (let path?, .picture?): ["path": path]
                case (let knots?, .response?): ["knots": knots]
                case (let value?, .choice?), (let value?, .entry?), (let value?, .surface?): ["value": value]
                case (.string(let field)?, _): ["field": .string(field)]
                case (let value?, .guide?): ["field": .null, "knots": .array([.array([.integer(0), value])])]
                case (let value?, _): ["value": value]
                }
            let children = keys.mapKeyedValues { key, _ in addresses.map { address in "\(address).\(key)" }.filter { address in edits[address] != nil } }
            let added = keys.filter { key, _ in held[key] != nil || children[key]?.isEmpty == true }
            let current = held.merging(added) { _, value in value }
            let parents: [String: JSONValue] = current.isEmpty ? [:] : [own?.key ?? path: .object(current)]
            let repeated = keys.flatMap { key, value in (children[key] ?? []).map { address in (address, value) } }
            return .write("variants.\(variant)", parents.merging(repeated) { _, child in child })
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

    func nextRow(at place: String) throws(RenderingError) -> String {
        switch MaterialDesign.scope(of: place) {
        case nil: return "\(place)[]"
        case .some:
            let (shown, path) = try shown(at: place)
            return switch shown.control(at: path)?.value {
            case .rows(let rows)?: "\(place)[\(rows.count)]"
            default: "\(place)[]"
            }
        }
    }

    func lanes(at place: String) throws(RenderingError) -> Int {
        let own = laid.values.lazy.filter { stage in place.hasPrefix("\(stage.place).") }.max { one, other in one.place.count < other.place.count }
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
        switch shown.members(at: path).last {
        case (let parameter, let indices)?:
            let lane = indices.dropFirst(parameter.count > 0 ? 1 : 0).first
            let address = lane.flatMap { _ in path.lastIndex(of: "[") }.map { bracket in String(path[..<bracket]) } ?? path
            let lanes = lane.map { lane in lane..<(lane + 1) } ?? 0..<max(1, parameter.lanes)
            return shown.control(at: address)?.following.contains { source in source.isHeld && source.lanes == lanes } == true
        case nil: return false
        }
    }

    // --- [STAGES]

    func edits(of material: Material) throws(RenderingError) -> [MaterialDesign.Edit] {
        let bodies = bodies(of: material)
        let formed = bodies.firstIndex(where: \.isFormed).map { index in index + 1 } ?? bodies.count
        var reserved: Set<ObjectIdentifier> = []
        func reserve(_ material: Material) {
            let path = sequence(first: material, next: \.before).prefix { body in reserved.insert(ObjectIdentifier(body)).inserted }
            taken.formUnion(path.compactMap(\.record.name))
            path.compactMap(\.second).forEach(reserve)
        }
        reserve(material)
        return try stages(bodies) { index in index < formed ? "formed[\(index)]" : "weathered[\(index - formed)]" }
    }

    func name(of number: UInt32, at place: String) throws(RenderingError) -> String { try name(of: latest[number], at: place) }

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

    private func name(of body: ObjectIdentifier?, at place: String) throws(RenderingError) -> String {
        let target = body.flatMap { key in laid[key].map { stage in (key, stage) } }
        let (body, stage) = try RenderingError.require(target, or: .refused(.init(.unknown, at: place, stating: "\(place) names a surface its stage does not stand on")))
        switch stage.name {
        case let name?: return name
        case nil:
            let stem = stage.type.split(separator: "_", maxSplits: 1).last.map(String.init) ?? stage.type
            let name = (1...).lazy.map { count in "\(stem)_\(count)" }.first { [taken] name in !taken.contains(name) } ?? stem
            taken.insert(name)
            laid[body]?.name = name
            named.append(.write("\(stage.place).name", name))
            return name
        }
    }
}
