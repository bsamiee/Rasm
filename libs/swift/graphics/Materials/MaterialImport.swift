internal import Concurrency
public import Foundation
internal import Imaging
public import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
public import Rendering
public import ShadingLayout
internal import USDKit
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialImport: Identifiable, Sendable {
    public enum Surface: Sendable {
        case maps(MaterialMaps)
        case design(MaterialDesign)
        case refused(RenderingError)
    }

    public let address: String
    public let name: String
    public let surface: Surface
    public var color: SIMD4<Float>? = nil
    public var extent = SIMD2<Float>.zero
    public var across = metal_wrap_mode_code.periodic
    public var down = metal_wrap_mode_code.periodic
    public var isMeasured = false
    public var isUnwrapped = false
    public var unread: [String] = []

    public var id: String { address }
}

private struct Document: Sendable {
    let name: String
    let read: Result<(graphs: [SurfaceGraph], pictures: PictureFolder), RenderingError>
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @concurrent public func materials(
        contentsOf url: URL, spanning width: Float? = nil, relief: Float? = nil, unpackingTo folder: URL? = nil, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> [MaterialImport] {
        let isWhole = PictureFolder.isFolder(url) || url.lastPathComponent.fileType == "zip"
        let files = try PictureFolder(of: isWhole ? url : url.deletingLastPathComponent())
        let names = isWhole ? files.names : [url.lastPathComponent]
        let pictures = names.filter { name in name.fileType == "exr" }
        let read = await Array(pictures.enumerated()).concurrentMap(maxConcurrent: 1) { [self] place, name in
            await maps(name, in: files) { share in await progress?((Double(place) + share) / Double(pictures.count)) }
        }
        let own = read.compactMap(\.self)
        let order = ["mtlx", "gltf", "glb", "usdz", "usd", "usda", "usdc", "mtl"]
        let listed = order.flatMap { kind in names.filter { name in name.fileType == kind } }
        let documents = await listed.concurrentMap { name in Document(name: name, read: Result { () throws(RenderingError) in try files.surfaces(of: name) }) }
        let told = documents.reduce(into: (kept: [Document](), claimed: Set<String>())) { held, document in
            let named = Set(document.pictures)
            let isAnother = !named.isEmpty && named.isSubset(of: held.claimed)
            held.kept += isAnother ? [] : [document]
            held.claimed.formUnion(named)
        }
        let taken = told.claimed.union(own.map(\.address))
        let left = names.filter { name in name.isPicture && !taken.contains(files.place(of: name) ?? name) }
        let sets = await TextureSet(library: self, pictures: files, width: width ?? 1, relief: relief).surfaces(of: left)
        let opened = await told.kept.concurrentMap { [self] document async -> [MaterialImport] in
            switch document.read {
            case .success(let read): await materials(of: isWhole ? read.graphs.map { graph in graph.placed(in: document.name) } : read.graphs, in: read.pictures, spanning: width, unpackingTo: folder)
            case .failure(let error): [MaterialImport(address: document.name, name: document.name, surface: .refused(error))]
            }
        }
        let formed = await materials(of: sets, in: files, spanning: width, unpackingTo: folder)
        let all = own + opened.flatMap(\.self) + formed
        switch (all.first?.surface, all.count) {
        case (nil, _): throw .refused(RenderingError.Refusal(.absent, stating: "\(url.lastPathComponent) holds no material that is read here"))
        case (.refused(let error)?, 1): throw error.named(url.lastPathComponent)
        case (_, _): return all
        }
    }

    package func materials(of graphs: [SurfaceGraph], in pictures: PictureFolder, spanning width: Float? = nil, unpackingTo folder: URL? = nil) async -> [MaterialImport] {
        let pictures = pictures.unpacking(to: folder)
        let unpacked = Result { () throws(RenderingError) in try pictures.unpack(Set(graphs.flatMap(\.nodes.files))) }
        return await graphs.concurrentMap { [self] graph -> MaterialImport in
            let read = Result { () throws(RenderingError) in
                try unpacked.get()
                let reading = try SurfaceReading(graph, in: pictures, spanning: width ?? 1)
                return (reading: reading, design: try MaterialDesign(Material(reading.record), in: self))
            }
            return switch read {
            case .failure(let error): MaterialImport(address: graph.address, name: graph.name, surface: .refused(error.named(graph.name)), color: graph.color, unread: graph.unread)
            case .success(let (reading, design)):
                MaterialImport(
                    address: graph.address, name: graph.name, surface: .design(design), color: graph.color, extent: reading.extent, across: reading.across, down: reading.down,
                    isMeasured: width != nil || reading.isMeasured, isUnwrapped: graph.statement["material:texcoord"] != nil, unread: reading.unread + lost(from: graph))
            }
        }
    }

    private func lost(from graph: SurfaceGraph) -> [String] {
        let taken: Set<material_property> = [.conductor, .conductor_weight, .coat, .coat_ior, .coat_darkening, .slope, .height, .coat_height, .visibility, .coverage]
        let stated = graph.texel
        return channels.values.filter { channel in !taken.contains(channel.property) && SurfaceInput(rawValue: channel.exchange) == nil }.filter { channel in
            zip(0..<channel.lanes, stated[channel.exchange] ?? []).contains { lane, value in value != channel.unformed[lane] }
        }.map(\.name)
    }

    // --- [MAPS]

    private func maps(_ name: String, in files: PictureFolder, progress: @Sendable (Double) async -> Void) async -> MaterialImport? {
        let source = try? files.data(name).map { data throws(RenderingError) in try OpenEXRSource(data, named: name) }
        let isOwn = source?.file.attributes.keys.contains { name in name.hasPrefix("material:") } ?? false
        let address = files.place(of: name) ?? name
        switch (source, isOwn) {
        case (let source?, true):
            switch await Result(catching: { () async throws(RenderingError) in try await maps(of: source, named: name, at: address, progress: progress) }) {
            case .success(let material): return material
            case .failure(let error): return MaterialImport(address: address, name: name, surface: .refused(error.named(name)))
            }
        case (_, _): return nil
        }
    }

    private func maps(
        of source: OpenEXRSource, named name: String, at address: String, progress: @Sendable (Double) async -> Void
    ) async throws(RenderingError) -> MaterialImport {
        let (file, attributes) = (source.file, source.file.attributes)
        let stored = Dictionary(uniqueKeysWithValues: channels.values.filter(\.isStored).map { channel in (channel.exchange, channel) })
        func refusal(_ reason: RenderingError.Refusal.Reason, _ statement: String) -> RenderingError { .refused(RenderingError.Refusal(reason, stating: "\(name) \(statement)")) }
        func stated<Value: Decodable>(_ key: String, as type: [String: Value].Type) throws(RenderingError) -> [String: Value] {
            try attributes[key].map { text throws(RenderingError) in
                try RenderingError.bridging(as: { _ in refusal(.malformed, "states \(key) in a way that cannot be read") }) { try JSONDecoder().decode(type, from: Data(text.utf8)) }
            } ?? [:]
        }
        let whole = try stated("material:texel", as: [String: [Float]].self)
        let parts = try stated("material:components", as: [String: Float].self)
        let wholes = whole.flatMap { name, values in
            stored[name].map { channel in zip(0..<channel.lanes, values).map { lane, value in (place: Int(channel.property.rawValue) + lane, value: value) } } ?? []
        }
        let lanes = parts.compactMap { address, value in
            let split = address.lastIndex(of: ".") ?? address.endIndex
            let lane = Int(address[split...].dropFirst()) ?? 0
            return stored[String(address[..<split])].flatMap { channel in (0..<channel.lanes).contains(lane) ? (place: Int(channel.property.rawValue) + lane, value: value) : nil }
        }
        let uniform = material_texel_unformed().setting(wholes + lanes)
        let layers = file.layers.map { layer in
            stored[layer.name].map { channel in Int(channel.property.rawValue)..<Int(channel.property.rawValue) + min(channel.lanes, layer.channels.count) }
        }
        let taken = zip(layers.indices, layers).flatMap { layer, places in (places ?? 0..<0).enumerated().map { lane, place in (layer: layer, lane: lane, place: place) } }
        let mask = taken.reduce(UInt64(0)) { held, lane in held | 1 << UInt64(lane.place / 4) }
        let texel = attributes["material:texel-meters"].flatMap { text in Float(text) } ?? 0
        let unread = zip(file.layers, layers).filter { _, places in places == nil }.map { layer, _ in layer.name }
        let edges = (attributes["material:uaddressmode"].flatMap(metal_wrap_mode_code.init(address:)), attributes["material:vaddressmode"].flatMap(metal_wrap_mode_code.init(address:)))
        let (slices, side, most) = (max(1, mask.nonzeroBitCount), max(file.width, file.height), device.maximumTexture2DExtent)
        let bytes = Int128(file.width) * Int128(file.height) * Int128(slices * MemoryLayout<SIMD4<Float>>.size)
        switch (mask != 0 || !whole.isEmpty, side <= most, bytes <= Int128(PixelBudget.memory.bytes)) {
        case (false, _, _): throw refusal(.absent, "holds no property that is known here")
        case (_, false, _): throw refusal(.outside(1...Double(most)), "is \(side) pixels a side, and this GPU takes \(most)")
        case (_, _, false): throw refusal(.outside(0...Double(PixelBudget.memory.bytes)), "holds more than memory takes")
        case (true, true, true): ()
        }

        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.storageMode) = (.type2DArray, .rgba32Float, .shared)
        (descriptor.width, descriptor.height, descriptor.arrayLength) = (file.width, file.height, slices)
        let texture = try device.texture(descriptor)
        let rows = (0..<UInt64.bitWidth).filter { row in mask >> UInt64(row) & 1 == 1 }
        try await source.read { lines, values async throws(RenderingError) in
            rows.enumerated().forEach { slice, row in
                let held = SIMD4<Float>((0..<4).map { lane in uniform.float(at: 4 * row + lane) })
                let given = taken.filter { lane in lane.place / 4 == row }
                let texels = (0..<lines.count * file.width).map { texel in given.reduce(into: held) { held, lane in held[lane.place % 4] = values[lane.layer][texel][lane.lane] } }
                unsafe texture.replace(
                    region: MTLRegionMake2D(0, lines.lowerBound, file.width, lines.count), mipmapLevel: 0, slice: slice, withBytes: texels,
                    bytesPerRow: file.width * MemoryLayout<SIMD4<Float>>.stride, bytesPerImage: 0)
            }
            await progress(Double(lines.upperBound) / Double(file.height))
        }
        let maps = mask == 0
            ? MaterialMaps(uniform: uniform, extent: SIMD2(Float(file.width), Float(file.height)) * texel) : MaterialMaps(rows: texture, texel: texel, rowMask: mask, uniform: uniform)
        return MaterialImport(
            address: address, name: URL(filePath: name).deletingPathExtension().lastPathComponent, surface: .maps(maps), extent: maps.extent,
            across: edges.0 ?? .periodic, down: edges.1 ?? .periodic, isMeasured: texel > 0, isUnwrapped: attributes["material:texcoord"] != nil, unread: unread)
    }
}

