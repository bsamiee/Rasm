public import Foundation
public import MaterialsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialPattern: Sendable {
    public var kind: MaterialFieldKind
    public var image: (any MTLTexture)?
    public var path: String?
    public var property: MaterialProperty
    public var lane: UInt32
    public var radius: Float
    public var scale: Float
    public var offset: SIMD3<Float>
    public var octaves: UInt32
    public var seed: UInt32
    public var range: ClosedRange<Float>
    public var curve: [MaterialKnot]

    public init(
        _ kind: MaterialFieldKind, image: (any MTLTexture)? = nil, path: String? = nil, property: MaterialProperty = .base, lane: UInt32 = 0, radius: Float = 0, scale: Float = 1,
        offset: SIMD3<Float> = .zero, octaves: UInt32 = 1, seed: UInt32 = 0, range: ClosedRange<Float> = 0...1, curve: [MaterialKnot] = []
    ) {
        (self.kind, self.image, self.path, self.property, self.lane) = (kind, image, path, property, lane)
        (self.radius, self.scale, self.offset, self.octaves, self.seed) = (radius, scale, offset, octaves, seed)
        (self.range, self.curve) = (range, curve)
    }

    fileprivate var record: MaterialField {
        get throws(RenderingError) {
            let limit = Int(material_curve_knots)
            try RenderingError.require(curve.count <= limit, .capacity(curve.count, limit: limit))
            var shape = MaterialCurve()
            shape.count = UInt32(curve.count)
            withUnsafeMutableBytes(of: &shape.knots) { held in curve.withUnsafeBytes { knots in unsafe held.copyMemory(from: knots) } }
            return unsafe MaterialField(
                image: image.map { unsafe opaque($0) }, kind: kind, property: property, lane: lane, radius: radius, scale: scale, offset: PackedFloat3(x: offset.x, y: offset.y, z: offset.z),
                octaves: octaves, seed: seed, least: range.lowerBound, most: range.upperBound, curve: shape, reserved: 0)
        }
    }
}

public struct Material: Sendable {
    public struct Control: Sendable {
        public var parameter: String
        public var least: SIMD4<Float>
        public var most: SIMD4<Float>
        public var pattern: MaterialPattern

        public init(_ parameter: String, from least: SIMD4<Float>, to most: SIMD4<Float>, over pattern: MaterialPattern) {
            (self.parameter, self.least, self.most, self.pattern) = (parameter, least, most, pattern)
        }
    }

    public struct Node: Sendable {
        public var stage: String
        public var record: Data
        public var varying: [Control]
        public var before: Int
        public var second: Int
        public var base: String?
        public var name: String?
        public var entries: [String: String]

        public init(_ stage: String, _ record: Data, varying: [Control] = [], before: Int, second: Int = 0, base: String? = nil, name: String? = nil, entries: [String: String] = [:]) {
            (self.stage, self.record, self.varying, self.before, self.second) = (stage, record, varying, before, second)
            (self.base, self.name, self.entries) = (base, name, entries)
        }

        public init<Record: BitwiseCopyable>(
            _ stage: String, _ record: Record, varying: [Control] = [], before: Int, second: Int = 0, base: String? = nil, name: String? = nil, entries: [String: String] = [:]
        ) {
            let bytes = withUnsafeBytes(of: record) { bytes in unsafe Data(bytes) }
            self.init(stage, bytes, varying: varying, before: before, second: second, base: base, name: name, entries: entries)
        }
    }

    public var nodes: [Node]
    public var formed: Int

    public init(nodes: [Node] = [], formed: Int = 0) { (self.nodes, self.formed) = (nodes, formed) }

    public func then<Record: BitwiseCopyable>(_ stage: String, _ record: Record, varying: [Control] = [], base: String? = nil, name: String? = nil) -> Self {
        Self(nodes: nodes + [Node(stage, record, varying: varying, before: nodes.count, base: base, name: name)], formed: formed)
    }

    public func then(_ next: Self) -> Self {
        let moved = next.moved(by: nodes.count).map { node in
            var joined = node
            joined.before = node.before == 0 ? nodes.count : node.before
            return joined
        }
        return Self(nodes: nodes + moved, formed: formed)
    }

    public func joined<Record: BitwiseCopyable>(with other: Self, by stage: String, _ record: Record, varying: [Control] = [], base: String? = nil, name: String? = nil) -> Self {
        let both = nodes + other.moved(by: nodes.count)
        return Self(nodes: both + [Node(stage, record, varying: varying, before: nodes.count, second: both.count, base: base, name: name)], formed: formed)
    }

    public func weathered(by next: Self) -> Self {
        let finished = Self(nodes: nodes, formed: nodes.count)
        return finished.then(next)
    }

