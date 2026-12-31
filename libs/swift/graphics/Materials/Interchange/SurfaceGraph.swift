internal import OrderedCollections
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceGraph: Sendable {
    enum Port: String, Sendable {
        case float, integer, boolean, color3, vector2, vector3, vector4, normal3, string, filename
        case surface = "surfaceshader"
        case displacement = "displacementshader"
    }

    struct Link: Sendable {
        let node: String
        let type: Port
        let outlet: String?
    }

    enum Value: Sendable {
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

        var type: Port {
            switch self {
            case .number, .length: .float
            case .integer: .integer
            case .flag: .boolean
            case .color: .color3
            case .vector: .vector3
            case .pair, .size: .vector2
            case .lanes: .vector4
            case .text: .string
            case .file: .filename
            case .link(let link): link.type
            }
        }

        var link: Link? {
            switch self {
            case .link(let link): link
            case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .file: nil
            }
        }

        func outlet(_ name: String, _ type: Port) -> Self { link.map { link in .link(Link(node: link.node, type: type, outlet: name)) } ?? self }
    }

    struct Node: Sendable {
        let category: String
        let type: Port
        let inputs: OrderedDictionary<String, Value>
    }

    let name: String
    var nodes: OrderedDictionary<String, Node> = [:]
    var surface: Value?
    var displacement: Value?
    var occlusion: Value?
    let statement: String?

    init(_ name: String, stating statement: String? = nil) { (self.name, self.statement) = (name, statement) }
}

extension SurfaceGraph {
    @discardableResult mutating func add(_ name: String, _ category: String, _ type: Port, _ inputs: OrderedDictionary<String, Value> = [:]) -> Value {
        nodes[name] = Node(category: category, type: type, inputs: inputs)
        return .link(Link(node: name, type: type, outlet: nil))
    }

    mutating func scaled(_ name: String, _ picture: Value, by factor: Float) -> Value { add("\(name)_scaled", "multiply", picture.type, ["in1": picture, "in2": .number(factor)]) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
