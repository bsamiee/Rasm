public import Foundation
internal import Imaging
public import MaterialsLayout
public import OrderedCollections
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialXNode: Equatable, Sendable {
    public indirect enum Value: Equatable, Sendable {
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
        case node(MaterialXNode)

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
            case .node(let node): node.type
            }
        }
    }

    public let name: String
    public let category: String
    public let type: String
    public let inputs: OrderedDictionary<String, Value>

    public init(_ name: String, _ category: String, _ type: String, _ inputs: OrderedDictionary<String, Value>) {
        (self.name, self.category, self.type, self.inputs) = (name, category, type, inputs)
    }

    public var definition: String {
        switch category {
        case "surfacematerial": "ND_surfacematerial"
        case "displacement", "normalmap": "ND_\(category)_float"
        case "extract", "magnitude": "ND_\(category)_\(inputs["in"]?.type ?? type)"
        case "add", "subtract", "multiply", "divide", "clamp", "remap", "invert": "ND_\(category)_\(type)\(type != "float" && inputs.values.contains { value in value.type == "float" } ? "FA" : "")"
        default: "ND_\(category)_\(type)"
        }
    }
}

public struct MaterialXDocument: Equatable, Sendable {
    public let material: MaterialXNode
    public let statement: OrderedDictionary<String, String>

    public init(_ material: MaterialXNode, stating statement: OrderedDictionary<String, String> = [:]) { (self.material, self.statement) = (material, statement) }

    public var nodes: [MaterialXNode] {
        func visit(_ node: MaterialXNode, _ held: inout OrderedDictionary<String, MaterialXNode>) {
            switch held[node.name] {
            case .some: ()
            case nil:
                node.inputs.values.compactMap(\.source).forEach { source in visit(source, &held) }
                held[node.name] = node
            }
        }
        var held: OrderedDictionary<String, MaterialXNode> = [:]
        visit(material, &held)
        return held.values.elements
    }
}

private struct OpenPbrInput: Sendable {
    enum Kind: Sendable {
        case number
        case share
        case length
        case color
        case reach
        case moment
        case normal
    }

    let name: String
    let kind: Kind
    let weight: String?
    let read: @Sendable (material_texel) -> SIMD4<Float>

    init(_ name: String, _ kind: Kind = .number, under weight: String? = nil, _ read: @escaping @Sendable (material_texel) -> SIMD4<Float>) {
        (self.name, self.kind, self.weight, self.read) = (name, kind, weight, read)
    }

    static func number(_ name: String, _ kind: Kind = .number, under weight: String? = nil, _ read: @escaping @Sendable (material_texel) -> Float) -> Self {
        Self(name, kind, under: weight) { texel in SIMD4(repeating: read(texel)) }
    }

    static func moment(_ name: String, under weight: String? = nil, _ read: @escaping @Sendable (material_texel) -> SIMD2<Float>) -> Self {
        Self(name, .moment, under: weight) { texel in
            let moment = read(texel)
            return SIMD4(moment.x, moment.y, moment.y, moment.y)
        }
    }

    var lanes: Int {
        switch kind {
        case .number, .share, .length: 1
        case .color, .reach, .moment, .normal: 3
        }
    }
}

private struct OpenPbrMap: Sendable {
    let input: OpenPbrInput
    let bounds: MeasuredPicture.Bounds

    var isFlat: Bool { input.kind == .normal && !isMap && most == SIMD3(0.5, 0.5, 1) }
    var isMap: Bool { (0..<input.lanes).contains { lane in bounds.least[lane] != bounds.most[lane] } }
    var most: SIMD3<Float> { SIMD3(bounds.most.x, bounds.most.y, bounds.most.z) }

    var range: ClosedRange<Float> {
        let (least, peak) = (bounds.least.x, most.max())
        return switch input.kind {
        case .color: 0...max(1, peak)
        case .share, .reach: 0...max(peak, .leastNormalMagnitude)
        case .moment: -1...1
        case .normal: 0...1
        case .number, .length: least >= 0 && peak <= 1 && input.kind == .number ? 0...1 : least...max(least, peak)
        }
    }

    var storing: @Sendable (material_texel) -> SIMD4<Float> {
        let (read, least, span) = (input.read, range.lowerBound, range.upperBound - range.lowerBound)
        return { texel in (read(texel) - least) / span }
    }

