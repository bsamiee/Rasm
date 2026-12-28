internal import Foundation
internal import Imaging
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import simd
internal import USDKit

// --- [TYPES] ---------------------------------------------------------------------------

private struct UsdScene {
    private static let kinds: [String: USDPrim.Attribute.ValueType] = ["float": .float, "color3": .color3f, "vector2": .float2, "vector3": .float3, "vector4": .float4, "normal3": .normal3f]

    let stage: USDStage
    let name: String

    init(_ stem: String) {
        name = stem.first.map { first in (first.isNumber ? "_" : "") + stem.identifier } ?? "Material"
        stage = USDStage(displayName: stem)
        (stage.upAxis, stage.metersPerUnit) = ("Y", 1)
    }

    // --- [LAYOUT]

    func lay(_ preview: SurfaceGraph, beside network: SurfaceGraph, on vertices: ShapeVertices?) throws(any Error) {
        let root = USDLayer.Path("/\(name)")
        switch vertices {
        case nil: stage.defaultPrim = try material(preview, beside: network, at: root)
        case let vertices?:
            let whole = stage.definePrim(at: root, type: "Xform")
            try whole.setMetadata("kind", value: USDToken("component"))
            let scope = stage.definePrim(at: root.appending(child: "Materials"), type: "Scope")
            let worn = try material(preview, beside: network, at: scope.path.appending(child: USDToken(name)))
            try surface(vertices, at: root.appending(child: "Surface"), wearing: worn)
            stage.defaultPrim = whole
        }
    }

    private func surface(_ vertices: ShapeVertices, at path: USDLayer.Path, wearing material: USDPrim) throws(any Error) {
        let mesh = stage.definePrim(at: path, type: "Mesh")
        func points(_ rows: [SIMD3<Float>]) -> USDArray<USDValue.Vec3f> { USDArray(rows.map(USDValue.Vec3f.init)) }
        mesh.state("doubleSided", true, as: .bool, .uniform)
        mesh.state("extent", points([vertices.bounds.least, vertices.bounds.most]), as: .float3.array)
        mesh.state("faceVertexCounts", USDArray([Int32](repeating: 3, count: vertices.triangles.count / 3)), as: .int32.array)
        mesh.state("faceVertexIndices", USDArray(vertices.triangles.map { index in Int32(index) }), as: .int32.array)
        mesh.state("points", points(vertices.positions), as: .point3f.array)
        try mesh.state("normals", points(vertices.normals), as: .normal3f.array).setMetadata("interpolation", value: USDToken("vertex"))
        try mesh.state("primvars:st", USDArray(vertices.coordinates.map(USDValue.Vec2f.init)), as: .textureCoordinate2f.array).setMetadata("interpolation", value: USDToken("vertex"))
        mesh.state("subdivisionScheme", USDToken("none"), as: .token, .uniform)
        try mesh.applyAPISchema("MaterialBindingAPI")
        mesh.makeRelationship(named: "material:binding", custom: false).targets = [material.path]
    }

    // --- [MATERIAL]

    private func material(_ preview: SurfaceGraph, beside network: SurfaceGraph, at path: USDLayer.Path) throws(any Error) -> USDPrim {
        let material = stage.definePrim(at: path, type: "Material")
        material.setCustomDataByKey("material", value: USDValue(network.statement.json))
        stage.rootLayer.setField(at: path, name: "apiSchemas", value: USDLayer.ListOperation<USDToken>(prependedItems: ["MaterialXConfigAPI"], appendedItems: [], deletedItems: []))
        material.state("config:mtlx:version", "1.39", as: .string, .uniform)
        try lay(preview, at: path, on: material, "outputs:")
        try lay(network, at: stage.definePrim(at: path.appending(child: "OpenPBR"), type: "NodeGraph").path, on: material, "outputs:mtlx:")
        return material
    }

    private func lay(_ graph: SurfaceGraph, at scope: USDLayer.Path, on material: USDPrim, _ outputs: String) throws(any Error) {
        let shaders = graph.nodes.map { title, node in
            let shader = stage.definePrim(at: scope.appending(child: USDToken(title)), type: "Shader")
            shader.state("info:id", USDToken(node.definition), as: .token, .uniform)
            return (shader: shader, node: node)
        }
        try shaders.forEach { shader, node in try node.inputs.forEach { name, value in try state(value, as: name, of: node, on: shader, in: scope) } }
        [("surface", graph.surface), ("displacement", graph.displacement)].forEach { name, value in value?.link.map { link in _ = connect(material, "\(outputs)\(name)", to: link, in: scope) } }
    }

    // --- [VALUES]

