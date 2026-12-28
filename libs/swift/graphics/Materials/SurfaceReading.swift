internal import Foundation
internal import ImageIO
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct PictureSurface: Sendable {
    let name: String
    let shader: MaterialXNode
    var displacement: MaterialXNode.Value? = nil
    var statement: [String: String] = [:]
    var unread: [String] = []
}

struct PictureFolder: Sendable {
    let folder: URL
    var held: [String: Data] = [:]
    var unpacked: URL? = nil

    func data(_ name: String) -> Data? { held[name] ?? (try? Data(contentsOf: url(name), options: .mappedIfSafe)) }

    func image(_ name: String) -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        return held[name].map { data in CGImageSourceCreateWithData(data as CFData, options) } ?? CGImageSourceCreateWithURL(url(name) as CFURL, options)
    }

    func size(_ name: String) -> SIMD2<Int>? {
        let facts = image(name).flatMap { image in CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any] }
        return facts.flatMap { facts in
            switch (facts[kCGImagePropertyPixelWidth] as? Int, facts[kCGImagePropertyPixelHeight] as? Int) {
            case (let width?, let height?): SIMD2(width, height)
            case (nil, _), (_, nil): nil
            }
        }
    }

    func source(_ name: String) throws(RenderingError) -> FieldPicture.Source? {
        switch (held[name], unpacked) {
        case (nil, _): return size(name).map { _ in .file(url(name)) }
        case (let data?, let folder?):
            let file = folder.appending(component: URL(filePath: name).lastPathComponent)
            try RenderingError.bridging(as: RenderingError.unwritten) { try data.write(to: file, options: .atomic) }
            return .file(file)
        case (_?, nil): return image(name).flatMap { image in CGImageSourceCreateImageAtIndex(image, 0, nil) }.map(FieldPicture.Source.image)
        }
    }

    private func url(_ name: String) -> URL { URL(filePath: name, relativeTo: folder).absoluteURL }
}

private enum Signal {
    case even(SIMD4<Float>)
    case varying(Field, field_lane)

    init(_ value: Float) { self = .even(SIMD4(repeating: value)) }

    var field: (field: Field, lane: field_lane) {
        switch self {
        case .even(let value): (.value(value), .each)
        case .varying(let field, let lane): (field, lane)
        }
    }

    func joined(_ operation: field_operation, _ other: Self) -> Self {
        switch (self, other) {
        case (.even(let one), .even(let two)): return .even(Self.applied(operation, one, two))
        case (_, _):
            let (one, two) = (field, other.field)
            return .varying(one.field.combined(operation, with: two.field, lanes: (one.lane, two.lane)), .each)
        }
    }

    func mixed(with other: Self, by share: Self) -> Self {
        switch share {
        case .even(let share): return joined(.sum, other.joined(.difference, self).joined(.product, .even(share)))
        case .varying:
            let (one, two, mask) = (field, other.field, share.joined(.product, Self(1)).field)
            return .varying(one.field.combined(.over, with: two.field, lanes: (one.lane, two.lane), within: mask.field), .each)
        }
    }

    func lane(_ index: Int) -> Self {
        switch self {
        case .even(let value): Self(value[index])
        case .varying(let field, .each): .varying(field, [field_lane.x, .y, .z, .w][index])
        case .varying: self
        }
    }

    func holding(_ last: Self) -> Self { joined(.product, .even(SIMD4(1, 1, 1, 0))).joined(.sum, last.lane(0).joined(.product, .even(SIMD4(0, 0, 0, 1)))) }

    private static func applied(_ operation: field_operation, _ one: SIMD4<Float>, _ two: SIMD4<Float>) -> SIMD4<Float> {
        switch operation {
        case .over: two
        case .sum: one + two
        case .difference: one - two
        case .product: one * two
        case .quotient: (one / two).replacing(with: 0, where: two .== 0)
        case .power: SIMD4((0..<4).map { lane in powf(one[lane], two[lane]) })
        case .least: pointwiseMin(one, two)
        case .greatest: pointwiseMax(one, two)
        case .apart: pointwiseMax(one - two, two - one)
        case .above: SIMD4<Float>.zero.replacing(with: 1, where: one .> two)
        case .united: one + two - one * two
        case .length: (one * one + two * two).squareRoot()
        case .heading: SIMD4((0..<4).map { lane in (atan2(two[lane], one[lane]) / (2 * .pi) + 1).truncatingRemainder(dividingBy: 1) })
        }
    }
}

// --- [READING] -------------------------------------------------------------------------

