internal import Encoding
internal import Files
internal import Foundation
internal import MaterialsLayout
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import System
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private enum GltfPlace: Hashable {
    case metallicRoughness
    case material
    case `extension`(String)
}

private struct GltfSlot {
    enum Factor {
        case color, scalar
        case packed([String])
    }

    static let all: [Self] = [
        .init(place: .metallicRoughness, texture: "baseColor", picture: "basecolor", lanes: 0...3, factor: .color),
        .init(place: .metallicRoughness, texture: "metallicRoughness", picture: "orm", lanes: 1...2, factor: .packed(["roughness", "metallic"])),
        .init(place: .material, texture: "occlusion", picture: "orm", lanes: 0...0, factor: nil), .init(place: .material, texture: "normal", picture: "normal", lanes: 0...2, factor: nil),
        .init(place: .material, texture: "emissive", picture: "emissive", lanes: 0...2, factor: nil),
        .init(place: .extension("specular"), texture: "specularColor", picture: "specular", lanes: 0...2, factor: .color),
        .init(place: .extension("clearcoat"), texture: "clearcoat", picture: "clearcoat", lanes: 0...0),
        .init(place: .extension("clearcoat"), texture: "clearcoatRoughness", picture: "clearcoat", lanes: 1...1),
        .init(place: .extension("clearcoat"), texture: "clearcoatNormal", picture: "clearcoat_normal", lanes: 0...2, factor: nil),
        .init(place: .extension("transmission"), texture: "transmission", picture: "transmission", lanes: 0...0),
        .init(place: .extension("volume"), texture: "thickness", picture: "transmission", lanes: 1...1),
        .init(place: .extension("sheen"), texture: "sheenColor", picture: "sheen", lanes: 0...2, factor: .color),
        .init(place: .extension("sheen"), texture: "sheenRoughness", picture: "sheen", lanes: 3...3),
        .init(place: .extension("iridescence"), texture: "iridescence", picture: "iridescence", lanes: 0...0),
        .init(place: .extension("iridescence"), texture: "iridescenceThickness", picture: "iridescence", lanes: 1...1, factor: nil),
        .init(place: .extension("diffuse_transmission"), texture: "diffuseTransmissionColor", picture: "diffuse_transmission", lanes: 0...2, factor: .color),
        .init(place: .extension("diffuse_transmission"), texture: "diffuseTransmission", picture: "diffuse_transmission", lanes: 3...3),
        .init(place: .extension("anisotropy"), texture: "anisotropy", picture: "anisotropy", lanes: 0...2, factor: nil),
        .init(place: .extension("retroreflection"), texture: "retroreflection", picture: "retroreflection", lanes: 0...0)
    ]

    let place: GltfPlace
    let texture: String
    let picture: String
    let lanes: ClosedRange<Int>
    var factor: Factor? = .scalar
}

private struct GltfBuffer {
    enum Content {
        case bytes(Data)
        case file(URL, count: Int)

        init(contentsOf url: URL) throws(RenderingError) {
            let size = try RenderingError.bridging(as: RenderingError.unwritten) { try url.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            self = .file(url, count: try RenderingError.require(size, or: .unmet(.requiredInput)))
        }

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
        count += RecordArena.aligned(content.count, alignment: 4)
        return .integer(Int128(views.count - 1))
    }

    func write(to url: URL, after header: Data) throws(any Error) {
        let file = try FileDescriptor.open(url.localPath, .writeOnly, options: [.create, .truncate], permissions: [.ownerReadWrite, .groupReadWrite, .otherReadWrite])
        try file.closeAfter {
            try file.writeAll(header)
            try parts.forEach { part in
                try file.writeAll(part.data())
                try file.writeAll(Data(count: RecordArena.aligned(part.count, alignment: 4) - part.count))
            }
        }
    }
}

private struct GltfAsset {
    let name: String
    let pictures: [String: MeasuredPicture]
    let order: [String]
    let found: MaterialFindings
    let domain: MaterialProgram.Domain
    let vertices: ShapeVertices?
    let isTurned: Bool
    let statement: [String: String]

