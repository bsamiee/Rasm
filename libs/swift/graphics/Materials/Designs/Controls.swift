internal import Algorithms
public import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

extension MaterialDesign {
    public struct Image: Hashable, Sendable {
        public let place: String
        public let path: String
        public let isColor: Bool
        public let page: Int
        public let layer: String?
        public let picture: FieldPicture?

        public var url: URL? { picture?.fileURL }
    }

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

    public enum Value: Sendable {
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

        func at(_ path: String) -> Control? {
            switch value {
            case _ where place == path: self
            case .part(let controls): controls.firstNonNil { control in control.at(path) }
            case .rows(let rows): rows.joined().firstNonNil { control in control.at(path) }
            case .numbers, .choice, .reference, .picture, .word, .response, .guide: nil
            }
        }
    }

    public struct Step: Identifiable, Sendable {
        public let place: String
        public let stage: MaterialLibrary.Stage
        public let entries: [Entry]
        public let before: Int?
        public let second: Int?
        let graph: MaterialGraph
        private let index: Int
        private let isField: Bool

        @unsafe fileprivate init(_ node: material_node, stage: MaterialLibrary.Stage, at index: Int, isField: Bool, of graph: MaterialGraph) {
            (self.stage, self.graph, self.index, self.isField) = (stage, graph, index, isField)
            place = unsafe node.place.map { place in unsafe String(cString: place) } ?? ""
            entries = unsafe node.listed.map { entry in unsafe Entry(entry) }
            (before, second) = unsafe (node.before == 0 ? nil : Int(node.before) - 1, node.second == 0 ? nil : Int(node.second) - 1)
        }

        public var id: String { name.map { name in isField ? "fields.\(name)" : "surfaces.\(name)" } ?? place }
        public var name: String? { entries.first { entry in entry.place.isEmpty }?.name }
        public var preset: String? { entries.first { entry in entry.place.isEmpty }?.preset }

        public var controls: [Control] {
            graph.reading { held in
                let node = unsafe held.nodes(areFields: isField)[index]
                let standard = unsafe node.standard.map { usual in unsafe UnsafeRawBufferPointer(start: usual, count: stage.size) }
                return unsafe NodeReading(node, for: self).controls(of: stage.name, in: UnsafeRawBufferPointer(start: node.record, count: stage.size), beside: standard)
            }
        }

        public func names(for control: Control) -> [String?] {
            switch control.parameter.kind {
            case .field, .surface:
                graph.reading { held in
                    let fields = control.parameter.kind == .field
                    let nodes = unsafe held.nodes(areFields: fields)
                    let declarations = graph.storage.declarations
                    let known = unsafe nodes.lazy.filter { node in unsafe declarations[String(cString: node.stage)] != nil }
                    return unsafe known.prefix(fields == isField ? index : nodes.count).map { node in
                        let root = unsafe node.listed.first { entry in unsafe entry.place.pointee == 0 }
                        return unsafe root?.name.map { name in unsafe String(cString: name) }
                    }
                }
            case .entry: listed(control.parameter.part ?? "", around: control.place.dropFirst(place.count + 1))
            case .number, .color, .choice, .word, .part, .picture, .guide, .response, .rows: []
            }
        }

        func names(in list: String) -> [Int: String?] {
            let prefix = "\(list)["
            let rows = entries.lazy.filter { entry in entry.place.hasPrefix(prefix) && entry.place.hasSuffix("]") }
            return Dictionary(rows.compactMap { entry in Int(entry.place.dropFirst(prefix.count).dropLast()).map { row in (row, entry.name) } }) { first, _ in first }
        }

        private func listed(_ list: String, around path: Substring) -> [String?] {
            let around = sequence(first: path) { path in path.lastIndex(of: ".").map { dot in path[..<dot] } }.dropFirst()
            let outer = around.map { path in "\(path).\(list)" } + [list]
            return outer.firstNonNil { list in
                let rows = names(in: list)
                return rows.keys.max().map { last in (0...last).map { row in rows[row, default: nil] } }
            } ?? []
        }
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

extension MaterialDesign.Following {
    @unsafe fileprivate init(_ control: field_control, from first: Int, isHeld: Bool) {
        (field, lanes) = unsafe (Int(control.field) - 1, first..<(first + Int(control.lanes)))
        (lane, reach, response) = unsafe (control.lane, control.reach, FieldResponse(control.response))
        self.isHeld = isHeld
    }
}

enum MaterialGraph: Sendable {
    case design(MaterialDesign.Document)
    case program(MaterialProgram)
    case preset(MaterialLibrary.Preset)

    var storage: MaterialLibrary.Storage {
        switch self {
        case .design(let design): design.library.storage
        case .program(let program): program.library.storage
        case .preset(let preset): preset.storage
        }
    }

    var images: [MaterialDesign.Image] {
        switch self {
        case .design(let design): design.images
        case .program(let program): program.images
        case .preset: []
        }
    }

