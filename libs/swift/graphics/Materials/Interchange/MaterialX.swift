internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import ParametersLayout
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

private struct OpenPbrMap {
    enum Kind { case number, length, color, reach, moment, normal }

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
        "subsurface_radius_scale", "height", "coat_height", "visibility", "geometry_thin_walled"
    ]

    private let maps: OrderedDictionary<String, OpenPbrMap>
    private let domain: MaterialProgram.Domain
    private let isSplit: Bool
    private let isEmbedded: Bool
    private(set) var graph: SurfaceGraph

    init(_ maps: OrderedDictionary<String, OpenPbrMap>, over domain: MaterialProgram.Domain, named stem: String, isSplit: Bool, isEmbedded: Bool, stating statement: String) {
        (self.maps, self.domain, self.isSplit, self.isEmbedded) = (maps, domain, isSplit, isEmbedded)
        graph = SurfaceGraph(stem, stating: statement)
        let shared = common()
        graph.surface = mixed("highlight", by: value("haze_weight")) { graph, isBroad in
            let lobe = isBroad ? "haze" : "core"
            return graph.mixed("\(lobe)_material", by: isSplit ? graph.value("base_metalness") : nil) { graph, isMetal in
                let layer = "\(lobe)_\(isMetal ? "metal" : "body")"
                return graph.mixed(layer, by: graph.value("geometry_thin_walled")) { graph, isThin in
                    let stated: [OrderedDictionary<String, SurfaceGraph.Value>] = [
                        graph.highlight(isBroad: isBroad), graph.substrate(isMetal: isMetal, isBroad: isBroad), ["geometry_thin_walled": .flag(isThin)]
                    ]
                    return graph.graph.add("\(layer)_\(isThin ? "sheet" : "solid")", "open_pbr_surface", .surface, stated.reduce(shared) { held, part in held.merging(part) { _, latest in latest } })
                }
            }
        }
        let (visibility, outer) = (isEmbedded ? nil : maps["visibility"], maps["coat_height"] == nil ? "height" : "coat_height")
        graph.occlusion = visibility.flatMap { map in
            map.isMap ? value("visibility") : map.most.x == 1 ? nil : graph.add("visibility", "constant", .float, ["value": .number(map.most.x)])
        }
        let relief = maps[outer].flatMap { map in map.isMap || map.most.x != 0 ? value(outer) : nil }
        graph.displacement = relief.map { height in graph.add("relief", "displacement", .displacement, ["displacement": height]) }
    }

    // --- [SIGNALS]

    private mutating func image(_ name: String, _ map: OpenPbrMap) -> SurfaceGraph.Value {
        let type: SurfaceGraph.Port =
            switch map.kind {
            case .number, .length: .float
            case .color, .reach: .color3
            case .moment: .vector2
            case .normal: .vector3
            }
        let file = SurfaceGraph.Value.file("\(graph.name)_\(name).png", colorSpace: map.kind == .color ? "srgb_texture" : nil)
        let size = SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel
        let isTile = !isEmbedded && domain.positions == nil && domain.across == .periodic && domain.down == .periodic && domain.placement.texel > 0
        return isTile
            ? graph.add("\(name)_map", "tiledimage", type, ["file": file, "realworldimagesize": .size(size), "realworldtilesize": .size(size)])
            : graph.add("\(name)_map", "image", type, ["file": file, "uaddressmode": .text(domain.across.names.materialX), "vaddressmode": .text(domain.down.names.materialX)])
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
            case (.normal, false): return graph.add("\(name)_frame", "normalmap", .vector3, ["in": .vector(most * 0.5 + 0.5)])
            case (.normal, true): return graph.add("\(name)_frame", "normalmap", .vector3, ["in": image(name, map)])
            case (.reach, true): return image(name, map)
            case (.color, true):
                let picture = image(name, map)
                return range.upperBound > 1 ? graph.scaled(name, picture, by: range.upperBound) : picture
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
        func step(_ suffix: String, _ category: String, _ inputs: OrderedDictionary<String, SurfaceGraph.Value>) -> SurfaceGraph.Value { graph.add("\(name)_\(suffix)", category, .float, inputs) }
        func turned(_ amount: SurfaceGraph.Value) -> SurfaceGraph.Value {
            let facing = value(normal) ?? graph.add("normal_world", "normal", .vector3, ["space": .text("world")])
            return graph.add("\(name)_axis", "rotate3d", .vector3, ["in": graph.add("tangent_world", "tangent", .vector3, ["space": .text("world")]), "amount": amount, "axis": facing])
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
        let scattering = value("scattering")
        let dispersion: SurfaceGraph.Value? = spread.map { map in map.isMap ? image("dispersion", map) : .number(1) }
        let abbe: SurfaceGraph.Value? = spread.map { map in .number(1 / (map.isMap ? map.range.upperBound : map.most.x)) }
        let radius: SurfaceGraph.Value? = reach.map { map in .length(map.isMap ? map.range.upperBound : map.most.max()) }
        let tint: SurfaceGraph.Value? = reach.map { map in map.isMap ? image("subsurface_radius_scale", map) : .color(map.most / map.most.max()) }
        let rest: [(String, SurfaceGraph.Value?)] = [
            ("transmission_scatter", scattering), ("transmission_dispersion_scale", dispersion), ("transmission_dispersion_abbe_number", abbe), ("subsurface_radius", radius),
            ("subsurface_radius_scale", tint)
        ]
        let coat = direction("coat_anisotropy", "coat", along: "geometry_coat_normal", "coat_roughness_anisotropy", "geometry_coat_tangent")
        let held: [(String, SurfaceGraph.Value)] = rest.compactMap { name, value in value.map { value in (name, value) } }
        return OrderedDictionary(uniqueKeysWithValues: stated + held).merging(coat) { _, latest in latest }
    }

    private mutating func mixed(_ name: String, by amount: SurfaceGraph.Value?, _ branch: (inout Self, Bool) -> SurfaceGraph.Value) -> SurfaceGraph.Value {
        switch amount {
        case nil: return branch(&self, false)
        case .number(let share)? where share <= 0: return branch(&self, false)
        case .number(let share)? where share >= 1: return branch(&self, true)
        case let share?:
            let (over, under) = (branch(&self, true), branch(&self, false))
            return graph.add(name, "mix", .surface, ["fg": over, "bg": under, "mix": share])
        }
    }

    private mutating func tinted(_ name: String, _ color: String) -> SurfaceGraph.Value? {
        switch (value(color), value("haze")) {
        case (let own?, let tint?): graph.add("\(name)_tinted", "multiply", .color3, ["in1": own, "in2": tint])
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXT]

extension SurfaceGraph.Node {
    var definition: String {
        switch category {
        case _ where category.hasPrefix("Usd"): category
        case "displacement", "normalmap": "ND_\(category)_float"
        case "extract", "magnitude": "ND_\(category)_\((inputs["in"]?.type ?? type).rawValue)"
        case "add", "subtract", "multiply", "divide", "clamp", "remap", "invert":
            "ND_\(category)_\(type.rawValue)\(type != .float && inputs.values.contains { value in value.type == .float } ? "FA" : "")"
        default: "ND_\(category)_\(type.rawValue)"
        }
    }
}

extension SurfaceGraph {
    var text: String {
        let ports = [surface, displacement].compactMap(\.self).map { value in Self.input(value.type.rawValue, value) }
        let stated: [(String, String)] = statement.map { text in [("statement", text)] } ?? []
        let kinds = stated.map { name, _ in Self.element("attributedef", [("name", "AD_\(name)"), ("attrname", name), ("type", "string"), ("value", ""), ("elements", "surfacematerial")]) }
        let rows = nodes.map { name, node in Self.element(node.category, [("name", name), ("type", node.type.rawValue)], node.inputs.map { name, value in Self.input(name, value) }) }
        let visibility = occlusion.map { value in [Self.element("output", [("name", "occlusion"), ("type", value.type.rawValue)] + value.attributes)] } ?? []
        let material = Self.element("surfacematerial", [("name", "material_\(name.identifier)"), ("type", "material")] + stated, ports)
        let document = XMLDocument(rootElement: Self.element("materialx", [("version", "1.39"), ("colorspace", "lin_rec709")], kinds + rows + visibility + [material]))
        (document.version, document.characterEncoding) = ("1.0", "UTF-8")
        return document.xmlString(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
    }

    private static func input(_ name: String, _ value: Value) -> XMLElement { element("input", [("name", name), ("type", value.type.rawValue)] + value.attributes) }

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
        func stated(_ key: String, _ text: String?) -> [(String, String)] { text.map { text in [(key, text)] } ?? [] }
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
        case .file(let value, let space): [("value", value)] + stated("colorspace", space)
        case .link(let link): [("nodename", link.node)] + stated("output", link.outlet)
        }
    }
}

extension MaterialBake {
    func writeMaterialX(to url: URL, from found: MaterialFindings, reporting report: (@Sendable (Double) -> Void)?) async throws(RenderingError) -> [URL] {
        let (graph, pictures, lower) = try await openPbr(named: url.stem, from: found)
        return try await delivered(to: url) { staging async throws(RenderingError) in
            try await write(pictures, to: staging, from: library.exchangedRows, within: found, reporting: report, lower)
            try RenderingError.bridging(as: RenderingError.unwritten) { try Data(graph.text.utf8).write(to: staging.appending(component: url.lastPathComponent)) }
            return pictures.map(\.file.name)
        }
    }

    func openPbr(
        named stem: String, from found: MaterialFindings, isEmbedded: Bool = false
    ) async throws(RenderingError) -> (
        graph: SurfaceGraph, pictures: [(file: PictureFile, read: @Sendable (TextureProfile.Projection) -> SIMD4<Float>)], lower: @Sendable (material_texel) -> TextureProfile.Projection
    ) {
        try RenderingError.require(
            library.deliveries[MaterialFormat.materialX.delivery] != nil, .missing, at: "deliveries.open_pbr", stating: "The listing states no inputs of an OpenPBR surface")
        let isHazy = found.range(.haze, lane: 3).upperBound > 0 && found.meets(.tinted, .haze)
        let isSplit = found.meets(.mixed, .conductor) || found.range(.conductor, lane: 3).upperBound > 0 && isHazy
        let lower: @Sendable (material_texel) -> TextureProfile.Projection = { [library] texel in
            let open = material_open_pbr(texel, isSplit, library.daylight(texel.surface))
            return TextureProfile.Projection(own: open, seen: open)
        }
        let files = library.openPbr.files.filter { file in found.reaches(file.lanes[0].property.stored) }
        let reads = files.map { file in file.reading(in: library) }
        let bounds = try await bounds(of: reads, from: library.exchangedRows, within: found, lower)
        let maps = zip(files, bounds).map { file, bounds in
            let peak = file.lanes.indices.prefix(3).map { lane in bounds.most[lane] }.max() ?? 0
            let low = file.lanes.indices.map { lane in bounds.least[lane] }.min() ?? 0
            let least: Float = file.lanes.count > 1 ? min(0, low) : low
            let range: ClosedRange<Float> = file.isColor ? 0...max(1, peak) : library.limits(of: file.lanes[0]) ?? least...max(least, peak)
            return (file.suffix, OpenPbrMap(file: file, bounds: bounds, range: range, isLength: library.properties[file.lanes[0].property.stored]?.unit == parameter_unit_meter))
        }
        let written = OpenPbrGraph(
            OrderedDictionary(uniqueKeysWithValues: maps), over: domain, named: stem, isSplit: isSplit, isEmbedded: isEmbedded,
            stating: try MaterialFindings.json(found.statement(for: .materialX, over: domain)))
        let pictures = zip(maps, reads).compactMap { row, read -> (file: PictureFile, read: @Sendable (TextureProfile.Projection) -> SIMD4<Float>)? in
            let (name, map) = row
            return map.isMap && written.graph.nodes["\(name)_map"] != nil ? (file: map.file.stored(as: "\(stem)_\(name).png", in: map.file.packing.map { _ in map.range }), read: read) : nil
        }
        return (written.graph, pictures, lower)
    }
}
