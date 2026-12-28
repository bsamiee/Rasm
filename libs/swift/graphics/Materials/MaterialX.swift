public import Foundation
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
public import Rendering
internal import ShadingLayout

// --- [TEXT] ----------------------------------------------------------------------------

extension SurfaceGraph.Node {
    var definition: String {
        switch category {
        case "displacement", "normalmap": "ND_\(category)_float"
        case "extract", "magnitude": "ND_\(category)_\(inputs["in"]?.type ?? type)"
        case "add", "subtract", "multiply", "divide", "clamp", "remap", "invert": "ND_\(category)_\(type)\(type != "float" && inputs.values.contains { value in value.type == "float" } ? "FA" : "")"
        default: "ND_\(category)_\(type)"
        }
    }
}

extension SurfaceGraph {
    public var text: String {
        let ports = [("surfaceshader", surface), ("displacementshader", displacement)].compactMap { name, value in value.map { value in Self.input(name, value) } }
        let stated = statement.isEmpty ? [] : [("statement", statement.json)]
        let kinds = stated.map { name, _ in
            Self.element("attributedef", [("name", "AD_\(name)"), ("attrname", name), ("type", "string"), ("value", ""), ("elements", "surfacematerial")])
        }
        let rows = nodes.map { name, node in Self.element(node.category, [("name", name), ("type", node.type)], node.inputs.map { name, value in Self.input(name, value) }) }
        let material = Self.element("surfacematerial", [("name", "material_\(name.identifier)"), ("type", "material")] + stated, ports)
        let document = XMLDocument(rootElement: Self.element("materialx", [("version", "1.39"), ("colorspace", "lin_rec709")], kinds + rows + [material]))
        (document.version, document.characterEncoding) = ("1.0", "UTF-8")
        return document.xmlString(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
    }

    private static func input(_ name: String, _ value: Value) -> XMLElement { element("input", [("name", name), ("type", value.type)] + value.attributes) }

    private static func element(_ name: String, _ attributes: [(String, String)], _ children: [XMLElement] = []) -> XMLElement {
        let element = XMLElement(name: name)
        attributes.compactMap { key, value in XMLNode.attribute(withName: key, stringValue: value) as? XMLNode }.forEach(element.addAttribute)
        children.forEach(element.addChild)
        return element
    }
}

extension SurfaceGraph.Value {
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
        case .link(let link): [("nodename", link.node)] + (link.outlet.map { outlet in [("output", outlet)] } ?? [])
        }
    }
}

extension String { var identifier: Self { Self(map { letter in letter.isASCII && (letter.isLetter || letter.isNumber) ? letter : "_" }) } }

// --- [READING] -------------------------------------------------------------------------

private struct MaterialXSource {
    private static let steps = 64
    private static let parts: Set<String> = ["input", "output", "nodegraph", "nodedef", "typedef", "unitdef", "unittypedef", "attributedef", "look", "property", "propertyset"]
    private static let meters: [String: Float] = [
        "nanometer": 1e-9, "micron": 1e-6, "micrometer": 1e-6, "millimeter": 0.001, "centimeter": 0.01, "meter": 1, "kilometer": 1000, "inch": 0.0254, "foot": 0.3048, "yard": 0.9144
    ]

    private let root: XMLElement
    private let elements: [String: XMLElement]

    init(_ text: Data) throws(any Error) {
        let root = try XMLDocument(data: text, options: .nodeLoadExternalEntitiesNever).rootElement() ?? XMLElement(name: "")
        let nodes = ([root] + root.elements(forName: "nodegraph")).flatMap { scope in (scope.children ?? []).compactMap { child in child as? XMLElement } }
        (self.root, elements) = (root, Dictionary(nodes.filter { node in node.name != "input" && node.name != "output" }.map { node in (node.path, node) }) { first, _ in first })
    }