    var seed: UInt32 { reading { graph in unsafe graph.seed } }
    var weathered: Range<Int> { reading { graph in unsafe (graph.formed == 0 ? graph.count : graph.formed)..<graph.count } }

    @safe func reading<Value>(_ read: (material_graph) -> Value) -> Value {
        defer { extendLifetime(self) }
        switch self {
        case .design(let design): return unsafe read(storage.runtime.design_graph_read(design.handle).pointee)
        case .program(let program): return unsafe read(storage.runtime.program_graph_read(program.handle).pointee)
        case .preset(let preset):
            var graph = unsafe material_graph()
            let record = unsafe preset.record
            unsafe (graph.nodes, graph.count, graph.fields, graph.field_count) = (record.node, 1, record.fields, record.field_count)
            return unsafe read(graph)
        }
    }

    func steps(areFields: Bool) -> [MaterialDesign.Step] {
        reading { graph in
            unsafe graph.nodes(areFields: areFields).enumerated().compactMap { index, node in
                let name = unsafe String(cString: node.stage)
                let stage =
                    switch self {
                    case .design(let design): design.library.stages[name]
                    case .program(let program): program.library.stages[name]
                    case .preset(let preset): preset.storage.stage(name)
                    }
                return stage.map { stage in unsafe MaterialDesign.Step(node, stage: stage, at: index, isField: areFields, of: self) }
            }
        }
    }
}

@safe private struct NodeReading {
    struct Place {
        var path = ""
        var start = 0
        var rows: UInt32? = 0
        var row: UInt32 = 0
        var isStated = false
    }

    private let step: MaterialDesign.Step
    private let stated: Set<String>
    private let names: [String: String]
    private let followed: [(control: field_control, isHeld: Bool)]

    init(_ node: material_node, for step: MaterialDesign.Step) {
        self.step = step
        unsafe stated = Set(UnsafeBufferPointer(start: node.stated, count: node.stated_count).map { place in unsafe String(cString: place) })
        names = Dictionary(step.entries.compactMap { entry in entry.name.map { name in (entry.place, name) } }) { first, _ in first }
        let moving: [(control: field_control, isHeld: Bool)] = unsafe UnsafeBufferPointer(start: node.controls, count: node.control_count).map { control in unsafe (control, false) }
        let held: [(control: field_control, isHeld: Bool)] = unsafe UnsafeBufferPointer(start: node.held, count: node.held_count).map { control in unsafe (control, true) }
        unsafe followed = moving + held
    }

    func controls(of part: String?, in record: UnsafeRawBufferPointer, beside standard: UnsafeRawBufferPointer?, at place: Place = Place()) -> [MaterialDesign.Control] {
        (declaration(of: part)?.parameters ?? [:]).values.lazy.filter { parameter in !parameter.flags.contains(.supplied) }.flatMap { parameter in
            let size = parameter.kind == .part ? declaration(of: parameter.part)?.size : nil
            let stride = size ?? max(1, parameter.lanes) * Int(parameter.scalar.size)
            let path = place.path.isEmpty ? parameter.name : "\(place.path).\(parameter.name)"
            let isStated = stated.contains(path)
            return (0..<max(1, parameter.count)).map { index in
                let name = parameter.count == 0 ? path : "\(path)[\(index)]"
                let own = Place(path: name, start: place.start + parameter.offset + index * stride, rows: place.rows, row: place.row, isStated: isStated)
                return unsafe control(parameter, in: record, beside: standard, at: own)
            }
        }
    }

    private func declaration(of part: String?) -> MaterialLibrary.Storage.Declaration? { part.flatMap { part in step.graph.storage.declarations[part] } }

    private func control(_ parameter: MaterialLibrary.Parameter, in record: UnsafeRawBufferPointer, beside standard: UnsafeRawBufferPointer?, at place: Place) -> MaterialDesign.Control {
        let width = Int(parameter.scalar.size)
        let following = unsafe followed.compactMap { entry -> MaterialDesign.Following? in
            let (offset, isOwn) = unsafe (Int(entry.control.offset) - place.start, entry.control.rows == place.rows && entry.control.row == place.row)
            let (lane, remainder) = offset.quotientAndRemainder(dividingBy: width)
            return unsafe isOwn && remainder == 0 && (0..<parameter.lanes).contains(lane) ? MaterialDesign.Following(entry.control, from: lane, isHeld: entry.isHeld) : nil
        }
        return unsafe MaterialDesign.Control(
            place: "\(step.place).\(place.path)", parameter: parameter, value: value(of: parameter, in: record, beside: standard, at: place),
            standard: standard.map { usual in unsafe value(of: parameter, in: usual, beside: nil, at: place) }, isStated: place.isStated, following: following)
    }

