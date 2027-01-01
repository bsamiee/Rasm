internal import Encoding
internal import Files
internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import System
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private struct GltfBuffer {
    private var chunks: [(write: (FileDescriptor) throws(any Error) -> Void, padding: Int)] = []
    private(set) var views: [JSONValue] = []
    private(set) var count = 0

    mutating func add<Row: BitwiseCopyable>(_ rows: [Row], for target: Int) -> JSONValue { add(bytes: rows.count * MemoryLayout<Row>.stride, for: target, write: rows.write) }

    mutating func add(contentsOf url: URL) throws(RenderingError) -> JSONValue {
        let size = try RenderingError.bridging(as: RenderingError.unwritten) { try url.status()?.size }
        let bytes = Int(try RenderingError.require(size, or: .unmet(.requiredInput)))
        return add(bytes: bytes) { file in _ = try file.writeAll(Data(contentsOf: url, options: .mappedIfSafe)) }
    }

    private mutating func add(bytes: Int, for target: Int? = nil, write: @escaping (FileDescriptor) throws(any Error) -> Void) -> JSONValue {
        let aligned = RecordArena.aligned(bytes, alignment: MemoryLayout<UInt32>.stride)
        var view: [String: JSONValue] = ["buffer": .integer(0), "byteOffset": .integer(Int128(count)), "byteLength": .integer(Int128(bytes))]
        view["target"] = target.map { target in .integer(Int128(target)) }
        views.append(.object(view))
        chunks.append((write, aligned - bytes))
        count += aligned
        return .integer(Int128(views.count - 1))
    }

    func write(to url: URL, including document: Data? = nil) throws(any Error) {
        let file = try FileDescriptor.open(url.localPath, .writeOnly, options: [.create, .truncate, .closeOnExec], permissions: [.ownerReadWrite, .groupReadWrite, .otherReadWrite])
        try file.closeAfter {
            try document?.writeHeader(to: file, binarySize: count)
            try chunks.forEach { write, padding in
                try write(file)
                try file.writeAll(repeatElement(UInt8.zero, count: padding))
            }
        }
    }
}

private struct GltfAsset {
    let name: String
    let pictures: [String: MeasuredPicture]
    let images: OrderedDictionary<String, (file: PictureFile, read: @Sendable (material_exchange) -> SIMD4<Float>)>
    let found: MaterialFindings
    let domain: MaterialProgram.Domain
    let vertices: ShapeVertices?
    let isTurned: Bool
    let statement: [String: String]

    private var isSolid: Bool { found.range(.geometry_thin_walled).lowerBound < 1 }

    private func texture(_ picture: MeasuredPicture?, _ lanes: ClosedRange<Int> = 0...2) -> JSONValue? {
        picture.flatMap { picture in
            let index = lanes.contains(where: picture.needsTexture) ? images.index(forKey: picture.picture.suffix) : nil
            return index.map { index in .object(["index": .integer(Int128(index))]) }
        }
    }

    private func color(_ picture: MeasuredPicture, _ lanes: ClosedRange<Int> = 0...2) -> JSONValue {
        .array(
            lanes.map { lane in
                let factor = picture.factor(lane)
                return JSONValue(picture.picture.colors == .peak ? factor : min(1, max(0, factor)))
            })
    }