    var surfaces: [SurfaceGraph] {
        let shown = elements.values.filter { node in !Self.parts.contains(node.name ?? "") }.sorted { one, other in one.path < other.path }
        let nodes = OrderedDictionary(uniqueKeysWithValues: shown.map { node in (node.path, SurfaceGraph.Node(node.name ?? "", node.text("type") ?? "", inputs(of: node))) })
        func graph(_ element: XMLElement, _ surface: SurfaceGraph.Value?) -> SurfaceGraph {
            let stated = element.text("statement").flatMap { text in try? JSONDecoder().decode([String: String].self, from: Data(text.utf8)) } ?? [:]
            var graph = SurfaceGraph(element.text("name") ?? element.path, at: element.path, stating: OrderedDictionary(uniqueKeysWithValues: stated.sorted { one, other in one.key < other.key }))
            (graph.nodes, graph.surface, graph.displacement) = (nodes, surface, element.port("displacementshader").flatMap(value))
            graph.unread = root.elements(forName: "xi:include").compactMap { link in link.text("href") }
            return graph
        }
        let materials = shown.filter { node in node.name == "surfacematerial" }.map { node in graph(node, node.port("surfaceshader").flatMap(value)) }
        let used = Set(nodes.values.flatMap { node in node.inputs.values.compactMap { value in value.link?.node } })
        let shaders = shown.filter { node in node.text("type") == "surfaceshader" && !used.contains(node.path) }
        return materials.isEmpty ? shaders.map { node in graph(node, .link(SurfaceGraph.Link(node: node.path, type: "surfaceshader", outlet: nil))) } : materials
    }

    // --- [LINKS]

    private func inputs(of node: XMLElement) -> OrderedDictionary<String, SurfaceGraph.Value> {
        OrderedDictionary(node.elements(forName: "input").compactMap { input in value(input).map { value in (input.text("name") ?? "", value) } }) { first, _ in first }
    }

    private func value(_ port: XMLElement) -> SurfaceGraph.Value? {
        let ports = Array(sequence(first: port, next: source).prefix(Self.steps))
        return (ports.count < Self.steps ? ports.last : nil).flatMap { last in
            element(last.text("nodename"), beside: last).map { node in .link(SurfaceGraph.Link(node: node.path, type: last.text("type") ?? node.text("type") ?? "", outlet: last.text("output"))) } ?? literal(last)
        }
    }

    private func source(of port: XMLElement) -> XMLElement? {
        let named = element(port.text("nodename"), beside: port)
        return switch (port.text("interfacename"), port.text("nodegraph")) {
        case (let name?, _): port.scope?.port(name)
        case (nil, let name?): elements[name]?.outlet(port.text("output"))
        case (nil, nil): named?.name == "nodegraph" ? named?.outlet(port.text("output")) : nil
        }
    }

    private func element(_ name: String?, beside port: XMLElement) -> XMLElement? { name.flatMap { name in elements[[port.scope?.path ?? "", name].filter { part in !part.isEmpty }.joined(separator: "/")] } }

    private func literal(_ input: XMLElement) -> SurfaceGraph.Value? {
        let numbers = input.text("value")?.split(separator: ",").compactMap { part in Float(part.trimmingCharacters(in: .whitespaces)) } ?? []
        let scale = input.text("unit").flatMap { unit in Self.meters[unit] }
        let lanes = SIMD4<Float>((0..<4).map { lane in lane < numbers.count ? numbers[lane] : lane == 3 ? 1 : 0 })
        return switch (input.text("type"), numbers.count) {
        case ("filename", _):
            input.text("value").map { name in
                .file(input.ancestors.reversed().compactMap { parent in parent.text("fileprefix") }.joined() + name, colorSpace: ([input] + input.ancestors).lazy.compactMap { held in held.text("colorspace") }.first)
            }
        case ("string", _): input.text("value").map(SurfaceGraph.Value.text)
        case ("boolean", _): input.text("value").map { text in .flag(text == "true") }
        case ("integer", 1): Int(exactly: numbers[0].rounded()).map(SurfaceGraph.Value.integer)
        case ("float", 1): scale.map { scale in .length(numbers[0] * scale) } ?? .number(numbers[0])
        case ("color3", 3), ("color4", 4): .color(SIMD3(lanes.x, lanes.y, lanes.z))
        case ("vector2", 2): scale.map { scale in .size(SIMD2(lanes.x, lanes.y) * scale) } ?? .pair(SIMD2(lanes.x, lanes.y))
        case ("vector3", 3): .vector(SIMD3(lanes.x, lanes.y, lanes.z))
        case ("vector4", 4): .lanes(lanes)
        case (_, _): nil
        }
    }
}

extension SurfaceGraph {
    static func surfaces(ofMaterialX text: Data) throws(any Error) -> [Self] { try MaterialXSource(text).surfaces }
}

extension XMLElement {
    fileprivate var ancestors: [XMLElement] { Array(sequence(first: self) { held in held.parent as? XMLElement }.dropFirst()) }
    fileprivate var path: String { ([self] + ancestors).reversed().compactMap { held in held.name == "materialx" ? nil : held.text("name") }.joined(separator: "/") }
    fileprivate var scope: XMLElement? { ((name == "output" ? parent : parent?.parent) as? XMLElement).flatMap { scope in scope.name == "nodegraph" ? scope : nil } }

