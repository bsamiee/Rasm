public import Foundation
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
public import Rendering
internal import ShadingLayout
internal import simd
package import USDKit

// --- [TYPES] ---------------------------------------------------------------------------

private enum UsdInput {
    case number(Float)
    case integer(Int32)
    case flag(Bool)
    case pair(SIMD2<Float>)
    case color(SIMD3<Float>)
    case vector(SIMD3<Float>)
    case lanes(SIMD4<Float>)
    case token(String)
    case text(String)
    case file(String)
    case output(USDLayer.Path, USDPrim.Attribute.ValueType)
}

private struct UsdScene {
    private static let centimeters: Float = 100

    let stage: USDStage
    let name: String
    let stem: String
    let pictures: [String: MeasuredPicture]
    let found: MaterialFindings
    let domain: MaterialProgram.Domain
    let network: SurfaceGraph

    init(_ stem: String, pictures: [String: MeasuredPicture], found: MaterialFindings, domain: MaterialProgram.Domain, network: SurfaceGraph) {
        name = stem.first.map { first in (first.isNumber ? "_" : "") + stem.identifier } ?? "Material"
        (self.stem, self.pictures, self.found, self.domain, self.network) = (stem, pictures, found, domain, network)
        stage = USDStage(displayName: stem)
        (stage.upAxis, stage.metersPerUnit) = ("Y", 1)
    }

    // --- [LAYOUT]

    func lay(on vertices: ShapeVertices?) throws(any Error) {
        let root = USDLayer.Path("/\(name)")
        switch vertices {
        case nil: stage.defaultPrim = try material(at: root)
        case let vertices?:
            let whole = stage.definePrim(at: root, type: "Xform")
            try whole.setMetadata("kind", value: USDToken("component"))
            let scope = stage.definePrim(at: root.appending(child: "Materials"), type: "Scope")
            let worn = try material(at: scope.path.appending(child: USDToken(name)))
            try surface(vertices, at: root.appending(child: "Surface"), wearing: worn)
            stage.defaultPrim = whole
        }
    }

    private func surface(_ vertices: ShapeVertices, at path: USDLayer.Path, wearing material: USDPrim) throws(any Error) {
        let mesh = stage.definePrim(at: path, type: "Mesh")
        func points(_ rows: [SIMD3<Float>]) -> USDArray<USDValue.Vec3f> { USDArray(rows.map(USDValue.Vec3f.init)) }
        mesh.state("doubleSided", true, as: .bool, .uniform)
        mesh.state("extent", points([vertices.bounds.least, vertices.bounds.most]), as: .float3.array)
        mesh.state("faceVertexCounts", USDArray([Int32](repeating: 3, count: vertices.triangles.count / 3)), as: .int32.array)
        mesh.state("faceVertexIndices", USDArray(vertices.triangles.map { index in Int32(index) }), as: .int32.array)
        mesh.state("points", points(vertices.positions), as: .point3f.array)
        try mesh.state("normals", points(vertices.normals), as: .normal3f.array).setMetadata("interpolation", value: USDToken("vertex"))
        try mesh.state("primvars:st", USDArray(vertices.coordinates.map(USDValue.Vec2f.init)), as: .textureCoordinate2f.array).setMetadata("interpolation", value: USDToken("vertex"))
        mesh.state("subdivisionScheme", USDToken("none"), as: .token, .uniform)
        try mesh.applyAPISchema("MaterialBindingAPI")
        mesh.makeRelationship(named: "material:binding", custom: false).targets = [material.path]
    }

    // --- [MATERIAL]