    func file(of stem: String) -> PictureFile { PictureFile(name: "\(stem)_\(input.name).png", lanes: input.lanes, isDeep: true, isColor: input.kind == .color) }
}

// --- [TEXT] ----------------------------------------------------------------------------

extension MaterialXDocument {
    public var text: String {
        let stated = statement.isEmpty ? [] : [("statement", statement.json)]
        let kinds = stated.map { name, _ in
            Self.element("attributedef", [("name", "AD_\(name)"), ("attrname", name), ("type", "string"), ("value", ""), ("elements", material.category)])
        }
        let rows = nodes.map { node in
            let inputs = node.inputs.map { name, value in Self.element("input", [("name", name), ("type", value.type)] + value.attributes) }
            return Self.element(node.category, [("name", node.name), ("type", node.type)] + (node == material ? stated : []), inputs)
        }
        let document = XMLDocument(rootElement: Self.element("materialx", [("version", "1.39"), ("colorspace", "lin_rec709")], kinds + rows))
        (document.version, document.characterEncoding) = ("1.0", "UTF-8")
        return document.xmlString(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
    }

    private static func element(_ name: String, _ attributes: [(String, String)], _ children: [XMLElement] = []) -> XMLElement {
        let element = XMLElement(name: name)
        attributes.compactMap { key, value in XMLNode.attribute(withName: key, stringValue: value) as? XMLNode }.forEach(element.addAttribute)
        children.forEach(element.addChild)
        return element
    }
}

extension MaterialXNode.Value {
    var source: MaterialXNode? {
        switch self {
        case .node(let node): node
        case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .file: nil
        }
    }

    fileprivate var attributes: [(String, String)] {
        let meters = [("unittype", "distance"), ("unit", "meter")]
        return switch self {
        case .number(let value): [("value", "\(value)")]
        case .integer(let value): [("value", "\(value)")]
        case .flag(let value): [("value", "\(value)")]
        case .color(let value), .vector(let value): [("value", "\(value.x), \(value.y), \(value.z)")]
        case .pair(let value): [("value", "\(value.x), \(value.y)")]
        case .lanes(let value): [("value", "\(value.x), \(value.y), \(value.z), \(value.w)")]
        case .length(let value): [("value", "\(value)")] + meters
        case .size(let value): [("value", "\(value.x), \(value.y)")] + meters
        case .text(let value): [("value", value)]
        case .file(let value, let space): [("value", value)] + (space.map { space in [("colorspace", space)] } ?? [])
        case .node(let node): [("nodename", node.name)]
        }
    }
}

extension OrderedDictionary<String, String> {
    var json: String {
        func quoted(_ text: String) -> String { "\"\(text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\"" }
        return "{\(sorted { one, other in one.key < other.key }.map { key, value in "\(quoted(key)):\(quoted(value))" }.joined(separator: ","))}"
    }
}

// --- [READING] -------------------------------------------------------------------------

extension MaterialXDocument {
    private static let meters: [String: Float] = [
        "nanometer": 1e-9, "micron": 1e-6, "micrometer": 1e-6, "millimeter": 0.001, "centimeter": 0.01, "meter": 1, "kilometer": 1000, "inch": 0.0254, "foot": 0.3048, "yard": 0.9144
    ]

    static func surfaces(of text: Data) throws(any Error) -> [PictureSurface] {
        let root = try XMLDocument(data: text).rootElement()
        let nodes = root?.children?.compactMap { child in child as? XMLElement } ?? []
        let materials = nodes.filter { node in node.name == "surfacematerial" }.compactMap { material in
            port("surfaceshader", of: material).flatMap(value).flatMap(\.source).map { shader in
                let stated = material.text("statement").map { text in try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) } ?? nil
                return PictureSurface(name: material.text("name") ?? shader.name, shader: shader, displacement: port("displacementshader", of: material).flatMap(value), statement: stated ?? [:])
            }
        }
        let shaders = nodes.filter { node in node.text("type") == "surfaceshader" && node.name != "nodegraph" }.map(node).map { shader in PictureSurface(name: shader.name, shader: shader) }
        return materials.isEmpty ? shaders : materials
    }

    private static func port(_ name: String, of node: XMLElement) -> XMLElement? { node.elements(forName: "input").first { input in input.text("name") == name } }

