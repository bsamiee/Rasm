internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import Encoding
public import Foundation
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialDesign: Sendable {
    public struct Image: Hashable, Sendable {
        public let place: String
        public let path: String
        public let isColor: Bool
        public let picture: FieldPicture?

        public var url: URL? { picture?.fileURL }
    }

    public struct Variant: Hashable, Sendable {
        public let name: String
        public let isApproved: Bool
    }

    let handle: material_design
    private let document = Mutex<JSONValue?>(nil)
    public let library: MaterialLibrary
    private let directory: URL?
    private let held: [String: FieldPicture]
    private let shown = Mutex<[String: MaterialDesign]>([:])
    public let images: [Image]
    public let variants: [Variant]

    // --- [DOCUMENTS]

    public convenience init(_ text: String, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        try self.init(text, in: library, relativeTo: directory, holding: [:])
    }

    public convenience init(contentsOf url: URL, in library: MaterialLibrary) throws(RenderingError) {
        let text = try RenderingError.bridging(as: { .libraryNotFound(url, $0) }, { try String(contentsOf: url, encoding: .utf8) })
        try self.init(text, in: library, relativeTo: url.deletingLastPathComponent())
    }

    public convenience init(stage: String, preset: String? = nil, in library: MaterialLibrary) throws(RenderingError) {
        let blank = try Self.blank(in: library)
        let made = try unsafe blank.edited([.write("formed[]", ["stage": stage, "base": preset].compactMapValues(\.self))])
        unsafe self.init(made, in: library, relativeTo: nil, holding: [:])
    }

    public convenience init(_ material: Material, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        let writer = MaterialWriter(in: library)
        let blank = try Self.blank(in: library)
        let made = try unsafe blank.edited(writer.edits(of: material))
        unsafe self.init(made, in: library, relativeTo: directory, holding: writer.pictures)
    }

    private convenience init(_ text: String, in library: MaterialLibrary, relativeTo directory: URL?, holding held: [String: FieldPicture]) throws(RenderingError) {
        defer { withExtendedLifetime(library) {} }
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_read(library.handle, text, text.utf8.count, design, error) }
        unsafe self.init(made, in: library, relativeTo: directory, holding: held)
    }

    @unsafe private init(_ handle: material_design, in library: MaterialLibrary, relativeTo directory: URL?, holding held: [String: FieldPicture]) {
        let graph = unsafe library.runtime.design_graph_read(handle).pointee
        images = unsafe UnsafeBufferPointer(start: graph.images, count: graph.image_count).map { image in
            let (path, isColor) = unsafe (String(cString: image.path), image.color != 0)
            let file = path.isEmpty ? nil : FieldPicture.file(URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).absoluteURL, holds: isColor ? .color : .data)
            return unsafe Image(place: String(cString: image.place), path: path, isColor: isColor, picture: held[path] ?? file)
        }
        variants = unsafe UnsafeBufferPointer(start: graph.variants, count: graph.variant_count).map { variant in
            unsafe Variant(name: String(cString: variant.name), isApproved: variant.approved != 0)
        }
        (self.library, self.directory, self.held) = (library, directory, held)
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.design_destroy(handle) } }

    private static func blank(in library: MaterialLibrary) throws(RenderingError) -> MaterialDesign { try MaterialDesign(#"{ "formed": [] }"#, in: library) }

    public var text: String { withExtendedLifetime(self) { unsafe String(cString: library.runtime.design_text_read(handle)) } }

    public func restated(as text: String) throws(RenderingError) -> MaterialDesign { try MaterialDesign(text, in: library, relativeTo: directory, holding: held) }

    // --- [STEPS]

    public var steps: [Step] { reading { graph in unsafe listed(graph.nodes, graph.count, isField: false) } }
    public var fields: [Step] { reading { graph in unsafe listed(graph.fields, graph.field_count, isField: true) } }
    public var weathered: Range<Int> { reading { graph in unsafe (graph.formed == 0 ? graph.count : graph.formed)..<graph.count } }

    @unsafe private func listed(_ first: UnsafePointer<material_node>?, _ count: Int, isField: Bool) -> [Step] {
        unsafe UnsafeBufferPointer(start: first, count: count).enumerated().compactMap { index, node in unsafe Step(node, at: index, isField: isField, of: self) }
    }

    @safe private func reading<Value>(_ read: (material_graph) -> Value) -> Value { withExtendedLifetime(self) { unsafe read(library.runtime.design_graph_read(handle).pointee) } }

    public func control(at place: String) -> Control? {
        func inner(_ controls: [Control], _ whole: String) -> Control? {
            let own = controls.first { control in whole == control.place }
            let around = controls.first { control in whole.hasPrefix("\(control.place).") || whole.hasPrefix("\(control.place)[") }
            return own
                ?? around.flatMap { control -> Control? in
                    switch control.value {
                    case .part(let controls): inner(controls, whole)
                    case .rows(let rows): inner(rows.flatMap(\.self), whole)
                    case .numbers, .choice, .reference, .picture, .word, .response, .guide: nil
                    }
                }
        }
        return (steps + fields).lazy.compactMap { step -> Control? in
            let start = [step.place, step.name].compactMap(\.self).first { start in place.hasPrefix("\(start).") }
            return start.flatMap { start in inner(step.controls, step.place + place.dropFirst(start.count)) }
        }.first
    }

    fileprivate func word(at place: String) -> String {
        let whole = document.withLock { held in
            held = held ?? (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))
            return held
        }
        let keys = place.split { letter in letter == "." || letter == "[" || letter == "]" }
        let found: JSONValue? = keys.reduce(whole) { held, key in held?[String(key)] ?? Int(key).flatMap { index in held?.array?.dropFirst(index).first } }
        return found?.string ?? ""
    }

    // --- [EDITS]

    public func applying(_ edits: Edit...) throws(RenderingError) -> MaterialDesign { try applying(edits) }

    public func applying(_ edits: [Edit]) throws(RenderingError) -> MaterialDesign {
        let writer = MaterialWriter(in: library) { [self] in (steps + fields).compactMap(\.name) }
        let stated = try edits.map { edit throws(RenderingError) in try edit.stated(by: writer, on: self) }.flatMap(\.self)
        let pictures = stated.compactMap(\.design).map(\.held) + [writer.pictures]
        let known = pictures.reduce(held) { held, more in held.merging(more) { _, latest in latest } }
        return try unsafe MaterialDesign(edited(stated), in: library, relativeTo: directory, holding: known)
    }

    public func showing(variant name: String) throws(RenderingError) -> MaterialDesign {
        switch shown.withLock({ held in held[name] }) {
        case let known?: return known
        case nil:
            let made = try applying(.take(variant: name))
            shown.withLock { held in held[name] = made }
            return made
        }
    }

    @unsafe private func edited(_ edits: [Edit]) throws(RenderingError) -> material_design {
        let arena = RecordArena()
        defer { withExtendedLifetime((self, arena, edits)) {} }
        let records = try unsafe edits.map { edit throws(RenderingError) in try unsafe edit.record(in: arena) }
        return try unsafe library.runtime.made { design, error in unsafe library.runtime.design_edit(handle, arena.copy(records), records.count, design, error) }
    }

    public func lifting(_ place: String) throws(RenderingError) -> MaterialDesign {
        defer { withExtendedLifetime(self) {} }
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_lift(handle, place, design, error) }
        return unsafe MaterialDesign(made, in: library, relativeTo: directory, holding: held)
    }

    public func weavingFile(at place: String) throws(RenderingError) -> String {
        defer { withExtendedLifetime(self) {} }
        return unsafe String(cString: try library.runtime.made { text, error in unsafe library.runtime.design_weave_read(handle, place, text, error) })
    }

    public func changes(from other: MaterialDesign) throws(RenderingError) -> [String] {
        try library.require(other.library)
        return withExtendedLifetime((self, other)) {
            let count = unsafe library.runtime.design_changes_read(handle, other.handle, nil, 0)
            var places = unsafe [UnsafePointer<CChar>?](repeating: nil, count: count)
            _ = unsafe library.runtime.design_changes_read(handle, other.handle, &places, count)
            return unsafe places.compactMap { place in unsafe place.map { held in unsafe String(cString: held) } }
        }
    }

    // --- [SAVING]

    @concurrent public func write(to url: URL, gatheringPictures gathers: Bool = false) async throws(RenderingError) {
        let folder = url.deletingLastPathComponent()
        let pictures = OrderedSet(images.compactMap(\.picture))
        let stem = url.deletingPathExtension().lastPathComponent
        let paths = try await pictures.elements.indices.concurrentMap { index async throws(RenderingError) -> (FieldPicture, String) in
            let picture = pictures[index]
            return (picture, try await picture.saved(in: folder, named: "\(stem)_\(index + 1)", copies: gathers, by: library.pictures.context))
        }
        let places = Dictionary(uniqueKeysWithValues: paths)
        let moved = images.compactMap { image -> Edit? in image.picture.flatMap { picture in places[picture] }.map { path in .write(image.place, path) } }
        let design = try moved.isEmpty ? self : applying(moved)
        try RenderingError.bridging(as: RenderingError.unwritten) { try design.text.write(to: url, atomically: true, encoding: .utf8) }
    }
}

