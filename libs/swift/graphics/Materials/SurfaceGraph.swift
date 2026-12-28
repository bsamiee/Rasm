internal import Foundation
public import OrderedCollections
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct SurfaceGraph: Equatable, Sendable {
    public struct Link: Hashable, Sendable {
        public let node: String
        public let type: String
        public let outlet: String?
    }

    public enum Value: Equatable, Sendable {
        case number(Float)
        case integer(Int)
        case flag(Bool)
        case color(SIMD3<Float>)
        case vector(SIMD3<Float>)
        case pair(SIMD2<Float>)
        case lanes(SIMD4<Float>)
        case length(Float)
        case size(SIMD2<Float>)
        case text(String)
        case file(String, colorSpace: String? = nil)
        case link(Link)

        public var type: String {
            switch self {
            case .number, .length: "float"
            case .integer: "integer"
            case .flag: "boolean"
            case .color: "color3"
            case .vector: "vector3"
            case .pair, .size: "vector2"
            case .lanes: "vector4"
            case .text: "string"
            case .file: "filename"
            case .link(let link): link.type
            }
        }

        var link: Link? {
            switch self {
            case .link(let link): link
            case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .file: nil
            }
        }

        var text: String? {
            switch self {
            case .text(let text): text
            case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .file, .link: nil
            }
        }

        var isFinite: Bool {
            switch self {
            case .number(let value), .length(let value): value.isFinite
            case .pair(let value), .size(let value): value.isFinite
            case .color(let value), .vector(let value): value.isFinite
            case .lanes(let value): value.isFinite
            case .integer, .flag, .text, .file, .link: true
            }
        }

        func outlet(_ lane: String) -> Self { link.map { link in .link(Link(node: link.node, type: "float", outlet: lane)) } ?? self }

        var isNeutral: Bool {
            switch self {
            case .number(let value), .length(let value): value == 0
            case .integer(let value): value == 0
            case .flag(let value): !value
            case .color(let value), .vector(let value): value == .zero
            case .file(let name, _): name.isEmpty
            case .text: true
            case .pair, .lanes, .size, .link: false
            }
        }
    }

    public struct Node: Equatable, Sendable {
        public let category: String
        public let type: String
        public let inputs: OrderedDictionary<String, Value>

        public init(_ category: String, _ type: String, _ inputs: OrderedDictionary<String, Value> = [:]) { (self.category, self.type, self.inputs) = (category, type, inputs) }
    }

    public var address: String
    public var name: String
    public var nodes: OrderedDictionary<String, Node> = [:]
    public var surface: Value? = nil
    public var displacement: Value? = nil
    public var occlusion: Value? = nil
    public var statement: OrderedDictionary<String, String> = [:]
    public var unread: [String] = []

    public init(_ name: String, at address: String? = nil, stating statement: OrderedDictionary<String, String> = [:]) { (self.name, self.address, self.statement) = (name, address ?? name, statement) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceGraph {
    package init(picture: String, named name: String) {
        self.init(name)
        let seen = add("picture", "image", "vector4", ["file": .file(picture, colorSpace: "srgb_texture")])
        surface = add("surface", "open_pbr_surface", "surfaceshader", ["base_color": seen, "specular_roughness": .number(0.5)])
    }

    func placed(in document: String) -> Self {
        var graph = self
        graph.address = "\(document)#\(address)"
        return graph
    }

    @discardableResult public mutating func add(_ name: String, _ category: String, _ type: String, _ inputs: OrderedDictionary<String, Value> = [:]) -> Value {
        nodes[name] = Node(category, type, inputs)
        return .link(Link(node: name, type: type, outlet: nil))
    }

    mutating func scaled(_ name: String, _ picture: Value?, by factor: Value) -> Value {
        picture.map { picture in add("\(name)_scaled", "multiply", factor.type, ["in1": picture, "in2": factor]) } ?? factor
    }

    func ordered() throws(RenderingError) -> OrderedDictionary<String, Node> {
        var waiting = [occlusion, displacement, surface].compactMap { value in value?.link?.node }.map { name in (name: name, isDone: false) }
        var (open, done): (Set<String>, OrderedDictionary<String, Node>) = ([], [:])
        while let (name, isDone) = waiting.popLast() {
            switch (nodes[name], isDone, open.contains(name)) {
            case (let node?, true, _):
                open.remove(name)
                done[name] = node
            case (.some, false, true): throw .refused(RenderingError.Refusal(.circular, stating: "\(self.name) runs in a circle through \(name)"))
            case (let node?, false, false) where node.inputs.values.contains { value in !value.isFinite }:
                throw .refused(RenderingError.Refusal(.malformed, stating: "\(self.name) states a number without an end in \(name)"))
            case (let node?, false, false) where done[name] == nil:
                open.insert(name)
                waiting.append((name, true))
                waiting += node.inputs.values.compactMap { value in value.link?.node }.map { name in (name, false) }
            case (.some, false, false), (nil, _, _): ()
            }
        }
        return done
    }
}

extension OrderedDictionary<String, String> {
    var texel: [String: [Float]] { self["material:texel"].flatMap { text in try? JSONDecoder().decode([String: [Float]].self, from: Data(text.utf8)) } ?? [:] }
    var texelMeters: Float? { self["material:texel-meters"].flatMap { text in Float(text) }.flatMap { texel in texel > 0 && texel <= 1000 ? texel : nil } }

    init(json text: String?) {
        let stated = text.flatMap { text in try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) } ?? [:]
        self.init(uniqueKeysWithValues: stated.sorted { one, other in one.key < other.key })
    }

    var json: String {
        func quoted(_ text: String) -> String { "\"\(text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\"" }
        return "{\(sorted { one, other in one.key < other.key }.map { key, value in "\(quoted(key)):\(quoted(value))" }.joined(separator: ","))}"
    }
}