struct SurfaceReading {
    private enum Control: CaseIterable {
        case color
        case opacity
        case metalness
        case roughness
        case ior
        case specular
        case strength
        case transmission
        case clear
        case depth
        case coat
        case varnish
        case fuzz
        case nap
        case fibers
        case light
        case luminance
        case film
        case bending
        case occlusion
        case normal
        case height
    }

    private struct Terms {
        var signals: [Control: Signal]
        var read: Set<String>
    }

    private static let encoded: Set<String> = ["srgb_texture", "srgb_rec709_scene", "sRGB"]
    private static let plain: Set<String> = ["lin_rec709", "lin_rec709_scene", "raw", "none", "data", ""]
    private static let pictured: Set<String> = ["image", "tiledimage", "gltf_image", "gltf_colorimage", "gltf_normalmap", "UsdUVTexture"]
    private static let applied: Set<String> = [
        "constant", "dot", "convert", "add", "subtract", "multiply", "divide", "power", "min", "max", "invert", "clamp", "mix", "remap", "range", "extract", "luminance", "ifgreater", "ifgreatereq",
        "normalmap", "normal", "displacement"
    ]
    private static let shaded: Set<String> = ["open_pbr_surface", "standard_surface", "gltf_pbr", "UsdPreviewSurface", "material_texture"]
    private static let idle: Set<String> = ["geometry_thin_walled", "geometry_tangent", "geometry_coat_tangent", "tangent", "coat_darkening", "opacityMode", "useSpecularWorkflow", "alpha_mode", "alpha_cutoff"]

    let pictures: PictureFolder
    let surface: PictureSurface
    let width: Float

    // --- [MATERIAL]

    func material() throws(RenderingError) -> (record: MaterialRecord<material_texture>, extent: SIMD2<Float>, edges: (metal_wrap_mode_code, metal_wrap_mode_code), unread: [String]) {
        let nodes = MaterialXDocument(surface.shader).nodes + (surface.displacement?.source.map { source in MaterialXDocument(source).nodes } ?? [])
        let images = nodes.filter { node in Self.pictured.contains(node.category) }
        let sources = try images.map { node throws(RenderingError) in (node, try file(of: node).flatMap { file throws(RenderingError) in try pictures.source(file.name) }) }
        let shown = Dictionary(sources.compactMap { node, source in source.map { source in (node.name, source) } }) { first, _ in first }
        let terms =
            switch terms(of: surface.shader, shown) {
            case let terms?: terms
            case nil: throw .refused(RenderingError.Refusal(.unsupported, at: surface.name, stating: "\(surface.name) is shaded by \(surface.shader.category), which no material here is read from"))
            }
        let height = surface.displacement.flatMap { value in signal(value, shown) } ?? terms.signals[.height]
        func held(_ control: Control, _ absent: Float) -> Signal { terms.signals[control] ?? Signal(absent) }
        let members: [MaterialMember<material_texture>] =
            [
                Self.lanes(held(.color, 0.8).holding(held(.opacity, 1)), at: \.color), Self.lanes(held(.specular, 1).holding(held(.strength, 1)), at: \.specular),
                Self.lanes(held(.light, 1).holding(held(.luminance, 0)), at: \.emission), Self.lanes(held(.fuzz, 1).holding(held(.nap, 0)), at: \.fuzz),
                Self.number(held(.metalness, 0), at: \.metalness), Self.number(held(.roughness, 0.5), at: \.roughness), Self.number(held(.ior, 1.5), at: \.ior),
                Self.number(held(.transmission, 0), at: \.transmission), Self.number(held(.depth, 0), at: \.depth), Self.number(held(.clear, 1), at: \.clear),
                Self.number(held(.coat, 0), at: \.coat), Self.number(held(.varnish, 0), at: \.coat_roughness), Self.number(held(.fibers, 0.5), at: \.fuzz_roughness),
                Self.number(held(.film, 0), at: \.film), Self.number(held(.bending, 1.4), at: \.film_ior), Self.number(held(.occlusion, 1), at: \.occlusion)
            ] + [terms.signals[.normal].map { normal in Self.facing(normal.joined(.product, .even(SIMD4(1, -1, 1, 1))), at: \.normal) }, height.map { height in Self.number(height, at: \.height) }].compactMap(\.self)
        let first = images.first { node in shown[node.name] != nil }
        let spaces = images.compactMap { node in file(of: node)?.space }.filter { space in !Self.encoded.contains(space) && !Self.plain.contains(space) }
        let strange = nodes.map(\.category).filter { name in ![Self.pictured, Self.applied, Self.shaded].contains { known in known.contains(name) } }
        let ports = surface.shader.inputs.filter { name, value in !terms.read.contains(name) && !Self.idle.contains(name) && ![.number(0), .integer(0), .flag(false), .color(.zero)].contains(value) }.keys
        let missing = images.filter { node in shown[node.name] == nil }.map { node in file(of: node)?.name ?? node.name }
        return (
            MaterialRecord(material_texture.self, preset: "photograph", named: surface.name, members), first.map(extent) ?? .zero, first.map(edges) ?? (.periodic, .periodic),
            Array(OrderedSet([surface.unread, strange, Array(ports), missing, spaces].joined()))
        )
    }