    private static func node(_ element: XMLElement) -> MaterialXNode {
        let inputs = element.elements(forName: "input").compactMap { input in value(input).map { value in (input.text("name") ?? "", value) } }
        return MaterialXNode(element.path, element.name ?? "", element.text("type") ?? "", OrderedDictionary(inputs) { first, _ in first })
    }

    private static func value(_ input: XMLElement) -> MaterialXNode.Value? {
        let graph = input.ancestors.first { parent in parent.name == "nodegraph" }
        func sibling(_ name: String) -> XMLElement? {
            (graph ?? input.ancestors.last)?.children?.lazy.compactMap { child in child as? XMLElement }.first { child in !["input", "output"].contains(child.name ?? "") && child.text("name") == name }
        }
        let outlet = input.text("output")
        switch (input.text("interfacename"), input.text("nodename"), input.text("nodegraph")) {
        case (let name?, _, _): return graph.flatMap { graph in port(name, of: graph) }.flatMap(value)
        case (nil, let name?, _): return sibling(name).map { found in found.name == "nodegraph" ? value(of: found, outlet) : node(found).value(outlet) } ?? nil
        case (nil, nil, let name?):
            let found = input.ancestors.last?.elements(forName: "nodegraph").first { found in found.text("name") == name }
            return found.flatMap { found in value(of: found, outlet) }
        case (nil, nil, nil): return literal(input)
        }
    }

    private static func value(of graph: XMLElement, _ outlet: String?) -> MaterialXNode.Value? {
        let outputs = graph.elements(forName: "output")
        return (outputs.first { output in output.text("name") == outlet } ?? outputs.first).flatMap(value)
    }

    private static func literal(_ input: XMLElement) -> MaterialXNode.Value? {
        let numbers = input.text("value")?.split(separator: ",").compactMap { part in Float(part.trimmingCharacters(in: .whitespaces)) } ?? []
        let scale = input.text("unit").flatMap { unit in meters[unit] }
        let lanes = SIMD4<Float>((0..<4).map { lane in lane < numbers.count ? numbers[lane] : lane == 3 ? 1 : 0 })
        return switch (input.text("type"), numbers.count) {
        case ("filename", _):
            input.text("value").map { name in
                .file(input.ancestors.reversed().compactMap { parent in parent.text("fileprefix") }.joined() + name, colorSpace: ([input] + input.ancestors).lazy.compactMap { held in held.text("colorspace") }.first)
            }
        case ("string", _): input.text("value").map(MaterialXNode.Value.text)
        case ("boolean", _): input.text("value").map { text in .flag(text == "true") }
        case ("integer", 1): .integer(Int(numbers[0]))
        case ("float", 1): scale.map { scale in .length(numbers[0] * scale) } ?? .number(numbers[0])
        case ("color3", 3), ("color4", 4): .color(SIMD3(lanes.x, lanes.y, lanes.z))
        case ("vector2", 2): scale.map { scale in .size(SIMD2(lanes.x, lanes.y) * scale) } ?? .pair(SIMD2(lanes.x, lanes.y))
        case ("vector3", 3): .vector(SIMD3(lanes.x, lanes.y, lanes.z))
        case ("vector4", 4): .lanes(lanes)
        case (_, _): nil
        }
    }
}

extension MaterialXNode {
    func value(_ outlet: String?) -> Value {
        let lane = ["outx": 0, "outr": 0, "r": 0, "outy": 1, "outg": 1, "g": 1, "outz": 2, "outb": 2, "b": 2, "outw": 3, "outa": 3, "a": 3][outlet ?? ""]
        return .node(lane.map { lane in MaterialXNode("\(name)_\(lane)", "extract", "float", ["in": .node(self), "index": .integer(lane)]) } ?? self)
    }
}

extension XMLElement {
    fileprivate var ancestors: [XMLElement] { Array(sequence(first: self) { held in held.parent as? XMLElement }.dropFirst()) }
    fileprivate var path: String { ([self] + ancestors).reversed().compactMap { held in held.text("name") }.joined(separator: "_") }

    fileprivate func text(_ name: String) -> String? { attribute(forName: name)?.stringValue }
}

// --- [OPEN_PBR] ------------------------------------------------------------------------