extension MaterialDesign: Equatable {
    public static func == (one: MaterialDesign, other: MaterialDesign) -> Bool {
        one === other || one.library === other.library && one.directory == other.directory && one.text == other.text && one.held == other.held
    }
}

// --- [READING] -------------------------------------------------------------------------

extension MaterialDesign {
    public struct Entry: Hashable, Sendable {
        public let place: String
        public let name: String?
        public let preset: String?
        public let source: String?
    }

    public struct Following: Equatable, Sendable {
        public let field: Int
        public let lanes: Range<Int>
        public let lane: field_lane
        public let reach: field_reach
        public let response: FieldResponse
        public let isHeld: Bool
    }

    public indirect enum Value: Sendable {
        case numbers([Double])
        case choice([String])
        case reference(Int)
        case picture(Image?)
        case word(String)
        case part([Control])
        case rows([[Control]])
        case response(FieldResponse)
        case guide(FieldResponse, field: Int?, lane: field_lane, extent: SIMD2<Float>)
    }

    public struct Control: Identifiable, Sendable {
        public let place: String
        public let parameter: MaterialLibrary.Parameter
        public let value: Value
        public let standard: Value?
        public let isStated: Bool
        public let following: [Following]

        public var id: String { place }
    }

    public struct Step: Identifiable, Sendable {
        public let place: String
        public let stage: MaterialLibrary.Stage
        public let entries: [Entry]
        public let before: Int?
        public let second: Int?
        private let design: MaterialDesign
        private let index: Int
        private let isField: Bool

