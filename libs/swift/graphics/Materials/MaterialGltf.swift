package import Encoding
public import Foundation
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private enum GltfPlace: Hashable {
    case metallicRoughness
    case material
    case `extension`(String)
}

private struct GltfSlot {
    struct Factor {
        let name: String
        let lane: Int
        let port: String
        var absent: Float = 0
    }

    let place: GltfPlace
    let texture: String
    let picture: String
    let lanes: ClosedRange<Int>
    var color: (name: String, port: String, absent: Float)? = nil
    var factors: [Factor] = []

    static let all: [Self] = [
        .init(place: .metallicRoughness, texture: "baseColorTexture", picture: "basecolor", lanes: 0...3, color: ("baseColorFactor", "base_color", 1)),
        .init(
            place: .metallicRoughness, texture: "metallicRoughnessTexture", picture: "orm", lanes: 1...2,
            factors: [.init(name: "roughnessFactor", lane: 1, port: "roughness", absent: 1), .init(name: "metallicFactor", lane: 2, port: "metallic", absent: 1)]),
        .init(place: .material, texture: "occlusionTexture", picture: "orm", lanes: 0...0), .init(place: .material, texture: "normalTexture", picture: "normal", lanes: 0...2),
        .init(place: .material, texture: "emissiveTexture", picture: "emissive", lanes: 0...2, color: ("emissiveFactor", "emissive", 0)),
        .init(place: .extension("specular"), texture: "specularColorTexture", picture: "specular", lanes: 0...2, color: ("specularColorFactor", "specular_color", 1)),
        .init(place: .extension("specular"), texture: "specularTexture", picture: "", lanes: 3...3, factors: [.init(name: "specularFactor", lane: 3, port: "specular", absent: 1)]),
        .init(place: .extension("clearcoat"), texture: "clearcoatTexture", picture: "clearcoat", lanes: 0...0, factors: [.init(name: "clearcoatFactor", lane: 0, port: "clearcoat")]),
        .init(
            place: .extension("clearcoat"), texture: "clearcoatRoughnessTexture", picture: "clearcoat", lanes: 1...1,
            factors: [.init(name: "clearcoatRoughnessFactor", lane: 1, port: "clearcoat_roughness")]),
        .init(place: .extension("clearcoat"), texture: "clearcoatNormalTexture", picture: "clearcoat_normal", lanes: 0...2),
        .init(place: .extension("transmission"), texture: "transmissionTexture", picture: "transmission", lanes: 0...0, factors: [.init(name: "transmissionFactor", lane: 0, port: "transmission")]),
        .init(place: .extension("volume"), texture: "thicknessTexture", picture: "transmission", lanes: 1...1, factors: [.init(name: "thicknessFactor", lane: 1, port: "thickness")]),
        .init(place: .extension("sheen"), texture: "sheenColorTexture", picture: "sheen", lanes: 0...2, color: ("sheenColorFactor", "sheen_color", 0)),
        .init(place: .extension("sheen"), texture: "sheenRoughnessTexture", picture: "sheen", lanes: 3...3, factors: [.init(name: "sheenRoughnessFactor", lane: 3, port: "sheen_roughness")]),
        .init(place: .extension("iridescence"), texture: "iridescenceTexture", picture: "iridescence", lanes: 0...0, factors: [.init(name: "iridescenceFactor", lane: 0, port: "iridescence")]),
        .init(place: .extension("iridescence"), texture: "iridescenceThicknessTexture", picture: "iridescence", lanes: 1...1),
        .init(
            place: .extension("diffuse_transmission"), texture: "diffuseTransmissionColorTexture", picture: "diffuse_transmission", lanes: 0...2,
            color: ("diffuseTransmissionColorFactor", "diffuse_transmission_color", 1)),
        .init(
            place: .extension("diffuse_transmission"), texture: "diffuseTransmissionTexture", picture: "diffuse_transmission", lanes: 3...3,
            factors: [.init(name: "diffuseTransmissionFactor", lane: 3, port: "diffuse_transmission")]),
        .init(place: .extension("anisotropy"), texture: "anisotropyTexture", picture: "anisotropy", lanes: 0...2, factors: [.init(name: "anisotropyStrength", lane: 2, port: "anisotropy_strength")]),
        .init(
            place: .extension("retroreflection"), texture: "retroreflectionTexture", picture: "retroreflection", lanes: 0...0,
            factors: [.init(name: "retroreflectionFactor", lane: 0, port: "retroreflection")])
    ]
}

