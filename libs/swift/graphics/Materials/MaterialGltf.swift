internal import Encoding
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
    let place: GltfPlace
    let texture: String
    let picture: String
    let lanes: ClosedRange<Int>
    var color: String? = nil
    var factors: [(name: String, lane: Int)] = []

    static let all: [Self] = [
        .init(place: .metallicRoughness, texture: "baseColorTexture", picture: "basecolor", lanes: 0...3, color: "baseColorFactor"),
        .init(place: .metallicRoughness, texture: "metallicRoughnessTexture", picture: "orm", lanes: 1...2, factors: [("roughnessFactor", 1), ("metallicFactor", 2)]),
        .init(place: .material, texture: "occlusionTexture", picture: "orm", lanes: 0...0), .init(place: .material, texture: "normalTexture", picture: "normal", lanes: 0...2),
        .init(place: .material, texture: "emissiveTexture", picture: "emissive", lanes: 0...2),
        .init(place: .extension("specular"), texture: "specularColorTexture", picture: "specular", lanes: 0...2, color: "specularColorFactor"),
        .init(place: .extension("clearcoat"), texture: "clearcoatTexture", picture: "clearcoat", lanes: 0...0, factors: [("clearcoatFactor", 0)]),
        .init(place: .extension("clearcoat"), texture: "clearcoatRoughnessTexture", picture: "clearcoat", lanes: 1...1, factors: [("clearcoatRoughnessFactor", 1)]),
        .init(place: .extension("clearcoat"), texture: "clearcoatNormalTexture", picture: "clearcoat_normal", lanes: 0...2),
        .init(place: .extension("transmission"), texture: "transmissionTexture", picture: "transmission", lanes: 0...0, factors: [("transmissionFactor", 0)]),
        .init(place: .extension("volume"), texture: "thicknessTexture", picture: "transmission", lanes: 1...1, factors: [("thicknessFactor", 1)]),
        .init(place: .extension("sheen"), texture: "sheenColorTexture", picture: "sheen", lanes: 0...2, color: "sheenColorFactor"),
        .init(place: .extension("sheen"), texture: "sheenRoughnessTexture", picture: "sheen", lanes: 3...3, factors: [("sheenRoughnessFactor", 3)]),
        .init(place: .extension("iridescence"), texture: "iridescenceTexture", picture: "iridescence", lanes: 0...0, factors: [("iridescenceFactor", 0)]),
        .init(place: .extension("iridescence"), texture: "iridescenceThicknessTexture", picture: "iridescence", lanes: 1...1),
        .init(
            place: .extension("diffuse_transmission"), texture: "diffuseTransmissionColorTexture", picture: "diffuse_transmission", lanes: 0...2, color: "diffuseTransmissionColorFactor"),
        .init(
            place: .extension("diffuse_transmission"), texture: "diffuseTransmissionTexture", picture: "diffuse_transmission", lanes: 3...3, factors: [("diffuseTransmissionFactor", 3)]),
        .init(place: .extension("anisotropy"), texture: "anisotropyTexture", picture: "anisotropy", lanes: 0...2)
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
    let notes: [(String, String)]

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
        let color = slot.color.map { name -> [String: JSONValue] in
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
        let returned = pictures["retroreflection"].map { picture in
            ["retroreflectionFactor": JSONValue(picture.factor(0))].merging(picture.isMap ? ["retroreflectionTexture": texture("retroreflection")] : [:]) { one, _ in one }
        }
        let held: [(String, [String: JSONValue]?)] = [
            ("iridescence", film), ("anisotropy", grain), ("retroreflection", returned), ("ior", ["ior": JSONValue(found.range(.specular_ior, lane: 0).upperBound)])
        ]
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
            "extras": .object(Dictionary(uniqueKeysWithValues: notes.map { key, text in (key, .string(text)) }))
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

struct GltfSource {
    private static let read: Set<String> = ["clearcoat", "transmission", "volume", "sheen", "specular", "ior", "emissive_strength", "iridescence", "unlit"]

    private let root: JSONValue
    private let binary: Data

    init(contentsOf url: URL) throws(any Error) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        func word(_ place: Int) -> Int { data.count < place + 4 ? 0 : Int(data.withUnsafeBytes { bytes in unsafe UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self)) }) }
        let isPacked = word(0) == 0x4654_6C67
        let end = isPacked ? min(data.count, 20 + word(12)) : data.count
        root = try JSONDecoder().decode(JSONValue.self, from: data.subdata(in: (isPacked ? 20 : 0)..<end))
        binary = isPacked && data.count > end + 8 ? data.subdata(in: end + 8..<min(data.count, end + 8 + word(end))) : Data()
    }

    var held: [String: Data] {
        let images = root["images"].rows.enumerated().compactMap { index, image -> (String, Data)? in
            let view = image["bufferView"]?.whole.flatMap { view in root["bufferViews"].rows.at(view) }
            let start = view?["byteOffset"]?.whole ?? 0
            let packed = view?["byteLength"]?.whole.flatMap { count in start + count <= binary.count ? binary.subdata(in: binary.startIndex + start..<binary.startIndex + start + count) : nil }
            let written = image["uri"]?.string.flatMap { text in text.hasPrefix("data:") ? text.split(separator: ",").last.flatMap { body in Data(base64Encoded: String(body)) } : nil }
            return (packed ?? written).map { data in (name(of: image, at: index), data) }
        }
        return Dictionary(images) { first, _ in first }
    }

    var surfaces: [PictureSurface] { root["materials"].rows.enumerated().map { index, material in surface(material, named: material["name"]?.string ?? "material_\(index)") } }

    private func name(of image: JSONValue, at index: Int) -> String {
        let link = image["uri"]?.string.flatMap { text in text.hasPrefix("data:") ? nil : text.removingPercentEncoding ?? text }
        return link ?? "\(image["name"]?.string ?? "image_\(index)").\(image["mimeType"]?.string == "image/jpeg" ? "jpg" : "png")"
    }

    // --- [MATERIAL]

    private func surface(_ material: JSONValue, named name: String) -> PictureSurface {
        let (body, extensions) = (material["pbrMetallicRoughness"], material["extensions"]?.object ?? [:])
        func own(_ name: String) -> JSONValue? { extensions["KHR_materials_\(name)"] }
        func factor(_ held: JSONValue?, _ key: String, _ absent: Float) -> Float { held?[key]?.float ?? absent }
        func color(_ held: JSONValue?, _ key: String, _ absent: Float) -> SIMD3<Float> {
            let lanes = held?[key].rows.compactMap(\.float) ?? []
            return lanes.count < 3 ? SIMD3(repeating: absent) : SIMD3(lanes[0], lanes[1], lanes[2])
        }
        func scaled(_ port: String, _ map: MaterialXNode.Value?, _ factor: MaterialXNode.Value) -> MaterialXNode.Value {
            map.map { map in .node(MaterialXNode("\(name)_\(port)", "multiply", factor.type, ["in1": map, "in2": factor])) } ?? factor
        }
        func lane(_ port: String, _ held: JSONValue?, _ key: String, _ outlet: String, _ value: Float) -> MaterialXNode.Value { scaled(port, map(held?[key])?.value(outlet), .number(value)) }
        func tint(_ port: String, _ held: JSONValue?, _ key: String, _ value: SIMD3<Float>) -> MaterialXNode.Value { scaled(port, map(held?[key], isColor: true)?.value(nil), .color(value)) }

        let alpha = scaled("alpha", map(body?["baseColorTexture"], isColor: true)?.value("a"), .number(body?["baseColorFactor"].rows.at(3)?.float ?? 1))
        let opacity: MaterialXNode.Value =
            switch material["alphaMode"]?.string {
            case "BLEND"?: alpha
            case "MASK"?: .node(MaterialXNode("\(name)_cutout", "ifgreatereq", "float", ["value1": alpha, "value2": .number(factor(material, "alphaCutoff", 0.5))]))
            case _: .number(1)
            }
        let shade = map(material["occlusionTexture"]).map { held in
            MaterialXNode("\(name)_occlusion", "mix", "float", ["bg": .number(1), "fg": held.value("r"), "mix": .number(factor(material["occlusionTexture"], "strength", 1))])
        }
        let normal = map(material["normalTexture"]).map { held in
            MaterialXNode("\(name)_normal", "normalmap", "vector3", ["in": .node(held), "scale": .number(factor(material["normalTexture"], "scale", 1))])
        }
        let film = own("iridescence").map { held in
            let (thin, thick) = (factor(held, "iridescenceThicknessMinimum", 100), factor(held, "iridescenceThicknessMaximum", 400))
            return map(held["iridescenceThicknessTexture"]).map { map in
                MaterialXNode.Value.node(MaterialXNode("\(name)_thickness", "remap", "float", ["in": map.value("g"), "outlow": .number(thin), "outhigh": .number(thick)]))
            } ?? .number(thick)
        }
        let inputs: [(String, MaterialXNode.Value?)] = [
            ("base_color", tint("base_color", body, "baseColorTexture", color(body, "baseColorFactor", 1))), ("alpha", opacity),
            ("metallic", own("unlit") == nil ? lane("metallic", body, "metallicRoughnessTexture", "b", factor(body, "metallicFactor", 1)) : .number(0)),
            ("roughness", lane("roughness", body, "metallicRoughnessTexture", "g", factor(body, "roughnessFactor", 1))), ("occlusion", shade.map(MaterialXNode.Value.node)),
            ("normal", normal.map(MaterialXNode.Value.node)), ("emissive", tint("emissive", material, "emissiveTexture", color(material, "emissiveFactor", 0))),
            ("emissive_strength", own("emissive_strength").map { held in .number(factor(held, "emissiveStrength", 1)) }), ("ior", own("ior").map { held in .number(factor(held, "ior", 1.5)) }),
            ("specular", own("specular").map { held in lane("specular", held, "specularTexture", "a", factor(held, "specularFactor", 1)) }),
            ("specular_color", own("specular").map { held in tint("specular_color", held, "specularColorTexture", color(held, "specularColorFactor", 1)) }),
            ("clearcoat", own("clearcoat").map { held in lane("clearcoat", held, "clearcoatTexture", "r", factor(held, "clearcoatFactor", 0)) }),
            ("clearcoat_roughness", own("clearcoat").map { held in lane("clearcoat_roughness", held, "clearcoatRoughnessTexture", "g", factor(held, "clearcoatRoughnessFactor", 0)) }),
            ("transmission", own("transmission").map { held in lane("transmission", held, "transmissionTexture", "r", factor(held, "transmissionFactor", 0)) }),
            ("attenuation_color", own("volume").map { held in .color(color(held, "attenuationColor", 1)) }),
            ("attenuation_distance", own("volume")?["attenuationDistance"]?.float.map(MaterialXNode.Value.length)),
            ("sheen_color", own("sheen").map { held in tint("sheen_color", held, "sheenColorTexture", color(held, "sheenColorFactor", 0)) }),
            ("sheen_roughness", own("sheen").map { held in lane("sheen_roughness", held, "sheenRoughnessTexture", "a", factor(held, "sheenRoughnessFactor", 0)) }),
            ("iridescence", own("iridescence").map { held in lane("iridescence", held, "iridescenceTexture", "r", factor(held, "iridescenceFactor", 0)) }), ("iridescence_thickness", film),
            ("iridescence_ior", own("iridescence").map { held in .number(factor(held, "iridescenceIor", 1.3)) })
        ]
        let lost = extensions.keys.filter { key in !Self.read.contains(key.replacing("KHR_materials_", with: "")) }.sorted()
        let worn = (map(own("clearcoat")?["clearcoatNormalTexture"]) == nil ? [] : ["clearcoatNormalTexture"]) + ((own("volume")?["thicknessFactor"]?.float ?? 0) > 0 ? ["thicknessFactor"] : [])
        let turned = root["extensionsUsed"].rows.contains(.string("KHR_texture_transform")) ? ["KHR_texture_transform"] : []
        return PictureSurface(
            name: name, shader: MaterialXNode(name, "gltf_pbr", "surfaceshader", OrderedDictionary(uniqueKeysWithValues: inputs.compactMap { port, value in value.map { value in (port, value) } })),
            statement: material["extras"]?.object?.compactMapValues(\.string) ?? [:], unread: lost + worn + turned)
    }

    private func map(_ info: JSONValue?, isColor: Bool = false) -> MaterialXNode? {
        let texture = info?["index"]?.whole.flatMap { index in root["textures"].rows.at(index) }
        let source = texture?["source"]?.whole ?? texture?["extensions"]?["EXT_texture_webp"]?["source"]?.whole
        return source.flatMap { index in
            root["images"].rows.at(index).map { image in
                let sampler = texture?["sampler"]?.whole.flatMap { sampler in root["samplers"].rows.at(sampler) }
                func edge(_ key: String) -> MaterialXNode.Value { .text([33071: "clamp", 33648: "mirror"][sampler?[key]?.whole ?? 10497] ?? "periodic") }
                let scale = info?["extensions"]?["KHR_texture_transform"]?["scale"].rows.compactMap(\.float) ?? []
                let tiling = scale.count == 2 ? SIMD2(scale[0], scale[1]) : .one
                return MaterialXNode(
                    "image_\(index)_\(isColor ? "color" : "data")_\(tiling.x)_\(tiling.y)", "image", "vector4",
                    [
                        "file": .file(name(of: image, at: index), colorSpace: isColor ? "srgb_texture" : nil), "uaddressmode": edge("wrapS"), "vaddressmode": edge("wrapT"),
                        "uvtiling": .pair(tiling)
                    ])
            }
        }
    }
}

