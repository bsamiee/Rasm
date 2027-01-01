internal import Encoding
internal import Files
internal import Foundation
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import USDKit
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private struct UsdSample: Sendable {
    let preview: material_exchange
    let openPbr: material_texel
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {
    func writeUsd(
        to url: URL, on shape: MaterialShape?, from found: MaterialFindings, packaging options: USDStage.ExportOptions?, reporting report: BakeProgress?
    ) async throws(RenderingError) -> [URL] {
        let isTinted = found.mattering.contains { channel in channel.property == .specular }
        let isSplit = isTinted || found.range(.coat, lane: 3).upperBound > 0 || found.meets(.mixed, .base) || found.varies(.specular_ior)
        let preview = ExchangePicture.usd(index: found.range(.specular_ior).upperBound, isSplit: isSplit)
        let open = try OpenPbr<UsdSample>(found, isEmbedded: true) { sample, _ in sample.openPbr }
        let lower: @Sendable (material_texel) -> UsdSample = { [library, split = open.isSplit] texel in
            let daylight = library.daylight(texel.surface)
            return UsdSample(preview: material_exchanged(texel, daylight), openPbr: material_open_pbr(texel, split, daylight))
        }
        let reads = preview.map { picture in { @Sendable (sample: UsdSample) in picture.pack(sample.preview) } }
        let bounds = try await bounds(of: reads + open.reads, from: library.exchangedRows, within: found, reporting: report?.part(0, of: 2), lower)
        let (shown, measured) = preview.measured(with: bounds)
        let stem = url.stem
        let textures = measured.map { map in (file: map.file(of: stem), map: map) }
        let graph = SurfaceGraph(preview: shown, maps: textures, named: stem, found: found, over: domain)
        let (network, maps) = try open.resolved(bounds.dropFirst(preview.count), named: stem, over: domain)
        let pictures = textures.map { file, map in (file: file, read: { @Sendable (sample: UsdSample) in map.picture.pack(sample.preview) }) } + maps
        let vertices = try shape.map { shape throws(RenderingError) in try ShapeVertices(shape, over: domain, isOriented: true) }
        return try await delivered(to: url) { staging async throws(RenderingError) in
            try await write(pictures, to: staging, from: library.exchangedRows, within: found, reporting: report?.part(1, of: 2), lower)
            return try RenderingError.bridging(as: RenderingError.unwritten) {
                let document = staging.appending(component: url.lastPathComponent)
                let file = options == nil ? document : document.deletingPathExtension().appendingPathExtension(MaterialFormat.Container.usdc.rawValue)
                let stage = try USDStage.open(file.localPath, options: [.createNew])
                try stage.lay(graph, beside: network, on: vertices)
                try stage.save()
                switch options {
                case nil: return pictures.map(\.file.name)
                case let options?:
                    try stage.exportPackage(to: document, options: options)
                    return []
                }
            }
        }
    }
}

extension USDStage {
    fileprivate func lay(_ preview: SurfaceGraph, beside network: SurfaceGraph, on vertices: ShapeVertices?) throws(any Error) {
        (upAxis, metersPerUnit) = ("Y", 1)
        let stem = preview.name
        let name = USDToken.isValidIdentifier(stem) ? stem : stem.first.map { first in (first.isNumber ? "_" : "") + stem.identifier } ?? "Material"
        let root = USDLayer.Path.absoluteRoot.appending(child: USDToken(name))
        switch vertices {
        case nil: defaultPrim = try material(preview, beside: network, at: root)
        case let vertices?:
            let whole = definePrim(at: root, type: "Xform")
            try whole.setMetadata("kind", value: USDToken("component"))
            let scope = definePrim(at: root.appending(child: "Materials"), type: "Scope")
            let worn = try material(preview, beside: network, at: scope.path.appending(child: USDToken(name)))
            try surface(vertices, at: root.appending(child: "Surface"), wearing: worn)
            defaultPrim = whole
        }
    }

    private func surface(_ vertices: ShapeVertices, at path: USDLayer.Path, wearing material: USDPrim) throws(any Error) {
        let mesh = definePrim(at: path, type: "Mesh")
        func points(_ rows: [SIMD3<Float>]) -> USDArray<USDValue.Vec3f> { USDArray(rows.lazy.map(USDValue.Vec3f.init)) }
        try mesh.state("doubleSided", true, .uniform)
        let (least, most) = vertices.bounds
        try mesh.state("extent", points([least, most]))
        try mesh.state("faceVertexCounts", USDArray(repeatElement(Int32(3), count: vertices.triangles.count / 3)))
        _ = try Int32(whole: vertices.positions.count - 1, at: "faceVertexIndices")
        try mesh.state("faceVertexIndices", USDArray(vertices.triangles.lazy.map { vertex in Int32(vertex) }))
        try mesh.state("points", points(vertices.positions), as: .point3f.array)
        try mesh.state("normals", points(vertices.normals), as: .normal3f.array).setMetadata("interpolation", value: USDToken("vertex"))
        try mesh.state("primvars:st", USDArray(vertices.coordinates.lazy.map(USDValue.Vec2f.init)), as: .textureCoordinate2f.array).setMetadata("interpolation", value: USDToken("vertex"))
        try mesh.state("primvars:tangents", USDArray(vertices.tangents.lazy.map(USDValue.Vec4f.init))).setMetadata("interpolation", value: USDToken("vertex"))
        try mesh.state("subdivisionScheme", USDToken("none"), .uniform)
        try mesh.applyAPISchema("MaterialBindingAPI")
        mesh.makeRelationship(named: "material:binding", custom: false).targets = [material.path]
    }

    private func material(_ preview: SurfaceGraph, beside network: SurfaceGraph, at path: USDLayer.Path) throws(any Error) -> USDPrim {
        var material = definePrim(at: path, type: "Material")
        material.displayName = preview.name
        material.customData["material"] = network.statement.map { text in USDValue(text) }
        try material.applyAPISchema("MaterialXConfigAPI")
        try material.state("config:mtlx:version", SurfaceGraph.version, .uniform)
        try material.lay(preview)
        try definePrim(at: path.appending(child: "OpenPBR"), type: "NodeGraph").lay(network, exposing: material)
        return material
    }
}

extension USDPrim {
    fileprivate func lay(_ graph: SurfaceGraph, exposing material: USDPrim? = nil) throws(any Error) {
        try graph.nodes.forEach { title, node in
            let shader = stage.definePrim(at: path.appending(child: USDToken(title)), type: "Shader")
            try shader.state("info:id", USDToken(node.definition), .uniform)
            try node.inputs.forEach { name, value in
                let input = try shader.state("inputs:\(name)", value, in: path)
                switch value.unit {
                case .luminance?: input.setCustomDataByKey(USDToken(SurfaceGraph.Unit.luminance.rawValue), value: USDValue(Double(1)))
                case let unit?: input.setCustomDataByKey("unit", value: USDValue(unit.rawValue))
                case nil: ()
                }
            }
        }
        let outputs: OrderedDictionary<SurfaceGraph.Outlet, SurfaceGraph.Value?> = [.surface: graph.surface, .displacement: graph.displacement]
        try outputs.compactMapValues(\.self).forEach { outlet, value in
            let terminal = try state("outputs:\(outlet.rawValue)", value, in: path)
            material?.makeAttribute(named: USDToken("outputs:mtlx:\(outlet.rawValue)"), as: terminal.typeName, custom: false).connections = [terminal.path]
        }
    }

    private func state(_ name: String, _ value: SurfaceGraph.Value, in scope: USDLayer.Path) throws(any Error) -> USDPrim.Attribute {
        let key = USDToken(name)
        switch value {
        case .number(let value, _): return try state(key, value)
        case .integer(let value): return try state(key, Int32(whole: value, at: name))
        case .flag(let value): return try state(key, value)
        case .color(let value, _): return try state(key, USDValue.Vec3f(value), as: .color3f)
        case .vector(let value): return try state(key, USDValue.Vec3f(value))
        case .normal(let value): return try state(key, USDValue.Vec3f(value), as: .normal3f)
        case .pair(let value), .size(let value): return try state(key, USDValue.Vec2f(value))
        case .lanes(let value): return try state(key, USDValue.Vec4f(value))
        case .text(let value): return try state(key, value)
        case .token(let value): return try state(key, USDToken(value))
        case .file(let file, let space):
            let asset = try state(key, USDLayer.AssetPath("./\(file)"))
            let spec = try RenderingError.require(stage.rootLayer.attribute(at: asset.path), or: .unwritten(nil))
            spec.colorSpace = space.map { name in USDToken(name) }
            return asset
        case .link(let node, let type, let outlet, _):
            let source = stage.prim(at: scope.appending(child: USDToken(node)))
            let output = source.makeAttribute(named: USDToken("outputs:\(outlet.rawValue)"), as: outlet == .rgb ? .float3 : type.usd, custom: false)
            let port = makeAttribute(named: key, as: type.usd, custom: false)
            port.connections = [output.path]
            return port
        }
    }

    @discardableResult fileprivate func state<Value: USDPrim.Attribute.Value>(
        _ name: USDToken, _ value: Value, _ variability: USDPrim.Property.Variability = .varying, as type: USDPrim.Attribute.ValueType = Value.valueType
    ) throws(RenderingError) -> USDPrim.Attribute {
        let attribute = makeAttribute(named: name, as: type, custom: false, variability: variability)
        try RenderingError.require(attribute.setValue(value), .unwritten(nil))
        return attribute
    }
}

extension SurfaceGraph.Port {
    fileprivate var usd: USDPrim.Attribute.ValueType {
        switch self {
        case .float: .float
        case .integer: .int32
        case .boolean: .bool
        case .color3: .color3f
        case .vector2: .float2
        case .vector3: .float3
        case .vector4: .float4
        case .normal3: .normal3f
        case .string: .string
        case .filename: .asset
        case .surface, .displacement, .token: .token
        }
    }
}

extension SurfaceGraph {
    fileprivate init(preview pictures: [String: MeasuredPicture], maps: [(file: PictureFile, map: MeasuredPicture)], named stem: String, found: MaterialFindings, over domain: MaterialProgram.Domain) {
        self.init(stem)
        let chart = maps.isEmpty ? nil : add("Coordinates", .coordinates, .vector2, ["varname": .text("st")], outlet: .result)
        maps.forEach { file, map in
            let picture = map.picture
            let (scale, bias): (SIMD4<Float>, SIMD4<Float>) = picture.isWhole ? (SIMD4(2, 2, 2, 1), SIMD4(-1, -1, -1, 0)) : (map.scale, map.offset)
            let inputs: OrderedDictionary<String, Value?> = [
                "file": .file(file.name), "sourceColorSpace": .token(picture.isColor ? "sRGB" : "raw"), "st": chart, "wrapS": .token(domain.across.names.usd), "wrapT": .token(domain.down.names.usd),
                "scale": .lanes(scale), "bias": .lanes(bias)
            ]
            add(picture.suffix, .texture, .vector4, inputs.compactMapValues(\.self))
        }
        func color(_ suffix: String, unit: SurfaceGraph.Unit? = nil) -> Value? {
            pictures[suffix].map { picture in
                let rgb = picture.picture.colors == .peak ? picture.color : simd_clamp(picture.color, .zero, .one)
                return picture.isColorful ? .link(suffix, .color3, .rgb, unit: unit) : .color(rgb, unit: unit)
            }
        }
        func lane(_ suffix: String, _ lane: Int) -> Value? { pictures[suffix].map { picture in picture.varies(lane) ? .link(suffix, .float, [.r, .g, .b, .a][lane]) : .number(picture.most[lane]) } }
        let (relief, isSplit) = (pictures["preview_height"].flatMap { height in height.isMap || height.most.y != 0 ? lane("preview_height", 1) : nil }, pictures["preview_diffuse"] != nil)
        let normal: Value? =
            switch pictures["preview_normal"] {
            case let normal? where normal.isMap: .link("preview_normal", .normal3, .rgb)
            case let normal? where normal.most != ExchangePicture.level: .normal(normal.turned)
            case _: nil
            }
        let mode = found.range(.transmission, lane: 3).upperBound > 0 ? "transparent" : "presence"
        let inputs: OrderedDictionary<String, Value?> = [
            "diffuseColor": color(isSplit ? "preview_diffuse" : "preview_color"), "specularColor": color("preview_specular"), "useSpecularWorkflow": isSplit ? .integer(1) : nil,
            "metallic": isSplit ? nil : lane("preview_orm", 2), "roughness": lane("preview_orm", 1), "occlusion": lane("preview_orm", 0), "opacity": lane("preview_opacity", 0),
            "clearcoat": lane("preview_clearcoat", 0), "clearcoatRoughness": lane("preview_clearcoat", 1), "normal": normal, "displacement": relief,
            "emissiveColor": color("preview_emissive", unit: .luminance), "opacityMode": .token(mode), "ior": .number(found.range(.specular_ior).upperBound)
        ]
        surface = add("Preview", .preview, .surface, inputs.compactMapValues(\.self), outlet: .surface)
        displacement = relief.map { _ in .link("Preview", .displacement, .displacement) }
    }
}

extension ExchangePicture {
    fileprivate static func usd(index: Float, isSplit: Bool) -> [Self] {
        let parted: [Self] = [
            .init(suffix: "preview_diffuse", isColor: true) { point in SIMD4(SIMD3(point.matte) * (1 - point.metalness), 1) },
            .init(suffix: "preview_specular", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.reflectance), SIMD3(point.metal), SIMD3(repeating: point.metalness)), 1) }
        ]
        let joined: [Self] = [.init(suffix: "preview_color", isColor: true) { point in SIMD4(simd_mix(SIMD3(point.matte), SIMD3(point.metal), SIMD3(repeating: point.metalness)), 1) }]
        let shared: [Self] = [
            .init(suffix: "preview_orm") { point in SIMD4(point.visibility, point.roughness, point.metalness, 1) },
            .init(suffix: "preview_normal", isWhole: true) { point in Self.facing(point.slope) },
            .init(suffix: "preview_opacity") { point in SIMD4(point.opacity * (1 - point.transmission * (1 - point.metalness)), 0, 0, 1) },
            .init(suffix: "preview_emissive", isColor: true, colors: .peak, weight: ("emission", 0)) { point in SIMD4(SIMD3(point.emission), 1) },
            .init(suffix: "preview_clearcoat", weight: ("preview_clearcoat", 0)) { point in SIMD4(shading_surface_coat_cover(point.coat, point.coat_index, index), point.coat_roughness, 0, 1) },
            .relief("preview_height"), .init(suffix: "emission", isWritten: false) { point in SIMD4(SIMD3(point.emission).max(), 0, 0, 1) }
        ]
        return (isSplit ? parted : joined) + shared
    }
}
