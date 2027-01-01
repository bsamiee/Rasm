internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import ParametersLayout
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct OpenPbr<Surface: Sendable>: Sendable {
    private let files: [TextureProfile.File]
    private let found: MaterialFindings
    private let isEmbedded: Bool
    let isSplit: Bool
    let reads: [@Sendable (Surface) -> SIMD4<Float>]

    init(_ found: MaterialFindings, isEmbedded: Bool, from texel: @escaping @Sendable (Surface, material_property) -> material_texel) throws(RenderingError) {
        let (library, name) = (found.library, MaterialFormat.materialX.rawValue)
        try RenderingError.require(library.deliveries[name] != nil, .missing, at: "deliveries.\(name)", stating: "The listing states no inputs of an OpenPBR surface")
        (self.found, self.isEmbedded) = (found, isEmbedded)
        let isHazy = found.range(.haze, lane: 3).upperBound > 0 && found.meets(.tinted, .haze)
        isSplit = found.meets(.mixed, .conductor) || found.range(.conductor, lane: 3).upperBound > 0 && isHazy
        files = library.openPbr.files.filter { file in
            let property = file.lanes[0].property.stored
            return switch property {
            case .visibility: !isEmbedded
            case .haze_within: false
            case .height: !found.meets(.covered, .height)
            case .coat_height: found.meets(.covered, .height)
            default: found.reaches(property)
            }
        }
        reads = files.map { file in file.reading(in: library, from: texel) }
    }

    func resolved(
        _ bounds: some Sequence<MeasuredPicture.Bounds>, named stem: String, over domain: MaterialProgram.Domain
    ) throws(RenderingError) -> (graph: SurfaceGraph, pictures: [(file: PictureFile, read: @Sendable (Surface) -> SIMD4<Float>)]) {
        let maps = zip(files, bounds).map { file, bounds in
            let lane = file.lanes[0]
            let peak = file.lanes.indices.lazy.map { lane in bounds.most[lane] }.max() ?? 0
            let range: ClosedRange<Float> =
                switch lane.property {
                case .dispersion, .subsurface_radius: 0...max(0, peak)
                default: file.isColor ? 0...max(1, peak) : found.library.limits(of: lane) ?? bounds.range(0)
                }
            return (file.suffix, OpenPbrMap(file: file, bounds: bounds, range: range))
        }
        let written = OpenPbrGraph(
            OrderedDictionary(uniqueKeysWithValues: maps), over: domain, named: stem, isSplit: isSplit, isEmbedded: isEmbedded,
            stating: try MaterialFindings.json(found.statement(for: .materialX, over: domain)))
        return (written.graph, zip(files, reads).compactMap { file, read in written.images[file.suffix].map { picture in (picture, read) } })
    }
}

private struct OpenPbrMap {
    let file: TextureProfile.File
    let bounds: MeasuredPicture.Bounds
    let range: ClosedRange<Float>

    var isMap: Bool { file.lanes.indices.contains { lane in bounds.least[lane] != bounds.most[lane] } }
    var most: SIMD3<Float> { SIMD3(bounds.most.x, bounds.most.y, bounds.most.z) }

    var type: SurfaceGraph.Port {
        switch file.lanes[0].property {
        case .geometry_normal, .geometry_coat_normal: .vector3
        default: file.lanes.count == 3 ? .color3 : file.lanes.count == 2 ? .vector2 : .float
        }
    }
}

private struct OpenPbrGraph {
    private(set) var images: [String: PictureFile] = [:]
    private let maps: OrderedDictionary<String, OpenPbrMap>
    private let domain: MaterialProgram.Domain
    private let isSplit: Bool
    private let isTiled: Bool
    private let depth: SurfaceGraph.Unit
    private(set) var graph: SurfaceGraph