extension material_texel {
    fileprivate func setting(_ lanes: [(place: Int, value: Float)]) -> Self {
        var texel = self
        withUnsafeMutableBytes(of: &texel) { bytes in lanes.forEach { lane in unsafe bytes.storeBytes(of: lane.value, toByteOffset: lane.place * MemoryLayout<Float>.stride, as: Float.self) } }
        return texel
    }
}

extension metal_wrap_mode_code {
    init?(address: String) {
        switch address {
        case "periodic", "repeat": self = .periodic
        case "clamp": self = .clamp
        case "mirror": self = .mirror
        case "black", "constant": self = .transparentBlack
        default: return nil
        }
    }
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension Document {
    var pictures: [String] {
        switch read {
        case .success(let read): read.graphs.flatMap(\.nodes.files).compactMap { name in read.pictures.place(of: name) }
        case .failure: []
        }
    }
}

extension PictureFolder {
    fileprivate func surfaces(of name: String) throws(RenderingError) -> (graphs: [SurfaceGraph], pictures: PictureFolder) {
        let (kind, folder) = (name.fileType, beside(name))
        func read<Value>(_ body: () throws(any Error) -> Value) throws(RenderingError) -> Value {
            try RenderingError.bridging(as: { error in .refused(RenderingError.Refusal(.malformed, stating: "\(name) cannot be read as a material: \(error.localizedDescription)")) }, body)
        }
        switch (kind, url(of: name)) {
        case ("usdz", let file?): return (try read { try SurfaceGraph.surfaces(in: USDStage.open(file)) }, try PictureFolder(of: file).titled(folder.title))
        case ("usd", let file?), ("usda", let file?), ("usdc", let file?): return (try read { try SurfaceGraph.surfaces(in: USDStage.open(file)) }, folder)
        case ("usdz", nil): throw .refused(RenderingError.Refusal(.unsupported, stating: "\(name) is an archive in an archive, so unpack the outer one first"))
        case (_, _):
            let data = try data(name) ?? Data()
            switch kind {
            case "mtlx": return (try read { try SurfaceGraph.surfaces(ofMaterialX: data) }, folder)
            case "mtl": return (SurfaceGraph.surfaces(ofMTL: String(decoding: data, as: UTF8.self)), folder)
            case "gltf", "glb":
                let document = try GltfDocument(data, named: name, in: folder)
                return (document.surfaces(), document.pictures)
            case _: return (try read { try SurfaceGraph.surfaces(in: USDStage(data, type: .usd)) }, folder)
            }
        }
    }
}