    private static func number(_ signal: Signal, at place: KeyPath<material_texture, Float>) -> MaterialMember<material_texture> {
        switch signal {
        case .even(let value): .set(value.x, at: place)
        case .varying(let field, let lane): .varying(place, following: Following(field, lane: lane == .each ? .x : lane))
        }
    }

    private static func lanes(_ signal: Signal, at place: KeyPath<material_texture, SIMD4<Float>>) -> MaterialMember<material_texture> {
        switch signal {
        case .even(let value): .set(value, at: place)
        case .varying(let field, let lane): .varying(place, following: Following(field, lane: lane))
        }
    }

    private static func facing(_ signal: Signal, at place: KeyPath<material_texture, packed_float3>) -> MaterialMember<material_texture> {
        switch signal {
        case .even(let value): .set(packed_float3(SIMD3(value.x, value.y, value.z)), at: place)
        case .varying(let field, let lane): .varying(place, following: Following(field, lane: lane))
        }
    }

    // --- [PICTURES]

    private func file(of node: MaterialXNode) -> (name: String, space: String?)? {
        switch node.inputs["file"] {
        case .file(let name, let space)?: (name, space)
        case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .node, nil: nil
        }
    }

    private func extent(of node: MaterialXNode) -> SIMD2<Float> {
        let size = file(of: node).flatMap { file in pictures.size(file.name) } ?? SIMD2(1, 1)
        let across = surface.statement["material:texel-meters"].flatMap { text in Float(text) }.map { texel in texel * Float(size.x) } ?? width
        let tiling: SIMD2<Float> =
            switch node.inputs["uvtiling"] {
            case .pair(let count)?, .size(let count)?: count
            case .number, .integer, .flag, .color, .vector, .lanes, .length, .text, .file, .node, nil: .one
            }
        return switch node.inputs["realworldimagesize"] {
        case .size(let size)?, .pair(let size)?: size
        case .number, .integer, .flag, .color, .vector, .lanes, .length, .text, .file, .node, nil: SIMD2(across, across * Float(size.y) / Float(size.x)) / tiling
        }
    }

    private func edges(of node: MaterialXNode) -> (metal_wrap_mode_code, metal_wrap_mode_code) {
        func edge(_ names: String...) -> metal_wrap_mode_code {
            names.lazy.compactMap { name -> metal_wrap_mode_code? in
                switch node.inputs[name] {
                case .text(let mode)?: metal_wrap_mode_code(address: mode)
                case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .file, .node, nil: nil
                }
            }.first ?? .periodic
        }
        return (edge("uaddressmode", "wrapS"), edge("vaddressmode", "wrapT"))
    }

    private func picture(_ node: MaterialXNode, _ shown: [String: FieldPicture.Source]) -> Signal? {
        shown[node.name].map { source in
            let isColor = file(of: node)?.space.map(Self.encoded.contains) ?? (node.category == "gltf_colorimage")
            let (size, sides) = (extent(of: node), edges(of: node))
            let place = field_placement(basis: .site, origin: .init(), turn: .init())
            return .varying(
                .picture(FieldPicture(source, holds: isColor ? .color : .data), at: place, extent: SIMD3(size.x, size.y, 0), across: sides.0, down: sides.1), node.type == "float" ? .x : .each)
        }
    }

    // --- [SIGNALS]

    private func signal(_ value: MaterialXNode.Value, _ shown: [String: FieldPicture.Source]) -> Signal? {
        switch value {
        case .number(let value), .length(let value): Signal(value)
        case .integer(let value): Signal(Float(value))
        case .flag(let value): Signal(value ? 1 : 0)
        case .color(let value), .vector(let value): .even(SIMD4(value, 1))
        case .pair(let value), .size(let value): .even(SIMD4(value.x, value.y, 0, 1))
        case .lanes(let value): .even(value)
        case .text, .file: nil
        case .node(let node): signal(of: node, shown)
        }
    }

