internal import Encoding
internal import Foundation
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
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
    }

    let place: GltfPlace
    let texture: String
    let picture: String
    let lanes: ClosedRange<Int>
    var color: String? = nil
    var factors: [Factor] = []

    static let all: [Self] = [
        .init(place: .metallicRoughness, texture: "baseColorTexture", picture: "basecolor", lanes: 0...3, color: "baseColorFactor"),
        .init(place: .metallicRoughness, texture: "metallicRoughnessTexture", picture: "orm", lanes: 1...2, factors: [.init(name: "roughnessFactor", lane: 1), .init(name: "metallicFactor", lane: 2)]),
        .init(place: .material, texture: "occlusionTexture", picture: "orm", lanes: 0...0), .init(place: .material, texture: "normalTexture", picture: "normal", lanes: 0...2),
        .init(place: .material, texture: "emissiveTexture", picture: "emissive", lanes: 0...2, color: "emissiveFactor"),
        .init(place: .extension("specular"), texture: "specularColorTexture", picture: "specular", lanes: 0...2, color: "specularColorFactor"),
        .init(place: .extension("clearcoat"), texture: "clearcoatTexture", picture: "clearcoat", lanes: 0...0, factors: [.init(name: "clearcoatFactor", lane: 0)]),
        .init(place: .extension("clearcoat"), texture: "clearcoatRoughnessTexture", picture: "clearcoat", lanes: 1...1, factors: [.init(name: "clearcoatRoughnessFactor", lane: 1)]),
        .init(place: .extension("clearcoat"), texture: "clearcoatNormalTexture", picture: "clearcoat_normal", lanes: 0...2),
        .init(place: .extension("transmission"), texture: "transmissionTexture", picture: "transmission", lanes: 0...0, factors: [.init(name: "transmissionFactor", lane: 0)]),
        .init(place: .extension("volume"), texture: "thicknessTexture", picture: "transmission", lanes: 1...1, factors: [.init(name: "thicknessFactor", lane: 1)]),
        .init(place: .extension("sheen"), texture: "sheenColorTexture", picture: "sheen", lanes: 0...2, color: "sheenColorFactor"),
        .init(place: .extension("sheen"), texture: "sheenRoughnessTexture", picture: "sheen", lanes: 3...3, factors: [.init(name: "sheenRoughnessFactor", lane: 3)]),
        .init(place: .extension("iridescence"), texture: "iridescenceTexture", picture: "iridescence", lanes: 0...0, factors: [.init(name: "iridescenceFactor", lane: 0)]),
        .init(place: .extension("iridescence"), texture: "iridescenceThicknessTexture", picture: "iridescence", lanes: 1...1),
        .init(place: .extension("diffuse_transmission"), texture: "diffuseTransmissionColorTexture", picture: "diffuse_transmission", lanes: 0...2, color: "diffuseTransmissionColorFactor"),
        .init(
            place: .extension("diffuse_transmission"), texture: "diffuseTransmissionTexture", picture: "diffuse_transmission", lanes: 3...3,
            factors: [.init(name: "diffuseTransmissionFactor", lane: 3)]),
        .init(place: .extension("anisotropy"), texture: "anisotropyTexture", picture: "anisotropy", lanes: 0...2, factors: [.init(name: "anisotropyStrength", lane: 2)]),
        .init(place: .extension("retroreflection"), texture: "retroreflectionTexture", picture: "retroreflection", lanes: 0...0, factors: [.init(name: "retroreflectionFactor", lane: 0)])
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
        let place: [String: JSONValue] = ["buffer": .integer(0), "byteOffset": .integer(Int128(count)), "byteLength": .integer(Int128(content.count))]
        let aim: [String: JSONValue] = target.map { target in ["target": .integer(Int128(target))] } ?? [:]
        views.append(.object(place.merging(aim) { one, _ in one }))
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
        let stated: [[GltfPlace: [String: JSONValue]]] = slots + [special, volume, light]
        return stated.reduce([:]) { held, next in held.merging(next) { one, other in one.merging(other) { _, latest in latest } } }
    }

    private func fields(of slot: GltfSlot, from picture: MeasuredPicture) -> [String: JSONValue] {
        let color = slot.color.map { name -> [String: JSONValue] in
            let held = picture.isColorful ? SIMD3(picture.scale.x, picture.scale.y, picture.scale.z) : picture.color
            let shown = picture.picture.colors == .peak ? held : simd_min(held, .one)
            let lanes: [Float] = [shown.x, shown.y, shown.z] + (slot.lanes.contains(3) ? [picture.factor(3)] : [])
            return [name: JSONValue.array(lanes.map(JSONValue.init))]
        }
        let factors = slot.factors.map { factor in (factor.name, JSONValue(picture.factor(factor.lane))) }
        let map = slot.lanes.contains(where: picture.varies) && picture.isMap ? [slot.texture: texture(slot.picture)] : [:]
        return (color ?? [:]).merging(factors) { one, _ in one }.merging(map) { one, _ in one }
    }

    private var light: [GltfPlace: [String: JSONValue]] {
        pictures["emissive"].map { picture in
            let strongest = picture.color.max()
            let color: SIMD3<Float> = picture.isColorful ? .one : picture.color / strongest
            return [.material: ["emissiveFactor": .array([color.x, color.y, color.z].map(JSONValue.init))], .extension("emissive_strength"): ["emissiveStrength": JSONValue(strongest)]]
        } ?? [:]
    }

    private var special: [GltfPlace: [String: JSONValue]] {
        let film = pictures["iridescence"].map { picture in
            ["iridescenceThicknessMinimum": JSONValue(picture.bounds.least.y), "iridescenceThicknessMaximum": JSONValue(picture.most.y), "iridescenceIor": JSONValue(pictures["media"]?.mean.x ?? 1.3)]
        }
        let grain = pictures["anisotropy"].map { picture in
            let way = SIMD2(picture.mean.x, picture.mean.y) * 2 - 1
            return ["anisotropyStrength": JSONValue(picture.isMap ? 1 : picture.most.z), "anisotropyRotation": JSONValue(picture.isMap ? 0 : atan2(way.y, way.x))]
        }
        let held: [(String, [String: JSONValue]?)] = [("iridescence", film), ("anisotropy", grain), ("ior", ["ior": JSONValue(found.range(.specular_ior, lane: 0).upperBound)])]
        return Dictionary(uniqueKeysWithValues: held.compactMap { name, fields in fields.map { fields in (GltfPlace.extension(name), fields) } })
    }

    private var volume: [GltfPlace: [String: JSONValue]] {
        switch (isSolid && pictures["transmission"] != nil, pictures["media"], pictures["attenuation"]) {
        case (true, let media?, let tint?):
            let color = simd_clamp(SIMD3(tint.mean.x, tint.mean.y, tint.mean.z), .zero, .one)
            let deep: [String: JSONValue] = tint.mean.w > 0 ? ["attenuationDistance": JSONValue(tint.mean.w), "attenuationColor": .array([color.x, color.y, color.z].map(JSONValue.init))] : [:]
            let split: [GltfPlace: [String: JSONValue]] = media.mean.y > 0 ? [GltfPlace.extension("dispersion"): ["dispersion": JSONValue(20 * media.mean.y)]] : [:]
            return split.merging([.extension("volume"): deep]) { one, _ in one }
        case (_, _, _): return [:]
        }
    }

    private var extensions: [String: JSONValue] {
        Dictionary(
            uniqueKeysWithValues: fields.compactMap { place, fields -> (String, JSONValue)? in
                switch place {
                case .extension(let name): ("KHR_materials_\(name)", .object(fields))
                case .metallicRoughness, .material: nil
                }
            })
    }

    private var material: JSONValue {
        let extras = Dictionary(uniqueKeysWithValues: statement.map { key, text in (key, JSONValue.string(text)) })
        let relief: [String: JSONValue] = pictures["height"].flatMap { height in
            order.firstIndex(of: height.picture.suffix).map { index in
                ["displacement": .object(["index": .integer(Int128(index)), "channel": .string("g"), "scaleMeters": JSONValue(height.scale.y), "offsetMeters": JSONValue(height.offset.y)])]
            }
        } ?? [:]
        let opacity = pictures["basecolor"]
        let mode = opacity?.bounds.least.w == 1 ? "OPAQUE" : opacity?.bounds.isPartClear == true ? "BLEND" : "MASK"
        let own: [String: JSONValue] = [
            "name": .string(name), "doubleSided": .bool(!isSolid), "alphaMode": .string(mode), "pbrMetallicRoughness": .object(fields[.metallicRoughness] ?? [:]), "extensions": .object(extensions),
            "extras": .object(extras.merging(relief) { _, value in value })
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
                let own: [String: JSONValue] = ["bufferView": view, "componentType": .integer(code), "count": .integer(Int128(count)), "type": .string(type)]
                return .object(own.merging(bounds) { one, _ in one })
            }
            let bounds = ["min": vertices.bounds.least, "max": vertices.bounds.most].mapValues { side in JSONValue.array([side.x, side.y, side.z].map(JSONValue.init)) }
            let needsTangents = ["normal", "clearcoat_normal", "anisotropy"].contains { suffix in pictures[suffix].map { picture in picture.isMap || suffix == "anisotropy" } ?? false }
            let count = vertices.positions.count
            func lanes(_ rows: [SIMD3<Float>]) -> [Float] { rows.flatMap { row in [row.x, row.y, row.z] } }
            let turned = vertices.coordinates.map { place in SIMD2<Float>(place.x, 1 - place.y) }
            let stated: [(String, Data, String, [String: JSONValue])] = [
                ("POSITION", packed(lanes(vertices.positions)), "VEC3", bounds), ("NORMAL", packed(lanes(vertices.normals)), "VEC3", [:]), ("TEXCOORD_0", packed(turned), "VEC2", [:])
            ]
            let tangents: [(String, Data, String, [String: JSONValue])] = needsTangents ? [("TANGENT", packed(vertices.tangents), "VEC4", [:])] : []
            let rows = stated + tangents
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
        let wraps = [domain.across, domain.down].map { mode in JSONValue.integer(mode.names.gltf) }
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
        let root: [String: JSONValue] = ["asset": .object(["version": .string("2.0")]), "materials": .array([material]), "extensionsUsed": .array(extensions.keys.sorted().map(JSONValue.string))]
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
        let images: [String] = isPacked ? [] : order.map { suffix in "\(name)_\(suffix).png" }
        let files: [[String]] = [[file], images, binary == file ? [] : [binary]]
        return Array(files.joined())
    }

    private static func head(_ text: Data, before count: Int) throws(RenderingError) -> Data {
        func words(_ values: [Int]) -> Data { values.map { value in UInt32(value).littleEndian }.withUnsafeBytes { bytes in unsafe Data(bytes) } }
        let whole = GltfBuffer.whole(text.count)
        let total = 20 + whole + (count == 0 ? 0 : 8 + count)
        try RenderingError.require(total <= Int(UInt32.max), .capacity(total, limit: Int(UInt32.max)))
        let json = text + Data(repeating: 0x20, count: whole - text.count)
        let opened: Data = words([0x4654_6C67, 2, total, whole, 0x4E4F_534A]) + json
        return count == 0 ? opened : opened + words([count, 0x004E_4942])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONValue { fileprivate init(_ value: Float) { self = .number(Double("\(value)") ?? 0) } }

// --- [PICTURES]

extension ExchangePicture {
    fileprivate static func gltf(facing index: Float) -> [Self] {
        let front = shading_surface_index_reflect(index)
        let body: [Self] = [
            .init(suffix: "basecolor", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.body), SIMD3(point.metal), SIMD3(repeating: point.metalness)), point.opacity) },
            .relief("height"),
            .init(suffix: "orm") { point in SIMD4(point.visibility, shading_surface_roughness_narrow(point.roughness, simd_length(point.stretch)), point.metalness, 1) },
            .init(suffix: "normal", isWhole: true) { point in Self.facing(point.slope) }
        ]
        let light: [Self] = [
            .init(suffix: "specular", isColor: true, colors: .peak) { point in SIMD4(front > 0 ? SIMD3<Float>(point.reflectance) / front : SIMD3<Float>.one, 1) },
            .init(suffix: "emissive", isColor: true, colors: .peak, weight: ("emission", 0)) { point in SIMD4(SIMD3(point.emission), 1) }
        ]
        let coats: [Self] = [
            .init(suffix: "clearcoat", weight: ("clearcoat", 0)) { point in SIMD4(shading_surface_coat_cover(point.coat, point.coat_index, 1.5), point.coat_roughness, 0, 1) },
            .init(suffix: "clearcoat_normal", isWhole: true, weight: ("clearcoat", 0)) { point in Self.facing(point.coat_slope) },
            .init(suffix: "transmission", second: .peak, weight: ("transmission", 0)) { point in SIMD4(point.transmission, point.thickness, 0, 1) }
        ]
        let layers: [Self] = [
            .init(suffix: "sheen", isColor: true, weight: ("fuzz", 0)) { point in SIMD4(SIMD3(point.sheen), point.sheen_roughness) },
            .init(suffix: "iridescence", second: .span, weight: ("iridescence", 0)) { point in SIMD4(point.film, point.film_thickness * 1000, 0, 1) },
            .init(suffix: "anisotropy", isWhole: true, weight: ("anisotropy", 2)) { point in
                let turn = -0.5 * atan2(point.stretch.y, point.stretch.x)
                return SIMD4(0.5 + 0.5 * cos(turn), 0.5 + 0.5 * sin(turn), shading_surface_roughness_elongate(point.roughness, simd_length(point.stretch)), 1)
            }, .init(suffix: "diffuse_transmission", isColor: true, weight: ("diffuse_transmission", 3)) { point in SIMD4(SIMD3(point.passing), point.passed) },
            .init(suffix: "retroreflection", weight: ("retroreflection", 0)) { point in SIMD4(point.retroreflection, 0, 0, 1) }
        ]
        let read: [Self] = [
            .init(suffix: "attenuation", isWritten: false) { point in SIMD4(SIMD3(point.attenuation), point.depth) },
            .init(suffix: "media", isWritten: false) { point in SIMD4(point.film_index, point.dispersion, 0, 1) },
            .init(suffix: "emission", isWritten: false) { point in SIMD4(SIMD3(point.emission).max(), 0, 0, 1) },
            .init(suffix: "fuzz", isWritten: false) { point in SIMD4(SIMD3(point.sheen).max(), 0, 0, 1) }
        ]
        return Array([body, light, coats, layers, read].joined())
    }
}

extension MaterialBake {
    func writeGltf(to url: URL, on vertices: ShapeVertices?, from found: MaterialFindings, progress: (@Sendable (Double) async -> Void)?) async throws(RenderingError) -> [URL] {
        let pictures = try await measured(ExchangePicture.gltf(facing: found.range(.specular_ior, lane: 0).upperBound), within: found.measure)
        let stem = url.stem
        let maps = pictures.values.filter(\.isMap)
        let asset = GltfAsset(
            name: stem, pictures: pictures, order: maps.map(\.picture.suffix).sorted(), found: found, domain: domain, vertices: vertices,
            statement: found.statement(for: library.deliveries["gltf"], over: domain, besides: [.coat, .coat_ior, .coat_darkening]))
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(maps.map { map in (map.file(of: stem), map.picture.pack) }, to: staging, within: found.measure, progress: progress, library.exchanged)
            return try asset.write(url.lastPathComponent, in: staging)
        }
    }
}