private struct GltfBuffer {
    enum Content {
        case bytes(Data)
        case file(URL, count: Int)

        var count: Int {
            switch self {
            case .bytes(let data): data.count
            case .file(_, let count): count
            }
        }

        func data() throws(any Error) -> Data {
            switch self {
            case .bytes(let data): data
            case .file(let url, _): try Data(contentsOf: url, options: .mappedIfSafe)
            }
        }
    }

    private(set) var parts: [Content] = []
    private(set) var views: [JSONValue] = []
    private(set) var count = 0

    mutating func add(_ content: Content, for target: Int? = nil) -> JSONValue {
        let view = ["buffer": .integer(0), "byteOffset": .integer(Int128(count)), "byteLength": .integer(Int128(content.count))].merging(target.map { ["target": .integer(Int128($0))] } ?? [:]) { one, _ in one }
        views.append(.object(view))
        parts.append(content)
        count += Self.whole(content.count)
        return .integer(Int128(views.count - 1))
    }

    func write(to file: FileHandle) throws(any Error) {
        try parts.forEach { part in
            try file.write(contentsOf: part.data())
            try file.write(contentsOf: Data(count: Self.whole(part.count) - part.count))
        }
    }

    static func whole(_ count: Int) -> Int { (count + 3) / 4 * 4 }
}

private struct GltfAsset {
    let name: String
    let pictures: [String: MeasuredPicture]
    let order: [String]
    let found: MaterialFindings
    let domain: MaterialProgram.Domain
    let vertices: ShapeVertices?
    let statement: OrderedDictionary<String, String>

    private var isSolid: Bool { found.range(.geometry_thin_walled, lane: 0).lowerBound < 1 }

    // --- [MATERIAL]

    private func texture(_ suffix: String) -> JSONValue { .object(["index": .integer(Int128(order.firstIndex(of: suffix) ?? 0))]) }

    private func isUsed(_ slot: GltfSlot) -> Bool {
        switch slot.place {
        case .extension("volume"): isSolid
        case .extension("specular"): pictures["specular"].map { picture in picture.isColorful || picture.color != .one } ?? false
        case .extension, .material, .metallicRoughness: true
        }
    }

    private var fields: [GltfPlace: [String: JSONValue]] {
        let slots = GltfSlot.all.filter(isUsed).compactMap { slot in pictures[slot.picture].map { picture in [slot.place: fields(of: slot, from: picture)] } }
        return (slots + [special, volume, light]).reduce([:]) { held, next in held.merging(next) { one, other in one.merging(other) { _, latest in latest } } }
    }

    private func fields(of slot: GltfSlot, from picture: MeasuredPicture) -> [String: JSONValue] {
        let color = slot.color.map { name, _, _ -> [String: JSONValue] in
            let held = picture.isColorful ? SIMD3(picture.scale.x, picture.scale.y, picture.scale.z) : picture.color
            let shown = picture.picture.colors == .peak ? held : simd_min(held, .one)
            return [name: JSONValue.array([shown.x, shown.y, shown.z].map(JSONValue.init) + (slot.lanes.contains(3) ? [JSONValue(picture.factor(3))] : []))]
        }
        let factors = slot.factors.map { factor in (factor.name, JSONValue(picture.factor(factor.lane))) }
        let map = slot.lanes.contains(where: picture.varies) && picture.isMap ? [slot.texture: texture(slot.picture)] : [:]
        return (color ?? [:]).merging(factors) { one, _ in one }.merging(map) { one, _ in one }
    }

    private var light: [GltfPlace: [String: JSONValue]] {
        pictures["emissive"].map { picture in
            let strongest = picture.color.max()
            let color: SIMD3<Float> = picture.isColorful ? .one : picture.color / strongest
            return [
                .material: ["emissiveFactor": .array([color.x, color.y, color.z].map(JSONValue.init))], .extension("emissive_strength"): ["emissiveStrength": JSONValue(strongest)]
            ]
        } ?? [:]
    }

