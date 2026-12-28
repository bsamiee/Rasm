public import Foundation
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MaterialPattern: Sendable {
    @Init(label: "_") public var kind: material_field_kind
    public var image: (any MTLTexture)? = nil
    public var path: String? = nil
    public var space: material_field_space = .automatic
    public var property: material_property = .base
    public var lane: UInt32 = 0
    public var radius: Float = 0
    public var scale: Float = 1
    public var offset: SIMD3<Float> = .zero
    public var octaves: UInt32 = 1
    public var seed: UInt32 = 0
    public var range: ClosedRange<Float> = 0...1
    public var curve: [material_knot] = []

    @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_field {
        let limit = Int(material_curve_knots)
        try RenderingError.require(curve.count <= limit, .capacity(curve.count, limit: limit))
        var shape = material_curve()
        shape.count = UInt32(curve.count)
        withUnsafeMutableBytes(of: &shape.knots) { held in curve.withUnsafeBytes { knots in unsafe held.copyMemory(from: knots) } }
        return try unsafe material_field(
            image: image.map(library.opaque), kind: kind, property: property, lane: lane, radius: radius, scale: scale, offset: packed_float3(offset), octaves: octaves, seed: seed,
            least: range.lowerBound, most: range.upperBound, curve: shape, space: space)
    }
}

@MemberwiseInit(.public) public struct Material: Sendable {
    @MemberwiseInit(.public) public struct Control: Sendable {
        @Init(label: "_") public var parameter: String
        public var lanes: Range<Int>? = nil
        @Init(label: "from") public var least: SIMD4<Float>
        @Init(label: "to") public var most: SIMD4<Float>
        @Init(label: "over") public var pattern: MaterialPattern
    }

    @MemberwiseInit(.public) public struct Node: Sendable {
        @Init(label: "_") public var stage: String
        @Init(label: "_") public var record: Data
        public var varying: [Control] = []
        public var before: Int
        public var second: Int = 0
        public var base: String? = nil
        public var name: String? = nil
        public var entries: [String: String] = [:]

        public init<Record: BitwiseCopyable>(
            _ stage: String, _ record: Record, varying: [Control] = [], before: Int, second: Int = 0, base: String? = nil, name: String? = nil, entries: [String: String] = [:]
        ) {
            let bytes = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }
            self.init(stage, bytes, varying: varying, before: before, second: second, base: base, name: name, entries: entries)
        }
    }

    public var nodes: [Node] = []
    public var formed: Int = 0

    public func then<Record: BitwiseCopyable>(_ stage: String, _ record: Record, varying: [Control] = [], base: String? = nil, name: String? = nil) -> Self {
        Self(nodes: nodes + [Node(stage, record, varying: varying, before: nodes.count, base: base, name: name)], formed: formed)
    }

    public func then(_ next: Self) -> Self {
        let root = next.nodes.indices.reversed().reduce(next.nodes.count) { surface, index in
            let before = next.nodes[index].before
            return surface == index + 1 && before > 0 ? before : surface
        }
        let boundary = formed == 0 && next.formed > 0 ? nodes.count + next.formed : formed
        return Self(nodes: nodes + next.moved(by: nodes.count, attaching: root), formed: boundary)
    }

    public func joined<Record: BitwiseCopyable>(with other: Self, by stage: String, _ record: Record, varying: [Control] = [], base: String? = nil, name: String? = nil) -> Self {
        let both = nodes + other.moved(by: nodes.count)
        return Self(nodes: both + [Node(stage, record, varying: varying, before: nodes.count, second: both.count, base: base, name: name)], formed: formed)
    }

    public func weathered(by next: Self) -> Self { Self(nodes: nodes, formed: nodes.count).then(next) }

    private func moved(by count: Int, attaching root: Int? = nil) -> [Node] {
        nodes.enumerated().map { index, node in
            var next = node
            next.before = node.before == 0 && root != index + 1 ? 0 : node.before + count
            next.second = node.second == 0 ? 0 : node.second + count
            return next
        }
    }

    // --- [RECORDS]

    @unsafe func graph(in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> UnsafePointer<material_graph> {
        let records = try unsafe nodes.map { node throws(RenderingError) in
            let (before, second): (UInt32, UInt32) =
                switch (UInt32(exactly: node.before), UInt32(exactly: node.second)) {
                case (let before?, let second?): (before, second)
                default: throw .unmet(.parameters)
                }
            let varying = try unsafe node.varying.map { control throws(RenderingError) in
                switch library.stages[node.stage]?.parameters[control.parameter] {
                case let place?:
                    let available = 0..<place.lanes
                    let lanes = control.lanes ?? available
                    try RenderingError.require(!lanes.isEmpty && lanes.clamped(to: available) == lanes, .parameters)
                    return try unsafe material_varying(
                        least: control.least, most: control.most, offset: UInt32(place.byteOffset(of: lanes.lowerBound)), lanes: UInt32(lanes.count), scalar: place.scalar, reserved: 0,
                        field: control.pattern.record(in: library))
                case nil: throw .functionNotFound(["\(node.stage).\(control.parameter)"])
                }
            }
            let entries = unsafe node.entries.sorted { one, other in one.key < other.key }.map { place, name in
                unsafe material_entry(place: arena.copy(place.utf8CString), name: arena.copy(name.utf8CString))
            }
            return unsafe material_node(
                stage: arena.copy(node.stage.utf8CString), record: UnsafeRawPointer(arena.copy(node.record)), size: node.record.count, varying: arena.buffer(varying), varying_count: varying.count,
                before: before, second: second, base: node.base.map { unsafe arena.copy($0.utf8CString) }, name: node.name.map { unsafe arena.copy($0.utf8CString) }, entries: arena.buffer(entries),
                entry_count: entries.count)
        }
        return unsafe arena.copy(CollectionOfOne(material_graph(nodes: arena.copy(records), count: records.count, formed: formed)))
    }
}

