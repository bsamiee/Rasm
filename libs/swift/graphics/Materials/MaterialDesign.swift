internal import Concurrency
public import Foundation
public import MaterialsLayout
internal import MemberwiseInit
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialDesign: Sendable {
    public struct Image: Hashable, Sendable {
        public let place: String
        public let path: String
        public let url: URL?
        public let isColor: Bool

        var source: PictureCache.Source? { url.map { url in PictureCache.Source(picture: .file(url, holds: isColor ? .color : .data)) } }
    }

    public struct Variant: Hashable, Sendable {
        public let name: String
        public let isApproved: Bool
    }

    let handle: material_design
    public let library: MaterialLibrary
    private let directory: URL?
    private let held: [MaterialProgram.ImageBinding]
    public let images: [Image]
    public let variants: [Variant]

    // --- [DOCUMENTS]

    public convenience init(_ text: String, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        defer { withExtendedLifetime(library) {} }
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_read(library.handle, text, text.utf8.count, design, error) }
        unsafe self.init(made, in: library, relativeTo: directory)
    }

    public convenience init(contentsOf url: URL, in library: MaterialLibrary) throws(RenderingError) {
        let text = try RenderingError.bridging(as: { .libraryNotFound(url, $0) }, { try String(contentsOf: url, encoding: .utf8) })
        try self.init(text, in: library, relativeTo: url.deletingLastPathComponent())
    }

    public convenience init(stage: String, preset: String? = nil, in library: MaterialLibrary) throws(RenderingError) {
        let formed = ["formed": [["stage": stage, "base": preset].compactMapValues(\.self)]]
        let json = try RenderingError.bridging(as: RenderingError.renderFailed) { try JSONEncoder().encode(formed) }
        try self.init(String(decoding: json, as: UTF8.self), in: library)
    }

    @concurrent public convenience init(_ material: Material, in library: MaterialLibrary, relativeTo directory: URL? = nil) async throws(RenderingError) {
        let bound = material.pictures.filter { picture in picture.fileURL == nil }
        let drawn = try await bound.concurrentMap { picture async throws(RenderingError) in (picture, try await library.pictures.picture(PictureCache.Source(picture: picture))) }
        let textures = Dictionary(uniqueKeysWithValues: drawn)
        let writer = MaterialGraph(in: library, drawing: textures)
        defer { withExtendedLifetime((library, writer, material)) {} }
        let graph = try unsafe writer.graph(of: material)
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_create(library.handle, graph, design, error) }
        unsafe self.init(made, in: library, relativeTo: directory, holding: Array(textures.values))
    }

    @unsafe private init(_ handle: material_design, in library: MaterialLibrary, relativeTo directory: URL?, holding held: [MaterialProgram.ImageBinding] = []) {
        let graph = unsafe library.runtime.design_graph_read(handle).pointee
        images = unsafe UnsafeBufferPointer(start: graph.images, count: graph.image_count).map { image in
            let path = unsafe String(cString: image.path)
            return unsafe Image(
                place: String(cString: image.place), path: path, url: path.isEmpty ? nil : URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).absoluteURL,
                isColor: image.color != 0)
        }
        variants = unsafe UnsafeBufferPointer(start: graph.variants, count: graph.variant_count).map { variant in
            unsafe Variant(name: String(cString: variant.name), isApproved: variant.approved != 0)
        }
        self.library = library
        self.directory = directory
        self.held = held
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.design_destroy(handle) } }

    public var text: String { withExtendedLifetime(self) { unsafe String(cString: library.runtime.design_text_read(handle)) } }

    // --- [STEPS]

    public var steps: [Step] { read { graph in unsafe (UnsafeBufferPointer(start: graph.nodes, count: graph.count)) } }
    public var fields: [Step] { read { graph in unsafe (UnsafeBufferPointer(start: graph.fields, count: graph.field_count)) } }
    public var weathered: Range<Int> {
        withExtendedLifetime(self) {
            let graph = unsafe library.runtime.design_graph_read(handle).pointee
            return unsafe (graph.formed == 0 ? graph.count : graph.formed)..<graph.count
        }
    }

    private func read(_ nodes: (material_graph) -> UnsafeBufferPointer<material_node>) -> [Step] {
        withExtendedLifetime(self) { unsafe nodes(library.runtime.design_graph_read(handle).pointee).compactMap { node in unsafe Step(node, of: self) } }
    }

    // --- [EDITS]

    public func applying(_ edits: Edit...) throws(RenderingError) -> MaterialDesign { try applying(edits) }

    public func applying(_ edits: [Edit]) throws(RenderingError) -> MaterialDesign {
        let arena = RecordArena()
        defer { withExtendedLifetime((self, arena, edits)) {} }
        let records = unsafe edits.map { edit in unsafe edit.record(in: arena) }
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_edit(handle, arena.copy(records), records.count, design, error) }
        return unsafe MaterialDesign(made, in: library, relativeTo: directory, holding: held + edits.flatMap(\.held))
    }

    public func lifting(_ place: String) throws(RenderingError) -> MaterialDesign {
        defer { withExtendedLifetime(self) {} }
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_lift(handle, place, design, error) }
        return unsafe MaterialDesign(made, in: library, relativeTo: directory, holding: held)
    }

    /// The weave at a place as a Weaving Information File, which weaving programs and looms open.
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

    public func write(to url: URL) throws(RenderingError) {
        let folder = url.deletingLastPathComponent().standardizedFileURL.pathComponents
        let files = images.compactMap { image in image.url.map { url in (place: image.place, path: url.path(from: folder)) } }
        let moved = try files.map { file throws(RenderingError) in try Edit.write(file.place, file.path) }
        let design = try moved.isEmpty ? self : applying(moved)
        try RenderingError.bridging(as: RenderingError.unwritten) { try design.text.write(to: url, atomically: true, encoding: .utf8) }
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

    fileprivate struct ListPlace: Equatable, Sendable {
        var rows: UInt32 = 0
        var row: UInt32 = 0
    }

    public struct Following: Equatable, Sendable {
        public let field: Int
        public let lanes: Range<Int>
        public let lane: field_lane
        public let reach: field_reach
        public let knots: [field_knot]
        public let blend: field_blend
        public let measure: field_measure
        public let isHeld: Bool
        fileprivate let offset: Int
        fileprivate let list: ListPlace

        fileprivate init(_ control: field_control, isHeld: Bool) {
            field = Int(control.field) - 1
            lanes = 0..<Int(control.lanes)
            (offset, list) = (Int(control.offset), ListPlace(rows: control.rows, row: control.row))
            (lane, reach) = (control.lane, control.reach)
            (blend, measure) = (control.response.blend, control.response.measure)
            knots = unsafe Array(UnsafeBufferPointer(start: control.response.knots.first, count: Int(control.response.knots.count)))
            self.isHeld = isHeld
        }

        fileprivate init(_ stated: Self, from first: Int) {
            (field, lane, reach, knots, blend, measure) = (stated.field, stated.lane, stated.reach, stated.knots, stated.blend, stated.measure)
            (isHeld, offset, list) = (stated.isHeld, stated.offset, stated.list)
            lanes = first..<(first + stated.lanes.count)
        }

        public static func == (one: Self, other: Self) -> Bool {
            (one.field, one.lane, one.reach, one.blend, one.measure, one.isHeld) == (other.field, other.lane, other.reach, other.blend, other.measure, other.isHeld)
                && one.lanes == other.lanes && one.knots.elementsEqual(other.knots) { a, b in a.at == b.at && a.value == b.value }
        }
    }

    public indirect enum Value: Sendable {
        case numbers([Double])
        case choice(String)
        case reference(Int)
        case picture(Image?)
        case word
        case part([Control])
        case rows([[Control]])
        case response
        case guide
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
        private let record: Data
        private let standard: Data?
        private let stated: Set<String>
        private let followed: [Following]

        public var id: String { place }
        public var name: String? { entries.first { entry in entry.place.isEmpty }?.name }
        public var preset: String? { entries.first { entry in entry.place.isEmpty }?.preset }
        public var controls: [Control] {
            unsafe record.withUnsafeBytes { bytes in
                switch standard {
                case let standard?: unsafe standard.withUnsafeBytes { usual in unsafe controls(of: stage, in: bytes.baseAddress, beside: usual.baseAddress, at: Position()) }
                case nil: unsafe controls(of: stage, in: bytes.baseAddress, beside: nil, at: Position())
                }
            }
        }

        fileprivate init?(_ node: material_node, of design: MaterialDesign) {
            switch unsafe design.library.stages[String(cString: node.stage)] {
            case nil: return nil
            case let stage?:
                self.stage = stage
                self.design = design
                place = unsafe node.place.map { place in unsafe String(cString: place) } ?? ""
                entries = unsafe UnsafeBufferPointer(start: node.entries, count: node.entry_count).map { entry in unsafe Entry(entry) }
                (before, second) = (node.before == 0 ? nil : Int(node.before) - 1, node.second == 0 ? nil : Int(node.second) - 1)
                record = unsafe Data(bytes: node.record, count: node.size)
                standard = unsafe node.standard.map { usual in unsafe Data(bytes: usual, count: node.size) }
                stated = unsafe Set(UnsafeBufferPointer(start: node.stated, count: node.stated_count).map { place in unsafe String(cString: place) })
                let following = unsafe UnsafeBufferPointer(start: node.controls, count: node.control_count).map { control in Following(control, isHeld: false) }
                followed = unsafe following + UnsafeBufferPointer(start: node.held, count: node.held_count).map { control in Following(control, isHeld: true) }
            }
        }

        // --- [RECORDS]

        private struct Position {
            var path = ""
            var offset = 0
            var list = ListPlace()

            func member(_ name: String, at offset: Int) -> Self { Self(path: path.isEmpty ? name : "\(path).\(name)", offset: self.offset + offset, list: list) }

            func row(_ index: Int, of list: Int) -> Self { Self(path: "\(path)[\(index)]", offset: 0, list: ListPlace(rows: UInt32(list) + 1, row: UInt32(index))) }
        }

        @unsafe private func controls(of part: MaterialLibrary.Stage, in record: UnsafeRawPointer?, beside standard: UnsafeRawPointer?, at position: Position) -> [Control] {
            switch record {
            case nil: []
            case let record?:
                part.parameters.values.filter { parameter in !parameter.flags.contains(.supplied) }.flatMap { parameter -> [Control] in
                    let member = position.member(parameter.name, at: parameter.offset)
                    let stride = parameter.kind == .part ? parameter.part.flatMap { name in design.library.stages[name]?.size } ?? 0 : parameter.lanes * parameter.width
                    let places =
                        parameter.count == 0 ? [member] : (0..<parameter.count).map { index in Position(path: "\(member.path)[\(index)]", offset: member.offset + index * stride, list: member.list) }
                    return unsafe places.map { place in unsafe control(parameter, in: record, beside: standard, at: place) }
                }
            }
        }

        @unsafe private func control(_ parameter: MaterialLibrary.Parameter, in record: UnsafeRawPointer, beside standard: UnsafeRawPointer?, at position: Position) -> Control {
            let bytes = position.offset..<(position.offset + max(1, parameter.lanes * parameter.width))
            let following = followed.filter { entry in entry.list == position.list && bytes.contains(entry.offset) }
            return unsafe Control(
                place: "\(place).\(position.path)", parameter: parameter, value: value(of: parameter, in: record, beside: standard, at: position),
                standard: standard.map { usual in unsafe value(of: parameter, in: usual, beside: nil, at: position) }, isStated: stated.contains(position.path),
                following: following.map { entry in Following(entry, from: (entry.offset - position.offset) / parameter.width) })
        }

        @unsafe private func value(of parameter: MaterialLibrary.Parameter, in record: UnsafeRawPointer, beside standard: UnsafeRawPointer?, at position: Position) -> Value {
            let place = unsafe record + position.offset
            var numbers: [Double] { (0..<parameter.lanes).map { lane in unsafe parameter.scalar.number(at: place + lane * parameter.width) } }
            let part = parameter.part.flatMap { name in design.library.stages[name] }
            switch parameter.kind {
            case .number, .color: return .numbers(numbers)
            case .choice:
                let held = numbers.first.map { number in Int64(number) }
                return parameter.cases.first { _, value in value == held }.map { name, _ in .choice(name) } ?? .numbers(numbers)
            case .entry, .surface, .field: return .reference(Int(numbers.first ?? 0))
            case .picture: return .picture(design.images.first { image in image.place == "\(self.place).\(position.path)" })
            case .word: return .word
            case .guide: return .guide
            case .response: return .response
            case .part: return unsafe .part(part.map { part in unsafe controls(of: part, in: record, beside: standard, at: position) } ?? [])
            case .rows:
                func listed(_ place: UnsafeRawPointer) -> (first: UnsafeRawPointer?, count: Int) {
                    unsafe (place.loadUnaligned(as: UnsafeRawPointer?.self), Int(place.loadUnaligned(fromByteOffset: MemoryLayout<UnsafeRawPointer?>.size, as: UInt32.self)))
                }
                let list = unsafe listed(place)
                let usual = unsafe standard.map { held in unsafe listed(held + position.offset) } ?? (nil, 0)
                return unsafe .rows(
                    part.map { part in
                        (0..<list.count).map { index in
                            let beside = unsafe index < usual.count ? usual.first.map { first in unsafe first + index * part.size } : nil
                            return unsafe controls(of: part, in: list.first.map { first in unsafe first + index * part.size }, beside: beside, at: position.row(index, of: position.offset))
                        }
                    } ?? [])
            }
        }
    }
}