    private func value(of parameter: MaterialLibrary.Parameter, in record: UnsafeRawBufferPointer, beside standard: UnsafeRawBufferPointer?, at place: Place) -> MaterialDesign.Value {
        func number(_ lane: Int) -> Double {
            let offset = place.start + lane * Int(parameter.scalar.size)
            return switch parameter.scalar {
            case .float32: unsafe Double(record.loadUnaligned(fromByteOffset: offset, as: Float.self))
            case .float16: unsafe Double(record.loadUnaligned(fromByteOffset: offset, as: Float16.self))
            case .uint32: unsafe Double(record.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            case .int32: unsafe Double(record.loadUnaligned(fromByteOffset: offset, as: Int32.self))
            case .uint16: unsafe Double(record.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            case .uint8: unsafe Double(record[offset])
            }
        }
        switch parameter.kind {
        case .number, .color: return .numbers((0..<max(1, parameter.lanes)).map(number))
        case .choice:
            let numbers = (0..<max(1, parameter.lanes)).map(number)
            let names = Int128(exactly: numbers[0]).flatMap { bits in parameter.cases.names(for: bits, isCombined: parameter.isCombined) }
            return names.map(MaterialDesign.Value.choice) ?? .numbers(numbers)
        case .entry, .surface, .field: return .reference(Int(number(0)))
        case .picture: return .picture(step.graph.images.first { image in image.place == "\(step.place).\(place.path)" })
        case .word:
            let named = parameter.name == "name" ? String(place.path.prefix(upTo: place.path.lastIndex(of: ".") ?? place.path.startIndex)) : place.path
            return .word(names[named] ?? "")
        case .response: return unsafe .response(FieldResponse(record.loadUnaligned(fromByteOffset: place.start, as: field_response.self)))
        case .guide:
            let guide = unsafe record.loadUnaligned(fromByteOffset: place.start, as: material_guide.self)
            return unsafe .guide(FieldResponse(guide.response), field: guide.field == 0 ? nil : Int(guide.field) - 1, lane: guide.lane, extent: SIMD2(guide.extent))
        case .part: return unsafe .part(controls(of: parameter.part, in: record, beside: standard, at: place))
        case .rows:
            func listed(_ record: UnsafeRawBufferPointer?) -> [UnsafeRawBufferPointer] {
                let first = unsafe record?.loadUnaligned(fromByteOffset: place.start, as: UnsafeRawPointer?.self)
                let count = unsafe record?.loadUnaligned(fromByteOffset: place.start + MemoryLayout<UnsafeRawPointer?>.stride, as: UInt32.self)
                return switch unsafe (first, count, declaration(of: parameter.part)?.size) {
                case (let first?, let count?, let stride?) where stride > 0: unsafe (0..<Int(count)).map { index in unsafe UnsafeRawBufferPointer(start: first + index * stride, count: stride) }
                default: unsafe []
                }
            }
            let (rows, usual) = unsafe (listed(record), listed(standard))
            return unsafe .rows(
                rows.enumerated().map { index, row in
                    let entry = Place(path: "\(place.path)[\(index)]", rows: place.rows == 0 ? UInt32(exactly: place.start + 1) : nil, row: UInt32(index))
                    return unsafe controls(of: parameter.part, in: row, beside: index < usual.count ? usual[index] : nil, at: entry)
                })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary.Preset {
    public var controls: [MaterialDesign.Control] { MaterialGraph.preset(self).steps(areFields: false).first?.controls ?? [] }
    public var fields: [MaterialDesign.Step] { MaterialGraph.preset(self).steps(areFields: true) }
}

extension material_node { @unsafe var listed: UnsafeBufferPointer<material_entry> { unsafe UnsafeBufferPointer(start: entries, count: entry_count) } }

extension material_graph {
    @unsafe fileprivate func nodes(areFields: Bool) -> UnsafeBufferPointer<material_node> { unsafe UnsafeBufferPointer(start: areFields ? fields : nodes, count: areFields ? field_count : count) }

    @unsafe func images(holding held: [String: FieldPicture], relativeTo directory: URL?) -> [MaterialDesign.Image] {
        unsafe UnsafeBufferPointer(start: images, count: image_count).map { image in
            let (path, layer, isColor, page) = unsafe (String(cString: image.path), String(cString: image.layer), image.color != 0, Int(image.page))
            let source = held[path]?.source ?? (path.isEmpty ? nil : .file(URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).absoluteURL))
            let picture = source.map { source in
                var picture = FieldPicture(source, holds: isColor ? .color : .data, page: page)
                picture.region = held[path]?.region
                return picture
            }
            return unsafe MaterialDesign.Image(place: String(cString: image.place), path: path, isColor: isColor, page: page, layer: layer.isEmpty ? nil : layer, picture: picture)
        }
    }
}

extension FieldResponse {
    fileprivate init(_ held: field_response) {
        self.init(
            knots: unsafe UnsafeBufferPointer(start: held.knots.first, count: Int(held.knots.count)).map { knot in Knot(knot.at, knot.value) }, blend: unsafe held.blend, measure: unsafe held.measure)
    }
}

extension FieldPicture {
    var fileURL: URL? {
        switch source {
        case .file(let url): url
        case .content, .texture, .image, .made: nil
        }
    }
}