        public var id: String { "\(isField) \(index)" }
        public var name: String? { entries.first { entry in entry.place.isEmpty }?.name }
        public var preset: String? { entries.first { entry in entry.place.isEmpty }?.preset }

        public var controls: [Control] {
            design.reading { graph in
                let node = unsafe (isField ? graph.fields : graph.nodes).map { nodes in unsafe nodes[index] }
                return unsafe node.map { node in unsafe ControlReader(node, at: place, of: design).controls(of: stage, in: node.record, beside: node.standard) } ?? []
            }
        }

        public func names(for control: Control) -> [String?] {
            switch control.parameter.kind {
            case .field: design.fields.prefix(isField ? index : Int.max).map(\.name)
            case .surface: design.steps.prefix(isField ? Int.max : index).map(\.name)
            case .entry: listed(control.parameter.part ?? "", around: control.place.dropFirst(place.count + 1))
            case .number, .color, .choice, .word, .part, .picture, .guide, .response, .rows: []
            }
        }

        private func listed(_ list: String, around path: Substring) -> [String?] {
            let around: [Substring] = Array(sequence(first: path) { path in path.lastIndex(of: ".").map { dot in path[..<dot] } }.dropFirst())
            let outer: [String] = around.map { path in "\(path).\(list)" } + [list]
            let named = outer.lazy.compactMap { list -> [Int: String?]? in
                let rows = entries.compactMap { entry -> (Int, String?)? in
                    let row = entry.place.hasPrefix("\(list)[") && entry.place.hasSuffix("]") ? Int(entry.place.dropFirst(list.count + 1).dropLast()) : nil
                    return row.map { row in (row, entry.name) }
                }
                return rows.isEmpty ? nil : Dictionary(rows) { first, _ in first }
            }.first
            return named.map { rows in (0...(rows.keys.max() ?? 0)).map { row in rows[row] ?? nil } } ?? []
        }

