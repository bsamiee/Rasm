internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

enum SurfaceInput: String, CaseIterable {
    case color = "base_color"
    case weight = "base_weight"
    case metalness = "base_metalness"
    case roughness = "specular_roughness"
    case ior = "specular_ior"
    case specular = "specular_color"
    case strength = "specular_weight"
    case transmission = "transmission_weight"
    case clear = "transmission_color"
    case depth = "transmission_depth"
    case coat = "coat_weight"
    case varnish = "coat_roughness"
    case fuzz = "fuzz_color"
    case nap = "fuzz_weight"
    case fibers = "fuzz_roughness"
    case light = "emission_color"
    case luminance = "emission_luminance"
    case film = "thin_film_thickness"
    case filmed = "thin_film_weight"
    case bending = "thin_film_ior"
    case opacity = "geometry_opacity"
    case normal = "geometry_normal"
    case occlusion = "occlusion"
    case height = "displacement"

    var absent: Float {
        switch self {
        case .color: 0.8
        case .weight, .specular, .strength, .clear, .fuzz, .light, .opacity, .occlusion: 1
        case .metalness, .transmission, .depth, .coat, .varnish, .nap, .luminance, .filmed, .normal, .height: 0
        case .roughness: 0.3
        case .ior: 1.5
        case .fibers, .film: 0.5
        case .bending: 1.4
        }
    }
}

enum SurfaceModel: String {
    case openPbr = "open_pbr_surface"
    case standard = "standard_surface"
    case gltf = "gltf_pbr"
    case glossiness = "gltf_specular_glossiness"
    case preview = "UsdPreviewSurface"
    case omniverse = "OmniPBR"
    case omniverseOpacity = "OmniPBR_Opacity"
    case omniverseCoat = "OmniPBR_ClearCoat"
    case omniverseCoatOpacity = "OmniPBR_ClearCoat_Opacity"
    case omniverseLayers = "OmniSurface"
    case omniverseLayersLite = "OmniSurfaceLite"
}

private enum Signal {
    case even(SIMD4<Float>)
    case varying(Field, field_lane)

    init(_ value: Float) { self = .even(SIMD4(repeating: value)) }

    var constant: SIMD4<Float>? {
        switch self {
        case .even(let value): value
        case .varying: nil
        }
    }

    var field: (field: Field, lane: field_lane) {
        switch self {
        case .even(let value): (.value(value), .each)
        case .varying(let field, let lane): (field, lane)
        }
    }

    func joined(_ operation: field_operation, _ other: Self) -> Self {
        switch (self, other) {
        case (.even(let one), .even(let two)): return .even(Self.held(Self.answer(operation, one, two)))
        case (_, _):
            let (one, two) = (field, other.field)
            return .varying(one.field.combined(operation, with: two.field, lanes: (one.lane, two.lane)), .each)
        }
    }

    func applied(_ operation: field_operation, _ value: Float) -> Self { joined(operation, Self(value)) }

    func mixed(with other: Self, by share: Self) -> Self {
        switch share {
        case .even(let share): return joined(.sum, other.joined(.difference, self).joined(.product, .even(share)))
        case .varying:
            let (one, two, mask) = (field, other.field, share.applied(.product, 1).field)
            return .varying(one.field.combined(.over, with: two.field, lanes: (one.lane, two.lane), within: mask.field), .each)
        }
    }

    // --- [LANES]

    func lane(_ index: Int) -> Self {
        switch self {
        case .even(let value): Self(value[index])
        case .varying(let field, .each): .varying(field, [field_lane.x, .y, .z, .w][index])
        case .varying: self
        }
    }

    static func gathered(_ lanes: [Self]) -> Self {
        lanes.enumerated().reduce(.even(lanes.count < 4 ? SIMD4(0, 0, 0, 1) : .zero)) { held, lane in
            var axis = SIMD4<Float>.zero
            axis[lane.offset] = 1
            return held.joined(.sum, lane.element.lane(0).joined(.product, .even(axis)))
        }
    }

    func holding(_ last: Self) -> Self { joined(.product, .even(SIMD4(1, 1, 1, 0))).joined(.sum, last.lane(0).joined(.product, .even(SIMD4(0, 0, 0, 1)))) }

    func folded(_ operation: field_operation, over lanes: Int) -> Self { (1..<max(lanes, 1)).reduce(lane(0)) { held, index in held.joined(operation, lane(index)) } }

    func through(_ matrix: simd_float3x3) -> Self {
        let columns = [matrix.columns.0, matrix.columns.1, matrix.columns.2].enumerated().map { index, column in lane(index).joined(.product, .even(SIMD4(column, 0))) }
        return columns.reduce(lane(3).joined(.product, .even(SIMD4(0, 0, 0, 1)))) { held, column in held.joined(.sum, column) }
    }

    // --- [SHARES]