    fileprivate func text(_ name: String) -> String? { attribute(forName: name)?.stringValue }
    fileprivate func port(_ name: String) -> XMLElement? { elements(forName: "input").first { input in input.text("name") == name } }

    fileprivate func outlet(_ name: String?) -> XMLElement? {
        let outputs = elements(forName: "output")
        return outputs.first { output in output.text("name") == name } ?? outputs.first
    }
}

// --- [OPEN_PBR] ------------------------------------------------------------------------

private struct OpenPbrMap {
    enum Kind {
        case number
        case length
        case color
        case reach
        case moment
        case normal
    }

    let file: TextureProfile.File
    let bounds: MeasuredPicture.Bounds
    let range: ClosedRange<Float>
    let isLength: Bool

    var isMap: Bool { file.lanes.indices.contains { lane in bounds.least[lane] != bounds.most[lane] } }
    var most: SIMD3<Float> { SIMD3(bounds.most.x, bounds.most.y, bounds.most.z) }

    var kind: Kind {
        switch (file.lanes[0].property, file.lanes.count) {
        case (.geometry_normal, _), (.geometry_coat_normal, _): .normal
        case (_, 2): .moment
        case (_, 3): file.isColor ? .color : .reach
        case (_, _): isLength ? .length : .number
        }
    }
}

private struct OpenPbrGraph {
    private static let composed: Set<String> = [
        "conductor", "edge_tint", "conductor_weight", "haze", "haze_weight", "haze_roughness", "haze_anisotropy", "haze_within", "anisotropy", "coat_anisotropy", "scattering", "dispersion",
        "subsurface_radius_scale", "height", "coat_height", "geometry_thin_walled"
    ]

    private let maps: OrderedDictionary<String, OpenPbrMap>
    private let domain: MaterialProgram.Domain
    private let stem: String
    private let isSplit: Bool
    private let isSized: Bool
    private(set) var graph: SurfaceGraph

    init(_ maps: OrderedDictionary<String, OpenPbrMap>, over domain: MaterialProgram.Domain, named stem: String, isSplit: Bool, isSized: Bool, stating statement: OrderedDictionary<String, String>) {
        (self.maps, self.domain, self.stem, self.isSplit, self.isSized) = (maps, domain, stem, isSplit, isSized)
        graph = SurfaceGraph(stem, stating: statement)
        let shared = common()
        graph.surface = mixed("highlight", by: value("haze_weight")) { graph, isBroad in
            let lobe = isBroad ? "haze" : "core"
            return graph.mixed("\(lobe)_material", by: isSplit ? graph.value("base_metalness") : nil) { graph, isMetal in
                let layer = "\(lobe)_\(isMetal ? "metal" : "body")"
                return graph.mixed(layer, by: graph.value("geometry_thin_walled")) { graph, isThin in
                    let stated = [graph.highlight(isBroad: isBroad), graph.substrate(isMetal: isMetal, isBroad: isBroad), ["geometry_thin_walled": .flag(isThin)]]
                    return graph.graph.add("\(layer)_\(isThin ? "sheet" : "solid")", "open_pbr_surface", "surfaceshader", stated.reduce(shared) { held, part in held.merging(part) { _, latest in latest } })
                }
            }
        }
        let relief = maps["coat_height"]?.isMap == true ? value("coat_height") : nil
        graph.displacement = relief.map { height in graph.add("relief", "displacement", "displacementshader", ["displacement": height]) }
    }

    func isShown(_ name: String) -> Bool { graph.nodes["\(name)_map"] != nil }

    // --- [SIGNALS]

    private mutating func image(_ name: String, _ map: OpenPbrMap) -> SurfaceGraph.Value {
        let type =
            switch map.kind {
            case .number, .length: "float"
            case .color, .reach: "color3"
            case .moment: "vector2"
            case .normal: "vector3"
            }
        let file = SurfaceGraph.Value.file("\(stem)_\(name).png", colorSpace: map.kind == .color ? "srgb_texture" : nil)
        let size = SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel
        let isTile = isSized && domain.positions == nil && domain.across == .periodic && domain.down == .periodic && domain.placement.texel > 0
        return isTile
            ? graph.add("\(name)_map", "tiledimage", type, ["file": file, "realworldimagesize": .size(size), "realworldtilesize": .size(size)])
            : graph.add("\(name)_map", "image", type, ["file": file, "uaddressmode": .text(domain.across.materialX), "vaddressmode": .text(domain.down.materialX)])
    }