    private func material(at path: USDLayer.Path) throws(any Error) -> USDPrim {
        let material = stage.definePrim(at: path, type: "Material")
        material.setCustomDataByKey("material", value: USDValue(network.statement.json))
        stage.rootLayer.setField(at: path, name: "apiSchemas", value: USDLayer.ListOperation<USDToken>(prependedItems: ["MaterialXConfigAPI"], appendedItems: [], deletedItems: []))
        material.state("config:mtlx:version", "1.39", as: .string, .uniform)
        let preview = try preview(at: path)
        material.state("outputs:surface", .output(preview.appending(property: "outputs:surface"), .token))
        (pictures["preview_height"]?.isMap == true ? ["outputs:displacement"] : []).forEach { output in
            material.state(output, .output(preview.appending(property: USDToken(output)), .token))
        }
        let graph = stage.definePrim(at: path.appending(child: "OpenPBR"), type: "NodeGraph").path
        try network.nodes.forEach { name, node in try add(node, named: name, to: graph) }
        [("outputs:mtlx:surface", network.surface), ("outputs:mtlx:displacement", network.displacement)].forEach { name, value in
            value?.link.map { link in material.state(name, .output(Self.output(of: link, in: graph), .token)) }
        }
        return material
    }

    @discardableResult private func shader(_ id: String, at path: USDLayer.Path, _ inputs: [(String, UsdInput)], outputs: [(String, USDPrim.Attribute.ValueType)]) -> USDPrim {
        let shader = stage.definePrim(at: path, type: "Shader")
        shader.state("info:id", USDToken(id), as: .token, .uniform)
        inputs.forEach { name, input in shader.state("inputs:\(name)", input) }
        outputs.forEach { name, type in shader.makeAttribute(named: USDToken("outputs:\(name)"), as: type, custom: false) }
        return shader
    }

    // --- [PREVIEW]

    private func preview(at path: USDLayer.Path) throws(any Error) -> USDLayer.Path {
        func color(_ suffix: String, _ input: String) -> [(String, UsdInput)] {
            pictures[suffix].map { picture in
                let held = picture.picture.colors == .peak ? picture.color : simd_clamp(picture.color, .zero, .one)
                return [(input, picture.isColorful ? .output(path.appending(child: USDToken(suffix)).appending(property: "outputs:rgb"), .color3f) : .color(held))]
            } ?? []
        }
        func lane(_ suffix: String, _ input: String, _ lane: Int) -> [(String, UsdInput)] {
            pictures[suffix].map { picture in
                let output = USDToken("outputs:\(["r", "g", "b", "a"][lane])")
                return [(input, picture.varies(lane) ? .output(path.appending(child: USDToken(suffix)).appending(property: output), .float) : .number(picture.most[lane]))]
            } ?? []
        }
        let isSplit = pictures["preview_diffuse"] != nil
        let body =
            isSplit
            ? color("preview_diffuse", "diffuseColor") + color("preview_specular", "specularColor") + [("useSpecularWorkflow", .integer(1))]
            : color("preview_color", "diffuseColor") + lane("preview_orm", "metallic", 2)
        let surface = lane("preview_orm", "roughness", 1) + lane("preview_orm", "occlusion", 0) + lane("preview_opacity", "opacity", 0)
        let coat = lane("preview_clearcoat", "clearcoat", 0) + lane("preview_clearcoat", "clearcoatRoughness", 1)
        let normal: [(String, UsdInput)] =
            pictures["preview_normal"]?.isMap == true ? [("normal", .output(path.appending(child: "preview_normal").appending(property: "outputs:rgb"), .normal3f))] : []
        let isRaised = pictures["preview_height"]?.isMap == true
        let light = color("preview_emissive", "emissiveColor")
        let rest: [(String, UsdInput)] = [
            ("opacityMode", .token(found.range(.transmission, lane: 3).upperBound > 0 ? "transparent" : "presence")), ("ior", .number(found.range(.specular_ior, lane: 0).upperBound))
        ]
        let shown = shader(
            "UsdPreviewSurface", at: path.appending(child: "Preview"), body + surface + coat + normal + (isRaised ? lane("preview_height", "displacement", 1) : []) + light + rest,
            outputs: [("surface", .token)] + (isRaised ? [("displacement", .token)] : []))
        light.forEach { input, _ in Self.measured(shown, input) }
        let maps = pictures.values.filter(\.isMap)
        let chart = path.appending(child: "Coordinates")
        (maps.isEmpty ? [] : [chart]).forEach { chart in shader("UsdPrimvarReader_float2", at: chart, [("varname", .text("st"))], outputs: [("result", .float2)]) }
        maps.forEach { map in
            let picture = map.picture
            let (scale, bias): (SIMD4<Float>, SIMD4<Float>) = picture.isWhole ? (SIMD4(2, 2, 2, 1), SIMD4(-1, -1, -1, 0)) : (map.scale, map.offset)
            shader(
                "UsdUVTexture", at: path.appending(child: USDToken(picture.suffix)),
                [
                    ("file", .file(map.file(of: stem).name)), ("sourceColorSpace", .token(picture.isColor ? "sRGB" : "raw")), ("st", .output(chart.appending(property: "outputs:result"), .float2)),
                    ("wrapS", .token(domain.across.usd)), ("wrapT", .token(domain.down.usd)), ("scale", .lanes(scale)), ("bias", .lanes(bias))
                ], outputs: picture.isColor || picture.isWhole ? [("rgb", .float3)] : ["r", "g", "b", "a"].map { lane in (lane, .float) })
        }
        return shown.path
    }