    private func moved(by count: Int) -> [Node] {
        nodes.map { node in
            var next = node
            next.before = node.before == 0 ? 0 : node.before + count
            next.second = node.second == 0 ? 0 : node.second + count
            return next
        }
    }

    // --- [RECORDS]

    var images: [any MTLTexture] { nodes.flatMap(\.varying).compactMap(\.pattern.image) }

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
            let entries = unsafe node.entries.sorted { $0.key < $1.key }.map { place, name in unsafe MaterialEntry(place: arena.copy(place.utf8CString), name: arena.copy(name.utf8CString)) }
            return unsafe MaterialNode(
                stage: arena.copy(node.stage.utf8CString), record: UnsafeRawPointer(arena.copy(node.record)), size: node.record.count, varying: arena.copy(varying), varyingCount: varying.count,
                before: UInt32(node.before), second: UInt32(node.second), base: node.base.map { unsafe arena.copy($0.utf8CString) }, name: node.name.map { unsafe arena.copy($0.utf8CString) },
                entries: entries.isEmpty ? nil : arena.copy(entries), entryCount: entries.count)
        }
        return unsafe arena.copy(CollectionOfOne(MaterialGraph(nodes: arena.copy(records), count: records.count, formed: formed)))
    }
}

@safe public final class MaterialDesign: Sendable {
    public struct Image: Equatable, Sendable {
        public let path: String
        public let node: Int
        public let control: Int
    }

    let library: MaterialLibrary
    let address: UInt

    public let text: String
    public let images: [Image]
    public let places: [String]

    // --- [DOCUMENTS]

    public convenience init(_ text: String, in library: MaterialLibrary, loading load: (Image) throws(RenderingError) -> (any MTLTexture)? = { _ in nil }) throws(RenderingError) {
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.read(OpaquePointer(bitPattern: library.address), text, text.utf8.count, design, error) }
        try self.init(made, in: library, loading: load)
    }

    public convenience init(contentsOf url: URL, in library: MaterialLibrary, loading load: (Image) throws(RenderingError) -> (any MTLTexture)? = { _ in nil }) throws(RenderingError) {
        let text = try RenderingError.bridging(as: { .libraryNotFound(url, $0) }) { try String(contentsOf: url, encoding: .utf8) }
        try self.init(text, in: library, loading: load)
    }

    public convenience init(_ material: Material, in library: MaterialLibrary) throws(RenderingError) {
        let arena = Arena()
        let images = unsafe material.nodes.enumerated().flatMap { index, node in
            unsafe node.varying.enumerated().compactMap { varying, control in
                unsafe control.pattern.path.map { path in unsafe MaterialImage(path: arena.copy(path.utf8CString), node: index, varying: varying) }
            }
        }
        let graph = try unsafe material.graph(in: library, arena: arena)
        let made = try unsafe library.runtime.made { design, error in
            unsafe library.runtime.design(OpaquePointer(bitPattern: library.address), graph, images.isEmpty ? nil : arena.copy(images), images.count, design, error)
        }
        withExtendedLifetime((arena, material)) {}
        try self.init(made, in: library) { image throws(RenderingError) in material.nodes[image.node].varying[image.control].pattern.image }
    }

    private init(
        _ address: UInt, in library: MaterialLibrary, holding held: Set<String> = [], loading load: (Image) throws(RenderingError) -> (any MTLTexture)?
    ) throws(RenderingError) {
        let (runtime, handle) = unsafe (library.runtime, OpaquePointer(bitPattern: address))
        var records: UnsafePointer<MaterialImage>?
        let count = unsafe runtime.images(handle, &records)
        self.library = library
        self.address = address
        text = unsafe String(cString: runtime.text(handle))
        images = unsafe UnsafeBufferPointer(start: records, count: count).map { image in unsafe Image(path: String(cString: image.path), node: image.node, control: image.varying) }
        places = unsafe (0..<runtime.graph(handle).pointee.count).map { node in unsafe String(cString: runtime.node(handle, node)) }
        _ = try images.enumerated().filter { !held.contains($0.element.path) }.map { index, image throws(RenderingError) in
            let texture = try load(image)
            unsafe runtime.picture(handle, index, texture.map { unsafe opaque($0) })
        }
    }

    deinit { unsafe library.runtime.drop(OpaquePointer(bitPattern: address)) }

    public func edited(_ place: String, to value: String?, loading load: (Image) throws(RenderingError) -> (any MTLTexture)? = { _ in nil }) throws(RenderingError) -> MaterialDesign {
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.edit(OpaquePointer(bitPattern: address), place, value, design, error) }
        return try MaterialDesign(made, in: library, holding: Set(images.map(\.path)), loading: load)
    }
}
