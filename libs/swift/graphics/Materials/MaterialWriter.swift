internal import Encoding
internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

final class MaterialWriter {
    private struct Reading: Hashable {
        let field: Field
        let names: [String]
    }

    private let library: MaterialLibrary
    private let named: () -> [String]
    private lazy var taken = Set(named())
    private var placed: [ObjectIdentifier: (place: String, name: String?)] = [:]
    private var reached: [ObjectIdentifier: [UInt32: Material]] = [:]
    private var fields: [Reading: String] = [:]
    private var shared: [MaterialDesign.Edit] = []
    private(set) var pictures: [String: FieldPicture] = [:]

    init(in library: MaterialLibrary, beside named: @escaping () -> [String] = { [] }) { (self.library, self.named) = (library, named) }

    // --- [WHOLE]

    func edits(of material: Material) throws(RenderingError) -> [MaterialDesign.Edit] {
        let bodies = bodies(of: material)
        let formed = bodies.firstIndex(where: \.isFormed).map { index in index + 1 } ?? bodies.count
        return try gathered { () throws(RenderingError) in
            try laid(bodies) { index in index < formed ? "formed[\(index)]" : "weathered[\(index - formed)]" }
        }
    }

    func edits(of record: StatedRecord, at place: String) throws(RenderingError) -> [MaterialDesign.Edit] {
        try gathered { () throws(RenderingError) in try changes(record, at: place, off: [:]) }
    }

    func edits(of field: Field, at place: String) throws(RenderingError) -> [MaterialDesign.Edit] {
        try gathered { () throws(RenderingError) in try stated(StatedRecord(field.record), at: place, off: [:]) }
    }

    private func gathered(_ write: () throws(RenderingError) -> [MaterialDesign.Edit]) throws(RenderingError) -> [MaterialDesign.Edit] {
        shared = []
        let own = try write()
        return own + shared
    }

    // --- [STAGES]

    private func bodies(of material: Material) -> [Material] { sequence(first: material, next: \.before).prefix { body in placed[ObjectIdentifier(body)] == nil }.reversed() }

    private func laid(_ bodies: [Material], at place: (Int) -> String) throws(RenderingError) -> [MaterialDesign.Edit] {
        try bodies.enumerated().map { index, body throws(RenderingError) in try stage(body, at: place(index), on: index == 0 ? body.before : nil) }.flatMap(\.self)
    }

    private func stage(_ material: Material, at place: String, on start: Material?) throws(RenderingError) -> [MaterialDesign.Edit] {
        let added = material.second.map(bodies(of:)) ?? []
        let branch: JSONValue? = material.second.map { second in added.isEmpty ? .string(name(of: second)) : .array([]) }
        let inputs = ["on": start.map { start in JSONValue.string(name(of: start)) }, "with": branch].compactMapValues(\.self)
        placed[ObjectIdentifier(material)] = (place, material.record.name)
        let joined = try laid(added) { index in "\(place).with[\(index)]" }
        let surfaces: [UInt32: Material] = [material.before, material.second].compactMap(\.self).reduce(into: [:]) { held, body in
            held.merge(reached[ObjectIdentifier(body)] ?? [:]) { nearest, _ in nearest }
        }
        reached[ObjectIdentifier(material)] = surfaces.merging([material.number: material]) { _, nearest in nearest }
        let taking = inputs.isEmpty ? [] : [MaterialDesign.Edit.write(place, inputs)]
        return try [beginning(of: material.record, at: place)] + taking + joined + changes(material.record, at: place, off: surfaces)
    }

    private func name(of material: Material) -> String {
        let held = placed[ObjectIdentifier(material)]
        switch held?.name {
        case let name?: return name
        case nil:
            let name = unused(material.record.type)
            placed[ObjectIdentifier(material)]?.name = name
            shared += held.map { held in [MaterialDesign.Edit.write("\(held.place).name", name)] } ?? []
            return name
        }
    }

    private func name(of number: UInt32, among surfaces: [UInt32: Material], at place: String) throws(RenderingError) -> String {
        switch surfaces[number] {
        case let material?: return name(of: material)
        case nil: throw .refused(RenderingError.Refusal(.unknown, at: place, stating: "\(place) names a surface its stage does not stand on"))
        }
    }

    private func unused(_ type: String) -> String {
        let stem = type.split(separator: "_", maxSplits: 1).last.map(String.init) ?? type
        let name = (1...).lazy.map { count in "\(stem)_\(count)" }.first { [taken] name in !taken.contains(name) } ?? stem
        taken.insert(name)
        return name
    }

    // --- [FIELDS]

    private func name(of field: Field, off surfaces: [UInt32: Material]) throws(RenderingError) -> String {
        let record = field.record
        let surface = try surface(readBy: record, off: surfaces)
        let reads = try (record.fields + record.controls.map(\.following.field)).map { read throws(RenderingError) in try name(of: read, off: surfaces) }
        let reading = Reading(field: field, names: reads + (surface.map { surface in [surface.name] } ?? []))
        switch fields[reading] {
        case let known?: return known
        case nil:
            let name = unused(record.name)
            fields[reading] = name
            let place = "fields.\(name)"
            shared += try stated(StatedRecord(record), at: place, off: surfaces)
            shared += surface.map { surface in [MaterialDesign.Edit.write("\(place).\(surface.member)", surface.name)] } ?? []
            return name
        }
    }