    private static func measured(_ shader: USDPrim, _ input: String) {
        shader.attribute(named: USDToken("inputs:\(input)")).setCustomDataByKey("candela_per_square_meter", value: USDValue(Double(1)))
    }

    // --- [OPEN_PBR]

    private static func output(of link: SurfaceGraph.Link, in graph: USDLayer.Path) -> USDLayer.Path { graph.appending(child: USDToken(link.node)).appending(property: "outputs:out") }

    private func add(_ node: SurfaceGraph.Node, named title: String, to graph: USDLayer.Path) throws(any Error) {
        let isSurface = node.category == "open_pbr_surface"
        let path = graph.appending(child: USDToken(title))
        let inputs = node.inputs.map { name, value -> (String, UsdInput) in
            let isLength = isSurface && ["transmission_depth", "subsurface_radius"].contains(name)
            return (name, isLength ? inCentimeters(value, at: graph.appending(child: USDToken("\(title)_\(name)_centimeters")), in: graph) : Self.input(value, in: graph))
        }
        let shader = shader(node.definition, at: path, inputs, outputs: [("out", Self.kind(node.type))])
        try node.inputs.forEach { name, value in
            let attribute = shader.attribute(named: USDToken("inputs:\(name)"))
            switch value {
            case .file(_, let space?): try attribute.setMetadata("colorSpace", value: USDToken(space))
            case .length where isSurface: attribute.setCustomDataByKey("unit", value: USDValue("centimeter"))
            case _ where isSurface && name == "emission_luminance": Self.measured(shader, name)
            default: ()
            }
        }
    }

    private func inCentimeters(_ value: SurfaceGraph.Value, at path: USDLayer.Path, in graph: USDLayer.Path) -> UsdInput {
        switch value {
        case .link(let source):
            shader("ND_multiply_float", at: path, [("in1", .output(Self.output(of: source, in: graph), .float)), ("in2", .number(Self.centimeters))], outputs: [("out", .float)])
            return .output(path.appending(property: "outputs:out"), .float)
        case .length(let meters), .number(let meters): return .number(meters * Self.centimeters)
        case .integer, .flag, .color, .vector, .pair, .lanes, .size, .text, .file: return Self.input(value, in: graph)
        }
    }

    private static func input(_ value: SurfaceGraph.Value, in graph: USDLayer.Path) -> UsdInput {
        switch value {
        case .number(let value), .length(let value): .number(value)
        case .integer(let value): .integer(Int32(value))
        case .flag(let value): .flag(value)
        case .color(let value): .color(value)
        case .vector(let value): .vector(value)
        case .pair(let value), .size(let value): .pair(value)
        case .lanes(let value): .lanes(value)
        case .text(let value): .text(value)
        case .file(let name, _): .file(name)
        case .link(let link): .output(output(of: link, in: graph), kind(link.type))
        }
    }

    private static func kind(_ type: String) -> USDPrim.Attribute.ValueType {
        switch type {
        case "float": .float
        case "color3": .color3f
        case "vector2": .float2
        case "vector3": .float3
        case "vector4": .float4
        default: .token
        }
    }
}