    private var extensions: [String: JSONValue] {
        let transmission = pictures["transmission"]
        let media = pictures["media"]?.mean
        let volume = isSolid ? transmission : nil
        let specular = pictures["specular"].flatMap { picture in picture.isColorful || picture.color != .one ? picture : nil }
        let entries: [String: JSONValue?] = [
            "ior": .object(["ior": JSONValue(found.range(.specular_ior).upperBound)]),
            "specular": specular.map { map in .fields(["specularColorFactor": color(map), "specularColorTexture": texture(map)]) },
            "emissive_strength": pictures["emissive"].map { map in .object(["emissiveStrength": JSONValue(map.color.max())]) },
            "clearcoat": pictures["clearcoat"].map { map in
                .fields([
                    "clearcoatFactor": JSONValue(map.factor(0)), "clearcoatTexture": texture(map, 0...0), "clearcoatRoughnessFactor": JSONValue(map.factor(1)),
                    "clearcoatRoughnessTexture": texture(map, 1...1), "clearcoatNormalTexture": texture(pictures["clearcoat_normal"])
                ])
            }, "transmission": transmission.map { map in .fields(["transmissionFactor": JSONValue(map.factor(0)), "transmissionTexture": texture(map, 0...0)]) },
            "volume": volume.map { map in
                let attenuation = pictures["attenuation"].flatMap { picture in picture.most.w > 0 ? picture.mean : nil }
                return .fields([
                    "thicknessFactor": JSONValue(map.factor(1)), "thicknessTexture": texture(map, 1...1), "attenuationDistance": attenuation.map { tint in JSONValue(tint.w) },
                    "attenuationColor": attenuation.map { tint in .array([tint.x, tint.y, tint.z].map { value in JSONValue(min(1, max(0, value))) }) }
                ])
            }, "dispersion": media.flatMap { media in volume != nil && media.y > 0 ? .object(["dispersion": JSONValue(20 * media.y)]) : nil },
            "sheen": pictures["sheen"].map { map in
                .fields(["sheenColorFactor": color(map), "sheenColorTexture": texture(map), "sheenRoughnessFactor": JSONValue(map.factor(3)), "sheenRoughnessTexture": texture(map, 3...3)])
            },
            "iridescence": pictures["iridescence"].map { map in
                .fields([
                    "iridescenceFactor": JSONValue(map.factor(0)), "iridescenceTexture": texture(map, 0...0), "iridescenceIor": media.map { media in JSONValue(media.x) },
                    "iridescenceThicknessMinimum": JSONValue(map.bounds.least.y), "iridescenceThicknessMaximum": JSONValue(map.most.y), "iridescenceThicknessTexture": texture(map, 1...1)
                ])
            },
            "diffuse_transmission": pictures["diffuse_transmission"].map { map in
                .fields([
                    "diffuseTransmissionColorFactor": color(map), "diffuseTransmissionColorTexture": texture(map), "diffuseTransmissionFactor": JSONValue(map.factor(3)),
                    "diffuseTransmissionTexture": texture(map, 3...3)
                ])
            },
            "anisotropy": pictures["anisotropy"].map { map in
                let way = SIMD2(map.mean.x, map.mean.y) * 2 - 1
                return .fields(["anisotropyStrength": JSONValue(map.isMap ? 1 : map.most.z), "anisotropyRotation": JSONValue(map.isMap ? 0 : atan2(way.y, way.x)), "anisotropyTexture": texture(map)])
            }, "retroreflection": pictures["retroreflection"].map { map in .fields(["retroreflectionFactor": JSONValue(map.factor(0)), "retroreflectionTexture": texture(map, 0...0)]) }
        ]
        return Dictionary(uniqueKeysWithValues: entries.lazy.compactMap { name, fields in fields.map { fields in ("KHR_materials_\(name)", fields) } })
    }

    private var material: (value: JSONValue, extensions: [String]) {
        let (base, orm, light) = (pictures["basecolor"], pictures["orm"], pictures["emissive"])
        let mode = base?.bounds.least.w == 1 ? "OPAQUE" : base?.bounds.isPartClear == true ? "BLEND" : "MASK"
        let pbr: JSONValue = .fields([
            "baseColorFactor": base.map { map in color(map, 0...3) }, "baseColorTexture": texture(base, 0...3), "metallicRoughnessTexture": texture(orm, 1...2),
            "roughnessFactor": orm.map { map in JSONValue(map.factor(1)) }, "metallicFactor": orm.map { map in JSONValue(map.factor(2)) }
        ])
        let factor = light.map { map in
            let peak = map.color.max()
            let tint: SIMD3<Float> = map.isColorful ? .one : peak > 0 ? map.color / peak : .zero
            return JSONValue.array([tint.x, tint.y, tint.z].map(JSONValue.init))
        }
        var extras = statement.mapValues(JSONValue.string)
        extras["displacement"] = pictures["height"].flatMap { height in
            texture(height, 1...1)?.stating(["channel": .string("g"), "scaleMeters": JSONValue(height.scale.y), "offsetMeters": JSONValue(height.offset.y)])
        }
        let declared = extensions
        let material: JSONValue = .fields([
            "name": .string(name), "doubleSided": .bool(!isSolid), "alphaMode": .string(mode), "pbrMetallicRoughness": pbr, "normalTexture": texture(pictures["normal"]),
            "occlusionTexture": texture(orm, 0...0), "emissiveFactor": factor, "emissiveTexture": texture(light), "extras": .object(extras), "extensions": .object(declared)
        ])
        return (material, declared.keys.sorted())
    }

