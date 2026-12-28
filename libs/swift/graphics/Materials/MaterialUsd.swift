public import Foundation
internal import MaterialsLayout
public import Rendering
internal import ShadingLayout
internal import simd
internal import zlib

// --- [TYPES] ---------------------------------------------------------------------------

private indirect enum UsdPrim {
    case prim(String, String, metadata: [String] = [], attributes: [String] = [], children: [Self] = [])

    func text(indented depth: Int = 0) -> String {
        switch self {
        case .prim(let type, let name, let metadata, let attributes, let children):
            let (outer, inner) = (String(repeating: "    ", count: depth), String(repeating: "    ", count: depth + 1))
            let stated = metadata.isEmpty ? "" : " (\n\(metadata.map { line in "\(inner)\(line)\n" }.joined())\(outer))"
            let rows = attributes.map { line in "\(inner)\(line)\n" } + children.map { child in "\n" + child.text(indented: depth + 1) }
            return "\(outer)def \(type) \"\(name)\"\(stated)\n\(outer){\n\(rows.joined())\(outer)}\n"
        }
    }
}

private struct UsdAsset {
    private static let light = "(customData = { double candela_per_square_meter = 1 })"

    let name: String
    let pictures: [String: MeasuredPicture]
    let found: MaterialFindings
    let domain: MaterialProgram.Domain
    let vertices: ShapeVertices?
    let notes: [(String, String)]

    private var identifier: String {
        let letters = name.map { letter in letter.isASCII && (letter.isLetter || letter.isNumber) ? letter : "_" }
        return letters.first.map { first in (first.isNumber ? "_" : "") + String(letters) } ?? "Material"
    }

    private var path: String { vertices == nil ? "/\(identifier)" : "/\(identifier)/Materials/\(identifier)" }

    func file(_ suffix: String) -> String { "\(name)_\(suffix).png" }

    // --- [MATERIAL]

    private func color(_ suffix: String, _ input: String, _ metadata: String = "") -> [String] {
        pictures[suffix].map { picture in
            let held = picture.picture.colors == .peak ? picture.color : simd_clamp(picture.color, .zero, .one)
            return picture.isColorful ? "color3f inputs:\(input).connect = <\(path)/\(suffix).outputs:rgb>\(metadata)" : "color3f inputs:\(input) = \(held.usd)\(metadata)"
        }.map { line in [line] } ?? []
    }

    private func lane(_ suffix: String, _ input: String, _ lane: Int) -> [String] {
        pictures[suffix].map { picture in
            picture.varies(lane) ? "float inputs:\(input).connect = <\(path)/\(suffix).outputs:\(["r", "g", "b", "a"][lane])>" : "float inputs:\(input) = \(picture.most[lane])"
        }.map { line in [line] } ?? []
    }

    private var preview: UsdPrim {
        let isSplit = pictures["preview_diffuse"] != nil
        let body = isSplit ? color("preview_diffuse", "diffuseColor") + color("preview_specular", "specularColor") + ["int inputs:useSpecularWorkflow = 1"] : color("preview_color", "diffuseColor")
        let surface = (isSplit ? [] : lane("preview_orm", "metallic", 2)) + lane("preview_orm", "roughness", 1) + lane("preview_orm", "occlusion", 0)
        let coat = lane("preview_clearcoat", "clearcoat", 0) + lane("preview_clearcoat", "clearcoatRoughness", 1)
        let clear = lane("preview_opacity", "opacity", 0) + ["token inputs:opacityMode = \"\(found.range(.transmission, lane: 3).upperBound > 0 ? "transparent" : "presence")\""]
        let normal = pictures["preview_normal"]?.isMap == true ? ["normal3f inputs:normal.connect = <\(path)/preview_normal.outputs:rgb>"] : []
        let relief = pictures["preview_height"]?.isMap == true ? lane("preview_height", "displacement", 1) + ["token outputs:displacement"] : []
        let light = color("preview_emissive", "emissiveColor", " \(Self.light)")
        return .prim(
            "Shader", "Preview",
            attributes: ["uniform token info:id = \"UsdPreviewSurface\""] + body + surface + coat + clear + normal + relief + light + [
                "float inputs:ior = \(found.range(.specular_ior, lane: 0).upperBound)", "token outputs:surface"
            ])
    }

    private func texture(_ picture: MeasuredPicture) -> UsdPrim {
        let (scale, bias): (SIMD4<Float>, SIMD4<Float>) = picture.picture.isWhole ? (SIMD4(2, 2, 2, 1), SIMD4(-1, -1, -1, 0)) : (picture.scale, picture.offset)
        let outputs = picture.picture.isColor || picture.picture.isWhole ? ["float3 outputs:rgb"] : ["r", "g", "b", "a"].map { lane in "float outputs:\(lane)" }
        return .prim(
            "Shader", picture.picture.suffix,
            attributes: [
                "uniform token info:id = \"UsdUVTexture\"", "asset inputs:file = @\(file(picture.picture.suffix))@", "token inputs:sourceColorSpace = \"\(picture.picture.isColor ? "sRGB" : "raw")\"",
                "float2 inputs:st.connect = <\(path)/Coordinates.outputs:result>", "token inputs:wrapS = \"\(domain.across.usd)\"", "token inputs:wrapT = \"\(domain.down.usd)\"",
                "float4 inputs:scale = \(scale.usd)", "float4 inputs:bias = \(bias.usd)"
            ] + outputs)
    }