        @unsafe fileprivate init?(_ node: material_node, at index: Int, isField: Bool, of design: MaterialDesign) {
            switch unsafe design.library.stages[String(cString: node.stage)] {
            case nil: return nil
            case let stage?:
                (self.stage, self.design, self.index, self.isField) = (stage, design, index, isField)
                place = unsafe node.place.map { place in unsafe String(cString: place) } ?? ""
                entries = unsafe UnsafeBufferPointer(start: node.entries, count: node.entry_count).map { entry in unsafe Entry(entry) }
                (before, second) = unsafe (node.before == 0 ? nil : Int(node.before) - 1, node.second == 0 ? nil : Int(node.second) - 1)
            }
        }
    }
}

@unsafe private struct ControlReader {
    struct Position {
        var path = ""
        var offset = 0
        var rows: UInt32 = 0
        var row: UInt32 = 0

        func member(_ name: String, at offset: Int) -> Self { Self(path: path.isEmpty ? name : "\(path).\(name)", offset: self.offset + offset, rows: rows, row: row) }
    }

    private let place: String
    private let design: MaterialDesign
    private let stated: Set<String>
    private let followed: [(control: field_control, isHeld: Bool)]

    init(_ node: material_node, at place: String, of design: MaterialDesign) {
        (self.place, self.design) = (place, design)
        unsafe stated = Set(UnsafeBufferPointer(start: node.stated, count: node.stated_count).map { place in unsafe String(cString: place) })
        unsafe followed = UnsafeBufferPointer(start: node.controls, count: node.control_count).map { control in unsafe (control, false) }
            + UnsafeBufferPointer(start: node.held, count: node.held_count).map { control in unsafe (control, true) }
    }

    func controls(of part: MaterialLibrary.Stage, in record: UnsafeRawPointer?, beside standard: UnsafeRawPointer?, at position: Position = Position()) -> [MaterialDesign.Control] {
        unsafe record.map { record in
            part.parameters.values.filter { parameter in !parameter.flags.contains(.supplied) }.flatMap { parameter -> [MaterialDesign.Control] in
                let member = position.member(parameter.name, at: parameter.offset)
                let stride = design.library.stride(of: parameter)
                let entries = (0..<parameter.count).map { index in Position(path: "\(member.path)[\(index)]", offset: member.offset + index * stride, rows: member.rows, row: member.row) }
                return (parameter.count == 0 ? [member] : entries).map { place in unsafe control(parameter, in: record, beside: standard, at: place) }
            }
        } ?? []
    }

    private func control(_ parameter: MaterialLibrary.Parameter, in record: UnsafeRawPointer, beside standard: UnsafeRawPointer?, at position: Position) -> MaterialDesign.Control {
        let bytes = position.offset..<(position.offset + max(1, parameter.lanes * parameter.width))
        let following = unsafe followed.filter { entry in unsafe entry.control.rows == position.rows && entry.control.row == position.row && bytes.contains(Int(entry.control.offset)) }
        return unsafe MaterialDesign.Control(
            place: "\(place).\(position.path)", parameter: parameter, value: value(of: parameter, in: record, beside: standard, at: position),
            standard: standard.map { usual in unsafe value(of: parameter, in: usual, beside: nil, at: position) }, isStated: stated.contains(position.path),
            following: following.map { entry in unsafe MaterialDesign.Following(entry.control, from: (Int(entry.control.offset) - position.offset) / parameter.width, isHeld: entry.isHeld) })
    }