    private func surface(readBy record: AuthoredRecord, off surfaces: [UInt32: Material]) throws(RenderingError) -> (member: String, name: String)? {
        let member = library.stages[record.name]?.parameters.values.first { parameter in parameter.kind == .surface }
        return try member.flatMap { member throws(RenderingError) -> (member: String, name: String)? in
            let number = unsafe record.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(fromByteOffset: member.offset, as: UInt32.self) }
            return try number == 0 ? nil : (member.name, name(of: number, among: surfaces, at: "\(record.name).\(member.name)"))
        }
    }

    // --- [RECORDS]

    private func beginning(of record: StatedRecord, at place: String) -> MaterialDesign.Edit {
        switch record.start {
        case .standing: .write(place, [String: String]())
        case .preset(let preset): .write(place, ["stage": record.type, "base": preset, "name": record.name].compactMapValues(\.self))
        case .bytes(let bytes): .record(place, PlainRecord(type: record.type, bytes: bytes, lists: record.lists, name: record.name))
        }
    }

    private func stated(_ record: StatedRecord, at place: String, off surfaces: [UInt32: Material]) throws(RenderingError) -> [MaterialDesign.Edit] {
        try [beginning(of: record, at: place)] + changes(record, at: place, off: surfaces)
    }

    private func changes(_ record: StatedRecord, at place: String, off surfaces: [UInt32: Material]) throws(RenderingError) -> [MaterialDesign.Edit] {
        try record.parts.map { part throws(RenderingError) -> [MaterialDesign.Edit] in
            switch part {
            case .member(let member): try change(member, of: record, at: place, off: surfaces)
            case .control(let control): try change(control, of: record.type, at: place, off: surfaces)
            }
        }.flatMap(\.self)
    }

    private func change(_ member: StatedRecord.Member, of record: StatedRecord, at place: String, off surfaces: [UInt32: Material]) throws(RenderingError) -> [MaterialDesign.Edit] {
        let size =
            switch member.content {
            case .bytes(let bytes): bytes.count
            case .field, .surface, .response, .guide, .picture, .list, .rows, .part: Int.max
            }
        let (path, parameter) = try location(of: member.offset, spanning: size, holding: member.type, in: record.type)
        let at = "\(place).\(path)"
        let lanes = max(1, parameter.lanes)
        switch member.content {
        case .part(let part): return try stated(part, at: at, off: surfaces)
        case .rows(let rows):
            let written = try rows.enumerated().map { index, row throws(RenderingError) in try stated(row, at: "\(at)[\(index)]", off: surfaces) }
            return [.write(at, [String]())] + written.flatMap(\.self)
        case .list(let rows, let count):
            let (type, stride) = (parameter.part ?? "", rows.count / max(1, count))
            let written = (0..<count).map { index in
                MaterialDesign.Edit.record("\(at)[\(index)]", PlainRecord(type: type, bytes: Data(rows.dropFirst(index * stride).prefix(stride))))
            }
            return record.isPlain ? [] : [.write(at, [String]())] + written
        case .bytes(let bytes) where parameter.kind == .part: return [.record(at, PlainRecord(type: member.type, bytes: bytes))]
        case .bytes(let bytes):
            let numbers = unsafe bytes.withUnsafeBytes { held in unsafe parameter.numbers(at: held.baseAddress, count: held.count / parameter.width) }
            return [.write(at, JSONValue.lanes(numbers))]
        case .field(let field): return [.write(at, try name(of: field, off: surfaces))]
        case .surface(let number): return [.write(at, try name(of: number, among: surfaces, at: at))]
        case .response(let response): return [.write(at, response.statement(lanes: lanes))]
        case .guide(let following, let extent):
            let guide = try statement(of: following, lanes: lanes, off: surfaces).filter { key, _ in key != "reach" }
            return [.write(at, guide.merging(["extent": .lanes([Double(extent.x), Double(extent.y)])]) { _, extent in extent })]
        case .picture(let picture):
            pictures[picture.path] = picture.fileURL == nil ? picture : nil
            return [.write(at, ["path": .string(picture.path), "content": .integer(Int128(picture.holds.rawValue))] as [String: JSONValue])]
        }
    }

    private func change(_ control: FieldControl, of type: String, at place: String, off surfaces: [UInt32: Material]) throws(RenderingError) -> [MaterialDesign.Edit] {
        let size = control.lanes * Int(parameter_scalar_size(control.scalar))
        let list = try control.row.map { row throws(RenderingError) in
            let (path, parameter) = try location(of: row.list, spanning: Int.max, holding: "", in: type)
            return (path: "\(path)[\(row.index)].", part: parameter.part ?? "")
        }
        let (path, _) = try location(of: control.offset, spanning: size, holding: "", in: list?.part ?? type)
        return [.write("\(place).\(list?.path ?? "")\(path)", try statement(of: control.following, lanes: control.lanes, off: surfaces))]
    }

    private func statement(of following: Following, lanes: Int, off surfaces: [UInt32: Material]) throws(RenderingError) -> [String: JSONValue] {
        try following.response.statement(lanes: lanes, following: name(of: following.field, off: surfaces), lane: following.lane, reach: following.reach)
    }

    private func location(of offset: Int, spanning size: Int, holding type: String, in record: String) throws(RenderingError) -> (path: String, parameter: MaterialLibrary.Parameter) {
        switch library.stages[record]?.parameters.values.last(where: { parameter in parameter.offset <= offset }) {
        case nil: throw .refused(RenderingError.Refusal(.unknown, at: record, stating: "No opened listing describes \(record)"))
        case let parameter?:
            let part = parameter.kind == .part ? parameter.part.flatMap { part in library.stages[part] } : nil
            let stride = library.stride(of: parameter)
            let (index, rest) = (offset - parameter.offset).quotientAndRemainder(dividingBy: stride)
            let isEntry = parameter.count > 0 && (size <= stride || size == Int.max)
            let name = isEntry ? "\(parameter.name)[\(index)]" : parameter.name
            switch part {
            case let part? where part.name != type:
                let inner = try location(of: rest, spanning: size, holding: type, in: part.name)
                return ("\(name).\(inner.path)", inner.parameter)
            case .some: return (name, parameter)
            case nil: return (parameter.lanes > 1 && size <= parameter.width ? "\(name)[\(rest / parameter.width)]" : name, parameter)
            }
        }
    }
}