    private func signal(of node: MaterialXNode, _ shown: [String: FieldPicture.Source]) -> Signal? {
        func port(_ name: String) -> Signal? { node.inputs[name].flatMap { value in signal(value, shown) } }
        func port(_ name: String, _ absent: Float) -> Signal { port(name) ?? Signal(absent) }
        func both(_ operation: field_operation, _ one: String = "in1", _ two: String = "in2") -> Signal { port(one, 0).joined(operation, port(two, operation == .product || operation == .quotient ? 1 : 0)) }
        func faced(_ value: Signal, _ scale: Signal) -> Signal {
            value.joined(.product, Signal(2)).joined(.difference, Signal(1)).joined(.product, scale.joined(.product, .even(SIMD4(1, 1, 0, 0))).joined(.sum, .even(SIMD4(0, 0, 1, 1))))
        }
        return switch node.category {
        case "image", "tiledimage": picture(node, shown)
        case "gltf_image", "gltf_colorimage": picture(node, shown).map { value in value.joined(.product, port(node.category == "gltf_image" ? "factor" : "color", 1)) }
        case "gltf_normalmap": picture(node, shown).map { value in faced(value, Signal(1)) }
        case "UsdUVTexture": picture(node, shown).map { value in value.joined(.product, port("scale", 1)).joined(.sum, port("bias", 0)) }
        case "add": both(.sum)
        case "subtract": both(.difference)
        case "multiply": both(.product)
        case "divide": both(.quotient)
        case "power": both(.power)
        case "min": both(.least)
        case "max": both(.greatest)
        case "ifgreater", "ifgreatereq": port("in2", 0).mixed(with: port("in1", 1), by: both(.above, "value1", "value2"))
        case "invert": port("amount", 1).joined(.difference, port("in", 0))
        case "clamp": port("in", 0).joined(.greatest, port("low", 0)).joined(.least, port("high", 1))
        case "mix": port("bg", 0).mixed(with: port("fg", 0), by: port("mix", 0))
        case "remap", "range":
            port("outlow", 0).mixed(
                with: port("outhigh", 1), by: port("in", 0).joined(.difference, port("inlow", 0)).joined(.quotient, port("inhigh", 1).joined(.difference, port("inlow", 0))))
        case "extract":
            switch node.inputs["index"] {
            case .integer(let index)?: port("in").map { value in value.lane(min(max(index, 0), 3)) }
            case .number, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .file, .node, nil: port("in").map { value in value.lane(0) }
            }
        case "luminance": port("in").map { value in value.joined(.product, .even(SIMD4(0.2126, 0.7152, 0.0722, 0))) }.map { value in value.lane(0).joined(.sum, value.lane(1)).joined(.sum, value.lane(2)) }
        case "normalmap": port("in").map { value in faced(value, port("scale", 1)) }
        case "normal": .even(SIMD4(0, 0, 1, 1))
        case "displacement": port("displacement").map { value in value.joined(.product, port("scale", 1)) }
        default: port("in") ?? port("value") ?? port("in1")
        }
    }

    // --- [SURFACES]