    private func value(of parameter: MaterialLibrary.Parameter, in record: UnsafeRawPointer, beside standard: UnsafeRawPointer?, at position: Position) -> MaterialDesign.Value {
        let place = unsafe record + position.offset
        let part = parameter.part.flatMap { name in design.library.stages[name] }
        switch parameter.kind {
        case .number, .color: return unsafe .numbers(parameter.numbers(at: place, count: parameter.lanes))
        case .choice:
            let numbers = unsafe parameter.numbers(at: place, count: parameter.lanes)
            let bits = numbers.first.map { number in Int64(number) } ?? 0
            let chosen = parameter.cases.filter { _, value in value == bits || parameter.flags.contains(.combined) && value != 0 && value & bits == value }
            return chosen.isEmpty ? .numbers(numbers) : .choice(Array(chosen.keys))
        case .entry, .surface, .field: return unsafe .reference(Int(parameter.numbers(at: place, count: 1).first ?? 0))
        case .picture: return .picture(design.images.first { image in image.place == "\(self.place).\(position.path)" })
        case .word: return .word(design.word(at: "\(self.place).\(position.path)"))
        case .response: return unsafe .response(FieldResponse(place.loadUnaligned(as: field_response.self)))
        case .guide:
            let guide = unsafe place.loadUnaligned(as: material_guide.self)
            return unsafe .guide(FieldResponse(guide.response), field: guide.field == 0 ? nil : Int(guide.field) - 1, lane: guide.lane, extent: SIMD2(guide.extent))
        case .part: return unsafe .part(part.map { part in unsafe controls(of: part, in: record, beside: standard, at: position) } ?? [])
        case .rows:
            func listed(_ record: UnsafeRawPointer?) -> [UnsafeRawPointer] {
                let rows = unsafe record.map { record in unsafe (record + position.offset).loadUnaligned(as: field_knot_rows.self) }
                let first = unsafe rows?.first.map { first in unsafe UnsafeRawPointer(first) }
                return unsafe first.map { first in unsafe (0..<Int(rows?.count ?? 0)).map { index in unsafe first + index * (part?.size ?? 0) } } ?? []
            }
            let (rows, usual) = unsafe (listed(record), listed(standard))
            return unsafe .rows(
                part.map { part in
                    unsafe rows.enumerated().map { index, row in
                        let entry = Position(path: "\(position.path)[\(index)]", rows: UInt32(position.offset) + 1, row: UInt32(index))
                        return unsafe controls(of: part, in: row, beside: index < usual.count ? usual[index] : nil, at: entry)
                    }
                } ?? [])
        }
    }
}

extension MaterialDesign.Following {
    @unsafe fileprivate init(_ control: field_control, from first: Int, isHeld: Bool) {
        (field, lanes) = unsafe (Int(control.field) - 1, first..<(first + Int(control.lanes)))
        (lane, reach, response) = unsafe (control.lane, control.reach, FieldResponse(control.response))
        self.isHeld = isHeld
    }
}

extension MaterialDesign.Entry {
    @unsafe init(_ entry: material_entry) {
        place = unsafe String(cString: entry.place)
        name = unsafe entry.name.map { text in unsafe String(cString: text) }
        preset = unsafe entry.base.map { text in unsafe String(cString: text) }
        source = unsafe entry.source.map { text in unsafe String(cString: text) }
    }
}

extension MaterialLibrary {
    func stride(of parameter: Parameter) -> Int { max(1, parameter.kind == .part ? parameter.part.flatMap { part in stages[part]?.size } ?? 0 : parameter.lanes * parameter.width) }
}

extension MaterialLibrary.Parameter {
    @unsafe func numbers(at place: UnsafeRawPointer?, count: Int) -> [Double] { unsafe place.map { place in (0..<count).map { lane in unsafe scalar.number(at: place + lane * width) } } ?? [] }
}

extension parameter_scalar {
    @unsafe fileprivate func number(at place: UnsafeRawPointer) -> Double {
        switch self {
        case parameter_scalar_float32: unsafe Double(place.loadUnaligned(as: Float.self))
        case parameter_scalar_uint32: unsafe Double(place.loadUnaligned(as: UInt32.self))
        case parameter_scalar_int32: unsafe Double(place.loadUnaligned(as: Int32.self))
        case parameter_scalar_uint16: unsafe Double(place.loadUnaligned(as: UInt16.self))
        default: unsafe Double(place.load(as: UInt8.self))
        }
    }
}