extension OpenPbrInput {
    static func listed(isSplit: Bool) -> [Self] {
        let body: [Self] = [
            Self("base_color", .color) { texel in texel.surface.base }, .number("base_weight") { texel in texel.surface.base.w },
            .number("base_diffuse_roughness") { texel in texel.surface.diffuse_roughness }, .number("base_metalness") { texel in texel.surface.conductor.w },
            Self("specular_color", .color) { texel in texel.surface.specular }, .number("specular_weight") { texel in texel.surface.specular.w },
            .number("specular_roughness") { texel in texel.surface.roughness }, .number("specular_ior") { texel in texel.surface.ior },
            .moment("specular_moment") { texel in texel.surface.anisotropy },
            .number("geometry_opacity") { texel in texel.surface.opacity }, .number("geometry_thin_walled") { texel in texel.surface.thin_wall },
            Self("geometry_normal", .normal) { texel in ExchangePicture.facing(texel.slope) }, .number("displacement", .length) { texel in texel.coat_height }
        ]
        let metal: [Self] = [
            Self("metal_color", .color, under: "base_metalness") { texel in texel.surface.conductor },
            Self("metal_edge", .color, under: "base_metalness") { texel in SIMD4(SIMD3(texel.surface.edge), 1) },
            .number("metal_weight", under: "base_metalness") { texel in texel.surface.conductor_weight }
        ]
        let haze: [Self] = [
            .number("haze_weight", under: "haze_weight") { texel in texel.surface.haze.w }, Self("haze_color", .color, under: "haze_weight") { texel in texel.surface.haze },
            .number("haze_roughness", under: "haze_weight") { texel in texel.surface.haze_roughness }, .moment("haze_moment", under: "haze_weight") { texel in texel.surface.haze_anisotropy }
        ]
        let interior: [Self] = [
            .number("transmission_weight", under: "transmission_weight") { texel in texel.surface.transmission.w },
            Self("transmission_color", .color, under: "transmission_weight") { texel in texel.surface.transmission },
            .number("transmission_depth", .length, under: "transmission_weight") { texel in texel.surface.transmission_depth },
            Self("transmission_scatter", .color, under: "transmission_weight") { texel in texel.surface.scattering },
            .number("transmission_scatter_anisotropy", under: "transmission_weight") { texel in texel.surface.scattering.w },
            .number("transmission_dispersion", .share, under: "transmission_weight") { texel in texel.surface.dispersion },
            .number("subsurface_weight", under: "subsurface_weight") { texel in texel.surface.subsurface.w },
            Self("subsurface_color", .color, under: "subsurface_weight") { texel in texel.surface.subsurface },
            Self("subsurface_radius", .reach, under: "subsurface_weight") { texel in texel.surface.subsurface_radius },
            .number("subsurface_scatter_anisotropy", under: "subsurface_weight") { texel in texel.surface.subsurface_radius.w }
        ]
        let layers: [Self] = [
            .number("coat_weight", under: "coat_weight") { texel in texel.surface.coat.w }, Self("coat_color", .color, under: "coat_weight") { texel in texel.surface.coat },
            .number("coat_roughness", under: "coat_weight") { texel in texel.surface.coat_roughness }, .number("coat_ior", under: "coat_weight") { texel in texel.surface.coat_ior },
            .number("coat_darkening", under: "coat_weight") { texel in texel.surface.coat_darkening }, .moment("coat_moment", under: "coat_weight") { texel in texel.surface.coat_anisotropy },
            Self("geometry_coat_normal", .normal, under: "coat_weight") { texel in ExchangePicture.facing(texel.coat_slope) },
            .number("fuzz_weight", under: "fuzz_weight") { texel in texel.surface.fuzz.w }, Self("fuzz_color", .color, under: "fuzz_weight") { texel in texel.surface.fuzz },
            .number("fuzz_roughness", under: "fuzz_weight") { texel in texel.surface.fuzz_roughness }, .number("thin_film_weight", under: "thin_film_weight") { texel in texel.surface.film_weight },
            .number("thin_film_thickness", under: "thin_film_weight") { texel in texel.surface.film_thickness },
            .number("thin_film_ior", under: "thin_film_weight") { texel in texel.surface.film_ior },
            .number("emission_luminance", under: "emission_luminance") { texel in texel.surface.emission.w },
            Self("emission_color", .color, under: "emission_luminance") { texel in texel.surface.emission }
        ]
        return body + (isSplit ? metal : []) + haze + interior + layers
    }
}

