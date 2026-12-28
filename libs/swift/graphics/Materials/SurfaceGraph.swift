internal import OrderedCollections
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceGraph: Equatable, Sendable {
    struct Link: Hashable, Sendable {
        let node: String
        let type: String
        let outlet: String?
    }

    enum Value: Equatable, Sendable {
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

        var type: String {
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

        func outlet(_ name: String, _ type: String) -> Self { link.map { link in .link(Link(node: link.node, type: type, outlet: name)) } ?? self }
    }

    struct Node: Equatable, Sendable {
        let category: String
        let type: String
        let inputs: OrderedDictionary<String, Value>

        init(_ category: String, _ type: String, _ inputs: OrderedDictionary<String, Value> = [:]) { (self.category, self.type, self.inputs) = (category, type, inputs) }
    }

    var name: String
    var nodes: OrderedDictionary<String, Node> = [:]
    var surface: Value? = nil
    var displacement: Value? = nil
    var occlusion: Value? = nil
    var statement: OrderedDictionary<String, String> = [:]

    init(_ name: String, stating statement: OrderedDictionary<String, String> = [:]) { (self.name, self.statement) = (name, statement) }
}

extension SurfaceGraph {
    @discardableResult mutating func add(_ name: String, _ category: String, _ type: String, _ inputs: OrderedDictionary<String, Value> = [:]) -> Value {
        nodes[name] = Node(category, type, inputs)
        return .link(Link(node: name, type: type, outlet: nil))
    }

    mutating func scaled(_ name: String, _ picture: Value?, by factor: Value) -> Value {
        picture.map { picture in add("\(name)_scaled", "multiply", factor.type, ["in1": picture, "in2": factor]) } ?? factor
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OrderedDictionary<String, String> {
    var json: String {
        func quoted(_ text: String) -> String { "\"\(text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\"" }
        return "{\(sorted { one, other in one.key < other.key }.map { key, value in "\(quoted(key)):\(quoted(value))" }.joined(separator: ","))}"
    }
}

extension String { var identifier: Self { Self(map { letter in letter.isASCII && (letter.isLetter || letter.isNumber) ? letter : "_" }) } }

extension shading_texture_wrap {
    var names: (address: String, usd: String, materialX: String, gltf: Int128) {
        switch self {
        case .periodic: ("periodic", "repeat", "periodic", 10497)
        case .mirror: ("mirror", "mirror", "mirror", 33648)
        case .clamp: ("clamp", "clamp", "clamp", 33071)
        case .transparent_black: ("black", "black", "constant", 33071)
        }
    }
}