    var share: Self { applied(.greatest, 0).applied(.least, 1) }
    var rest: Self { Self(1).joined(.difference, self) }
    var luminance: Self { joined(.product, .even(SIMD4(0.2126, 0.7152, 0.0722, 0))).folded(.sum, over: 3) }

    func reaching(_ least: Self) -> Self { least.joined(.above, self).rest }
    func cut(below least: Float) -> Self { least > 0 ? reaching(Self(least)) : self }

    private static func held(_ value: SIMD4<Float>) -> SIMD4<Float> {
        let most = SIMD4<Float>(repeating: .greatestFiniteMagnitude)
        return simd_clamp(value.replacing(with: 0, where: value .!= value), -most, most)
    }

    private static func answer(_ operation: field_operation, _ one: SIMD4<Float>, _ two: SIMD4<Float>) -> SIMD4<Float> {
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

private struct Chart {
    var scale = SIMD2<Float>.one
    var shift = SIMD2<Float>.zero
}

private struct Surface {
    var signals: [SurfaceInput: Signal]
    var unread: [String] = []

    var color: Signal {
        let body = self(.color).joined(.product, self(.weight))
        let isThin = self(.depth).constant.map { depth in depth.x <= 0 } ?? false
        return (isThin ? body.mixed(with: signals[.clear] ?? body, by: self(.transmission)) : body).holding(self(.opacity))
    }

    func callAsFunction(_ input: SurfaceInput) -> Signal { signals[input] ?? Signal(input.absent) }

    func layered(under over: Self, by share: Signal) -> Self {
        let mixed = SurfaceInput.allCases.compactMap { input -> (SurfaceInput, Signal)? in
            switch (signals[input], over.signals[input]) {
            case (nil, nil): nil
            case (nil, let only?) where input == .normal || input == .height: (input, only)
            case (let only?, nil) where input == .normal || input == .height: (input, only)
            case (_, _): (input, self(input).mixed(with: over(input), by: share))
            }
        }
        return Self(signals: Dictionary(uniqueKeysWithValues: mixed), unread: unread + over.unread)
    }
}

// --- [READING] -------------------------------------------------------------------------

struct SurfaceReading: Sendable {
    let record: MaterialRecord<material_texture>
    let extent: SIMD2<Float>
    let across: metal_wrap_mode_code
    let down: metal_wrap_mode_code
    let isMeasured: Bool
    let unread: [String]

    init(_ graph: SurfaceGraph, in pictures: PictureFolder, spanning width: Float) throws(RenderingError) {
        let nodes = try graph.ordered()
        let opened = nodes.files.map { name in (name: name, picture: pictures.picture(name)) }
        let shown = Dictionary(
            uniqueKeysWithValues: opened.compactMap { name, picture -> (String, PictureFolder.Picture)? in
                switch picture {
                case .success(let picture): (name, picture)
                case .failure: nil
                }
            })
        let lost = opened.compactMap { name, picture -> String? in
            switch picture {
            case .success: nil
            case .failure(let error): error.refusal?.description ?? name
            }
        }
        var evaluation = SurfaceEvaluation(nodes, showing: shown, width: width, texel: graph.statement.texelMeters)
        nodes.forEach { name, node in evaluation.take(name, node) }
        isMeasured = graph.statement.texelMeters != nil || nodes.values.contains { node in node.pair("realworldimagesize") != nil }
        let read = graph.surface?.link.flatMap { link in evaluation.surfaces[link.node] }
        let shader = graph.surface?.link.flatMap { link in nodes[link.node]?.category }
        var surface =
            switch read {
            case let surface?: surface
            case nil: throw .refused(RenderingError.Refusal(.unsupported, stating: "\(graph.name) \(shader.map { name in "is shaded by \(name), which no material here is read from" } ?? "has no shader")"))
            }
        surface.signals[.height] = graph.displacement.flatMap { value in evaluation.signal(value) } ?? surface.signals[.height]
        surface.signals[.occlusion] = graph.occlusion.flatMap { value in evaluation.signal(value) } ?? surface.signals[.occlusion]

        record = MaterialRecord(material_texture.self, preset: "photograph", named: graph.name, Self.members(of: surface))
        let first = nodes.values.first { node in node.file.map { file in shown[file.name] != nil } ?? false }
        extent = first.map { node in evaluation.placement(of: node).extent } ?? .zero
        (across, down) = first.map(evaluation.edges) ?? (.periodic, .periodic)
        unread = Array(OrderedSet([graph.unread, evaluation.strange.elements, surface.unread, lost].joined()))
    }

    // --- [MEMBERS]

    private static func members(of surface: Surface) -> [MaterialMember<material_texture>] {
        let numbers: [(SurfaceInput, KeyPath<material_texture, Float>)] = [
            (.metalness, \.metalness), (.roughness, \.roughness), (.ior, \.ior), (.transmission, \.transmission), (.depth, \.depth), (.coat, \.coat), (.varnish, \.coat_roughness),
            (.fibers, \.fuzz_roughness), (.bending, \.film_ior), (.occlusion, \.occlusion)
        ]
        let colors: [MaterialMember<material_texture>] = [
            member(surface.color, at: \.color, \.self), member(surface(.specular).holding(surface(.strength)), at: \.specular, \.self),
            member(surface(.light).holding(surface(.luminance)), at: \.emission, \.self), member(surface(.fuzz).holding(surface(.nap)), at: \.fuzz, \.self),
            member(surface(.clear), at: \.clear, tint), member(surface(.film).joined(.product, surface(.filmed)), at: \.film, \.x)
        ]
        let normal = surface.signals[.normal].map { normal in member(normal.joined(.product, .even(SIMD4(1, -1, 1, 1))), at: \.normal, tint) }
        let height = surface.signals[.height].map { height in member(height, at: \.height, \.x) }
        return colors + numbers.map { input, place in member(surface(input), at: place, \.x) } + [normal, height].compactMap(\.self)
    }

    private static func tint(_ value: SIMD4<Float>) -> packed_float3 { packed_float3(SIMD3(value.x, value.y, value.z)) }

    private static func member<Number: FieldNumber & BitwiseCopyable>(
        _ signal: Signal, at place: KeyPath<material_texture, Number>, _ number: (SIMD4<Float>) -> Number
    ) -> MaterialMember<material_texture> {
        switch signal {
        case .even(let value): .set(number(value), at: place)
        case .varying(let field, let lane): .varying(place, following: Following(field, lane: lane))
        }
    }
}

extension SurfaceGraph {
    package var color: SIMD4<Float>? {
        switch Result(catching: ordered) {
        case .failure: return nil
        case .success(let nodes):
            var evaluation = SurfaceEvaluation(nodes, showing: nil)
            nodes.forEach { name, node in evaluation.take(name, node) }
            return surface?.link.flatMap { link in evaluation.surfaces[link.node]?.color.constant }
        }
    }
}

extension OrderedDictionary<String, SurfaceGraph.Node> {
    var files: OrderedSet<String> { OrderedSet(values.compactMap(\.file).map { file in file.name }.filter { name in !name.isEmpty }) }
}

extension SurfaceGraph.Node {
    fileprivate var file: (name: String, space: String?)? {
        switch inputs["file"] {
        case .file(let name, let space)?: (name, space)
        case .number, .integer, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .link, nil: nil
        }
    }

    fileprivate func pair(_ name: String) -> SIMD2<Float>? {
        switch inputs[name] {
        case .pair(let value)?, .size(let value)?: value
        case .number(let value)?: SIMD2(repeating: value)
        case .integer, .flag, .color, .vector, .lanes, .length, .text, .file, .link, nil: nil
        }
    }

    fileprivate func isOn(_ name: String, _ absent: Bool = false) -> Bool { inputs[name].map { value in !value.isNeutral } ?? absent }
}

private final class Ports {
    let node: SurfaceGraph.Node
    private let value: (SurfaceGraph.Value) -> Signal?
    private(set) var read: Set<String> = []

    init(_ node: SurfaceGraph.Node, _ value: @escaping (SurfaceGraph.Value) -> Signal?) { (self.node, self.value) = (node, value) }

    subscript(_ name: String) -> Signal? {
        read.insert(name)
        return node.inputs[name].flatMap(value)
    }

    func callAsFunction(_ name: String, _ absent: Float) -> Signal { self[name] ?? Signal(absent) }

    func number(_ name: String, _ absent: Float) -> Float { self[name]?.constant?.x ?? absent }

    func isOn(_ name: String, _ absent: Bool = false) -> Bool {
        read.insert(name)
        return node.isOn(name, absent)
    }

    func text(_ name: String) -> String? {
        read.insert(name)
        return node.inputs[name]?.text
    }

    func given(_ flag: String, _ signal: Signal) -> Signal? { isOn(flag) ? signal : nil }
}

// --- [EVALUATION] ----------------------------------------------------------------------

private struct SurfaceEvaluation {
    private static let encoded: Set<String> = ["srgb_texture", "srgb_rec709_scene", "sRGB", "srgb_displayp3", "srgb_p3d65_scene"]
    private static let plain: Set<String> = ["lin_rec709", "lin_rec709_scene", "raw", "none", "data", ""]
    private static let wide: [String: metal_working_gamut] = [
        "acescg": acescg_gamut, "lin_ap1": acescg_gamut, "lin_ap1_scene": acescg_gamut, "lin_displayp3": display_p3_gamut, "lin_p3d65_scene": display_p3_gamut, "lin_rec2020": rec2020_gamut,
        "lin_rec2020_scene": rec2020_gamut
    ]
    private static let farthest: Float = 1e6
    private static let spaces = encoded.union(plain).union(wide.keys)
    private static let lanes = ["r": 0, "g": 1, "b": 2, "a": 3, "x": 0, "y": 1, "z": 2, "w": 3]
    private static let pictured: Set<String> = ["image", "tiledimage", "gltf_image", "gltf_colorimage", "gltf_normalmap", "UsdUVTexture"]
    private static let charted: Set<String> = ["texcoord", "geompropvalue", "UsdPrimvarReader_float2", "UsdTransform2d", "place2d"]
    private static let turned: Set<String> = ["tangent", "bitangent", "rotate3d"]
    private static let families = ["subsurface", "transmission", "diffuse_transmission", "coat", "fuzz", "sheen", "thin_film"]
    private static let idle: Set<String> = ["geometry_thin_walled", "geometry_tangent", "geometry_coat_tangent", "tangent", "coat_darkening"]

    private let pictures: [String: PictureFolder.Picture]?
    private let whole: SIMD2<Float>
    private var signals: [String: Signal] = [:]
    private var charts: [String: Chart] = [:]
    private var known: Set<String> = []
    private(set) var surfaces: [String: Surface] = [:]
    private(set) var strange: OrderedSet<String> = []

    init(_ nodes: OrderedDictionary<String, SurfaceGraph.Node>, showing pictures: [String: PictureFolder.Picture]?, width: Float = 1, texel: Float? = nil) {
        let size = nodes.values.lazy.compactMap(\.file).compactMap { file in pictures?[file.name]?.size }.first ?? SIMD2(1, 1)
        let across = texel.map { texel in texel * Float(size.x) } ?? width
        self.pictures = pictures
        whole = nodes.values.lazy.compactMap { node in node.pair("realworldimagesize") }.first { size in size.min() > 0 && size.max() <= Self.farthest } ?? SIMD2(across, across * Float(size.y) / Float(size.x))
    }

    mutating func take(_ name: String, _ node: SurfaceGraph.Node) {
        let (chart, surface) = (chart(of: node), surface(of: node) ?? layers(of: node))
        let signal = chart == nil && surface == nil ? signal(of: node) : nil
        (charts[name], surfaces[name], signals[name]) = (chart, surface, signal)
        let isRead = chart != nil || surface != nil || signal != nil
        let isPictured = Self.pictured.contains(node.category)
        let isNamed = isRead || isPictured || Self.turned.contains(node.category) || node.inputs.values.contains { value in isLost(value) }
        known.formUnion(isRead ? [name] : [])
        strange.formUnion(isNamed ? [] : [node.category])
        strange.formUnion(node.isOn("rotation") || node.isOn("rotate") ? ["turned coordinates"] : [])
        strange.formUnion(isPictured && laid(node).scale.min() < 0 ? ["mirrored coordinates"] : [])
        strange.formUnion(node.file?.space.map { space in Self.spaces.contains(space) ? [] : [space] } ?? [])
    }

    private func isLost(_ value: SurfaceGraph.Value) -> Bool { value.link.map { link in !known.contains(link.node) } ?? false }

    // --- [PICTURES]

    private func chart(of node: SurfaceGraph.Node) -> Chart? {
        let held = ["in", "texcoord", "in1"].lazy.compactMap { name in node.inputs[name]?.link }.compactMap { link in charts[link.node] }.first
        switch (node.category, held) {
        case ("multiply", let held?):
            let by = node.pair("in2") ?? .one
            return Chart(scale: held.scale * by, shift: held.shift * by)
        case (let name, let held) where Self.charted.contains(name):
            let isInverse = name == "place2d"
            let (stated, moved, pivot) = (node.pair("scale") ?? .one, node.pair(isInverse ? "offset" : "translation") ?? .zero, node.pair("pivot") ?? .zero)
            let scale = isInverse ? SIMD2<Float>.one / stated.replacing(with: 1, where: stated .== 0) : stated
            let own = held ?? Chart()
            return Chart(scale: own.scale * scale, shift: own.shift * scale + (isInverse ? pivot - pivot * scale - moved : moved))
        case (_, _): return nil
        }
    }

    private func laid(_ node: SurfaceGraph.Node) -> Chart {
        let chart = ["texcoord", "st"].lazy.compactMap { name in node.inputs[name]?.link }.compactMap { link in charts[link.node] }.first ?? Chart()
        let tiling = node.pair("uvtiling") ?? .one
        return Chart(scale: chart.scale * tiling, shift: chart.shift * tiling - (node.pair("uvoffset") ?? .zero))
    }

    func placement(of node: SurfaceGraph.Node) -> (origin: SIMD2<Float>, extent: SIMD2<Float>) {
        let chart = laid(node)
        let scale = simd_clamp(simd_abs(chart.scale).replacing(with: 1, where: chart.scale .== 0), SIMD2(repeating: 1 / Self.farthest), SIMD2(repeating: Self.farthest))
        let shift = simd_clamp(chart.shift, SIMD2(repeating: -Self.farthest), SIMD2(repeating: Self.farthest))
        return (-SIMD2(shift.x, 1 - scale.y - shift.y) / scale * whole, whole / scale)
    }

    func edges(of node: SurfaceGraph.Node) -> (metal_wrap_mode_code, metal_wrap_mode_code) {
        func edge(_ names: String...) -> metal_wrap_mode_code { names.lazy.compactMap { name in node.inputs[name]?.text }.compactMap(metal_wrap_mode_code.init(address:)).first ?? .periodic }
        return (edge("uaddressmode", "wrapS"), edge("vaddressmode", "wrapT"))
    }

    private func picture(_ node: SurfaceGraph.Node) -> Signal? {
        let space = node.file.flatMap(\.space) ?? node.inputs["sourceColorSpace"]?.text ?? (node.category == "gltf_colorimage" ? "sRGB" : "raw")
        let shown = node.file.flatMap { file in pictures?[file.name] }
        return pictures == nil ? .varying(.value(SIMD4<Float>.zero), .each) : shown.map { picture in
            let (sides, placed) = (edges(of: node), placement(of: node))
            let place = field_placement(basis: .site, origin: packed_float3(SIMD3(placed.origin, 0)), turn: .init())
            let held = FieldPicture(picture.source, holds: Self.encoded.contains(space) ? .color : .data)
            let field = Signal.varying(.picture(held, at: place, extent: SIMD3(placed.extent, 0), across: sides.0, down: sides.1), node.type == "float" ? .x : .each)
            return Self.wide[space].map { gamut in field.through(gamut.toRec709) } ?? field
        }
    }

    // --- [SIGNALS]

    func signal(_ value: SurfaceGraph.Value) -> Signal? {
        switch value {
        case .number(let value), .length(let value): Signal(value)
        case .integer(let value): Signal(Float(value))
        case .flag(let value): Signal(value ? 1 : 0)
        case .color(let value), .vector(let value): .even(SIMD4(value, 1))
        case .pair(let value), .size(let value): .even(SIMD4(value.x, value.y, 0, 1))
        case .lanes(let value): .even(value)
        case .text, .file: nil
        case .link(let link):
            signals[link.node].map { signal in
                Self.lanes[(link.outlet ?? "").replacing("out", with: "")].map { lane in signal.lane(lane) } ?? signal
            }
        }
    }

    private static func faced(_ value: Signal, _ scale: Signal) -> Signal {
        value.applied(.product, 2).applied(.difference, 1).joined(.product, scale.joined(.product, .even(SIMD4(1, 1, 0, 0))).joined(.sum, .even(SIMD4(0, 0, 1, 1))))
    }

    private func signal(of node: SurfaceGraph.Node) -> Signal? {
        func port(_ name: String) -> Signal? { node.inputs[name].flatMap { value in signal(value) } }
        func port(_ name: String, _ absent: Float) -> Signal { port(name) ?? Signal(absent) }
        func both(_ operation: field_operation, _ absent: Float = 0) -> Signal { port("in1", 0).joined(operation, port("in2", absent)) }
        func blended(_ operation: field_operation) -> Signal { port("bg", 0).mixed(with: port("bg", 0).joined(operation, port("fg", 0)), by: port("mix", 1)) }
        let lanes = node.inputs["in"].map(\.type).flatMap { type in ["float": 1, "vector2": 2, "color3": 3, "vector3": 3][type] } ?? 4
        let isBroken = node.inputs.values.contains { value in isLost(value) }
        return switch node.category {
        case "multiply": isBroken ? port("in1") ?? port("in2") : both(.product, 1)
        case let name where Self.pictured.contains(name):
            picture(node).map { value in
                switch name {
                case "gltf_image": value.joined(.product, port("factor", 1))
                case "gltf_colorimage": value.joined(.product, port("color", 1))
                case "gltf_normalmap": Self.faced(value, Signal(1))
                case "UsdUVTexture": value.joined(.product, port("scale", 1)).joined(.sum, port("bias", 0))
                default: value
                }
            }
        case _ where isBroken: nil
        case "constant": port("value")
        case "dot", "convert", "separate2", "separate3", "separate4", "separate2c", "separate3c", "separate4c": port("in")
        case "add": both(.sum)
        case "subtract": both(.difference)
        case "divide": both(.quotient, 1)
        case "power", "safepower": both(.power, 1)
        case "min": both(.least)
        case "max": both(.greatest)
        case "plus": blended(.sum)
        case "minus": blended(.difference)
        case "difference": blended(.apart)
        case "screen": blended(.united)
        case "sqrt": port("in", 0).applied(.power, 0.5)
        case "absval": port("in", 0).applied(.apart, 0)
        case "invert": port("amount", 1).joined(.difference, port("in", 0))
        case "clamp": port("in", 0).joined(.greatest, port("low", 0)).joined(.least, port("high", 1))
        case "contrast": port("in", 0).joined(.difference, port("pivot", 0.5)).joined(.product, port("amount", 1)).joined(.sum, port("pivot", 0.5))
        case "mix": port("bg", 0).mixed(with: port("fg", 0), by: port("mix", 0))
        case "remap", "range": port("outlow", 0).mixed(with: port("outhigh", 1), by: share(of: port("in", 0), port("inlow", 0), port("inhigh", 1)))
        case "smoothstep": Self.eased(share(of: port("in", 0), port("low", 0), port("high", 1)).share)
        case "saturate": port("in").map { value in value.luminance.mixed(with: value, by: port("amount", 1)) }
        case "luminance": port("in")?.luminance
        case "ifgreater": port("in2", 0).mixed(with: port("in1", 0), by: port("value1", 1).joined(.above, port("value2", 0)))
        case "ifgreatereq": port("in2", 0).mixed(with: port("in1", 0), by: port("value1", 1).reaching(port("value2", 0)))
        case "ifequal": port("in1", 0).mixed(with: port("in2", 0), by: port("value1", 0).joined(.apart, port("value2", 0)).applied(.above, 0))
        case "extract":
            switch node.inputs["index"] {
            case .integer(let index)?: port("in")?.lane(min(max(index, 0), 3))
            case .number, .flag, .color, .vector, .pair, .lanes, .length, .size, .text, .file, .link, nil: port("in")?.lane(0)
            }
        case "combine2", "combine3", "combine4": .gathered(["in1", "in2", "in3", "in4"].compactMap { name in node.inputs[name] == nil ? nil : port(name) })
        case "swizzle": port("in").map { value in Self.swizzled(value, node.inputs["channels"]?.text ?? "") }
        case "dotproduct": both(.product, 0).folded(.sum, over: 3)
        case "magnitude": port("in").map { value in value.joined(.product, value).folded(.sum, over: lanes).applied(.power, 0.5) }
        case "maxcomponent": port("in")?.folded(.greatest, over: lanes)
        case "mincomponent": port("in")?.folded(.least, over: lanes)
        case "normalmap": port("in").map { value in Self.faced(value, port("scale", 1)) }
        case "normal": .even(SIMD4(0, 0, 1, 1))
        case "displacement": port("displacement").map { value in value.joined(.product, port("scale", 1)) }
        default: nil
        }
    }

    private func share(of value: Signal, _ low: Signal, _ high: Signal) -> Signal { value.joined(.difference, low).joined(.quotient, high.joined(.difference, low)) }

    private static func eased(_ share: Signal) -> Signal { share.joined(.product, share).joined(.product, Signal(3).joined(.difference, share.applied(.product, 2))) }

    private static func swizzled(_ value: Signal, _ channels: String) -> Signal {
        let lanes = channels.map { letter in Self.lanes[String(letter)].map { lane in value.lane(lane) } ?? Signal(letter == "1" ? 1 : 0) }
        return lanes.count == 1 ? lanes[0] : .gathered(Array(lanes.prefix(4)))
    }

    // --- [SURFACES]

    private func layers(of node: SurfaceGraph.Node) -> Surface? {
        let sides = ["bg", "fg"].map { name in node.inputs[name]?.link.flatMap { link in surfaces[link.node] } }
        return switch (sides[0], sides[1]) {
        case (let under?, let over?): under.layered(under: over, by: node.inputs["mix"].flatMap { value in signal(value) } ?? Signal(0))
        case (let side, let other): side ?? other
        }
    }

    private func surface(of node: SurfaceGraph.Node) -> Surface? {
        let ports = Ports(node, signal(_:))
        let signals: [SurfaceInput: Signal?]? =
            switch SurfaceModel(rawValue: node.category) {
            case .openPbr?: Dictionary(uniqueKeysWithValues: SurfaceInput.allCases.map { input in (input, input == .clear ? ports(input.rawValue, 1) : ports[input.rawValue]) })
            case .standard?: Self.standard(ports)
            case .gltf?: Self.gltf(ports)
            case .glossiness?: Self.glossy(ports)
            case .preview?: Self.preview(ports)
            case .omniverse?, .omniverseOpacity?, .omniverseCoat?, .omniverseCoatOpacity?: Self.omniverse(ports)
            case .omniverseLayers?, .omniverseLayersLite?: Self.omniverseLayers(ports)
            case nil: nil
            }
        return signals.map { signals in
            let unread = node.inputs.filter { name, value in !ports.read.contains(name) && !Self.idle.contains(name) && !value.isNeutral && matters(name, of: node) }.keys
            return Surface(signals: signals.compactMapValues(\.self), unread: Array(unread))
        }
    }

    private func matters(_ name: String, of node: SurfaceGraph.Node) -> Bool {
        Self.families.first { family in name.hasPrefix("\(family)_") }.map { family in node.isOn("\(family)_weight") || node.isOn(family) } ?? true
    }

    private static func standard(_ port: Ports) -> [SurfaceInput: Signal?] {
        let film = port("thin_film_thickness", 0)
        return [
            .color: port["base_color"], .weight: port("base", 0.8), .opacity: port("opacity", 1).folded(.sum, over: 3).applied(.quotient, 3), .metalness: port["metalness"],
            .roughness: port("specular_roughness", 0.2), .ior: port["specular_IOR"], .specular: port["specular_color"], .strength: port["specular"], .transmission: port["transmission"],
            .clear: port("transmission_color", 1), .depth: port["transmission_depth"], .coat: port["coat"], .varnish: port("coat_roughness", 0.1), .fuzz: port["sheen_color"], .nap: port["sheen"],
            .fibers: port("sheen_roughness", 0.3).applied(.power, 0.4), .light: port["emission_color"], .luminance: port["emission"], .film: film.applied(.product, 0.001),
            .filmed: film.applied(.above, 0), .bending: port("thin_film_IOR", 1.5), .normal: port["normal"]
        ]
    }

    private static func gltf(_ port: Ports) -> [SurfaceInput: Signal?] {
        let (color, alpha, sheen) = (port("base_color", 1), port("alpha", 1), port["sheen_color"])
        let (mode, cutoff) = (port.number("alpha_mode", 0), port("alpha_cutoff", 0.5))
        let depth = port["attenuation_distance"].flatMap { depth in port.isOn("thickness") ? depth : nil }
        let tint = port("attenuation_color", 1)
        let opacity = mode == 0 ? Signal(1) : mode == 1 ? alpha.reaching(cutoff) : alpha
        return [
            .color: color, .opacity: opacity, .metalness: port("metallic", 1), .roughness: port("roughness", 1), .ior: port["ior"],
            .specular: port["specular_color"], .strength: port["specular"], .transmission: port["transmission"], .clear: depth == nil ? color : tint, .depth: depth, .coat: port["clearcoat"],
            .varnish: port["clearcoat_roughness"], .fuzz: sheen, .nap: sheen.map { _ in Signal(1) }, .fibers: port("sheen_roughness", 0).applied(.power, 0.4), .light: port("emissive", 0),
            .luminance: port("emissive_strength", 1), .film: port("iridescence_thickness", 100).applied(.product, 0.001), .filmed: port["iridescence"], .bending: port("iridescence_ior", 1.3),
            .occlusion: port["occlusion"], .normal: port["normal"]
        ]
    }

    private static func glossy(_ port: Ports) -> [SurfaceInput: Signal?] {
        let mirrored = port("specular", 1)
        let (color, metalness) = divided(port("diffuse", 1).joined(.product, mirrored.folded(.greatest, over: 3).rest), mirrored)
        let own: [SurfaceInput: Signal?] = [
            .color: color, .clear: color, .metalness: metalness, .roughness: port("glossiness", 1).rest, .specular: tinted(mirrored, Signal(1.5), metalness), .strength: Signal(1)
        ]
        return gltf(port).merging(own) { _, own in own }
    }

    private static func preview(_ port: Ports) -> [SurfaceInput: Signal?] {
        let (isSplit, least) = (port.number("useSpecularWorkflow", 0) > 0, port.number("opacityThreshold", 0))
        let (seen, mirrored, index, held) = (port("diffuseColor", 0.18), port("specularColor", 0), port("ior", 1.5), port("opacity", 1))
        let isClear = port.text("opacityMode") != "presence" && least <= 0
        let split = divided(seen, mirrored)
        let body: [SurfaceInput: Signal?] =
            isSplit ? [.color: split.color, .metalness: split.metalness, .specular: tinted(mirrored, index, split.metalness)] : [.color: seen, .metalness: port["metallic"]]
        let clear: [SurfaceInput: Signal?] = isClear ? [.opacity: Signal(1), .transmission: held.rest] : [.opacity: held.cut(below: least)]
        let rest: [SurfaceInput: Signal?] = [
            .roughness: port("roughness", 0.5), .ior: index, .coat: port["clearcoat"], .varnish: port("clearcoatRoughness", 0.01), .light: port("emissiveColor", 0), .luminance: Signal(1), .occlusion: port["occlusion"], .normal: port["normal"],
            .height: port["displacement"]
        ]
        return rest.merging(body) { _, own in own }.merging(clear) { _, own in own }
    }

    private static func divided(_ diffuse: Signal, _ specular: Signal) -> (color: Signal, metalness: Signal) {
        let (light, facing) = (diffuse.folded(.greatest, over: 3), specular.folded(.greatest, over: 3))
        let linear = light.joined(.sum, facing).applied(.difference, 0.08)
        let square = linear.joined(.product, linear).joined(.sum, facing.applied(.difference, 0.04).applied(.product, 0.16))
        let share = square.applied(.greatest, 0).applied(.power, 0.5).joined(.difference, linear).applied(.quotient, 0.08).share
        let metalness = share.joined(.product, facing.applied(.above, 0.04))
        let own = specular.joined(.difference, metalness.rest.applied(.product, 0.04)).applied(.greatest, 0)
        return (diffuse.joined(.sum, own).share, metalness)
    }

    private static func tinted(_ mirrored: Signal, _ index: Signal, _ metalness: Signal) -> Signal {
        let bend = index.applied(.difference, 1).joined(.quotient, index.applied(.sum, 1))
        return mirrored.joined(.quotient, bend.joined(.product, bend)).applied(.least, 1).mixed(with: Signal(1), by: metalness)
    }

    // --- [OMNIVERSE]

    private static func omniverse(_ port: Ports) -> [SurfaceInput: Signal?] {
        let packed = port["ORM_texture"].flatMap { packed in port.isOn("enable_ORM_texture") ? packed : nil }
        func measured(_ name: String, _ absent: Float, lane: Int, _ picture: String) -> Signal {
            let (stated, share, own) = (port("\(name)_constant", absent), port("\(name)_texture_influence", 0), port[picture]?.lane(0))
            return (packed?.lane(lane) ?? own).map { map in stated.mixed(with: map, by: share) } ?? stated
        }
        let (seen, shade, least) = (port["diffuse_texture"] ?? port("diffuse_color_constant", 0.2), port["ao_texture"]?.lane(0), port.number("opacity_threshold", 0))
        let kept = seen.luminance.mixed(with: seen, by: port("albedo_desaturation", 0).rest)
        let light = (port["emissive_color"] ?? .even(SIMD4(1, 0.1, 0.1, 1))).joined(.product, port("emissive_color_texture", 1)).joined(.product, port("emissive_mask_texture", 1))
        let cut = port("opacity_constant", 1).joined(.product, port("opacity_texture", 1).lane(0))
        let turned = port("bump_factor", 1).joined(.product, .even(SIMD4(1, port.isOn("flip_tangent_v", true) ? -1 : 1, 1, 1)))
        return [
            .color: kept.joined(.product, port("albedo_brightness", 1)).joined(.sum, port("albedo_add", 0)).joined(.product, port("diffuse_tint", 1)),
            .roughness: measured("reflection_roughness", 0.5, lane: 1, "reflectionroughness_texture"), .metalness: measured("metallic", 0, lane: 2, "metallic_texture"),
            .occlusion: packed?.lane(0) ?? shade, .strength: port("specular_level", 0.5).applied(.product, 2).share, .light: light,
            .luminance: port.given("enable_emission", port("emissive_intensity", 40).applied(.quotient, .pi)), .opacity: port.given("enable_opacity", cut.cut(below: least)),
            .coat: port.given("enable_clearcoat", port("clearcoat_weight", 1)), .varnish: port["clearcoat_reflection_roughness"],
            .normal: port["normalmap_texture"].map { map in faced(map, turned) }
        ]
    }

    private static func omniverseLayers(_ port: Ports) -> [SurfaceInput: Signal?] {
        func shown(_ name: String, _ absent: Float) -> Signal {
            let stated = port(name, absent)
            return port["\(name)_image"] ?? stated
        }
        func side(_ letter: String) -> Float { port.isOn("geometry_normal_image_flip_\(letter)_channel") ? -1 : 1 }
        let (cut, least) = (shown("geometry_opacity", 1), port.number("geometry_opacity_threshold", 0))
        let turned = port("geometry_normal_strength", 1).joined(.product, .even(SIMD4(side("r"), side("g"), 1, 1)))
        return [
            .color: shown("diffuse_reflection_color", 1), .weight: shown("diffuse_reflection_weight", 0.8), .metalness: shown("metalness", 0), .roughness: shown("specular_reflection_roughness", 0.2),
            .ior: port["specular_reflection_ior"], .specular: shown("specular_reflection_color", 1), .strength: shown("specular_reflection_weight", 1),
            .transmission: port.given("enable_specular_transmission", shown("specular_transmission_weight", 0)), .clear: shown("specular_transmission_color", 1), .coat: shown("coat_weight", 0),
            .varnish: shown("coat_roughness", 0.1), .light: shown("emission_color", 1),
            .luminance: shown("emission_intensity", 1).joined(.product, shown("emission_weight", 0)).applied(.quotient, .pi), .film: shown("thin_film_thickness", 400).applied(.product, 0.001),
            .filmed: port.given("enable_thin_film", Signal(1)), .bending: port["thin_film_ior"], .opacity: port.given("enable_opacity", cut.cut(below: least)),
            .normal: port["geometry_normal_image"].map { map in faced(map, turned) }
        ]
    }
}

extension metal_working_gamut {
    fileprivate var toRec709: simd_float3x3 {
        func matrix(_ held: metal_packed_float3x3) -> simd_float3x3 { simd_float3x3(SIMD3(held.c0), SIMD3(held.c1), SIMD3(held.c2)) }
        return matrix(rec709_gamut.from_xyz) * matrix(to_xyz)
    }
}