    private var material: UsdPrim {
        let maps = pictures.values.filter(\.isMap).sorted { one, other in one.picture.suffix < other.picture.suffix }
        let coordinates = UsdPrim.prim(
            "Shader", "Coordinates", attributes: ["uniform token info:id = \"UsdPrimvarReader_float2\"", "string inputs:varname = \"st\"", "float2 outputs:result"])
        let relief = pictures["preview_height"]?.isMap == true ? ["token outputs:displacement.connect = <\(path)/Preview.outputs:displacement>"] : []
        let held = notes.map { key, text in "string \"\(key)\" = \"\(text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\"" }.joined(separator: "; ")
        return .prim(
            "Material", identifier, metadata: ["customData = { dictionary material = { \(held) } }"], attributes: ["token outputs:surface.connect = <\(path)/Preview.outputs:surface>"] + relief,
            children: [preview] + (maps.isEmpty ? [] : [coordinates]) + maps.map(texture))
    }

    // --- [LAYER]

    private func surface(_ vertices: ShapeVertices) -> UsdPrim {
        let (least, most) = (vertices.positions.reduce(vertices.positions[0], simd_min), vertices.positions.reduce(vertices.positions[0], simd_max))
        return .prim(
            "Mesh", "Surface", metadata: ["prepend apiSchemas = [\"MaterialBindingAPI\"]"],
            attributes: [
                "uniform bool doubleSided = 1", "float3[] extent = [\(least.usd), \(most.usd)]", "int[] faceVertexCounts = [\([String](repeating: "3", count: vertices.triangles.count / 3).joined(separator: ", "))]",
                "int[] faceVertexIndices = [\(vertices.triangles.map(\.description).joined(separator: ", "))]", "rel material:binding = <\(path)>",
                "normal3f[] normals = [\(vertices.normals.map(\.usd).joined(separator: ", "))] (interpolation = \"vertex\")", "point3f[] points = [\(vertices.positions.map(\.usd).joined(separator: ", "))]",
                "texCoord2f[] primvars:st = [\(vertices.coordinates.map(\.usd).joined(separator: ", "))] (interpolation = \"vertex\")", "uniform token subdivisionScheme = \"none\""
            ])
    }

    var layer: String {
        let root =
            vertices.map { vertices in
                UsdPrim.prim("Xform", identifier, metadata: ["kind = \"component\""], children: [.prim("Scope", "Materials", children: [material]), surface(vertices)])
            } ?? material
        return "#usda 1.0\n(\n    defaultPrim = \"\(identifier)\"\n    metersPerUnit = 1\n    upAxis = \"Y\"\n)\n\n\(root.text())"
    }
}

extension SIMD where Scalar == Float { fileprivate var usd: String { "(\(indices.map { lane in "\(self[lane])" }.joined(separator: ", ")))" } }

extension metal_wrap_mode_code {
    fileprivate var usd: String {
        switch self {
        case .periodic: "repeat"
        case .mirror: "mirror"
        case .clamp: "clamp"
        case .black: "black"
        }
    }
}

// --- [PACKAGE] -------------------------------------------------------------------------

private struct UsdPackage {
    private var files = Data()
    private var directory = Data()
    private var count: UInt16 = 0

    mutating func add(_ name: String, _ data: Data) {
        let (title, start, size) = (Data(name.utf8), files.count, UInt32(data.count))
        let check = UInt32(truncatingIfNeeded: unsafe crc32(0, Array(data), uInt(data.count)))
        let filling = (64 - (start + 34 + title.count) % 64) % 64 + 4
        let facts = Self.joined([Data(count: 4), UInt16(0x21).stored, check.stored, size.stored, size.stored, UInt16(title.count).stored])
        let version = UInt16(20).stored
        files += Self.joined([
            UInt32(0x0403_4B50).stored, version, Data(count: 2), facts, UInt16(filling).stored, title, UInt16(0x1986).stored, UInt16(filling - 4).stored, Data(count: filling - 4), data
        ])
        directory += Self.joined([UInt32(0x0201_4B50).stored, version, version, Data(count: 2), facts, Data(count: 12), UInt32(start).stored, title])
        count += 1
    }

    var data: Data {
        Self.joined([
            files, directory, UInt32(0x0605_4B50).stored, Data(count: 4), count.stored, count.stored, UInt32(directory.count).stored, UInt32(files.count).stored, Data(count: 2)
        ])
    }

    private static func joined(_ parts: [Data]) -> Data { parts.reduce(into: Data()) { held, part in held.append(part) } }
}

extension FixedWidthInteger { fileprivate var stored: Data { withUnsafeBytes(of: littleEndian) { bytes in unsafe Data(bytes) } } }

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
        let pictures = try await measured(ExchangePicture.usd(index: found.range(.specular_ior, lane: 0).upperBound, isSplit: isSplit))
        let images = try await encoded(pictures.values, progress: progress).sorted { one, other in one.key < other.key }
        let asset = UsdAsset(
            name: url.deletingPathExtension().lastPathComponent, pictures: pictures, found: found, domain: domain, vertices: vertices, notes: found.fields(over: domain, white: nil))
        let layer = Data(asset.layer.utf8)
        let beside = images.map { suffix, data in (name: asset.file(suffix), data: data) }
        let folder = url.deletingLastPathComponent()
        let files: [(url: URL, data: Data)] =
            switch url.pathExtension.lowercased() {
            case "usdz":
                [(url, ([(name: "\(asset.name).usda", data: layer)] + beside).reduce(into: UsdPackage()) { package, file in package.add(file.name, file.data) }.data)]
            default: [(url, layer)] + beside.map { file in (folder.appending(component: file.name), file.data) }
            }
        return try files.map { file throws(RenderingError) in
            try RenderingError.bridging(as: { .exportFailed($0) }) { try file.data.write(to: file.url, options: .atomic) }
            return file.url
        }
    }
}
