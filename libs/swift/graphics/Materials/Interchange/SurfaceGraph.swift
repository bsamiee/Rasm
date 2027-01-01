internal import OrderedCollections
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceGraph: Sendable {
    enum Port: String, Sendable {
        case float, integer, boolean, color3, vector2, vector3, vector4, normal3, string, token, filename
        case surface = "surfaceshader"
        case displacement = "displacementshader"
    }

    enum Shader: String, Sendable {
        case preview = "UsdPreviewSurface"
        case coordinates = "UsdPrimvarReader_float2"
        case texture = "UsdUVTexture"
        case openPbr = "open_pbr_surface"
        case image, tiledimage, constant, normalmap, displacement, mix, remap, multiply, add, divide, clamp, invert, sqrt, extract, magnitude, atan2, rotate3d
    }

    enum Unit: String, Sendable {
        case meter, centimeter, micron
        case luminance = "candela_per_square_meter"
    }

    enum Outlet: String, Sendable { case out, surface, displacement, result, rgb, r, g, b, a }

    enum Value: Sendable {
        case number(Float, unit: Unit? = nil)
        case integer(Int)
        case flag(Bool)
        case color(SIMD3<Float>, unit: Unit? = nil)
        case vector(SIMD3<Float>)
        case normal(SIMD3<Float>)
        case pair(SIMD2<Float>)
        case lanes(SIMD4<Float>)
        case size(SIMD2<Float>)
        case text(String)
        case token(String)
        case file(String, colorSpace: String? = nil)
        case link(String, Port, Outlet = .out, unit: Unit? = nil)

        var unit: Unit? {
            switch self {
            case .number(_, let unit), .color(_, let unit), .link(_, _, _, let unit): unit
            case .size: .meter
            default: nil
            }
        }

        var type: Port {
            switch self {
            case .number: .float
            case .integer: .integer
            case .flag: .boolean
            case .color: .color3
            case .vector: .vector3
            case .normal: .normal3
            case .pair, .size: .vector2
            case .lanes: .vector4
            case .text: .string
            case .token: .token
            case .file: .filename
            case .link(_, let type, _, _): type
            }
        }
    }

    struct Node: Sendable {
        let category: Shader
        let type: Port
        let inputs: OrderedDictionary<String, Value>

        var definition: String {
            let name = category.rawValue
            return switch category {
            case .preview, .coordinates, .texture: name
            case .displacement, .normalmap: "ND_\(name)_float"
            case .extract, .magnitude: "ND_\(name)_\((inputs["in"]?.type ?? type).rawValue)"
            case .multiply, .remap: "ND_\(name)_\(type.rawValue)\(type != .float && inputs.values.contains { value in value.type == .float } ? "FA" : "")"
            default: "ND_\(name)_\(type.rawValue)"
            }
        }
    }

    static let version = "1.39"
    let name: String
    let statement: String?
    var nodes: OrderedDictionary<String, Node> = [:]
    var surface: Value?
    var displacement: Value?
    var occlusion: Value?

    init(_ name: String, stating statement: String? = nil) { (self.name, self.statement) = (name, statement) }

    @discardableResult mutating func add(_ name: String, _ category: Shader, _ type: Port, _ inputs: OrderedDictionary<String, Value>, outlet: Outlet = .out, unit: Unit? = nil) -> Value {
        nodes[name] = Node(category: category, type: type, inputs: inputs)
        return .link(name, type, outlet, unit: unit)
    }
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
