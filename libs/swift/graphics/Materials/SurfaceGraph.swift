public import OrderedCollections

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
    }

    public struct Node: Equatable, Sendable {
        public let category: String
        public let type: String
        public let inputs: OrderedDictionary<String, Value>

        public init(_ category: String, _ type: String, _ inputs: OrderedDictionary<String, Value> = [:]) { (self.category, self.type, self.inputs) = (category, type, inputs) }
    }

    public var name: String
    public var nodes: OrderedDictionary<String, Node> = [:]
    public var surface: Value? = nil
    public var displacement: Value? = nil
    public var statement: OrderedDictionary<String, String> = [:]

    public init(_ name: String, stating statement: OrderedDictionary<String, String> = [:]) { (self.name, self.statement) = (name, statement) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceGraph {
    @discardableResult public mutating func add(_ name: String, _ category: String, _ type: String, _ inputs: OrderedDictionary<String, Value> = [:]) -> Value {
        nodes[name] = Node(category, type, inputs)
        return .link(Link(node: name, type: type, outlet: nil))
    }

    mutating func scaled(_ name: String, _ picture: Value?, by factor: Value) -> Value {
        picture.map { picture in add("\(name)_scaled", "multiply", factor.type, ["in1": picture, "in2": factor]) } ?? factor
    }
}

extension OrderedDictionary<String, String> {
    var json: String {
        func quoted(_ text: String) -> String { "\"\(text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\"" }
        return "{\(sorted { one, other in one.key < other.key }.map { key, value in "\(quoted(key)):\(quoted(value))" }.joined(separator: ","))}"
    }
}