    private func geometry(in buffer: inout GltfBuffer) throws(RenderingError) -> [String: JSONValue] {
        try vertices.map { vertices throws(RenderingError) -> [String: JSONValue] in
            func accessor(_ view: JSONValue, _ type: String, _ code: Int128, _ count: Int, _ bounds: [String: JSONValue] = [:]) -> JSONValue {
                let own: [String: JSONValue] = ["bufferView": view, "componentType": .integer(code), "count": .integer(Int128(count)), "type": .string(type)]
                return .object(own.merging(bounds) { one, _ in one })
            }
            func attribute<Row: BitwiseCopyable>(_ rows: [Row], bounds: [String: JSONValue] = [:]) -> JSONValue {
                let lanes = MemoryLayout<Row>.stride / MemoryLayout<Float>.stride
                return accessor(buffer.add(rows, for: 34962), "VEC\(lanes)", 5126, rows.count, bounds)
            }
            let (least, most) = vertices.bounds
            let bounds = ["min": least, "max": most].mapValues { side in JSONValue.array([side.x, side.y, side.z].map(JSONValue.init)) }
            let rows: [(String, JSONValue)] =
                [
                    ("POSITION", attribute(vertices.positions.map(packed_float3.init), bounds: bounds)), ("NORMAL", attribute(vertices.normals.map(packed_float3.init))),
                    ("TEXCOORD_0", attribute(vertices.coordinates.map { place in SIMD2<Float>(place.x, 1 - place.y) }))
                ] + (isTurned ? [("TANGENT", attribute(vertices.tangents))] : [])
            let triangles = try vertices.triangles.map { index throws(RenderingError) in try UInt32(whole: index, at: "indices").littleEndian }
            let indices = accessor(buffer.add(triangles, for: 34963), "SCALAR", 5125, triangles.count)
            let places = Dictionary(uniqueKeysWithValues: rows.enumerated().map { index, row in (row.0, JSONValue.integer(Int128(index))) })
            let primitive: [String: JSONValue] = ["attributes": .object(places), "indices": .integer(Int128(rows.count)), "material": .integer(0)]
            return [
                "accessors": .array(rows.map(\.1) + [indices]), "meshes": .array([.object(["name": .string(name), "primitives": .array([.object(primitive)])])]),
                "nodes": .array([.object(["name": .string(name), "mesh": .integer(0)])]), "scenes": .array([.object(["nodes": .array([.integer(0)])])]), "scene": .integer(0)
            ]
        } ?? [:]
    }