    init(_ maps: OrderedDictionary<String, OpenPbrMap>, over domain: MaterialProgram.Domain, named stem: String, isSplit: Bool, isEmbedded: Bool, stating statement: String) {
        (self.maps, self.domain, self.isSplit) = (maps, domain, isSplit)
        isTiled = !isEmbedded && domain.positions == nil && domain.across == .periodic && domain.down == .periodic && domain.placement.texel > 0
        depth = isEmbedded ? .centimeter : .meter
        graph = SurfaceGraph(stem, stating: statement)
        let shared = common()
        let metal = isSplit ? value("base_metalness") : nil
        let wall = value("geometry_thin_walled")
        graph.surface = mixed("highlight", by: value("haze_weight")) { surface, isBroad in
            let lobe = isBroad ? "haze" : "core"
            let highlight = shared.merging(surface.highlight(isBroad: isBroad)) { _, latest in latest }
            return surface.mixed("\(lobe)_material", by: metal) { surface, isMetal in
                let layer = "\(lobe)_\(isMetal ? "metal" : "body")"
                let inputs = highlight.merging(surface.substrate(isMetal: isMetal, isBroad: isBroad)) { _, latest in latest }
                return surface.mixed(layer, by: wall) { surface, isThin in
                    var stated = inputs
                    stated["geometry_thin_walled"] = .flag(isThin)
                    return surface.graph.add("\(layer)_\(isThin ? "sheet" : "solid")", .openPbr, .surface, stated)
                }
            }
        }
        let outer = maps["coat_height"] == nil ? "height" : "coat_height"
        graph.occlusion = maps["visibility"].map { map in map.isMap ? image(map) : graph.add("visibility", .constant, .float, ["value": .number(map.most.x)]) }
        let relief = maps[outer].flatMap { map in map.isMap || map.most.x != 0 ? value(outer) : nil }
        graph.displacement = relief.map { height in graph.add("relief", .displacement, .displacement, ["displacement": height]) }
    }

    private func distance(_ meters: Float) -> Float { depth == .meter ? meters : Float(Measurement(value: Double(meters), unit: UnitLength.meters).converted(to: .centimeters).value) }

    private mutating func image(_ map: OpenPbrMap) -> SurfaceGraph.Value {
        let (name, type) = (map.file.suffix, map.type)
        let picture = map.file.stored(as: "\(graph.name)_\(map.file.suffix).png", in: map.file.packing.map { _ in map.range })
        images[name] = picture
        let file = SurfaceGraph.Value.file(picture.name, colorSpace: picture.isColor ? "srgb_texture" : "raw")
        return isTiled
            ? graph.add("\(name)_map", .tiledimage, type, ["file": file, "realworldimagesize": .size(domain.extent), "realworldtilesize": .size(domain.extent)])
            : graph.add("\(name)_map", .image, type, ["file": file, "uaddressmode": .text(domain.across.names.materialX), "vaddressmode": .text(domain.down.names.materialX)])
    }

    private mutating func value(_ name: String) -> SurfaceGraph.Value? {
        maps[name].map { map in
            let (range, most) = (map.range, map.most)
            let unit: SurfaceGraph.Unit? =
                switch map.file.lanes[0].property {
                case .transmission_depth: depth
                case .height, .coat_height: .meter
                case .thin_film_thickness: .micron
                case .emission where map.file.lanes[0].index == 3: .luminance
                default: nil
                }
            func amount(_ value: Float) -> Float { unit == depth ? distance(value) : value }
            switch (map.type, map.isMap) {
            case (.vector3, let isMap):
                let direction: SurfaceGraph.Value = isMap ? image(map) : .vector(most * 0.5 + 0.5)
                return graph.add("\(name)_frame", .normalmap, .vector3, ["in": direction])
            case (.color3, false): return .color(most)
            case (.color3, true):
                let picture = image(map)
                return range.upperBound > 1 ? graph.add("\(name)_scaled", .multiply, .color3, ["in1": picture, "in2": .number(range.upperBound)]) : picture
            case (.vector2, false): return .pair(SIMD2(most.x, most.y))
            case (_, false): return .number(amount(most.x), unit: unit)
            case (_, true):
                let held = image(map)
                return range == 0...1 && unit == nil
                    ? held : graph.add("\(name)_range", .remap, held.type, ["in": held, "outlow": .number(amount(range.lowerBound)), "outhigh": .number(amount(range.upperBound))], unit: unit)
            }
        }
    }