private struct OpenPbr {
    private static let shared = [
        "base_color", "base_weight", "base_diffuse_roughness", "base_metalness", "specular_color", "specular_weight", "specular_roughness", "specular_ior", "transmission_weight", "transmission_color",
        "transmission_depth", "transmission_scatter", "transmission_scatter_anisotropy", "subsurface_weight", "subsurface_color", "subsurface_scatter_anisotropy", "coat_weight", "coat_color",
        "coat_roughness", "coat_ior", "coat_darkening", "geometry_coat_normal", "fuzz_weight", "fuzz_color", "fuzz_roughness", "thin_film_weight", "thin_film_thickness", "thin_film_ior",
        "emission_luminance", "emission_color", "geometry_opacity", "geometry_normal"
    ]

    let maps: [String: OpenPbrMap]
    let domain: MaterialProgram.Domain
    let stem: String
    let isSplit: Bool
    let isSized: Bool

    // --- [SIGNALS]

    private func image(_ map: OpenPbrMap) -> MaterialXNode {
        let types: (type: String, space: String?) =
            switch map.input.kind {
            case .number, .share, .length: ("float", nil)
            case .color: ("color3", "srgb_texture")
            case .reach: ("color3", nil)
            case .moment: ("vector2", nil)
            case .normal: ("vector3", nil)
            }
        let file = MaterialXNode.Value.file(map.file(of: stem).name, colorSpace: types.space)
        let size = SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel
        let isTile = isSized && domain.positions == nil && domain.across == .periodic && domain.down == .periodic && domain.placement.texel > 0
        return isTile
            ? MaterialXNode("\(map.input.name)_map", "tiledimage", types.type, ["file": file, "realworldimagesize": .size(size), "realworldtilesize": .size(size)])
            : MaterialXNode("\(map.input.name)_map", "image", types.type, ["file": file, "uaddressmode": .text(domain.across.materialX), "vaddressmode": .text(domain.down.materialX)])
    }

    private func value(_ name: String) -> MaterialXNode.Value? {
        maps[name].map { map in
            let (range, most) = (map.range, map.most)
            func ranged(_ type: String, _ low: MaterialXNode.Value, _ high: MaterialXNode.Value) -> MaterialXNode.Value {
                .node(MaterialXNode("\(name)_range", "remap", type, ["in": .node(image(map)), "outlow": low, "outhigh": high]))
            }
            return switch (map.input.kind, map.isMap) {
            case (.number, false), (.share, false): .number(most.x)
            case (.length, false): .length(most.x)
            case (.color, false), (.reach, false): .color(most)
            case (.moment, false): .pair(SIMD2(most.x, most.y))
            case (.normal, let isMap): .node(MaterialXNode("\(name)_frame", "normalmap", "vector3", ["in": isMap ? .node(image(map)) : .vector(most)]))
            case (.color, true): range.upperBound > 1 ? .node(MaterialXNode("\(name)_scaled", "multiply", "color3", ["in1": .node(image(map)), "in2": .number(range.upperBound)])) : .node(image(map))
            case (.moment, true): ranged("vector2", .number(-1), .number(1))
            case (.length, true): ranged("float", .length(range.lowerBound), .length(range.upperBound))
            case (.number, true): range == 0...1 ? .node(image(map)) : ranged("float", .number(range.lowerBound), .number(range.upperBound))
            case (.share, true), (.reach, true): .node(image(map))
            }
        }
    }