    func write(_ file: String, in folder: URL, isPacked: Bool) throws(RenderingError) -> [String] {
        var buffer = GltfBuffer()
        let geometry = try geometry(in: &buffer)
        let unreserved = CharacterSet.urlPathAllowed.intersection(.alphanumerics).union(CharacterSet(charactersIn: "-._~"))
        func link(_ name: String) throws(RenderingError) -> JSONValue { .string(try RenderingError.require(name.addingPercentEncoding(withAllowedCharacters: unreserved), or: .unwritten(nil))) }
        let pictured = try images.map { suffix, image throws(RenderingError) in
            let (key, source) = isPacked ? ("bufferView", try buffer.add(contentsOf: folder.appending(component: image.file.name))) : ("uri", try link(image.file.name))
            return JSONValue.object(["name": .string(suffix), "mimeType": .string("image/png"), key: source])
        }
        let companions = isPacked ? nil : images.values.map(\.file.name)
        let binary = isPacked || buffer.count == 0 ? nil : "\(name).bin"
        let whole = JSONValue.fields(["byteLength": .integer(Int128(buffer.count)), "uri": try binary.map(link)])
        let sampler = JSONValue.object(["wrapS": .integer(domain.across.names.gltf), "wrapT": .integer(domain.down.names.gltf)])
        let textures = pictured.indices.map { index in JSONValue.object(["source": .integer(Int128(index)), "sampler": .integer(0)]) }
        let material = self.material
        let document = JSONValue.object(geometry).stating([
            "asset": .object(["version": .string("2.0")]), "materials": .array([material.value]), "extensionsUsed": .array(material.extensions.map(JSONValue.string)),
            "bufferViews": buffer.views.isEmpty ? nil : .array(buffer.views), "buffers": buffer.views.isEmpty ? nil : .array([whole]), "images": pictured.isEmpty ? nil : .array(pictured),
            "samplers": pictured.isEmpty ? nil : .array([sampler]), "textures": textures.isEmpty ? nil : .array(textures)
        ])
        let encoder = JSONEncoder(outputFormatting: isPacked ? [.sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])
        let url = folder.appending(component: file)
        return try RenderingError.bridging(as: RenderingError.unwritten) {
            let text = try encoder.encode(document)
            switch companions {
            case nil:
                try buffer.write(to: url, including: text)
                return []
            case let pictures?:
                let companion: [String] =
                    try binary.map { name in
                        try buffer.write(to: folder.appending(component: name))
                        return [name]
                    } ?? []
                try text.write(to: url)
                return pictures + companion
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array where Element: BitwiseCopyable { fileprivate func write(to file: FileDescriptor) throws(any Error) { try withUnsafeBytes { bytes in _ = try unsafe file.writeAll(bytes) } } }

extension Data {
    fileprivate func writeHeader(to file: FileDescriptor, binarySize: Int) throws(any Error) {
        let word = MemoryLayout<UInt32>.stride
        let size = RecordArena.aligned(count, alignment: word)
        let total = (binarySize == 0 ? 5 : 7) * word + size + binarySize
        try RenderingError.require(total <= Int(UInt32.max), .capacity(total, limit: Int(UInt32.max)))
        let header = [UInt32(0x4654_6C67).littleEndian, UInt32(2).littleEndian, UInt32(total).littleEndian, UInt32(size).littleEndian, UInt32(0x4E4F_534A).littleEndian]
        let binary = binarySize == 0 ? [] : [UInt32(binarySize).littleEndian, UInt32(0x004E_4942).littleEndian]
        try header.write(to: file)
        try file.writeAll(self)
        try file.writeAll(repeatElement(UInt8(ascii: " "), count: size - count))
        try binary.write(to: file)
    }
}

extension JSONValue {
    fileprivate init(_ value: Float) { self = .stated(value.finiteValue) }

    fileprivate static func fields(_ fields: [String: Self?]) -> Self { .object(fields.compactMapValues(\.self)) }
}

extension ExchangePicture {
    fileprivate static func gltf(facing index: Float) -> [Self] {
        let front = shading_surface_index_reflect(index)
        let nanometers = Float(Measurement(value: 1, unit: UnitLength.micrometers).converted(to: .nanometers).value)
        return [
            .init(suffix: "basecolor", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.body), SIMD3(point.metal), SIMD3(repeating: point.metalness)), point.opacity) }, .relief("height"),
            .init(suffix: "orm", unfactored: (0...0, .one)) { point in SIMD4(point.visibility, shading_surface_roughness_narrow(point.roughness, simd_length(point.stretch)), point.metalness, 1) },
            .init(suffix: "normal", isWhole: true, unfactored: (0...2, Self.level)) { point in Self.facing(point.slope) },
            .init(suffix: "specular", isColor: true, colors: .peak) { point in SIMD4(front > 0 ? SIMD3<Float>(point.reflectance) / front : SIMD3<Float>.one, 1) },
            .init(suffix: "emissive", isColor: true, colors: .peak, weight: ("emission", 0)) { point in SIMD4(SIMD3(point.emission), 1) },
            .init(suffix: "clearcoat", weight: ("clearcoat", 0)) { point in SIMD4(shading_surface_coat_cover(point.coat, point.coat_index, 1.5), point.coat_roughness, 0, 1) },
            .init(suffix: "clearcoat_normal", isWhole: true, weight: ("clearcoat", 0), unfactored: (0...2, Self.level)) { point in Self.facing(point.coat_slope) },
            .init(suffix: "transmission", second: .peak, weight: ("transmission", 0)) { point in SIMD4(point.transmission, point.thickness, 0, 1) },
            .init(suffix: "sheen", isColor: true, weight: ("fuzz", 0)) { point in SIMD4(SIMD3(point.sheen), point.sheen_roughness) },
            .init(suffix: "iridescence", second: .span, weight: ("iridescence", 0)) { point in SIMD4(point.film, point.film_thickness * nanometers, 0, 1) },
            .init(suffix: "anisotropy", isWhole: true, weight: ("anisotropy", 2)) { point in
                let turn = material_moment_direction(point.stretch).y
                return SIMD4(0.5 + 0.5 * cos(turn), 0.5 + 0.5 * sin(turn), shading_surface_roughness_elongate(point.roughness, simd_length(point.stretch)), 1)
            }, .init(suffix: "diffuse_transmission", isColor: true, weight: ("diffuse_transmission", 3)) { point in SIMD4(SIMD3(point.passing), point.passed) },
            .init(suffix: "retroreflection", weight: ("retroreflection", 0)) { point in SIMD4(point.retroreflection, 0, 0, 1) },
            .init(suffix: "attenuation", isWritten: false) { point in SIMD4(SIMD3(point.attenuation), point.depth) },
            .init(suffix: "media", isWritten: false) { point in SIMD4(point.film_index, point.dispersion, 0, 1) },
            .init(suffix: "emission", isWritten: false) { point in SIMD4(SIMD3(point.emission).max(), 0, 0, 1) },
            .init(suffix: "fuzz", isWritten: false) { point in SIMD4(SIMD3(point.sheen).max(), 0, 0, 1) }
        ]
    }
}

extension MaterialBake {
    func writeGltf(to url: URL, on shape: MaterialShape?, from found: MaterialFindings, isPacked: Bool, reporting report: BakeProgress?) async throws(RenderingError) -> [URL] {
        let exchange = ExchangePicture.gltf(facing: found.range(.specular_ior).upperBound)
        let ranges = try await bounds(of: exchange.map(\.pack), from: library.exchangedRows, within: found, reporting: report?.part(0, of: 2), library.exchanged)
        let (pictures, maps) = exchange.measured(with: ranges)
        let stem = url.stem
        let images = OrderedDictionary(uniqueKeysWithValues: maps.map { map in (map.picture.suffix, (file: map.file(of: stem), read: map.picture.pack)) })
        let isTurned = pictures["anisotropy"] != nil || images["normal"] != nil || images["clearcoat_normal"] != nil
        let asset = GltfAsset(
            name: stem, pictures: pictures, images: images, found: found, domain: domain,
            vertices: try shape.map { shape throws(RenderingError) in try ShapeVertices(shape, over: domain, isOriented: isTurned) }, isTurned: isTurned,
            statement: try found.statement(for: .gltf, over: domain, besides: [.coat, .coat_ior, .coat_darkening]))
        return try await delivered(to: url) { staging async throws(RenderingError) in
            try await write(images.values.elements, to: staging, from: library.exchangedRows, within: found, reporting: report?.part(1, of: 2), library.exchanged)
            return try asset.write(url.lastPathComponent, in: staging, isPacked: isPacked)
        }
    }
}