    private mutating func direction(_ moment: String, _ name: String, _ strength: String, _ axis: String) -> OrderedDictionary<String, SurfaceGraph.Value> {
        func step(_ suffix: String, _ category: SurfaceGraph.Shader, _ inputs: OrderedDictionary<String, SurfaceGraph.Value>) -> SurfaceGraph.Value {
            graph.add("\(name)_\(suffix)", category, .float, inputs)
        }
        func turned(_ encoded: SurfaceGraph.Value) -> SurfaceGraph.Value { graph.add("\(name)_axis", .normalmap, .vector3, ["in": encoded]) }
        switch value(moment) {
        case .pair(let held)?:
            let facts = material_moment_direction(packed_float2(x: held.x, y: held.y))
            let encoded = SIMD3<Float>(cos(facts.y), sin(facts.y), 0) * 0.5 + 0.5
            return facts.x > 0 ? [strength: .number(facts.x), axis: turned(.vector(encoded))] : [:]
        case let map?:
            let length = step("strength", .clamp, ["in": step("length", .magnitude, ["in": map])])
            let ratio = step("ratio", .divide, ["in1": step("minor", .invert, ["in": length]), "in2": step("major", .add, ["in1": length, "in2": .number(1)])])
            let (across, down) = (step("across", .extract, ["in": map, "index": .integer(0)]), step("down", .extract, ["in": map, "index": .integer(1)]))
            let degrees = step("degrees", .multiply, ["in1": step("angle", .atan2, ["iny": down, "inx": across]), "in2": .number(-90 / .pi)])
            let local = graph.add("\(name)_rotation", .rotate3d, .vector3, ["in": .vector(SIMD3(1, 0, 0)), "amount": degrees, "axis": .vector(SIMD3(0, 0, 1))])
            let encoded = graph.add("\(name)_encoded", .remap, .vector3, ["in": local, "inlow": .number(-1)])
            return [strength: step("anisotropy", .invert, ["in": step("aspect", .sqrt, ["in": ratio])]), axis: turned(encoded)]
        case nil: return [:]
        }
    }

    private mutating func common() -> OrderedDictionary<String, SurfaceGraph.Value> {
        let stated = maps.compactMap { name, map -> (String, SurfaceGraph.Value)? in
            switch map.file.lanes[0].property.stored {
            case .conductor, .edge_tint, .conductor_weight, .haze, .haze_roughness, .haze_anisotropy, .haze_within, .anisotropy, .coat_anisotropy, .scattering, .dispersion, .subsurface_radius,
                .height, .coat_height, .visibility, .geometry_thin_walled:
                nil
            default: value(name).map { held in (name, held) }
            }
        }
        let spread = maps["dispersion"].flatMap { map in map.most.x > 0 ? map : nil }
        let reach = maps["subsurface_radius_scale"]
        let scattering = value("scattering")
        let dispersion: SurfaceGraph.Value? = spread.map { map in map.isMap ? image(map) : .number(1) }
        let abbe: SurfaceGraph.Value? = spread.map { map in .number(1 / map.range.upperBound) }
        let radius: SurfaceGraph.Value? = reach.map { map in .number(distance(map.range.upperBound), unit: depth) }
        let tint: SurfaceGraph.Value? = reach.map { map in map.isMap ? image(map) : .color(map.most.max() > 0 ? map.most / map.most.max() : .zero) }
        let rest: [(String, SurfaceGraph.Value?)] = [
            ("transmission_scatter", scattering), ("transmission_dispersion_scale", dispersion), ("transmission_dispersion_abbe_number", abbe), ("subsurface_radius", radius),
            ("subsurface_radius_scale", tint)
        ]
        let coat = direction("coat_anisotropy", "coat", "coat_roughness_anisotropy", "geometry_coat_tangent")
        let held: [(String, SurfaceGraph.Value)] = rest.compactMap { name, value in value.map { value in (name, value) } }
        return OrderedDictionary(uniqueKeysWithValues: stated + held).merging(coat) { _, latest in latest }
    }

    private mutating func mixed(_ name: String, by amount: SurfaceGraph.Value?, _ branch: (inout Self, Bool) -> SurfaceGraph.Value) -> SurfaceGraph.Value {
        switch amount {
        case nil: return branch(&self, false)
        case .number(let share, _)? where share <= 0: return branch(&self, false)
        case .number(let share, _)? where share >= 1: return branch(&self, true)
        case let share?:
            let (over, under) = (branch(&self, true), branch(&self, false))
            return graph.add(name, .mix, .surface, ["fg": over, "bg": under, "mix": share])
        }
    }

    private mutating func tinted(_ name: String, _ color: String) -> SurfaceGraph.Value? {
        switch (value(color), value("haze")) {
        case (let own?, let tint?): graph.add("\(name)_tinted", .multiply, .color3, ["in1": own, "in2": tint])
        case (let own, _): own
        }
    }

