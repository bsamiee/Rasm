public import Foundation
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MaterialPattern: Sendable {
    @Init(label: "_") public var kind: MaterialFieldKind
    public var image: (any MTLTexture)? = nil
    public var path: String? = nil
    public var space: MaterialFieldSpace = .automatic
    public var property: MaterialProperty = .base
    public var lane: UInt32 = 0
    public var radius: Float = 0
    public var scale: Float = 1
    public var offset: SIMD3<Float> = .zero
    public var octaves: UInt32 = 1
    public var seed: UInt32 = 0
    public var range: ClosedRange<Float> = 0...1
    public var curve: [MaterialKnot] = []

    fileprivate var record: MaterialField {
        get throws(RenderingError) {
            let limit = Int(material_curve_knots)
            try RenderingError.require(curve.count <= limit, .capacity(curve.count, limit: limit))
            var shape = MaterialCurve()
            shape.count = UInt32(curve.count)
            withUnsafeMutableBytes(of: &shape.knots) { held in curve.withUnsafeBytes { knots in unsafe held.copyMemory(from: knots) } }
            return unsafe MaterialField(
                image: image.map { unsafe opaque($0) }, kind: kind, property: property, lane: lane, radius: radius, scale: scale, offset: PackedFloat3(x: offset.x, y: offset.y, z: offset.z),
                octaves: octaves, seed: seed, least: range.lowerBound, most: range.upperBound, curve: shape, space: space)
        }
    }
}

@MemberwiseInit(.public) public struct Material: Sendable {
    @MemberwiseInit(.public) public struct Control: Sendable {
        @Init(label: "_") public var parameter: String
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

    public func weathered(by next: Self) -> Self {
        let finished = Self(nodes: nodes, formed: nodes.count)
        return finished.then(next)
    }

    private func moved(by count: Int, attaching root: Int? = nil) -> [Node] {
        nodes.enumerated().map { index, node in
            var next = node
            next.before = node.before == 0 && root != index + 1 ? 0 : node.before + count
            next.second = node.second == 0 ? 0 : node.second + count
            return next
        }
    }

    // --- [RECORDS]

    @unsafe func graph(in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> UnsafePointer<MaterialGraph> {
        let records = try unsafe nodes.map { node throws(RenderingError) in
            let varying = try unsafe node.varying.map { control throws(RenderingError) in
                switch library.stages[node.stage]?.parameters[control.parameter] {
                case let place?:
                    unsafe MaterialVarying(
                        least: control.least, most: control.most, offset: UInt32(place.offset), lanes: UInt32(place.lanes), scalar: place.scalar, reserved: 0, field: try control.pattern.record)
                case nil: throw .functionNotFound(["\(node.stage).\(control.parameter)"])
                }
            }
            let entries = unsafe node.entries.sorted { one, other in one.key < other.key }.map { place, name in
                unsafe MaterialEntry(place: arena.copy(place.utf8CString), name: arena.copy(name.utf8CString))
            }
            return unsafe MaterialNode(
                stage: arena.copy(node.stage.utf8CString), record: UnsafeRawPointer(arena.copy(node.record)), size: node.record.count, varying: arena.copy(varying), varyingCount: varying.count,
                before: UInt32(node.before), second: UInt32(node.second), base: node.base.map { unsafe arena.copy($0.utf8CString) }, name: node.name.map { unsafe arena.copy($0.utf8CString) },
                entries: entries.isEmpty ? nil : arena.copy(entries), entryCount: entries.count)
        }
        return unsafe arena.copy(CollectionOfOne(MaterialGraph(nodes: arena.copy(records), count: records.count, formed: formed)))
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

    let handle: MaterialHandle
    let library: MaterialLibrary
    private let directory: URL?
    public let text: String
    public let images: [Image]
    public let places: [String]

    // --- [DOCUMENTS]

    public convenience init(_ text: String, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        let made = try unsafe library.runtime.made { design, error throws(RenderingError) in try unsafe library.runtime.designRead(library.handle.pointer, text, text.utf8.count, design, error) }
        unsafe self.init(made, in: library, relativeTo: directory)
    }

    public convenience init(contentsOf url: URL, in library: MaterialLibrary) throws(RenderingError) {
        let text = try RenderingError.bridging(as: { .libraryNotFound(url, $0) }, { try String(contentsOf: url, encoding: .utf8) })
        try self.init(text, in: library, relativeTo: url.deletingLastPathComponent())
    }

    public convenience init(_ material: Material, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((arena, material)) {} }
        let images = unsafe material.nodes.enumerated().flatMap { index, node in
            unsafe node.varying.enumerated().compactMap { varying, control in
                unsafe control.pattern.path.map { path in unsafe MaterialImage(path: arena.copy(path.utf8CString), node: index, varying: varying) }
            }
        }
        let graph = try unsafe material.graph(in: library, arena: arena)
        let made = try unsafe library.runtime.made { design, error throws(RenderingError) in
            try unsafe library.runtime.designCreate(library.handle.pointer, graph, images.isEmpty ? nil : arena.copy(images), images.count, design, error)
        }
        unsafe self.init(made, in: library, relativeTo: directory)
    }

    @unsafe private init(_ handle: OpaquePointer, in library: MaterialLibrary, relativeTo directory: URL?) {
        let runtime = library.runtime
        let graph = unsafe runtime.designGraphRead(handle).pointee
        var records: UnsafePointer<MaterialImage>?
        let count = unsafe runtime.designImagesRead(handle, &records)
        self.library = library
        self.handle = unsafe MaterialHandle(handle)
        self.directory = directory
        text = unsafe String(cString: runtime.designTextRead(handle))
        images = unsafe UnsafeBufferPointer(start: records, count: count).map { image in
            let path = unsafe String(cString: image.path)
            let node = unsafe graph.nodes[image.node]
            let control = unsafe UnsafeBufferPointer(start: node.varying, count: node.varyingCount)[image.varying]
            let offset = unsafe Int(control.offset)
            let stage = unsafe library.stages[String(cString: node.stage)]
            let color = stage?.parameters.values.contains { $0.isColor && $0.bytes.contains(offset) } ?? false
            return unsafe Image(path: path, url: URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).absoluteURL, isColor: color, node: image.node, control: image.varying)
        }
        places = unsafe (0..<graph.count).map { node in unsafe String(cString: runtime.designPlaceRead(handle, node)) }
    }

    deinit { unsafe library.runtime.designDestroy(handle.raw) }

    public func edited<Value: Encodable>(_ place: String, to value: Value) throws(RenderingError) -> MaterialDesign {
        let json = try RenderingError.bridging(as: { .renderFailed($0) }) { try JSONEncoder().encode(value) }
        return try edited(place, json: String(decoding: json, as: UTF8.self))
    }

    public func resetting(_ place: String) throws(RenderingError) -> MaterialDesign { try edited(place, json: nil) }

    private func edited(_ place: String, json value: String?) throws(RenderingError) -> MaterialDesign {
        let made = try unsafe library.runtime.made { design, error throws(RenderingError) in try unsafe library.runtime.designEdit(handle.pointer, place, value, design, error) }
        return unsafe MaterialDesign(made, in: library, relativeTo: directory)
    }
}