    private var special: [GltfPlace: [String: JSONValue]] {
        let film = pictures["iridescence"].map { picture in
            [
                "iridescenceThicknessMinimum": JSONValue(picture.bounds.least.y), "iridescenceThicknessMaximum": JSONValue(picture.most.y),
                "iridescenceIor": JSONValue(pictures["media"]?.mean.x ?? 1.3)
            ]
        }
        let grain = pictures["anisotropy"].map { picture in
            let way = SIMD2(picture.mean.x, picture.mean.y) * 2 - 1
            return [
                "anisotropyStrength": JSONValue(picture.isMap ? 1 : picture.most.z), "anisotropyRotation": JSONValue(picture.isMap ? 0 : atan2(way.y, way.x))
            ]
        }
        let held: [(String, [String: JSONValue]?)] = [("iridescence", film), ("anisotropy", grain), ("ior", ["ior": JSONValue(found.range(.specular_ior, lane: 0).upperBound)])]
        return Dictionary(uniqueKeysWithValues: held.compactMap { name, fields in fields.map { fields in (.extension(name), fields) } })
    }

    private var volume: [GltfPlace: [String: JSONValue]] {
        switch (isSolid && pictures["transmission"] != nil, pictures["media"], pictures["attenuation"]) {
        case (true, let media?, let tint?):
            let color = simd_clamp(SIMD3(tint.mean.x, tint.mean.y, tint.mean.z), .zero, .one)
            let deep = tint.mean.w > 0 ? ["attenuationDistance": JSONValue(tint.mean.w), "attenuationColor": .array([color.x, color.y, color.z].map(JSONValue.init))] : [:]
            let split = media.mean.y > 0 ? [GltfPlace.extension("dispersion"): ["dispersion": JSONValue(20 * media.mean.y)]] : [:]
            return split.merging([.extension("volume"): deep]) { one, _ in one }
        case (_, _, _): return [:]
        }
    }

    private var extensions: [String: JSONValue] {
        Dictionary(
            uniqueKeysWithValues: fields.compactMap { place, fields in
                switch place {
                case .extension(let name): ("KHR_materials_\(name)", .object(fields))
                case .metallicRoughness, .material: nil
                }
            })
    }

    private var material: JSONValue {
        let opacity = pictures["basecolor"]
        let mode = opacity?.bounds.least.w == 1 ? "OPAQUE" : opacity?.bounds.isPartClear == true ? "BLEND" : "MASK"
        let own: [String: JSONValue] = [
            "name": .string(name), "doubleSided": .bool(!isSolid), "alphaMode": .string(mode), "pbrMetallicRoughness": .object(fields[.metallicRoughness] ?? [:]), "extensions": .object(extensions),
            "extras": .object(Dictionary(uniqueKeysWithValues: statement.map { key, text in (key, .string(text)) }))
        ]
        return .object(own.merging(fields[.material] ?? [:]) { one, _ in one })
    }

    // --- [GEOMETRY]

    private func geometry(in buffer: inout GltfBuffer) -> [String: JSONValue] {
        switch vertices {
        case nil: return [:]
        case let vertices?:
            func packed<Row: BitwiseCopyable>(_ rows: [Row]) -> Data { rows.withUnsafeBytes { bytes in unsafe Data(bytes) } }
            func accessor(_ view: JSONValue, _ type: String, _ code: Int128, _ count: Int, _ bounds: [String: JSONValue] = [:]) -> JSONValue {
                .object(["bufferView": view, "componentType": .integer(code), "count": .integer(Int128(count)), "type": .string(type)].merging(bounds) { one, _ in one })
            }
            let bounds = ["min": vertices.bounds.least, "max": vertices.bounds.most].mapValues { side in JSONValue.array([side.x, side.y, side.z].map(JSONValue.init)) }
            let needsTangents = ["normal", "clearcoat_normal", "anisotropy"].contains { suffix in pictures[suffix].map { picture in picture.isMap || suffix == "anisotropy" } ?? false }
            let count = vertices.positions.count
            let rows: [(String, Data, String, [String: JSONValue])] =
                [
                    ("POSITION", packed(vertices.positions.flatMap { [$0.x, $0.y, $0.z] }), "VEC3", bounds), ("NORMAL", packed(vertices.normals.flatMap { [$0.x, $0.y, $0.z] }), "VEC3", [:]),
                    ("TEXCOORD_0", packed(vertices.coordinates.map { SIMD2($0.x, 1 - $0.y) }), "VEC2", [:])
                ] + (needsTangents ? [("TANGENT", packed(vertices.tangents), "VEC4", [:])] : [])
            let attributes = rows.map { row in accessor(buffer.add(.bytes(row.1), for: 34962), row.2, 5126, count, row.3) }
            let indices = accessor(buffer.add(.bytes(packed(vertices.triangles)), for: 34963), "SCALAR", 5125, vertices.triangles.count)
            let places = Dictionary(uniqueKeysWithValues: rows.enumerated().map { index, row in (row.0, JSONValue.integer(Int128(index))) })
            let primitive: [String: JSONValue] = ["attributes": .object(places), "indices": .integer(Int128(rows.count)), "material": .integer(0)]
            return [
                "accessors": .array(attributes + [indices]), "meshes": .array([.object(["name": .string(name), "primitives": .array([.object(primitive)])])]),
                "nodes": .array([.object(["name": .string(name), "mesh": .integer(0)])]), "scenes": .array([.object(["nodes": .array([.integer(0)])])]), "scene": .integer(0)
            ]
        }
    }