// --- [WRITING] -------------------------------------------------------------------------

extension MaterialDesign {
    public struct Edit: Sendable {
        private enum Content: Sendable {
            case nothing
            case text(String)
            case value(any Encodable & Sendable)
            case numbers([Double])
            case design(MaterialDesign)
            case answer(FieldResponse, field: (name: String, lane: field_lane, reach: field_reach)? = nil)
            case plain(PlainRecord)
            case material(Material)
            case field(Field)
            case members(StatedRecord)
        }

        private let place: String
        private let kind: material_edit_kind
        private let content: Content

        fileprivate var design: MaterialDesign? {
            switch content {
            case .design(let design): design
            case .nothing, .text, .value, .numbers, .answer, .plain, .material, .field, .members: nil
            }
        }

        // --- [VALUES]

        public static func set(_ place: String, _ numbers: Double...) -> Self { set(place, numbers) }
        public static func set(_ place: String, _ numbers: [Double]) -> Self { Self(place: place, kind: .lanes, content: .numbers(numbers)) }
        public static func write(_ place: String, _ value: some Encodable & Sendable) -> Self { Self(place: place, kind: .text, content: .value(value)) }
        public static func json(_ place: String, _ text: String) -> Self { Self(place: place, kind: .text, content: .text(text)) }
        public static func follow(_ place: String, _ field: String, lane: field_lane = .x, reach: field_reach = .texel, response: FieldResponse = FieldResponse()) -> Self {
            Self(place: place, kind: .text, content: .answer(response, field: (field, lane, reach)))
        }
        public static func respond(_ place: String, _ response: FieldResponse) -> Self { Self(place: place, kind: .text, content: .answer(response)) }

        // --- [RECORDS]

        public static func change<Record: BitwiseCopyable>(_ place: String, _ members: MaterialMember<Record>...) -> Self {
            Self(place: place, kind: .node, content: .members(StatedRecord(type: String(describing: Record.self), start: .standing, name: nil, parts: members.map(\.part))))
        }
        public static func field(_ name: String, _ field: Field) -> Self { Self(place: "fields.\(name)", kind: .node, content: .field(field)) }
        public static func field(_ name: String, _ field: SurfaceField) -> Self { self.field(name, field.field) }
        public static func lay(_ material: Material, at place: String = "formed") -> Self { Self(place: place, kind: .design, content: .material(material)) }
        public static func lay(_ design: MaterialDesign, at place: String) -> Self { Self(place: place, kind: .design, content: .design(design)) }
        static func record(_ place: String, _ record: PlainRecord) -> Self { Self(place: place, kind: .node, content: .plain(record)) }

        // --- [PLACES]

        public static func move(_ source: String, to place: String) -> Self { Self(place: place, kind: .move, content: .text(source)) }
        public static func copy(_ source: String, to place: String) -> Self { Self(place: place, kind: .copy, content: .text(source)) }
        public static func update(_ place: String = "") -> Self { Self(place: place, kind: .update, content: .nothing) }
        public static func keep(_ place: String = "") -> Self { Self(place: place, kind: .keep, content: .nothing) }
        public static func restore(_ place: String) -> Self { Self(place: place, kind: .restore, content: .nothing) }

        // --- [VARIANTS]

        public static func take(variant name: String, at place: String = "") -> Self { Self(place: place, kind: .variant, content: .text(name)) }
        public static func approve(variant name: String, _ isApproved: Bool = true) -> Self { write("variants.\(name)", ["approved": isApproved]) }
        public func within(variant name: String) -> Self { Self(place: "variants.\(name).\(place)", kind: kind, content: content) }

        // --- [LOWERING]