    private func direction(_ moment: String, _ name: String, along normal: String, _ strength: String, _ axis: String) -> OrderedDictionary<String, MaterialXNode.Value> {
        func turned(_ amount: MaterialXNode.Value) -> MaterialXNode.Value {
            let tangent = MaterialXNode("tangent_world", "tangent", "vector3", ["space": .text("world")])
            let facing = value(normal) ?? .node(MaterialXNode("normal_world", "normal", "vector3", ["space": .text("world")]))
            return .node(MaterialXNode("\(name)_axis", "rotate3d", "vector3", ["in": .node(tangent), "amount": amount, "axis": facing]))
        }
        func step(_ suffix: String, _ category: String, _ inputs: OrderedDictionary<String, MaterialXNode.Value>) -> MaterialXNode.Value {
            .node(MaterialXNode("\(name)_\(suffix)", category, "float", inputs))
        }
        switch value(moment) {
        case .pair(let held)?:
            let facts = material_moment_direction(packed_float2(x: held.x, y: held.y))
            return facts.x > 0 ? [strength: .number(facts.x), axis: turned(.number(facts.y * 180 / .pi))] : [:]
        case let map?:
            let length = step("strength", "clamp", ["in": step("length", "magnitude", ["in": map])])
            let ratio = step("ratio", "divide", ["in1": step("minor", "invert", ["in": length]), "in2": step("major", "add", ["in1": length, "in2": .number(1)])])
            let (across, down) = (step("across", "extract", ["in": map, "index": .integer(0)]), step("down", "extract", ["in": map, "index": .integer(1)]))
            let degrees = step("degrees", "multiply", ["in1": step("angle", "atan2", ["iny": down, "inx": across]), "in2": .number(-90 / .pi)])
            return [strength: step("anisotropy", "invert", ["in": step("aspect", "sqrt", ["in": ratio])]), axis: turned(degrees)]
        case nil: return [:]
        }
    }

    // --- [SURFACE]

    private var common: OrderedDictionary<String, MaterialXNode.Value> {
        let stated = Self.shared.compactMap { name in value(name).map { held in (name, held) } }
        let spread = maps["transmission_dispersion"].flatMap { map -> OrderedDictionary<String, MaterialXNode.Value>? in
            map.most.x > 0
                ? ["transmission_dispersion_scale": map.isMap ? .node(image(map)) : .number(1), "transmission_dispersion_abbe_number": .number(1 / map.most.x)] : nil
        }
        let reach = maps["subsurface_radius"].flatMap { map -> OrderedDictionary<String, MaterialXNode.Value>? in
            let longest = map.most.max()
            return longest > 0 ? ["subsurface_radius": .length(longest), "subsurface_radius_scale": map.isMap ? .node(image(map)) : .color(map.most / longest)] : nil
        }
        let coat = direction("coat_moment", "coat", along: "geometry_coat_normal", "coat_roughness_anisotropy", "geometry_coat_tangent")
        return [spread ?? [:], reach ?? [:], coat].reduce(OrderedDictionary(uniqueKeysWithValues: stated)) { held, part in held.merging(part) { _, latest in latest } }
    }

    private func mixed(_ name: String, by amount: MaterialXNode.Value?, _ branch: (Bool) -> MaterialXNode) -> MaterialXNode {
        switch amount {
        case nil: branch(false)
        case .number(let share)? where share <= 0: branch(false)
        case .number(let share)? where share >= 1: branch(true)
        case let share?: MaterialXNode(name, "mix", "surfaceshader", ["fg": .node(branch(true)), "bg": .node(branch(false)), "mix": share])
        }
    }

    private func tinted(_ name: String, _ color: String) -> MaterialXNode.Value? {
        switch (value(color), value("haze_color")) {
        case (let own?, let tint?): .node(MaterialXNode("\(name)_tinted", "multiply", "color3", ["in1": own, "in2": tint]))
        case (let own, _): own
        }
    }

    private func highlight(isBroad: Bool) -> OrderedDictionary<String, MaterialXNode.Value> {
        let core = direction(isBroad ? "haze_moment" : "specular_moment", isBroad ? "haze" : "core", along: "geometry_normal", "specular_roughness_anisotropy", "geometry_tangent")
        let own: OrderedDictionary<String, MaterialXNode.Value?> =
            isBroad ? ["specular_roughness": value("haze_roughness"), "specular_color": tinted("specular", "specular_color")] : [:]
        return core.merging(own.compactMapValues(\.self)) { _, latest in latest }
    }

    private func substrate(isMetal: Bool, isBroad: Bool) -> OrderedDictionary<String, MaterialXNode.Value> {
        let color = isBroad ? tinted("metal", "metal_color") : value("metal_color")
        let edge = isBroad ? tinted("edge", "metal_edge") : value("metal_edge")
        let metal: OrderedDictionary<String, MaterialXNode.Value?> = [
            "base_metalness": .number(1), "base_weight": .number(1), "base_color": color, "specular_color": edge, "specular_weight": value("metal_weight")
        ]
        return switch (isSplit, isMetal) {
        case (false, _): [:]
        case (true, false): ["base_metalness": .number(0)]
        case (true, true): metal.compactMapValues(\.self)
        }
    }