    private var isSolid: Bool { found.range(.geometry_thin_walled).lowerBound < 1 }

    // --- [MATERIAL]

    private var fields: [GltfPlace: [String: JSONValue]] {
        let slots = GltfSlot.all.filter(isUsed).compactMap { slot in pictures[slot.picture].map { picture in [slot.place: fields(of: slot, from: picture)] } }
        let stated: [[GltfPlace: [String: JSONValue]]] = slots + [special, volume, light]
        return stated.reduce([:]) { held, next in held.merging(next) { one, other in one.merging(other) { _, latest in latest } } }
    }

    private var light: [GltfPlace: [String: JSONValue]] {
        pictures["emissive"].map { picture in
            let strongest = picture.color.max()
            let color: SIMD3<Float> = picture.isColorful ? .one : strongest > 0 ? picture.color / strongest : .zero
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
        let held: [(String, [String: JSONValue]?)] = [("iridescence", film), ("anisotropy", grain), ("ior", ["ior": JSONValue(found.range(.specular_ior).upperBound)])]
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

    private var material: (value: JSONValue, extensions: [String]) {
        let fields = self.fields
        let extensions = Dictionary(
            uniqueKeysWithValues: fields.compactMap { place, fields -> (String, JSONValue)? in
                switch place {
                case .extension(let name): ("KHR_materials_\(name)", .object(fields))
                case .metallicRoughness, .material: nil
                }
            })
        let extras = statement.mapValues(JSONValue.string)
        let relief: [String: JSONValue] =
            pictures["height"].flatMap { height in
                order.firstIndex(of: height.picture.suffix).map { index in
                    ["displacement": .object(["index": .integer(Int128(index)), "channel": .string("g"), "scaleMeters": JSONValue(height.scale.y), "offsetMeters": JSONValue(height.offset.y)])]
                }
            } ?? [:]
        let opacity = pictures["basecolor"]
        let mode = opacity?.bounds.least.w == 1 ? "OPAQUE" : opacity?.bounds.isPartClear == true ? "BLEND" : "MASK"
        var own: [String: JSONValue] = [
            "name": .string(name), "doubleSided": .bool(!isSolid), "alphaMode": .string(mode), "pbrMetallicRoughness": .object(fields[.metallicRoughness] ?? [:]),
            "extras": .object(extras.merging(relief) { _, value in value })
        ]
        own["extensions"] = extensions.isEmpty ? nil : .object(extensions)
        return (.object(own.merging(fields[.material] ?? [:]) { one, _ in one }), extensions.keys.sorted())
    }

    private func isUsed(_ slot: GltfSlot) -> Bool {
        switch slot.place {
        case .extension("volume"): isSolid
        case .extension("specular"): pictures["specular"].map { picture in picture.isColorful || picture.color != .one } ?? false
        case .extension, .material, .metallicRoughness: true
        }
    }

    private func fields(of slot: GltfSlot, from picture: MeasuredPicture) -> [String: JSONValue] {
        let map: [String: JSONValue] =
            picture.isMap && slot.lanes.contains(where: picture.needsTexture)
            ? order.firstIndex(of: slot.picture).map { index in ["\(slot.texture)Texture": .object(["index": .integer(Int128(index))])] } ?? [:] : [:]
        switch slot.factor {
        case nil: return map
        case .scalar?: return map.merging(["\(slot.texture)Factor": JSONValue(picture.factor(slot.lanes.lowerBound))]) { one, _ in one }
        case .packed(let names)?:
            let factors = zip(names, slot.lanes).map { name, lane in ("\(name)Factor", JSONValue(picture.factor(lane))) }
            return map.merging(factors) { one, _ in one }
        case .color?:
            let held = picture.isColorful ? SIMD3(picture.scale.x, picture.scale.y, picture.scale.z) : picture.color
            let shown = picture.picture.colors == .peak ? held : simd_min(held, .one)
            let lanes: [Float] = [shown.x, shown.y, shown.z] + (slot.lanes.contains(3) ? [picture.factor(3)] : [])
            return map.merging(["\(slot.texture)Factor": .array(lanes.map(JSONValue.init))]) { one, _ in one }
        }
    }

    // --- [GEOMETRY]

    private func geometry(in buffer: inout GltfBuffer) throws(RenderingError) -> [String: JSONValue] {
        switch vertices {
        case nil: return [:]
        case let vertices?:
            func packed<Row: BitwiseCopyable>(_ rows: [Row]) -> Data { rows.withUnsafeBytes { bytes in unsafe Data(bytes) } }
            func accessor(_ view: JSONValue, _ type: String, _ code: Int128, _ count: Int, _ bounds: [String: JSONValue] = [:]) -> JSONValue {
                let own: [String: JSONValue] = ["bufferView": view, "componentType": .integer(code), "count": .integer(Int128(count)), "type": .string(type)]
                return .object(own.merging(bounds) { one, _ in one })
            }
            let (least, most) = vertices.bounds
            let bounds = ["min": least, "max": most].mapValues { side in JSONValue.array([side.x, side.y, side.z].map(JSONValue.init)) }
            let count = vertices.positions.count
            let turned = vertices.coordinates.map { place in SIMD2<Float>(place.x, 1 - place.y) }
            let stated: [(String, Data, String, [String: JSONValue])] = [
                ("POSITION", packed(vertices.positions.map(packed_float3.init)), "VEC3", bounds), ("NORMAL", packed(vertices.normals.map(packed_float3.init)), "VEC3", [:]),
                ("TEXCOORD_0", packed(turned), "VEC2", [:])
            ]
            let tangents: [(String, Data, String, [String: JSONValue])] = isTurned ? [("TANGENT", packed(vertices.tangents), "VEC4", [:])] : []
            let rows = stated + tangents
            let attributes = rows.map { row in accessor(buffer.add(.bytes(row.1), for: 34962), row.2, 5126, count, row.3) }
            let triangles = try vertices.triangles.map { index throws(RenderingError) in try UInt32(whole: index, at: "indices") }
            let indices = accessor(buffer.add(.bytes(packed(triangles)), for: 34963), "SCALAR", 5125, vertices.triangles.count)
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
        let laid = try geometry(in: &buffer)
        func link(_ file: String) -> JSONValue { .string(file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file) }
        let images = order.map { suffix in "\(name)_\(suffix).png" }
        let pictured = try zip(order, images).map { suffix, image throws(RenderingError) in
            let (key, value) = isPacked ? ("bufferView", try buffer.add(.init(contentsOf: folder.appending(component: image)))) : ("uri", link(image))
            return JSONValue.object(["name": .string(suffix), "mimeType": .string("image/png"), key: value])
        }
        let wraps = [domain.across, domain.down].map { mode in JSONValue.integer(mode.names.gltf) }
        let binary = isPacked || buffer.count == 0 ? nil : "\(name).bin"
        var whole: [String: JSONValue] = ["byteLength": .integer(Int128(buffer.count))]
        whole["uri"] = binary.map(link)
        let buffers: [String: JSONValue] = buffer.count == 0 ? [:] : ["bufferViews": .array(buffer.views), "buffers": .array([.object(whole)])]
        let textures: [String: JSONValue] =
            order.isEmpty
            ? [:]
            : [
                "images": .array(pictured), "samplers": .array([.object(["wrapS": wraps[0], "wrapT": wraps[1]])]),
                "textures": .array(order.indices.map { index in .object(["source": .integer(Int128(index)), "sampler": .integer(0)]) })
            ]
        let material = self.material
        let used: [String: JSONValue] = material.extensions.isEmpty ? [:] : ["extensionsUsed": .array(material.extensions.map(JSONValue.string))]
        let root: [String: JSONValue] = ["asset": .object(["version": .string("2.0")]), "materials": .array([material.value])]
        let document = [laid, buffers, textures, used].reduce(root) { held, next in held.merging(next) { one, _ in one } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = isPacked ? [.sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let text = try RenderingError.bridging(as: RenderingError.unwritten) { try encoder.encode(JSONValue.object(document)) }
        let url = folder.appending(component: file)
        let output = isPacked ? url : binary.map { name in folder.appending(component: name) }
        let header = isPacked ? try Self.head(text, before: buffer.count) : Data()
        let separate = isPacked ? nil : text
        try RenderingError.bridging(as: RenderingError.unwritten) {
            try output.map { output in try buffer.write(to: output, after: header) }
            try separate?.write(to: url)
        }
        return isPacked ? [] : images + [binary].compactMap(\.self)
    }

    private static func head(_ text: Data, before count: Int) throws(RenderingError) -> Data {
        func words(_ values: [Int]) -> Data { values.map { value in UInt32(truncatingIfNeeded: value).littleEndian }.withUnsafeBytes { bytes in unsafe Data(bytes) } }
        let whole = RecordArena.aligned(text.count, alignment: 4)
        let total = 20 + whole + (count == 0 ? 0 : 8 + count)
        try RenderingError.require(total <= Int(UInt32.max), .capacity(total, limit: Int(UInt32.max)))
        let json = text + Data(repeating: 0x20, count: whole - text.count)
        let opened: Data = words([0x4654_6C67, 2, total, whole, 0x4E4F_534A]) + json
        return count == 0 ? opened : opened + words([count, 0x004E_4942])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONValue { fileprivate init(_ value: Float) { self = .number(Double(value.finiteValue)) } }

extension ExchangePicture {
    fileprivate static func gltf(facing index: Float) -> [Self] {
        let front = shading_surface_index_reflect(index)
        let body: [Self] = [
            .init(suffix: "basecolor", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.body), SIMD3(point.metal), SIMD3(repeating: point.metalness)), point.opacity) }, .relief("height"),
            .init(suffix: "orm", unfactored: (0...0, .one)) { point in SIMD4(point.visibility, shading_surface_roughness_narrow(point.roughness, simd_length(point.stretch)), point.metalness, 1) },
            .init(suffix: "normal", isWhole: true, unfactored: (0...2, Self.level)) { point in Self.facing(point.slope) }
        ]
        let light: [Self] = [
            .init(suffix: "specular", isColor: true, colors: .peak) { point in SIMD4(front > 0 ? SIMD3<Float>(point.reflectance) / front : SIMD3<Float>.one, 1) },
            .init(suffix: "emissive", isColor: true, colors: .peak, weight: ("emission", 0)) { point in SIMD4(SIMD3(point.emission), 1) }
        ]
        let coats: [Self] = [
            .init(suffix: "clearcoat", weight: ("clearcoat", 0)) { point in SIMD4(shading_surface_coat_cover(point.coat, point.coat_index, 1.5), point.coat_roughness, 0, 1) },
            .init(suffix: "clearcoat_normal", isWhole: true, weight: ("clearcoat", 0), unfactored: (0...2, Self.level)) { point in Self.facing(point.coat_slope) },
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
    func writeGltf(to url: URL, on shape: MaterialShape?, from found: MaterialFindings, reporting report: BakeProgress?) async throws(RenderingError) -> [URL] {
        let (pictures, maps) = try await measured(ExchangePicture.gltf(facing: found.range(.specular_ior).upperBound), within: found, reporting: report?.part(0, of: 2))
        let stem = url.stem
        let isTurned = pictures["anisotropy"] != nil || maps.contains { map in ["normal", "clearcoat_normal"].contains(map.picture.suffix) }
        let asset = GltfAsset(
            name: stem, pictures: pictures, order: maps.map(\.picture.suffix), found: found, domain: domain,
            vertices: try shape.map { shape throws(RenderingError) in try ShapeVertices(shape, over: domain, isOriented: isTurned) }, isTurned: isTurned,
            statement: try found.statement(for: .gltf, over: domain, besides: [.coat, .coat_ior, .coat_darkening]))
        return try await delivered(to: url) { staging async throws(RenderingError) in
            try await write(maps.map { map in (map.file(of: stem), map.picture.pack) }, to: staging, from: library.exchangedRows, within: found, reporting: report?.part(1, of: 2), library.exchanged)
            return try asset.write(url.lastPathComponent, in: staging)
        }
    }
}