struct PlainRecord: Sendable {
    struct List: Sendable {
        let offset: Int
        let rows: Data
        let count: Int
    }

    let type: String
    let bytes: Data
    var lists: [List] = []
    var name: String? = nil

    @unsafe func node(in arena: RecordArena) -> material_node {
        let held = unsafe arena.copy(bytes)
        unsafe lists.forEach { list in
            let first = unsafe list.count == 0 ? nil : UnsafePointer(arena.copy(list.rows).assumingMemoryBound(to: field_knot.self))
            unsafe held.storeBytes(of: field_knot_rows(first: first, count: UInt32(list.count), offset: 0), toByteOffset: list.offset, as: field_knot_rows.self)
        }
        let entry = unsafe name.map { name in unsafe material_entry(place: arena.text(""), name: arena.text(name), base: nil, source: nil) }
        return unsafe material_node(
            stage: arena.text(type), place: nil, record: UnsafeRawPointer(held), standard: nil, size: bytes.count, controls: nil, control_count: 0, held: nil, held_count: 0, entries: arena.stored(entry),
            entry_count: name == nil ? 0 : 1, stated: nil, stated_count: 0, before: 0, second: 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StatedRecord {
    fileprivate var isPlain: Bool {
        switch start {
        case .bytes: true
        case .preset, .standing: false
        }
    }

    fileprivate var lists: [PlainRecord.List] {
        parts.compactMap { part in
            switch part {
            case .member(let member):
                switch member.content {
                case .list(let rows, let count): PlainRecord.List(offset: member.offset, rows: rows, count: count)
                case .bytes, .field, .surface, .response, .guide, .picture, .rows, .part: nil
                }
            case .control: nil
            }
        }
    }
}

// --- [STATEMENTS]

extension JSONValue {
    fileprivate static func lanes(_ numbers: [Double]) -> Self { numbers.count == 1 ? .number(numbers[0]) : .array(numbers.map(Self.number)) }
}

extension FieldResponse {
    init(_ held: field_response) {
        self.init(
            knots: unsafe UnsafeBufferPointer(start: held.knots.first, count: Int(held.knots.count)).map { knot in Knot(knot.at, knot.value) }, blend: unsafe held.blend,
            measure: unsafe held.measure)
    }

    func statement(lanes: Int, following field: String, lane: field_lane, reach: field_reach) -> [String: JSONValue] {
        statement(lanes: lanes).merging(["field": .string(field), "lane": .integer(Int128(lane.rawValue)), "reach": .integer(Int128(reach.rawValue))]) { _, source in source }
    }

    func statement(lanes: Int) -> [String: JSONValue] {
        let points = knots.map { knot in JSONValue.array([.number(Double(knot.at)), .lanes((0..<min(lanes, 4)).map { lane in Double(knot.value[lane]) })]) }
        return ["knots": .array(points), "blend": .integer(Int128(blend.rawValue)), "measure": .integer(Int128(measure.rawValue))]
    }
}

extension FieldPicture {
    var fileURL: URL? {
        switch source {
        case .file(let url): url
        case .content, .texture, .image, .made: nil
        }
    }

    fileprivate var path: String { fileURL?.path(percentEncoded: false) ?? "picture_\(String(UInt(bitPattern: hashValue), radix: 16))" }
}