extension MaterialDesign.Entry {
    init(_ entry: material_entry) {
        place = unsafe String(cString: entry.place)
        name = unsafe entry.name.map { text in unsafe String(cString: text) }
        preset = unsafe entry.base.map { text in unsafe String(cString: text) }
        source = unsafe entry.source.map { text in unsafe String(cString: text) }
    }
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
            case numbers([Double])
            case design(MaterialDesign)
        }

        private let place: String
        private let kind: material_edit_kind
        private let content: Content

        fileprivate var held: [MaterialProgram.ImageBinding] {
            switch content {
            case .design(let design): design.held
            case .nothing, .text, .numbers: []
            }
        }

        public static func set(_ place: String, _ numbers: Double...) -> Self { set(place, numbers) }
        public static func set(_ place: String, _ numbers: [Double]) -> Self { Self(place: place, kind: .lanes, content: .numbers(numbers)) }
        public static func json(_ place: String, _ text: String) -> Self { Self(place: place, kind: .text, content: .text(text)) }
        public static func write(_ place: String, _ value: some Encodable) throws(RenderingError) -> Self {
            json(place, String(decoding: try RenderingError.bridging(as: { .renderFailed($0) }) { try JSONEncoder().encode(value) }, as: UTF8.self))
        }
        public static func lay(_ design: MaterialDesign, at place: String) -> Self { Self(place: place, kind: .design, content: .design(design)) }
        public static func move(_ source: String, to place: String) -> Self { Self(place: place, kind: .move, content: .text(source)) }
        public static func copy(_ source: String, to place: String) -> Self { Self(place: place, kind: .copy, content: .text(source)) }
        public static func take(variant name: String, at place: String = "") -> Self { Self(place: place, kind: .variant, content: .text(name)) }
        public static func update(_ place: String = "") -> Self { Self(place: place, kind: .update, content: .nothing) }
        public static func keep(_ place: String = "") -> Self { Self(place: place, kind: .keep, content: .nothing) }
        public static func restore(_ place: String) -> Self { Self(place: place, kind: .restore, content: .nothing) }

        @unsafe fileprivate func record(in arena: RecordArena) -> material_edit {
            let (value, count): (UnsafeRawPointer?, Int) =
                switch content {
                case .nothing: (nil, 0)
                case .text(let text): unsafe (UnsafeRawPointer(arena.copy(text.utf8CString)), text.utf8.count)
                case .numbers(let numbers): unsafe (UnsafeRawPointer(arena.copy(numbers)), numbers.count)
                case .design(let design): unsafe (unsafeBitCast(design.handle, to: UnsafeRawPointer.self), 1)
                }
            return unsafe material_edit(place: arena.copy(place.utf8CString), value: value, count: count, kind: kind, reserved: 0)
        }
    }
}

extension URL {
    fileprivate func path(from folder: [String]) -> String {
        let parts = standardizedFileURL.pathComponents
        let shared = zip(parts, folder).prefix { one, other in one == other }.count
        return (Array(repeating: "..", count: folder.count - shared) + parts.dropFirst(shared)).joined(separator: "/")
    }
}