    private mutating func value(_ name: String) -> SurfaceGraph.Value? {
        switch maps[name] {
        case nil: return nil
        case let map?:
            let (range, most) = (map.range, map.most)
            switch (map.kind, map.isMap) {
            case (.number, false): return .number(most.x)
            case (.length, false): return .length(most.x)
            case (.color, false), (.reach, false): return .color(most)
            case (.moment, false): return .pair(SIMD2(most.x, most.y))
            case (.normal, false): return graph.add("\(name)_frame", "normalmap", "vector3", ["in": .vector(most * 0.5 + 0.5)])
            case (.normal, true): return graph.add("\(name)_frame", "normalmap", "vector3", ["in": image(name, map)])
            case (.reach, true): return image(name, map)
            case (.color, true): return range.upperBound > 1 ? graph.scaled(name, image(name, map), by: .number(range.upperBound)) : image(name, map)
            case (.number, true) where range == 0...1: return image(name, map)
            case (.number, true), (.length, true), (.moment, true):
                let held = image(name, map)
                let (low, high): (SurfaceGraph.Value, SurfaceGraph.Value) =
                    map.kind == .length ? (.length(range.lowerBound), .length(range.upperBound)) : (.number(range.lowerBound), .number(range.upperBound))
                return graph.add("\(name)_range", "remap", held.type, ["in": held, "outlow": low, "outhigh": high])
            }
        }
    }