    @discardableResult private func connect(_ prim: USDPrim, _ name: String, to link: SurfaceGraph.Link, in scope: USDLayer.Path) -> USDPrim.Attribute {
        let (output, kind) = (USDToken("outputs:\(link.outlet ?? "out")"), Self.kinds[link.type] ?? .token)
        let source = scope.appending(child: USDToken(link.node))
        stage.prim(at: source).makeAttribute(named: output, as: link.outlet == "rgb" ? .float3 : kind, custom: false)
        let attribute = prim.makeAttribute(named: USDToken(name), as: kind, custom: false)
        attribute.connections = [source.appending(property: output)]
        return attribute
    }

    private func state(_ value: SurfaceGraph.Value, as name: String, of node: SurfaceGraph.Node, on shader: USDPrim, in scope: USDLayer.Path) throws(any Error) {
        let port = "inputs:\(name)"
        let isToken = node.category.hasPrefix("Usd") && name != "varname"
        let attribute =
            switch value {
            case .number(let value), .length(let value): shader.state(port, value, as: .float)
            case .integer(let value): shader.state(port, Int32(value), as: .int32)
            case .flag(let value): shader.state(port, value, as: .bool)
            case .color(let value): shader.state(port, USDValue.Vec3f(value), as: .color3f)
            case .vector(let value): shader.state(port, USDValue.Vec3f(value), as: .float3)
            case .pair(let value), .size(let value): shader.state(port, USDValue.Vec2f(value), as: .float2)
            case .lanes(let value): shader.state(port, USDValue.Vec4f(value), as: .float4)
            case .text(let value): isToken ? shader.state(port, USDToken(value), as: .token) : shader.state(port, value, as: .string)
            case .file(let value, _): shader.state(port, USDLayer.AssetPath("./\(value)"), as: .asset)
            case .link(let link): connect(shader, port, to: link, in: scope)
            }
        switch (value, name) {
        case (.file(_, let space?), _): try attribute.setMetadata("colorSpace", value: USDToken(space))
        case (.length, _) where node.type == "surfaceshader": attribute.setCustomDataByKey("unit", value: USDValue("centimeter"))
        case (_, "emission_luminance"), (_, "emissiveColor"): attribute.setCustomDataByKey("candela_per_square_meter", value: USDValue(Double(1)))
        case (_, _): ()
        }
    }
}

extension USDPrim {
    @discardableResult fileprivate func state(
        _ name: String, _ value: some USDPrim.Attribute.Value, as type: USDPrim.Attribute.ValueType, _ variability: USDPrim.Property.Variability = .varying
    ) -> USDPrim.Attribute {
        let attribute = makeAttribute(named: USDToken(name), as: type, custom: false, variability: variability)
        attribute.setValue(value)
        return attribute
    }
}

// --- [GRAPHS] --------------------------------------------------------------------------

extension SurfaceGraph {
    fileprivate init(preview pictures: [String: MeasuredPicture], named stem: String, found: MaterialFindings, over domain: MaterialProgram.Domain) {
        self.init(stem)
        let maps = pictures.values.filter(\.isMap).sorted { one, other in one.picture.suffix < other.picture.suffix }
        let chart = maps.isEmpty ? nil : add("Coordinates", "UsdPrimvarReader_float2", "vector2", ["varname": .text("st")])
        maps.forEach { map in
            let picture = map.picture
            let (scale, bias): (SIMD4<Float>, SIMD4<Float>) = picture.isWhole ? (SIMD4(2, 2, 2, 1), SIMD4(-1, -1, -1, 0)) : (map.scale, map.offset)
            let inputs: OrderedDictionary<String, Value?> = [
                "file": .file(map.file(of: stem).name), "sourceColorSpace": .text(picture.isColor ? "sRGB" : "raw"), "st": chart?.outlet("result", "vector2"), "wrapS": .text(domain.across.names.usd),
                "wrapT": .text(domain.down.names.usd), "scale": .lanes(scale), "bias": .lanes(bias)
            ]
            add(picture.suffix, "UsdUVTexture", "vector4", inputs.compactMapValues(\.self))
        }
        func map(_ suffix: String, _ outlet: String, _ type: String) -> Value { .link(Link(node: suffix, type: type, outlet: outlet)) }
        func color(_ suffix: String) -> Value? {
            pictures[suffix].map { picture in picture.isColorful ? map(suffix, "rgb", "color3") : .color(picture.picture.colors == .peak ? picture.color : simd_clamp(picture.color, .zero, .one)) }
        }
        func lane(_ suffix: String, _ lane: Int) -> Value? { pictures[suffix].map { picture in picture.varies(lane) ? map(suffix, ["r", "g", "b", "a"][lane], "float") : .number(picture.most[lane]) } }
        let (isRaised, isSplit) = (pictures["preview_height"]?.isMap == true, pictures["preview_diffuse"] != nil)
        let normal = pictures["preview_normal"]?.isMap == true ? map("preview_normal", "rgb", "normal3") : nil
        let mode = found.range(.transmission, lane: 3).upperBound > 0 ? "transparent" : "presence"
        let inputs: OrderedDictionary<String, Value?> = [
            "diffuseColor": color(isSplit ? "preview_diffuse" : "preview_color"), "specularColor": color("preview_specular"), "useSpecularWorkflow": isSplit ? .integer(1) : nil,
            "metallic": isSplit ? nil : lane("preview_orm", 2), "roughness": lane("preview_orm", 1), "occlusion": lane("preview_orm", 0), "opacity": lane("preview_opacity", 0),
            "clearcoat": lane("preview_clearcoat", 0), "clearcoatRoughness": lane("preview_clearcoat", 1), "normal": normal,
            "displacement": isRaised ? lane("preview_height", 1) : nil, "emissiveColor": color("preview_emissive"),
            "opacityMode": .text(mode), "ior": .number(found.range(.specular_ior, lane: 0).upperBound)
        ]
        let shader = add("Preview", "UsdPreviewSurface", "surfaceshader", inputs.compactMapValues(\.self))
        (surface, displacement) = (shader.outlet("surface", "surfaceshader"), isRaised ? shader.outlet("displacement", "displacementshader") : nil)
    }