    private mutating func highlight(isBroad: Bool) -> OrderedDictionary<String, SurfaceGraph.Value> {
        let core = direction(isBroad ? "haze_anisotropy" : "anisotropy", isBroad ? "haze" : "core", "specular_roughness_anisotropy", "geometry_tangent")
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

extension SurfaceGraph {
    fileprivate var xml: Data {
        let ports = [surface, displacement].compactMap(\.self).map { value in Self.input(value.type.rawValue, value) }
        let stated: [(String, String)] = statement.map { text in [("statement", text)] } ?? []
        let kinds = stated.map { name, _ in Self.element("attributedef", [("name", "AD_\(name)"), ("attrname", name), ("type", "string"), ("value", ""), ("elements", "surfacematerial")]) }
        let rows = nodes.map { name, node in
            let attributes = [("name", name), ("type", node.type.rawValue), ("nodedef", node.definition)]
            return Self.element(node.category.rawValue, attributes, node.inputs.map { name, value in Self.input(name, value) })
        }
        let visibility = occlusion.map { value in [Self.element("output", [("name", "occlusion"), ("type", value.type.rawValue)] + value.attributes)] } ?? []
        let material = Self.element("surfacematerial", [("name", "material_\(name.identifier)"), ("type", "material")] + stated, ports)
        let document = XMLDocument(rootElement: Self.element("materialx", [("version", Self.version), ("colorspace", "lin_rec709")], kinds + rows + visibility + [material]))
        (document.version, document.characterEncoding) = ("1.0", "UTF-8")
        return document.xmlData(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
    }

    private static func input(_ name: String, _ value: Value) -> XMLElement { element("input", [("name", name), ("type", value.type.rawValue)] + value.attributes) }

    private static func element(_ name: String, _ attributes: [(String, String)], _ children: [XMLElement] = []) -> XMLElement {
        let element = XMLElement(name: name)
        element.attributes = attributes.map { key, value in
            let attribute = XMLNode(kind: .attribute)
            (attribute.name, attribute.stringValue) = (key, value)
            return attribute
        }
        element.setChildren(children)
        return element
    }
}

extension SurfaceGraph.Value {
    fileprivate var attributes: [(String, String)] {
        let distance = unit.flatMap { unit in unit == .luminance ? nil : unit.rawValue }.map { unit in [("unittype", "distance"), ("unit", unit)] } ?? []
        func stated(_ key: String, _ text: String?) -> [(String, String)] { text.map { text in [(key, text)] } ?? [] }
        return switch self {
        case .number(let value, _): [("value", "\(value)")] + distance
        case .integer(let value): [("value", "\(value)")]
        case .flag(let value): [("value", "\(value)")]
        case .color(let value, _), .vector(let value), .normal(let value): [("value", "\(value.x), \(value.y), \(value.z)")]
        case .pair(let value): [("value", "\(value.x), \(value.y)")]
        case .lanes(let value): [("value", "\(value.x), \(value.y), \(value.z), \(value.w)")]
        case .size(let value): [("value", "\(value.x), \(value.y)")] + distance
        case .text(let value), .token(let value): [("value", value)]
        case .file(let value, let space): [("value", value)] + stated("colorspace", space)
        case .link(let node, _, let outlet, _): [("nodename", node)] + stated("output", outlet == .out ? nil : outlet.rawValue) + distance
        }
    }
}

extension MaterialBake {
    func writeMaterialX(to url: URL, from found: MaterialFindings, reporting report: BakeProgress?) async throws(RenderingError) -> [URL] {
        let surface = try OpenPbr<material_texel>(found, isEmbedded: false) { texel, _ in texel }
        let lower: @Sendable (material_texel) -> material_texel = { [library, isSplit = surface.isSplit] texel in material_open_pbr(texel, isSplit, library.daylight(texel.surface)) }
        let bounds = try await bounds(of: surface.reads, from: library.exchangedRows, within: found, reporting: report?.part(0, of: 2), lower)
        let (graph, pictures) = try surface.resolved(bounds, named: url.stem, over: domain)
        return try await delivered(to: url) { staging async throws(RenderingError) in
            try await write(pictures, to: staging, from: library.exchangedRows, within: found, reporting: report?.part(1, of: 2), lower)
            try RenderingError.bridging(as: RenderingError.unwritten) { try graph.xml.write(to: staging.appending(component: url.lastPathComponent)) }
            return pictures.map(\.file.name)
        }
    }
}