// --- [ATTRIBUTES] ----------------------------------------------------------------------

extension USDPrim {
    @discardableResult fileprivate func state(
        _ name: String, _ value: some USDPrim.Attribute.Value, as type: USDPrim.Attribute.ValueType, _ variability: USDPrim.Property.Variability = .varying
    ) -> USDPrim.Attribute {
        let attribute = makeAttribute(named: USDToken(name), as: type, custom: false, variability: variability)
        attribute.setValue(value)
        return attribute
    }

    @discardableResult fileprivate func state(_ name: String, _ input: UsdInput) -> USDPrim.Attribute {
        switch input {
        case .number(let value): return state(name, value, as: .float)
        case .integer(let value): return state(name, value, as: .int32)
        case .flag(let value): return state(name, value, as: .bool)
        case .pair(let value): return state(name, USDValue.Vec2f(value), as: .float2)
        case .color(let value): return state(name, USDValue.Vec3f(value), as: .color3f)
        case .vector(let value): return state(name, USDValue.Vec3f(value), as: .float3)
        case .lanes(let value): return state(name, USDValue.Vec4f(value), as: .float4)
        case .token(let value): return state(name, USDToken(value), as: .token)
        case .text(let value): return state(name, value, as: .string)
        case .file(let value): return state(name, USDLayer.AssetPath("./\(value)"), as: .asset)
        case .output(let source, let type):
            let attribute = makeAttribute(named: USDToken(name), as: type, custom: false)
            attribute.connections = [source]
            return attribute
        }
    }
}

extension metal_wrap_mode_code {
    fileprivate var usd: String {
        switch self {
        case .periodic: "repeat"
        case .mirror: "mirror"
        case .clamp: "clamp"
        case .transparentBlack: "black"
        }
    }
}

// --- [READING] -------------------------------------------------------------------------

private struct UsdNetwork {
    private static let steps = 64
    private static let referenceWhite: Float = 203
    private static let colored = ["Color", "color", "color_image", "diffuse_texture", "emissive_color_texture"]

    let stage: USDStage