    fileprivate var inCentimeters: Self {
        var graph = self
        nodes.filter { _, node in node.type == "surfaceshader" }.forEach { title, node in
            let lengths = node.inputs.filter { name, _ in ["transmission_depth", "subsurface_radius"].contains(name) }.map { name, value -> (String, Value) in
                switch value {
                case .length(let meters), .number(let meters): (name, .length(meters * 100))
                case .link: (name, graph.scaled("\(title)_\(name)", value, by: .number(100)))
                case .integer, .flag, .color, .vector, .pair, .lanes, .size, .text, .file: (name, value)
                }
            }
            graph.nodes[title] = Node(node.category, node.type, node.inputs.merging(lengths) { _, length in length })
        }
        return graph
    }
}

// --- [PICTURES] ------------------------------------------------------------------------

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
            .init(suffix: "preview_height", isDeep: true, second: .span) { point in SIMD4(0, point.height, 0, 1) },
            .init(suffix: "emission", isWritten: false) { point in SIMD4(SIMD3(point.emission).max(), 0, 0, 1) }
        ]
        return (isSplit ? parted : joined) + shared
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {
    func writeUsd(to url: URL, on vertices: ShapeVertices?, from found: MaterialFindings, progress: (@Sendable (Double) async -> Void)?) async throws(RenderingError) -> [URL] {
        let isSplit = found.range(.coat, lane: 3).upperBound > 0 || found.meets(.mixed, .base) || found.mattering.contains(.specular) || found.meets(.varies, .specular_ior)
        let shown = try await measured(ExchangePicture.usd(index: found.range(.specular_ior, lane: 0).upperBound, isSplit: isSplit), within: found.measure)
        let stem = url.stem
        let (network, pictures, lower) = try await openPbr(named: stem, from: found, isSized: false)
        let maps = shown.values.filter(\.isMap)
        let isPacked = url.pathExtension.lowercased() == "usdz"
        func half(from start: Double) -> (@Sendable (Double) async -> Void)? { progress.map { report in { share in await report(start + share / 2) } } }
        return try await deliver(to: url.deletingLastPathComponent()) { staging async throws(RenderingError) in
            try await write(maps.map { map in (map.file(of: stem), map.picture.pack) }, to: staging, within: found.measure, progress: half(from: 0), material_exchanged)
            try await write(pictures, to: staging, within: found.measure, progress: half(from: 0.5), lower)
            try RenderingError.bridging(as: RenderingError.unwritten) {
                let scene = UsdScene(stem)
                try scene.lay(SurfaceGraph(preview: shown, named: stem, found: found, over: domain), beside: network.inCentimeters, on: vertices)
                let file = staging.appending(component: isPacked ? "\(stem).usdc" : url.lastPathComponent)
                try scene.stage.rootLayer.export(to: file)
                try (isPacked ? [file] : []).forEach { file in try USDStage.open(file).exportPackage(to: staging.appending(component: url.lastPathComponent)) }
            }
            let files: [[String]] = [[url.lastPathComponent], maps.map { map in map.file(of: stem).name }, pictures.map { picture in picture.file.name }]
            return isPacked ? files[0] : Array(files.joined())
        }
    }
}