    private mutating func direction(_ moment: String, _ name: String, along normal: String, _ strength: String, _ axis: String) -> OrderedDictionary<String, SurfaceGraph.Value> {
        func step(_ suffix: String, _ category: String, _ inputs: OrderedDictionary<String, SurfaceGraph.Value>) -> SurfaceGraph.Value { graph.add("\(name)_\(suffix)", category, "float", inputs) }
        func turned(_ amount: SurfaceGraph.Value) -> SurfaceGraph.Value {
            let facing = value(normal) ?? graph.add("normal_world", "normal", "vector3", ["space": .text("world")])
            return graph.add("\(name)_axis", "rotate3d", "vector3", ["in": graph.add("tangent_world", "tangent", "vector3", ["space": .text("world")]), "amount": amount, "axis": facing])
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

    private mutating func common() -> OrderedDictionary<String, SurfaceGraph.Value> {
        let stated = maps.keys.filter { name in !Self.composed.contains(name) }.compactMap { name in value(name).map { held in (name, held) } }
        let spread = maps["dispersion"].flatMap { map in map.most.x > 0 ? map : nil }
        let reach = maps["subsurface_radius_scale"].flatMap { map in map.most.max() > 0 ? map : nil }
        let rest: [(String, SurfaceGraph.Value?)] = [
            ("transmission_scatter", value("scattering")), ("transmission_dispersion_scale", spread.map { map in map.isMap ? image("dispersion", map) : .number(1) }),
            ("transmission_dispersion_abbe_number", spread.map { map in .number(1 / (map.isMap ? map.range.upperBound : map.most.x)) }),
            ("subsurface_radius", reach.map { map in .length(map.isMap ? map.range.upperBound : map.most.max()) }),
            ("subsurface_radius_scale", reach.map { map in map.isMap ? image("subsurface_radius_scale", map) : .color(map.most / map.most.max()) })
        ]
        let coat = direction("coat_anisotropy", "coat", along: "geometry_coat_normal", "coat_roughness_anisotropy", "geometry_coat_tangent")
        return OrderedDictionary(uniqueKeysWithValues: stated + rest.compactMap { name, value in value.map { value in (name, value) } }).merging(coat) { _, latest in latest }
    }

    private mutating func mixed(_ name: String, by amount: SurfaceGraph.Value?, _ branch: (inout Self, Bool) -> SurfaceGraph.Value) -> SurfaceGraph.Value {
        switch amount {
        case nil: return branch(&self, false)
        case .number(let share)? where share <= 0: return branch(&self, false)
        case .number(let share)? where share >= 1: return branch(&self, true)
        case let share?:
            let (over, under) = (branch(&self, true), branch(&self, false))
            return graph.add(name, "mix", "surfaceshader", ["fg": over, "bg": under, "mix": share])
        }
    }

    private mutating func tinted(_ name: String, _ color: String) -> SurfaceGraph.Value? {
        switch (value(color), value("haze")) {
        case (let own?, let tint?): graph.add("\(name)_tinted", "multiply", "color3", ["in1": own, "in2": tint])
        case (let own, _): own
        }
    }

    private mutating func highlight(isBroad: Bool) -> OrderedDictionary<String, SurfaceGraph.Value> {
        let core = direction(isBroad ? "haze_anisotropy" : "anisotropy", isBroad ? "haze" : "core", along: "geometry_normal", "specular_roughness_anisotropy", "geometry_tangent")
        let own: OrderedDictionary<String, SurfaceGraph.Value?> = isBroad ? ["specular_roughness": value("haze_roughness"), "specular_color": tinted("specular", "specular_color")] : [:]
        return core.merging(own.compactMapValues(\.self)) { _, latest in latest }
    }

    private mutating func substrate(isMetal: Bool, isBroad: Bool) -> OrderedDictionary<String, SurfaceGraph.Value> {
        switch (isSplit, isMetal) {
        case (false, _): return [:]
        case (true, false): return ["base_metalness": .number(0)]
        case (true, true):
            let metal: OrderedDictionary<String, SurfaceGraph.Value?> = [
                "base_metalness": .number(1), "base_weight": .number(1), "base_color": isBroad ? tinted("metal", "conductor") : value("conductor"),
                "specular_color": isBroad ? tinted("edge", "edge_tint") : value("edge_tint"), "specular_weight": value("conductor_weight")
            ]
            return metal.compactMapValues(\.self)
        }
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
    @concurrent public func materialX(named stem: String) async throws(RenderingError) -> SurfaceGraph { try await openPbr(named: stem, from: try await findings()).graph }

    @concurrent public func writeMaterialX(to url: URL, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> [URL] {
        let found = try await findings()
        let (graph, pictures, lower) = try await openPbr(named: url.deletingPathExtension().lastPathComponent, from: found)
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(pictures, to: staging, within: found.measure, progress: progress, lower)
            try RenderingError.bridging(as: RenderingError.unwritten) { try Data(graph.text.utf8).write(to: staging.appending(component: url.lastPathComponent)) }
            return [url.lastPathComponent] + pictures.map { picture in picture.file.name }
        }
    }

    func openPbr(named stem: String, from found: MaterialFindings, isSized: Bool = true) async throws(RenderingError) -> (
        graph: SurfaceGraph, pictures: [(file: PictureFile, read: @Sendable (material_texel) -> SIMD4<Float>)], lower: @Sendable (material_texel) -> material_texel
    ) {
        let isHazy = found.range(.haze, lane: 3).upperBound > 0 && found.meets(.tinted, .haze)
        let isSplit = found.meets(.mixed, .conductor) || found.range(.conductor, lane: 3).upperBound > 0 && isHazy
        let lower: @Sendable (material_texel) -> material_texel = { texel in material_open_pbr(texel, isSplit) }
        let files = library.openPbr.files.filter { file in found.reaches(file.lanes[0].stored) }
        let reads = files.map { file -> @Sendable (material_texel) -> SIMD4<Float> in { texel in file.lanes(of: texel) } }
        let bounds = try await bounds(of: reads, within: found.measure, lower)
        let maps = zip(files, bounds).map { file, bounds in
            let peak = max(bounds.most.x, file.lanes.count > 1 ? bounds.most.y : bounds.most.x, file.lanes.count > 2 ? bounds.most.z : bounds.most.x)
            let least = file.lanes.count > 1 && bounds.least.min() >= 0 ? 0 : bounds.least.x
            let range = file.isColor ? 0...max(1, peak) : found.limits(of: file.lanes[0], isColor: false) ?? least...max(least, peak)
            return (file.suffix, OpenPbrMap(file: file, bounds: bounds, range: range, isLength: found.channels[file.lanes[0].stored]?.unit == parameter_unit_meter))
        }
        let written = OpenPbrGraph(
            OrderedDictionary(uniqueKeysWithValues: maps), over: domain, named: stem, isSplit: isSplit, isSized: isSized, stating: found.statement(for: library.deliveries["open_pbr"], over: domain))
        let pictures = zip(maps, reads).compactMap { row, read -> (file: PictureFile, read: @Sendable (material_texel) -> SIMD4<Float>)? in
            let (name, map) = row
            return map.isMap && written.isShown(name) ? (file: map.file.stored(as: "\(stem)_\(name).png", in: map.file.packing.map { _ in map.range }), read: read) : nil
        }
        return (written.graph, pictures, lower)
    }
}