    func surface(of material: USDPrim) -> SurfaceGraph {
        let text = material.customDataByKey("material")?.value(as: String.self) ?? "{}"
        let stated = ((try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))) ?? [:]).sorted { one, other in one.key < other.key }
        var graph = SurfaceGraph(material.path.name.string, at: material.path.description, stating: OrderedDictionary(uniqueKeysWithValues: stated))
        func shader(_ output: String) -> (prim: USDPrim, outlet: String)? { source(of: material.attribute(named: USDToken(output))) }
        let surfaces = ["outputs:mtlx:surface", "outputs:mdl:surface", "outputs:surface"].compactMap(shader).map { found in (found: found, category: category(of: found.prim)) }
        let place = surfaces.firstIndex { surface in surface.category == "mix" || SurfaceModel(rawValue: surface.category) != nil } ?? 0
        let shade = surfaces.first { surface in surface.category == SurfaceModel.preview.rawValue }.flatMap { surface in source(of: surface.found.prim.attribute(named: "inputs:occlusion")) }
        let ends = [surfaces.dropFirst(place).first?.found, shader("outputs:mtlx:displacement"), shade]
        let start = ends.compactMap(\.self).map { found in (prim: found.prim, isColor: false) }
        let parts = sequence(state: (waiting: start, seen: Set<String>())) { state -> OrderedDictionary<String, SurfaceGraph.Node>? in
            state.waiting.popLast().map { prim, isColor in
                let found = state.seen.insert(Self.name(of: prim, isColor: isColor)).inserted ? read(prim, isColor: isColor) : nil
                state.waiting += found?.next ?? []
                return found?.nodes ?? [:]
            }
        }
        graph.nodes = parts.reduce(into: [:]) { nodes, part in nodes.merge(part) { known, _ in known } }
        let links = ends.map { found in found.map { found in Self.link(found, isColor: false) } }
        (graph.surface, graph.displacement, graph.occlusion) = (links[0], links[1], links[2])
        graph.unread = surfaces.prefix(place).map { surface in surface.category.isEmpty ? "a shader without a name" : surface.category }
        return graph
    }

    // --- [LINKS]

    private static func name(of prim: USDPrim, isColor: Bool = false) -> String { prim.path.description + (isColor ? " in color" : "") }

    private static func link(_ found: (prim: USDPrim, outlet: String), isColor: Bool) -> SurfaceGraph.Value {
        .link(SurfaceGraph.Link(node: name(of: found.prim, isColor: isColor), type: found.outlet.count == 1 ? "float" : "vector4", outlet: found.outlet))
    }

    private func last(of attribute: USDPrim.Attribute) -> USDPrim.Attribute? {
        let chain = Array(sequence(first: attribute) { held in
            held.isValid ? held.connections.first.map { source in stage.attribute(at: source) }.flatMap { next in next.isValid && !stage.prim(at: next.primPath).isSchema("Shader") ? next : nil } : nil
        }.prefix(Self.steps))
        return chain.count < Self.steps ? chain.last : nil
    }

    private func source(of attribute: USDPrim.Attribute) -> (prim: USDPrim, outlet: String)? {
        last(of: attribute).flatMap { held in held.isValid ? held.connections.first : nil }.flatMap { source in
            let prim = stage.prim(at: source.primPath)
            return prim.isValid && prim.isSchema("Shader") ? (prim: prim, outlet: source.name.strippingLeadingNamespace().string) : nil
        }
    }

    // --- [NODES]

    private func category(of prim: USDPrim) -> String {
        let id = prim.attribute(named: "info:id").value().map { (id: USDToken) in id.string } ?? ""
        let own = prim.attribute(named: "info:mdl:sourceAsset:subIdentifier").value().map { (name: USDToken) in name.string }
        let words = id.dropFirst(3).split(separator: "_")
        return own ?? (id.hasPrefix("ND_") ? words.prefix(["open": 3, "standard": 2, "gltf": 2][words.first ?? ""] ?? 1).joined(separator: "_") : id)
    }

    private func read(_ prim: USDPrim, isColor: Bool) -> (nodes: OrderedDictionary<String, SurfaceGraph.Node>, next: [(prim: USDPrim, isColor: Bool)]) {
        let category = category(of: prim)
        var part = SurfaceGraph("")
        var next: [(prim: USDPrim, isColor: Bool)] = []
        let inputs = prim.authoredAttributes.filter { attribute in attribute.name.string.hasPrefix("inputs:") }.compactMap { attribute -> (String, SurfaceGraph.Value)? in
            let name = attribute.name.strippingLeadingNamespace().string
            let (found, shows) = (source(of: attribute), Self.colored.contains { ending in name.hasSuffix(ending) })
            next += found.map { found in [(found.prim, shows)] } ?? []
            let held = found.map { found in Self.link(found, isColor: shows) } ?? value(attribute)
            return held.map { held in (name, scaled(held, attribute, named: "\(Self.name(of: prim)) \(name)", in: category, into: &part)) }
        }
        let output = prim.authoredAttributes.first { attribute in attribute.name.string.hasPrefix("outputs:") }?.typeName
        let stated = OrderedDictionary(inputs) { first, _ in first }
        let space = stated["sourceColorSpace"]?.text.flatMap { space in space == "auto" ? nil : space } ?? (isColor ? "sRGB" : "raw")
        let own: OrderedDictionary<String, SurfaceGraph.Value> = category == "UsdUVTexture" ? ["sourceColorSpace": .text(space)] : [:]
        let shown = category.hasPrefix("Omni") ? pictured(stated, of: prim, into: &part) : stated
        part.add(Self.name(of: prim, isColor: isColor), category, output == .float ? "float" : "vector4", shown.merging(own) { _, own in own })
        return (part.nodes, next)
    }

    private func scaled(_ value: SurfaceGraph.Value, _ attribute: USDPrim.Attribute, named name: String, in category: String, into graph: inout SurfaceGraph) -> SurfaceGraph.Value {
        let stated = attribute.customDataByKey("candela_per_square_meter")?.value(as: Double.self).map { light in Float(light) }
        let factor: Float? =
            switch (category, attribute.name.strippingLeadingNamespace().string) {
            case (_, "emissiveColor"): stated ?? Self.referenceWhite
            case (_, "emission_luminance"): stated
            case ("open_pbr_surface", "transmission_depth"), ("open_pbr_surface", "subsurface_radius"): 0.01
            case ("UsdPreviewSurface", "displacement"): Float(stage.metersPerUnit)
            case (_, _): nil
            }
        return switch (factor, value) {
        case (nil, _), (1?, _): value
        case (let factor?, .number(let number)): .number(number * factor)
        case (let factor?, .color(let color)): .color(color * factor)
        case (let factor?, _): graph.scaled(name, value, by: .number(factor))
        }
    }

    private func pictured(_ inputs: OrderedDictionary<String, SurfaceGraph.Value>, of prim: USDPrim, into graph: inout SurfaceGraph) -> OrderedDictionary<String, SurfaceGraph.Value> {
        func pair(_ names: [String], _ absent: Float) -> SIMD2<Float> {
            let held = names.compactMap { name in inputs[name] }.compactMap { value -> SIMD2<Float>? in
                switch value {
                case .pair(let pair): pair
                case .number(let number): SIMD2(repeating: number)
                case .integer, .flag, .color, .vector, .lanes, .length, .size, .text, .file, .link: nil
                }
            }
            return held.count == 2 ? SIMD2(held[0].x, held[1].x) : held.first ?? SIMD2(repeating: absent)
        }
        let (scale, shift) = (pair(inputs["texture_scale"] == nil ? ["uvw_s_scale", "uvw_t_scale"] : ["texture_scale"], 1), pair(inputs["texture_translate"] == nil ? ["uvw_s_offset", "uvw_t_offset"] : ["texture_translate"], 0))
        let kept = inputs.filter { name, _ in !name.hasPrefix("texture_") && !name.hasPrefix("uvw_") }.map { name, value -> (String, SurfaceGraph.Value) in
            switch value {
            case .file(let file, let space):
                let isColor = space == "sRGB" || space != "raw" && Self.colored.contains { ending in name.hasSuffix(ending) }
                let picture = graph.add(
                    "\(Self.name(of: prim)) \(name)", "image", "vector4",
                    ["file": .file(file, colorSpace: isColor ? "srgb_texture" : nil), "uvtiling": .pair(scale), "uvoffset": .pair(-shift), "rotation": inputs["texture_rotate"] ?? .number(0)])
                return (name, picture)
            case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .link: return (name, value)
            }
        }
        return OrderedDictionary(uniqueKeysWithValues: kept)
    }

    // --- [VALUES]

    private func value(_ attribute: USDPrim.Attribute) -> SurfaceGraph.Value? {
        last(of: attribute).flatMap { held in
            let space = (held.metadata("colorSpace") as USDToken?)?.string
            func read<Held: USDPrim.Attribute.Value>(_ make: (Held) -> SurfaceGraph.Value) -> SurfaceGraph.Value? { held.value().map(make) }
            let numbers = read { (held: Float) in .number(held) } ?? read { (held: Int32) in .integer(Int(held)) } ?? read { (held: Bool) in .flag(held) }
            let rows = read { (held: USDValue.Vec2f) in .pair(held.simd) } ?? read { (held: USDValue.Vec3f) in .color(held.simd) } ?? read { (held: USDValue.Vec4f) in .lanes(held.simd) }
            let texts = read { (held: USDToken) in .text(held.string) } ?? read { (held: String) in .text(held) }
            let file = read { (held: USDLayer.AssetPath) in .file(Self.entry(held.resolvedPath ?? held.authoredPath), colorSpace: space) }
            return numbers ?? rows ?? texts ?? file
        }
    }

    private static func entry(_ path: String) -> String { path.hasSuffix("]") ? path.split(separator: "[").last.map { name in String(name.dropLast()) } ?? path : path }
}