extension JSONValue {
    fileprivate subscript(_ key: String) -> Self? { object?[key] }

    fileprivate var float: Float? { number.map { value in Float(value) } ?? whole.map { value in Float(value) } }
    fileprivate var whole: Int? { integer.flatMap { value in Int(exactly: value) } ?? number.flatMap { value in Int(exactly: value) } }
}

extension JSONValue? { fileprivate var rows: [JSONValue] { self?.array ?? [] } }

extension Array { fileprivate func at(_ index: Int) -> Element? { indices.contains(index) ? self[index] : nil } }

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
        let lost = library.deliveries["gltf"]?.outcomes(for: found).filter { outcome in outcome.rule.fidelity == .dropped }.map(\.property) ?? []
        let stem = url.deletingPathExtension().lastPathComponent
        let maps = pictures.values.filter(\.isMap)
        let asset = GltfAsset(
            name: stem, pictures: pictures, order: maps.map(\.picture.suffix).sorted(), found: found, domain: domain, vertices: vertices,
            notes: found.fields(over: domain, white: nil, where: Set(lost + [.coat, .coat_ior, .coat_darkening]).contains))
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(maps.map { map in (map.file(of: stem), map.storing) }, to: staging, within: found.measure, progress: progress, material_exchanged)
            return try asset.write(url.lastPathComponent, in: staging)
        }
    }
}