        fileprivate func stated(by writer: MaterialWriter, on design: MaterialDesign) throws(RenderingError) -> [Self] {
            switch content {
            case .nothing, .text, .value, .numbers, .design, .plain: return [self]
            case .material(let material): return try [Self(place: place, kind: kind, content: .design(MaterialDesign(material, in: design.library, relativeTo: design.directory)))]
            case .field(let field): return try writer.edits(of: field, at: place)
            case .members(let record): return try writer.edits(of: record, at: place)
            case .answer(let response, let field):
                let target = place.hasPrefix("variants.") ? place.split(separator: ".", maxSplits: 2).last.map(String.init) ?? place : place
                let lanes = max(1, design.control(at: target)?.parameter.lanes ?? 1)
                return [.write(place, field.map { field in response.statement(lanes: lanes, following: field.name, lane: field.lane, reach: field.reach) } ?? response.statement(lanes: lanes))]
            }
        }

        @unsafe fileprivate func record(in arena: RecordArena) throws(RenderingError) -> material_edit {
            let (value, count): (UnsafeRawPointer?, Int)
            switch content {
            case .nothing, .answer, .material, .field, .members: unsafe (value, count) = (nil, 0)
            case .text(let text): unsafe (value, count) = (UnsafeRawPointer(arena.text(text)), text.utf8.count)
            case .value(let stated):
                let text = try RenderingError.bridging(as: { _ in .refused(RenderingError.Refusal(.unfit, at: place, stating: "\(place) was given a value no design can state")) }) { try JSONEncoder().encode(stated) }
                unsafe (value, count) = (UnsafeRawPointer(arena.copy(text)), text.count)
            case .numbers(let numbers): unsafe (value, count) = (UnsafeRawPointer(arena.copy(numbers)), numbers.count)
            case .design(let design): unsafe (value, count) = (unsafeBitCast(design.handle, to: UnsafeRawPointer.self), 1)
            case .plain(let record): unsafe (value, count) = (UnsafeRawPointer(arena.copy(CollectionOfOne(record.node(in: arena)))), 1)
            }
            return unsafe material_edit(place: arena.text(place), value: value, count: count, kind: kind, reserved: 0)
        }
    }
}

// --- [PICTURES] ------------------------------------------------------------------------

extension FieldPicture {
    fileprivate func saved(in folder: URL, named name: String, copies: Bool, by context: CIContext) async throws(RenderingError) -> String {
        let image: CIImage?
        let options: [CIImageOption: Any] = holds == .color ? [:] : [.colorSpace: NSNull()]
        switch source {
        case .file(let url):
            let (parts, home) = (url.standardizedFileURL.pathComponents, folder.standardizedFileURL.pathComponents)
            let shared = zip(parts, home).prefix { one, other in one == other }.count
            let path = (Array(repeating: "..", count: home.count - shared) + parts.dropFirst(shared)).joined(separator: "/")
            let file = "\(name)_\(url.lastPathComponent)"
            return try await !copies || shared == home.count
                ? path
                : deliver(to: folder) { staging throws(RenderingError) in
                    try RenderingError.bridging(as: RenderingError.unwritten) { try FileManager.default.copyItem(at: url, to: staging.appending(component: file)) }
                    return [file]
                }.first?.lastPathComponent ?? file
        case .image(let drawn): image = CIImage(cgImage: drawn, options: options)
        case .texture(let texture): image = CIImage(mtlTexture: texture, options: [.colorSpace: NSNull()])?.oriented(.downMirrored)
        case .content, .made: image = nil
        }
        switch image {
        case nil: throw .refused(RenderingError.Refusal(.unfit, stating: "A picture made for each frame has no file a design can name"))
        case let image?:
            let (extent, width, height) = try image.extent.finitePixelExtent()
            let pixels = try await context.floatPixels(of: image, in: extent, colorSpace: holds == .color ? PixelColorSpace.extendedLinearSRGB.cgColorSpace : nil, alphaMode: .unpremultiplied)
            let file = OpenEXR(width: width, height: height, layers: [OpenEXR.Layer("", channels: ["R", "G", "B", "A"])])
            try await file.write(to: folder.appending(component: "\(name).exr")) { lines in [Array(pixels[(lines.lowerBound * width)..<(lines.upperBound * width)])] }
            return "\(name).exr"
        }
    }
}