    private func terms(of node: MaterialXNode, _ shown: [String: FieldPicture.Source]) -> Terms? {
        var read: Set<String> = []
        func stated(_ name: String) -> Signal? {
            read.insert(name)
            return node.inputs[name].flatMap { value in signal(value, shown) }
        }
        func port(_ name: String, _ absent: Float) -> Signal { stated(name) ?? Signal(absent) }
        func fibers(_ sheen: Signal) -> Signal { sheen.joined(.power, Signal(0.4)) }
        let signals: [Control: Signal?]? =
            switch node.category {
            case "open_pbr_surface":
                [
                    .color: port("base_color", 0.8).joined(.product, port("base_weight", 1)), .opacity: port("geometry_opacity", 1), .metalness: port("base_metalness", 0),
                    .roughness: port("specular_roughness", 0.3), .ior: port("specular_ior", 1.5), .specular: port("specular_color", 1), .strength: port("specular_weight", 1),
                    .transmission: port("transmission_weight", 0), .clear: port("transmission_color", 1), .depth: port("transmission_depth", 0), .coat: port("coat_weight", 0),
                    .varnish: port("coat_roughness", 0), .fuzz: port("fuzz_color", 1), .nap: port("fuzz_weight", 0), .fibers: port("fuzz_roughness", 0.5), .light: port("emission_color", 1),
                    .luminance: port("emission_luminance", 0), .film: port("thin_film_thickness", 0.5).joined(.product, port("thin_film_weight", 0)), .bending: port("thin_film_ior", 1.4),
                    .normal: stated("geometry_normal")
                ]
            case "standard_surface":
                [
                    .color: port("base_color", 1).joined(.product, port("base", 0.8)), .opacity: port("opacity", 1).lane(0), .metalness: port("metalness", 0), .roughness: port("specular_roughness", 0.2),
                    .ior: port("specular_IOR", 1.5), .specular: port("specular_color", 1), .strength: port("specular", 1), .transmission: port("transmission", 0),
                    .clear: port("transmission_color", 1), .depth: port("transmission_depth", 0), .coat: port("coat", 0), .varnish: port("coat_roughness", 0.1), .fuzz: port("sheen_color", 1),
                    .nap: port("sheen", 0), .fibers: fibers(port("sheen_roughness", 0.3)), .light: port("emission_color", 1), .luminance: port("emission", 0),
                    .film: port("thin_film_thickness", 0).joined(.product, Signal(0.001)), .bending: port("thin_film_IOR", 1.5), .normal: stated("normal")
                ]
            case "gltf_pbr":
                [
                    .color: port("base_color", 1), .opacity: port("alpha", 1), .metalness: port("metallic", 1), .roughness: port("roughness", 1), .ior: port("ior", 1.5),
                    .specular: port("specular_color", 1), .strength: port("specular", 1), .transmission: port("transmission", 0), .clear: port("attenuation_color", 1),
                    .depth: port("attenuation_distance", 0), .coat: port("clearcoat", 0), .varnish: port("clearcoat_roughness", 0), .fuzz: port("sheen_color", 0),
                    .nap: Signal(node.inputs["sheen_color"] == nil ? 0 : 1), .fibers: fibers(port("sheen_roughness", 0)), .light: port("emissive", 0), .luminance: port("emissive_strength", 1),
                    .film: port("iridescence_thickness", 100).joined(.product, port("iridescence", 0)).joined(.product, Signal(0.001)), .bending: port("iridescence_ior", 1.3),
                    .occlusion: port("occlusion", 1), .normal: stated("normal")
                ]
            case "UsdPreviewSurface": preview(node, port, stated)
            case "material_texture":
                [
                    .color: stated("color"), .opacity: stated("opacity"), .metalness: stated("metalness"), .roughness: stated("roughness"), .specular: stated("specular"),
                    .transmission: stated("transmission"), .coat: stated("coat"), .varnish: stated("coat_roughness"), .fuzz: stated("fuzz"), .nap: node.inputs["fuzz"].map { _ in Signal(1) },
                    .light: stated("emission"), .luminance: node.inputs["emission"].map { _ in port("luminance", 1) }, .occlusion: stated("occlusion"), .normal: stated("normal"), .height: stated("height")
                ]
            default: nil
            }
        return signals.map { signals in Terms(signals: signals.compactMapValues(\.self), read: read) } ?? (node.category == "mix" ? layered(node, shown) : nil)
    }

    private func layered(_ node: MaterialXNode, _ shown: [String: FieldPicture.Source]) -> Terms? {
        let share = node.inputs["mix"].flatMap { value in signal(value, shown) } ?? Signal(0)
        let sides = ["bg", "fg"].map { name in node.inputs[name]?.source.flatMap { source in terms(of: source, shown) } }
        return switch (sides[0], sides[1]) {
        case (let under?, let over?):
            Terms(signals: under.signals.merging(over.signals) { one, two in one.mixed(with: two, by: share) }, read: under.read.union(over.read).union(["bg", "fg", "mix"]))
        case (let side, let other): side ?? other
        }
    }

    private func preview(_ node: MaterialXNode, _ port: (String, Float) -> Signal, _ stated: (String) -> Signal?) -> [Control: Signal?] {
        let isSplit = node.inputs["useSpecularWorkflow"] == .integer(1)
        let isClear = node.inputs["opacityMode"] == .text("transparent")
        let (body, facing, opacity) = (port("diffuseColor", 0.18), port("specularColor", 0), port("opacity", 1))
        let strongest = facing.lane(0).joined(.greatest, facing.lane(1)).joined(.greatest, facing.lane(2))
        let metal = strongest.joined(.difference, Signal(0.08)).joined(.quotient, Signal(0.42)).joined(.greatest, Signal(0)).joined(.least, Signal(1))
        return [
            .color: isSplit ? body.joined(.greatest, facing.joined(.product, metal)) : body, .metalness: isSplit ? metal : port("metallic", 0), .roughness: port("roughness", 0.5), .ior: port("ior", 1.5),
            .opacity: isClear ? Signal(1) : opacity, .transmission: isClear ? Signal(1).joined(.difference, opacity) : Signal(0), .coat: port("clearcoat", 0), .varnish: port("clearcoatRoughness", 0.01),
            .light: port("emissiveColor", 0), .luminance: Signal(1), .occlusion: port("occlusion", 1), .normal: stated("normal"), .height: stated("displacement")
        ]
    }
}