    // --- [WRITING]

    func write(_ file: String, in folder: URL) throws(RenderingError) -> [String] {
        let isPacked = !file.lowercased().hasSuffix(".gltf")
        var buffer = GltfBuffer()
        let laid = geometry(in: &buffer)
        func link(_ file: String) -> JSONValue { .string(file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file) }
        let pictured = try order.map { suffix throws(RenderingError) in
            let image = "\(name)_\(suffix).png"
            let url = folder.appending(component: image)
            let size = try RenderingError.bridging(as: RenderingError.unwritten) { try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
            let place: (key: String, value: JSONValue) = isPacked ? ("bufferView", buffer.add(.file(url, count: size))) : ("uri", link(image))
            return JSONValue.object(["name": .string(suffix), "mimeType": .string("image/png"), place.key: place.value])
        }
        let wraps = [domain.across, domain.down].map { mode in JSONValue.integer(mode.gltf) }
        let bytes = JSONValue.integer(Int128(buffer.count))
        let whole: [String: JSONValue] = isPacked ? ["byteLength": bytes] : ["byteLength": bytes, "uri": link("\(name).bin")]
        let buffers: [String: JSONValue] = buffer.count == 0 ? [:] : ["bufferViews": .array(buffer.views), "buffers": .array([.object(whole)])]
        let textures: [String: JSONValue] =
            order.isEmpty
            ? [:]
            : [
                "images": .array(pictured), "samplers": .array([.object(["wrapS": wraps[0], "wrapT": wraps[1]])]),
                "textures": .array(order.indices.map { index in .object(["source": .integer(Int128(index)), "sampler": .integer(0)]) })
            ]
        let root: [String: JSONValue] = [
            "asset": .object(["version": .string("2.0")]), "materials": .array([material]), "extensionsUsed": .array(extensions.keys.sorted().map(JSONValue.string))
        ]
        let document = [laid, buffers, textures].reduce(root) { held, next in held.merging(next) { one, _ in one } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = isPacked ? [.sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let text = try RenderingError.bridging(as: RenderingError.unwritten) { try encoder.encode(JSONValue.object(document)) }
        let binary = isPacked || buffer.count == 0 ? file : "\(name).bin"
        let opened = try [binary: Data()].merging([file: isPacked ? Self.head(text, before: buffer.count) : text]) { _, latest in latest }
        try RenderingError.bridging(as: RenderingError.unwritten) {
            try opened.forEach { name, data in try data.write(to: folder.appending(component: name)) }
            let held = try FileHandle(forWritingTo: folder.appending(component: binary))
            _ = try held.seekToEnd()
            try buffer.write(to: held)
            try held.close()
        }
        return [file] + (isPacked ? [] : order.map { suffix in "\(name)_\(suffix).png" }) + (binary == file ? [] : [binary])
    }

    private static func head(_ text: Data, before count: Int) throws(RenderingError) -> Data {
        func words(_ values: [Int]) -> Data { values.map { value in UInt32(value).littleEndian }.withUnsafeBytes { bytes in unsafe Data(bytes) } }
        let whole = GltfBuffer.whole(text.count)
        let total = 20 + whole + (count == 0 ? 0 : 8 + count)
        try RenderingError.require(total <= Int(UInt32.max), .capacity(total, limit: Int(UInt32.max)))
        let json = text + Data(repeating: 0x20, count: whole - text.count)
        return words([0x4654_6C67, 2, total, whole, 0x4E4F_534A]) + json + (count == 0 ? Data() : words([count, 0x004E_4942]))
    }
}

extension JSONValue { fileprivate init(_ value: Float) { self = .number(Double("\(value)") ?? 0) } }

extension metal_wrap_mode_code {
    fileprivate var gltf: Int128 {
        switch self {
        case .periodic: 10497
        case .mirror: 33648
        case .clamp, .transparentBlack: 33071
        }
    }
}

// --- [READING] -------------------------------------------------------------------------

package struct GltfDocument: Sendable {
    private static let glossy = "KHR_materials_pbrSpecularGlossiness"
    private static let known: Set<String> = Set(
        GltfSlot.all.compactMap { slot in
            switch slot.place {
            case .extension(let name): "KHR_materials_\(name)"
            case .metallicRoughness, .material: nil
            }
        } + ["KHR_materials_ior", "KHR_materials_emissive_strength", "KHR_materials_dispersion", "KHR_materials_unlit", glossy])

    package let root: JSONValue
    package let pictures: PictureFolder
    private let title: String
    private let buffers: [Data]

    package init(contentsOf url: URL) throws(RenderingError) {
        let data = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a glTF") }) { try Data(contentsOf: url, options: .mappedIfSafe) }
        try self.init(data, named: url.lastPathComponent, in: PictureFolder(of: url))
    }

    init(_ data: Data, named title: String, in folder: PictureFolder) throws(RenderingError) {
        func refusal(_ reason: RenderingError.Refusal.Reason, _ statement: String) -> RenderingError { .refused(RenderingError.Refusal(reason, stating: "\(title) \(statement)")) }
        let isPacked = data.word(0) == 0x4654_6C67
        let (start, length) = isPacked ? (20, data.word(12) ?? .max) : (0, data.count)
        let text = data.dropFirst(start).prefix(length)
        let root = try RenderingError.bridging(as: { _ in refusal(.malformed, text.count == length ? "holds no text of a glTF" : "ends before its text does") }) {
            try JSONDecoder().decode(JSONValue.self, from: Data(text))
        }
        let end = start + text.count
        let chunk = isPacked && data.word(end + 4) == 0x004E_4942 ? data.dropFirst(end + 8).prefix(data.word(end) ?? 0) : Data()
        let buffers = root["buffers"].rows.map { buffer in
            switch buffer["uri"]?.string {
            case nil: chunk
            case let link?: Self.stated(link) ?? (try? folder.data(link.removingPercentEncoding ?? link)) ?? Data()
            }
        }
        (self.root, self.title, self.buffers) = (root, title, buffers)
        let views = root["bufferViews"].rows
        let images = root["images"].rows.enumerated().compactMap { index, image -> (String, Data)? in
            let packed = image["bufferView"]?.whole.flatMap { view in Self.bytes(of: views.at(view), in: buffers) }
            return (packed ?? image["uri"]?.string.flatMap(Self.stated)).map { data in (Self.name(of: image, at: index), data) }
        }
        pictures = folder.holding(Dictionary(uniqueKeysWithValues: images))
        switch root["asset"]?["version"]?.string?.hasPrefix("2") {
        case true?: ()
        case false?, nil: throw refusal(.unsupported, "is no glTF of version 2")
        }
    }

    // --- [BYTES]

    package func bytes(ofView index: Int) throws(RenderingError) -> Data {
        switch Self.bytes(of: root["bufferViews"].rows.at(index), in: buffers) {
        case let bytes?: return bytes
        case nil: throw .refused(RenderingError.Refusal(.malformed, stating: "\(title) states bytes it does not have, in its buffer view \(index)"))
        }
    }

    private static func bytes(of view: JSONValue?, in buffers: [Data]) -> Data? {
        let buffer = view?["buffer"]?.whole.flatMap(buffers.at)
        let (start, count) = (view?["byteOffset"]?.whole ?? 0, view?["byteLength"]?.whole ?? -1)
        return buffer.flatMap { buffer in start >= 0 && count >= 0 && count <= buffer.count && start <= buffer.count - count ? buffer.dropFirst(start).prefix(count) : nil }
    }

    private static func stated(_ link: String) -> Data? {
        link.hasPrefix("data:") ? link.firstIndex(of: ",").flatMap { comma in Data(base64Encoded: String(link[link.index(after: comma)...]), options: .ignoreUnknownCharacters) } : nil
    }

    private static func name(of image: JSONValue, at index: Int) -> String {
        let link = image["uri"]?.string.flatMap { text in text.hasPrefix("data:") ? nil : text.removingPercentEncoding ?? text }
        let kind = (image["mimeType"]?.string ?? "image/png").split(separator: "/").last.map { kind in kind == "jpeg" ? "jpg" : String(kind) } ?? "png"
        return link ?? "\(image["name"]?.string ?? "image")_\(index).\(kind)"
    }

    // --- [MATERIAL]

    package func surfaces(at indices: Set<Int>? = nil) -> [SurfaceGraph] {
        root["materials"].rows.enumerated().filter { index, _ in indices?.contains(index) ?? true }.map { index, material in surface(material, at: index) }
    }

    private func surface(_ material: JSONValue, at index: Int) -> SurfaceGraph {
        let own = material["extensions"]?.object ?? [:]
        let stated = (material["extras"]?.object ?? [:]).compactMap { key, value in value.string.map { text in (key, text) } }.sorted { one, other in one.0 < other.0 }
        var graph = SurfaceGraph(material["name"]?.string ?? "material_\(index)", at: "\(index)", stating: OrderedDictionary(uniqueKeysWithValues: stated))
        let slots = GltfSlot.all.flatMap { slot -> [(String, SurfaceGraph.Value)] in
            let held: JSONValue? =
                switch slot.place {
                case .metallicRoughness: material["pbrMetallicRoughness"] ?? .object([:])
                case .material: material
                case .extension(let name): own["KHR_materials_\(name)"]
                }
            return held.map { held in ports(of: slot, in: held, into: &graph) } ?? []
        }
        func single(_ name: String, _ key: String) -> SurfaceGraph.Value? { own["KHR_materials_\(name)"]?[key]?.float.map(SurfaceGraph.Value.number) }
        let singles: [(String, SurfaceGraph.Value?)] = [
            ("alpha_mode", .integer(["MASK": 1, "BLEND": 2][material["alphaMode"]?.string ?? ""] ?? 0)), ("alpha_cutoff", .number(material["alphaCutoff"]?.float ?? 0.5)), ("ior", single("ior", "ior")),
            ("emissive_strength", single("emissive_strength", "emissiveStrength")), ("dispersion", single("dispersion", "dispersion")), ("attenuation_distance", single("volume", "attenuationDistance")),
            ("attenuation_color", own["KHR_materials_volume"]?["attenuationColor"].color.map(SurfaceGraph.Value.color)), ("metallic", own["KHR_materials_unlit"].map { _ in .number(0) })
        ]
        let divided = own[Self.glossy].map { held in glossiness(held, into: &graph) }
        let replaced: Set<String> = divided == nil ? [] : ["base_color", "metallic", "roughness", "specular_color", "ior"]
        let ports = (slots.filter { port, _ in !replaced.contains(port) } + singles.compactMap { port, value in value.map { value in (port, value) } } + (divided ?? []))
        let inputs = OrderedDictionary(ports) { _, latest in latest }
        graph.surface = graph.add("surface", divided == nil ? "gltf_pbr" : "gltf_specular_glossiness", "surfaceshader", inputs)
        graph.unread += own.keys.filter { name in !Self.known.contains(name) }.sorted()
        return graph
    }

    private func ports(of slot: GltfSlot, in held: JSONValue, into graph: inout SurfaceGraph) -> [(String, SurfaceGraph.Value)] {
        let info = held[slot.texture]
        let picture = image(info, isColor: slot.color != nil, into: &graph)
        func number(_ held: JSONValue?, _ key: String, _ absent: Float) -> SurfaceGraph.Value { .number(held?[key]?.float ?? absent) }
        let color = slot.color.map { name, port, absent in (port, graph.scaled(port, picture, by: .color(held[name].color ?? SIMD3(repeating: absent)))) }
        let alpha = slot.color.flatMap { name, _, _ in
            slot.lanes.contains(3) ? ("alpha", graph.scaled("alpha", picture?.outlet("a"), by: .number(held[name].rows.at(3)?.float ?? 1))) : nil
        }
        let factors = slot.factors.map { factor in
            (factor.port, graph.scaled(factor.port, picture?.outlet(["r", "g", "b", "a"][factor.lane]), by: number(held, factor.name, factor.absent)))
        }
        let shaped: [(String, SurfaceGraph.Value)] =
            switch (slot.texture, picture) {
            case ("normalTexture", let map?): [("normal", graph.add("normal", "normalmap", "vector3", ["in": map, "scale": number(info, "scale", 1)]))]
            case ("clearcoatNormalTexture", let map?): [("clearcoat_normal", graph.add("clearcoat_normal", "normalmap", "vector3", ["in": map, "scale": number(info, "scale", 1)]))]
            case ("occlusionTexture", let map?):
                [("occlusion", graph.add("occlusion", "mix", "float", ["bg": .number(1), "fg": map.outlet("r"), "mix": number(info, "strength", 1)]))]
            case ("iridescenceThicknessTexture", let map):
                [
                    ("iridescence_ior", number(held, "iridescenceIor", 1.3)),
                    ("iridescence_thickness", graph.add("iridescence_thickness", "mix", "float", [
                        "bg": number(held, "iridescenceThicknessMinimum", 100), "fg": number(held, "iridescenceThicknessMaximum", 400), "mix": map?.outlet("g") ?? .number(1)
                    ]))
                ]
            case (_, _): []
            }
        return [color, alpha].compactMap(\.self) + factors + shaped
    }

    private func glossiness(_ held: JSONValue, into graph: inout SurfaceGraph) -> [(String, SurfaceGraph.Value)] {
        let (seen, mirror) = (image(held["diffuseTexture"], isColor: true, into: &graph), image(held["specularGlossinessTexture"], isColor: true, into: &graph))
        return [
            ("diffuse", graph.scaled("diffuse", seen, by: .color(held["diffuseFactor"].color ?? .one))),
            ("alpha", graph.scaled("diffuse_alpha", seen?.outlet("a"), by: .number(held["diffuseFactor"].rows.at(3)?.float ?? 1))),
            ("specular", graph.scaled("mirror", mirror, by: .color(held["specularFactor"].color ?? .one))),
            ("glossiness", graph.scaled("glossiness", mirror?.outlet("a"), by: .number(held["glossinessFactor"]?.float ?? 1)))
        ]
    }

    private func image(_ info: JSONValue?, isColor: Bool, into graph: inout SurfaceGraph) -> SurfaceGraph.Value? {
        let texture = info?["index"]?.whole.flatMap { index in root["textures"].rows.at(index) }
        let others = ["EXT_texture_webp", "EXT_texture_avif", "KHR_texture_basisu"].lazy.compactMap { name in texture?["extensions"]?[name]?["source"]?.whole }
        let source = (texture?["source"]?.whole ?? others.first).flatMap { index in root["images"].rows.at(index).map { image in Self.name(of: image, at: index) } }
        let sampler = texture?["sampler"]?.whole.flatMap { sampler in root["samplers"].rows.at(sampler) }
        func edge(_ key: String) -> SurfaceGraph.Value { .text([33071: "clamp", 33648: "mirror"][sampler?[key]?.whole ?? 10497] ?? "periodic") }
        let laid = info?["extensions"]?["KHR_texture_transform"]
        func pair(_ key: String, _ absent: Float) -> SIMD2<Float> {
            let lanes = laid?[key].rows.compactMap(\.float) ?? []
            return lanes.count == 2 ? SIMD2(lanes[0], lanes[1]) : SIMD2(repeating: absent)
        }
        let (scale, offset, turn, set) = (pair("scale", 1), pair("offset", 0), laid?["rotation"]?.float ?? 0, laid?["texCoord"]?.whole ?? info?["texCoord"]?.whole ?? 0)
        graph.unread += set > 0 && source != nil && !graph.unread.contains("TEXCOORD_\(set)") ? ["TEXCOORD_\(set)"] : []
        return source.map { source in
            let name = "\(source) \(isColor) \(edge("wrapS")) \(edge("wrapT")) \(scale) \(offset) \(turn)"
            let chart = laid.map { _ in
                graph.add("\(name) laid", "UsdTransform2d", "vector2", ["scale": .pair(scale), "translation": .pair(SIMD2(offset.x, 1 - scale.y - offset.y)), "rotation": .number(turn)])
            }
            let inputs: [(String, SurfaceGraph.Value?)] = [
                ("file", .file(source, colorSpace: isColor ? "srgb_texture" : nil)), ("uaddressmode", edge("wrapS")), ("vaddressmode", edge("wrapT")), ("texcoord", chart)
            ]
            return graph.add(name, "image", "vector4", OrderedDictionary(uniqueKeysWithValues: inputs.compactMap { port, value in value.map { value in (port, value) } }))
        }
    }
}

extension JSONValue {
    var float: Float? { double.map { value in Float(value) } }
    var whole: Int? { integer.flatMap { value in Int(exactly: value) } ?? number.flatMap { value in Int(exactly: value) } }
}

extension JSONValue? {
    var rows: [JSONValue] { self?.array ?? [] }

    fileprivate var color: SIMD3<Float>? {
        let lanes = rows.compactMap(\.float)
        return lanes.count < 3 ? nil : SIMD3(lanes[0], lanes[1], lanes[2])
    }
}

extension Array { func at(_ index: Int) -> Element? { indices.contains(index) ? self[index] : nil } }

// --- [PICTURES] ------------------------------------------------------------------------

extension ExchangePicture {
    fileprivate static func gltf(facing index: Float) -> [Self] {
        let front = surface_index_reflect(index)
        return [
            .init(suffix: "basecolor", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.body), SIMD3(point.metal), SIMD3(repeating: point.metalness)), point.opacity) },
            .init(suffix: "orm") { point in SIMD4(point.visibility, surface_roughness_narrow(point.roughness, simd_length(point.stretch)), point.metalness, 1) },
            .init(suffix: "normal", isWhole: true) { point in Self.facing(point.slope) },
            .init(suffix: "specular", isColor: true, colors: .peak) { point in SIMD4(front > 0 ? SIMD3<Float>(point.reflectance) / front : SIMD3<Float>.one, 1) },
            .init(suffix: "emissive", isColor: true, colors: .peak, weight: ("emission", 0)) { point in SIMD4(SIMD3(point.emission), 1) },
            .init(suffix: "clearcoat", weight: ("clearcoat", 0)) { point in SIMD4(surface_coat_cover(point.coat, point.coat_index, 1.5), point.coat_roughness, 0, 1) },
            .init(suffix: "clearcoat_normal", isWhole: true, weight: ("clearcoat", 0)) { point in Self.facing(point.coat_slope) },
            .init(suffix: "transmission", second: .peak, weight: ("transmission", 0)) { point in SIMD4(point.transmission, point.thickness, 0, 1) },
            .init(suffix: "sheen", isColor: true, weight: ("fuzz", 0)) { point in SIMD4(SIMD3(point.sheen), point.sheen_roughness) },
            .init(suffix: "iridescence", second: .span, weight: ("iridescence", 0)) { point in SIMD4(point.film, point.film_thickness * 1000, 0, 1) },
            .init(suffix: "anisotropy", isWhole: true, weight: ("anisotropy", 2)) { point in
                let turn = -0.5 * atan2(point.stretch.y, point.stretch.x)
                return SIMD4(0.5 + 0.5 * cos(turn), 0.5 + 0.5 * sin(turn), surface_roughness_elongate(point.roughness, simd_length(point.stretch)), 1)
            },
            .init(suffix: "diffuse_transmission", isColor: true, weight: ("diffuse_transmission", 3)) { point in SIMD4(SIMD3(point.passing), point.passed) },
            .init(suffix: "retroreflection", weight: ("retroreflection", 0)) { point in SIMD4(point.retroreflection, 0, 0, 1) },
            .init(suffix: "attenuation", isWritten: false) { point in SIMD4(SIMD3(point.attenuation), point.depth) },
            .init(suffix: "media", isWritten: false) { point in SIMD4(point.film_index, point.dispersion, 0, 1) },
            .init(suffix: "emission", isWritten: false) { point in SIMD4(SIMD3(point.emission).max(), 0, 0, 1) }, .init(suffix: "fuzz", isWritten: false) { point in SIMD4(SIMD3(point.sheen).max(), 0, 0, 1) }
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {
    @concurrent public func writeGltf(to url: URL, on shape: MaterialShape = .sheet(), progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> [URL] {
        let found = try await findings()
        let vertices = try ShapeVertices(shape, over: domain)
        let pictures = try await measured(ExchangePicture.gltf(facing: found.range(.specular_ior, lane: 0).upperBound), within: found.measure)
        let stem = url.deletingPathExtension().lastPathComponent
        let maps = pictures.values.filter(\.isMap)
        let asset = GltfAsset(
            name: stem, pictures: pictures, order: maps.map(\.picture.suffix).sorted(), found: found, domain: domain, vertices: vertices,
            statement: found.statement(for: library.deliveries["gltf"], over: domain, besides: [.coat, .coat_ior, .coat_darkening]))
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(maps.map { map in (map.file(of: stem), map.picture.pack) }, to: staging, within: found.measure, progress: progress, material_exchanged)
            return try asset.write(url.lastPathComponent, in: staging)
        }
    }
}