extension SurfaceGraph {
    package static func surfaces(in stage: USDStage, at paths: Set<String>? = nil) -> [Self] {
        let prims = paths.map { paths in paths.sorted().map { path in stage.prim(at: USDLayer.Path(path)) }.filter(\.isValid) } ?? stage.descendants
        return prims.filter { prim in prim.isSchema("Material") }.map(UsdNetwork(stage: stage).surface)
    }
}

// --- [PICTURES] ------------------------------------------------------------------------

extension ExchangePicture {
    fileprivate static func usd(index: Float, isSplit: Bool) -> [Self] {
        let tones: [Self] =
            isSplit
            ? [
                .init(suffix: "preview_diffuse", isColor: true) { point in SIMD4(SIMD3(point.matte) * (1 - point.metalness), 1) },
                .init(suffix: "preview_specular", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.reflectance), SIMD3(point.metal), SIMD3(repeating: point.metalness)), 1) }
            ] : [.init(suffix: "preview_color", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.matte), SIMD3(point.metal), SIMD3(repeating: point.metalness)), 1) }]
        return tones + [
            .init(suffix: "preview_orm") { point in SIMD4(point.visibility, point.roughness, point.metalness, 1) },
            .init(suffix: "preview_normal", isWhole: true) { point in Self.facing(point.slope) },
            .init(suffix: "preview_opacity") { point in SIMD4(point.opacity * (1 - point.transmission * (1 - point.metalness)), 0, 0, 1) },
            .init(suffix: "preview_emissive", isColor: true, colors: .peak, weight: ("emission", 0)) { point in SIMD4(SIMD3(point.emission), 1) },
            .init(suffix: "preview_clearcoat", weight: ("preview_clearcoat", 0)) { point in SIMD4(surface_coat_cover(point.coat, point.coat_index, index), point.coat_roughness, 0, 1) },
            .init(suffix: "preview_height", isDeep: true, second: .span) { point in SIMD4(0, point.height, 0, 1) },
            .init(suffix: "emission", isWritten: false) { point in SIMD4(SIMD3(point.emission).max(), 0, 0, 1) }
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {
    @concurrent public func writeUsd(to url: URL, on shape: MaterialShape = .sheet(), progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> [URL] {
        let found = try await findings()
        let vertices = try ShapeVertices(shape, over: domain)
        let isSplit = found.range(.coat, lane: 3).upperBound > 0 || found.meets(.mixed, .base) || found.mattering.contains(.specular) || found.meets(.varies, .specular_ior)
        let shown = try await measured(ExchangePicture.usd(index: found.range(.specular_ior, lane: 0).upperBound, isSplit: isSplit), within: found.measure)
        let stem = url.deletingPathExtension().lastPathComponent
        let (network, pictures, lower) = try await openPbr(named: stem, from: found, isSized: false)
        let maps = shown.values.filter(\.isMap)
        let isPacked = url.pathExtension.lowercased() == "usdz"
        let layer = isPacked ? "\(stem).usdc" : url.lastPathComponent
        func half(from start: Double) -> (@Sendable (Double) async -> Void)? { progress.map { report in { share in await report(start + share / 2) } } }
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(maps.map { map in (map.file(of: stem), map.picture.pack) }, to: staging, within: found.measure, progress: half(from: 0), material_exchanged)
            try await write(pictures, to: staging, within: found.measure, progress: half(from: 0.5), lower)
            try RenderingError.bridging(as: RenderingError.unwritten) {
                let scene = UsdScene(stem, pictures: shown, found: found, domain: domain, network: network)
                try scene.lay(on: vertices)
                let file = staging.appending(component: layer)
                try scene.stage.rootLayer.export(to: file)
                try (isPacked ? [file] : []).forEach { file in try USDStage.open(file).exportPackage(to: staging.appending(component: url.lastPathComponent)) }
            }
            return [url.lastPathComponent] + (isPacked ? [] : maps.map { map in map.file(of: stem).name } + pictures.map { picture in picture.file.name })
        }
    }
}