    var material: MaterialXNode {
        let common = common
        let surface = mixed("highlight", by: value("haze_weight")) { isBroad in
            let lobe = isBroad ? "haze" : "core"
            return mixed("\(lobe)_material", by: isSplit ? value("base_metalness") : nil) { isMetal in
                let layer = "\(lobe)_\(isMetal ? "metal" : "body")"
                return mixed(layer, by: value("geometry_thin_walled")) { isThin in
                    let stated = [highlight(isBroad: isBroad), substrate(isMetal: isMetal, isBroad: isBroad), ["geometry_thin_walled": .flag(isThin)]]
                    let inputs = stated.reduce(common) { held, part in held.merging(part) { _, latest in latest } }
                    return MaterialXNode("\(layer)_\(isThin ? "sheet" : "solid")", "open_pbr_surface", "surfaceshader", inputs)
                }
            }
        }
        let relief = maps["displacement"]?.isMap == true ? value("displacement") : nil
        let displaced = relief.map { height in ("displacementshader", MaterialXNode.Value.node(MaterialXNode("relief", "displacement", "displacementshader", ["displacement": height]))) }
        let letters = stem.map { letter in letter.isASCII && (letter.isLetter || letter.isNumber) ? letter : "_" }
        return MaterialXNode(
            "material_\(String(letters))", "surfacematerial", "material", OrderedDictionary(uniqueKeysWithValues: [("surfaceshader", .node(surface))] + [displaced].compactMap(\.self)))
    }
}

extension metal_wrap_mode_code {
    fileprivate var materialX: String {
        switch self {
        case .periodic: "periodic"
        case .clamp: "clamp"
        case .mirror: "mirror"
        case .transparentBlack: "constant"
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {
    @concurrent public func materialX(named stem: String) async throws(RenderingError) -> MaterialXDocument { try await openPbr(named: stem, from: try await findings()).document }

    @concurrent public func writeMaterialX(to url: URL, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> [URL] {
        let found = try await findings()
        let (document, pictures, lower) = try await openPbr(named: url.deletingPathExtension().lastPathComponent, from: found)
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(pictures, to: staging, within: found.measure, progress: progress, lower)
            try RenderingError.bridging(as: RenderingError.unwritten) { try Data(document.text.utf8).write(to: staging.appending(component: url.lastPathComponent)) }
            return [url.lastPathComponent] + pictures.map(\.file.name)
        }
    }

    func openPbr(named stem: String, from found: MaterialFindings, isSized: Bool = true) async throws(RenderingError) -> (
        document: MaterialXDocument, pictures: [(file: PictureFile, store: @Sendable (material_texel) -> SIMD4<Float>)], lower: @Sendable (material_texel) -> material_texel
    ) {
        let isMetallic = found.range(.conductor, lane: 3).upperBound > 0
        let isHazy = found.range(.haze, lane: 3).upperBound > 0 && found.meets(.tinted, .haze)
        let isSplit = found.meets(.mixed, .conductor) || isMetallic && isHazy
        let inputs = OpenPbrInput.listed(isSplit: isSplit)
        let lower: @Sendable (material_texel) -> material_texel = { texel in material_open_pbr(texel, isSplit) }
        let bounds = try await bounds(of: inputs.map(\.read), within: found.measure, lower)
        let measured = Dictionary(uniqueKeysWithValues: zip(inputs, bounds).map { input, bounds in (input.name, OpenPbrMap(input: input, bounds: bounds)) })
        let maps = measured.filter { _, map in !map.isFlat && map.input.weight.map { weight in (measured[weight]?.most.x ?? 0) > 0 } ?? true }
        let graph = OpenPbr(maps: maps, domain: domain, stem: stem, isSplit: isSplit, isSized: isSized)
        let kept = Set(library.deliveries["open_pbr"]?.properties ?? [])
        let stated = found.fields(over: domain, white: nil) { property in !kept.contains(property) }
        let pictures = maps.values.filter(\.isMap).sorted { one, other in one.input.name < other.input.name }.map { map in (file: map.file(of: stem), store: map.storing) }
        return (MaterialXDocument(graph.material, stating: OrderedDictionary(uniqueKeysWithValues: stated)), pictures, lower)
    }
}