@safe public final class MaterialDesign: Sendable {
    public struct Image: Hashable, Sendable {
        public let path: String
        public let url: URL
        public let isColor: Bool
        public let node: Int
        public let control: Int
    }

    let handle: material_design
    let library: MaterialLibrary
    private let directory: URL?
    public let text: String
    public let images: [Image]
    public let places: [String]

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

    public convenience init(_ material: Material, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((library, arena, material)) {} }
        let images = unsafe material.nodes.enumerated().flatMap { index, node in
            unsafe node.varying.enumerated().compactMap { varying, control in
                unsafe control.pattern.path.map { path in unsafe material_image(path: arena.copy(path.utf8CString), node: index, varying: varying) }
            }
        }
        let graph = try unsafe material.graph(in: library, arena: arena)
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_create(library.handle, graph, arena.buffer(images), images.count, design, error) }
        unsafe self.init(made, in: library, relativeTo: directory)
    }

    @unsafe private init(_ handle: material_design, in library: MaterialLibrary, relativeTo directory: URL?) {
        let runtime = library.runtime
        let graph = unsafe runtime.design_graph_read(handle).pointee
        var records: UnsafePointer<material_image>?
        let count = unsafe runtime.design_images_read(handle, &records)
        self.library = library
        self.directory = directory
        text = unsafe String(cString: runtime.design_text_read(handle))
        images = unsafe UnsafeBufferPointer(start: records, count: count).map { image in
            let path = unsafe String(cString: image.path)
            let node = unsafe graph.nodes[image.node]
            let control = unsafe UnsafeBufferPointer(start: node.varying, count: node.varying_count)[image.varying]
            let offset = unsafe Int(control.offset)
            let stage = unsafe library.stages[String(cString: node.stage)]
            let color = stage?.parameters.values.contains { $0.containsColor(at: offset) } ?? false
            return unsafe Image(path: path, url: URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).absoluteURL, isColor: color, node: image.node, control: image.varying)
        }
        places = unsafe (0..<graph.count).map { node in unsafe String(cString: runtime.design_place_read(handle, node)) }
        unsafe self.handle = handle
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.design_destroy(handle) } }

    public func edited<Value: Encodable>(_ place: String, to value: Value) throws(RenderingError) -> MaterialDesign {
        let json = try RenderingError.bridging(as: { .renderFailed($0) }) { try JSONEncoder().encode(value) }
        return try edited(place, json: String(decoding: json, as: UTF8.self))
    }

    public func resetting(_ place: String) throws(RenderingError) -> MaterialDesign { try edited(place, json: nil) }

    private func edited(_ place: String, json value: String?) throws(RenderingError) -> MaterialDesign {
        defer { withExtendedLifetime(self) {} }
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_edit(handle, place, value, design, error) }
        return unsafe MaterialDesign(made, in: library, relativeTo: directory)
    }
}
