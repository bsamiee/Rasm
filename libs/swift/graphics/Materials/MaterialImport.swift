internal import Concurrency
public import Foundation
internal import Imaging
public import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
public import Rendering
public import ShadingLayout
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialImport: Sendable {
    public enum Surface: Sendable {
        case maps(MaterialMaps)
        case design(MaterialDesign)
    }

    public let name: String
    public let surface: Surface
    public let extent: SIMD2<Float>
    public let across: metal_wrap_mode_code
    public let down: metal_wrap_mode_code
    public let isUnwrapped: Bool
    public let unread: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @concurrent public func materials(
        contentsOf url: URL, spanning width: Float = 1, relief: Float? = nil, unpackingTo folder: URL? = nil, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> [MaterialImport] {
        let kind = url.pathExtension.lowercased()
        let exchange = kind == "exr" ? Result { () throws(RenderingError) in try OpenEXRSource(contentsOf: url) } : nil
        switch exchange {
        case .success(let source)? where source.file.attributes.keys.contains(where: { name in name.hasPrefix("material:") }): return [try await maps(of: source, at: url, progress: progress)]
        case .success, .failure, nil:
            let (surfaces, pictures) = try surfaces(contentsOf: url, as: kind, spanning: width, relief: relief, unpackingTo: folder)
            _ = try surfaces.isEmpty ? exchange?.get() : nil
            try RenderingError.require(!surfaces.isEmpty, .requiredInput)
            return try await surfaces.concurrentMap { surface async throws(RenderingError) in
                let (record, extent, edges, unread) = try SurfaceReading(pictures: pictures, surface: surface, width: width).material()
                let design = try await MaterialDesign(Material(record), in: self)
                return MaterialImport(
                    name: surface.name, surface: .design(design), extent: extent, across: edges.0, down: edges.1, isUnwrapped: surface.statement["material:texcoord"] != nil,
                    unread: unread + self.lost(from: surface.statement))
            }
        }
    }

    private func surfaces(
        contentsOf url: URL, as kind: String, spanning width: Float, relief: Float?, unpackingTo folder: URL?
    ) throws(RenderingError) -> (surfaces: [PictureSurface], pictures: PictureFolder) {
        let beside = PictureFolder(folder: url.deletingLastPathComponent(), unpacked: folder)
        func read<Value>(_ body: () throws(any Error) -> Value) throws(RenderingError) -> Value { try RenderingError.bridging(as: { _ in .unreadable(url, as: "a material document") }, body) }
        func packed() throws(any Error) -> PictureFolder { PictureFolder(folder: beside.folder, held: try Data(contentsOf: url, options: .mappedIfSafe).entries, unpacked: folder) }
        switch kind {
        case "mtlx": return (try read { try MaterialXDocument.surfaces(of: Data(contentsOf: url)) }, beside)
        case "gltf", "glb":
            let source = try read { try GltfSource(contentsOf: url) }
            return (source.surfaces, PictureFolder(folder: beside.folder, held: source.held, unpacked: folder))
        case "usd", "usda", "usdc", "usdz":
            let pictures = try read { try kind == "usdz" ? packed() : beside }
            return (try read { try UsdSource(contentsOf: url).surfaces }, pictures)
        case "zip":
            let pictures = try read { try packed() }
            return (try TextureSet(library: self, pictures: pictures, width: width, relief: relief).surfaces(of: pictures.held.keys.filter(\.isPicture).sorted()), pictures)
        case _:
            let held = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])?.compactMap { file in file as? URL } ?? []
            let pictures = PictureFolder(folder: held.isEmpty ? beside.folder : url, unpacked: folder)
            let names = (held.isEmpty ? [url] : held).map { file in file.path(percentEncoded: false) }.filter(\.isPicture).sorted()
            return (try TextureSet(library: self, pictures: pictures, width: width, relief: relief).surfaces(of: names), pictures)
        }
    }

    private func lost(from statement: [String: String]) -> [String] {
        let carried: Set<material_property> = [
            .base, .conductor, .conductor_weight, .specular, .specular_roughness, .specular_ior, .geometry_opacity, .transmission, .transmission_depth, .coat, .coat_roughness, .fuzz, .fuzz_roughness,
            .emission, .thin_film_weight, .thin_film_thickness, .thin_film_ior, .slope, .height, .coat_height, .visibility, .coverage
        ]
        let stated = statement["material:texel"].flatMap { text in try? JSONDecoder().decode([String: [Float]].self, from: Data(text.utf8)) } ?? [:]
        return channels.values.filter { channel in
            !carried.contains(channel.property) && stated[channel.exchange].map { lanes in zip(0..<channel.lanes, lanes).contains { lane, value in value != channel.unformed[lane] } } ?? false
        }.map(\.name)
    }

    // --- [MAPS]

    private func maps(of source: OpenEXRSource, at url: URL, progress: (@Sendable (Double) async -> Void)?) async throws(RenderingError) -> MaterialImport {
        let (file, attributes) = (source.file, source.file.attributes)
        let stored = Dictionary(uniqueKeysWithValues: channels.values.filter(\.isStored).map { channel in (channel.exchange, channel) })
        func stated<Value: Decodable>(_ name: String, as type: [String: Value].Type) throws(RenderingError) -> [String: Value] {
            try attributes[name].map { text throws(RenderingError) in
                try RenderingError.bridging(as: { _ in .unreadable(url, as: "a material document") }) { try JSONDecoder().decode(type, from: Data(text.utf8)) }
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
            return stored[String(address[..<split])].flatMap { channel in lane < channel.lanes ? (place: Int(channel.property.rawValue) + lane, value: value) : nil }
        }
        let uniform = material_texel_unformed().setting(wholes + lanes)
        let layers = file.layers.map { layer in stored[layer.name].map { channel in (first: Int(channel.property.rawValue), count: min(channel.lanes, layer.channels.count)) } }
        let mask = layers.compactMap(\.self).flatMap { layer in (0..<layer.count).map { lane in (layer.first + lane) / 4 } }.reduce(UInt64(0)) { held, row in held | 1 << UInt64(row) }
        let texel = attributes["material:texel-meters"].flatMap { text in Float(text) } ?? 0
        let unread = zip(file.layers, layers).filter { _, place in place == nil }.map { layer, _ in layer.name }
        let edges = (attributes["material:uaddressmode"].flatMap(metal_wrap_mode_code.init(address:)), attributes["material:vaddressmode"].flatMap(metal_wrap_mode_code.init(address:)))
        try RenderingError.require(mask != 0 || !whole.isEmpty, .requiredInput)

        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.storageMode) = (.type2DArray, .rgba32Float, .shared)
        (descriptor.width, descriptor.height, descriptor.arrayLength) = (file.width, file.height, max(1, mask.nonzeroBitCount))
        let texture = try device.texture(descriptor)
        let rows = (0..<UInt64.bitWidth).filter { row in mask >> UInt64(row) & 1 == 1 }
        try await source.read { lines, values async throws(RenderingError) in
            rows.enumerated().forEach { slice, row in
                let held = SIMD4<Float>((0..<4).map { lane in uniform.float(at: 4 * row + lane) })
                let given = zip(layers, values).flatMap { place, values in
                    place.map { place in (0..<place.count).filter { lane in (place.first + lane) / 4 == row }.map { lane in (from: lane, to: (place.first + lane) % 4, values: values) } } ?? []
                }
                let texels = (0..<lines.count * file.width).map { texel in given.reduce(into: held) { held, lane in held[lane.to] = lane.values[texel][lane.from] } }
                unsafe texture.replace(
                    region: MTLRegionMake2D(0, lines.lowerBound, file.width, lines.count), mipmapLevel: 0, slice: slice, withBytes: texels,
                    bytesPerRow: file.width * MemoryLayout<SIMD4<Float>>.stride, bytesPerImage: 0)
            }
            await progress?(Double(lines.upperBound) / Double(file.height))
        }
        let maps = mask == 0
            ? MaterialMaps(uniform: uniform, extent: SIMD2(Float(file.width), Float(file.height)) * texel) : MaterialMaps(rows: texture, texel: texel, rowMask: mask, uniform: uniform)
        return MaterialImport(
            name: url.deletingPathExtension().lastPathComponent, surface: .maps(maps), extent: maps.extent, across: edges.0 ?? .periodic, down: edges.1 ?? .periodic,
            isUnwrapped: attributes["material:texcoord"] != nil, unread: unread)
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

// --- [ARCHIVES] ------------------------------------------------------------------------

extension String { fileprivate var isPicture: Bool { UTType(filenameExtension: URL(filePath: self).pathExtension)?.conforms(to: .image) == true && !URL(filePath: self).lastPathComponent.hasPrefix("._") } }

extension Data {
    fileprivate var entries: [String: Data] {
        func number<Number: FixedWidthInteger>(_ place: Int, _: Number.Type) -> Int {
            place + MemoryLayout<Number>.size <= count ? Int(truncatingIfNeeded: withUnsafeBytes { bytes in unsafe Number(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: Number.self)) }) : 0
        }
        func part(_ start: Int, _ length: Int) -> Data { start + length <= count ? subdata(in: startIndex + start..<startIndex + start + length) : Data() }
        let end = range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards).map { found in found.lowerBound - startIndex } ?? count
        let rows = sequence(state: number(end + 16, UInt32.self)) { place -> (name: String, data: Data)? in
            switch number(place, UInt32.self) == 0x0201_4B50 {
            case false: return nil
            case true:
                let (method, size, start) = (number(place + 10, UInt16.self), number(place + 20, UInt32.self), number(place + 42, UInt32.self))
                let (title, extra, note) = (number(place + 28, UInt16.self), number(place + 30, UInt16.self), number(place + 32, UInt16.self))
                let name = String(decoding: part(place + 46, title), as: UTF8.self)
                let packed = part(start + 30 + number(start + 26, UInt16.self) + number(start + 28, UInt16.self), size)
                place += 46 + title + extra + note
                return (name, method == 0 ? packed : (try? (packed as NSData).decompressed(using: .zlib) as Data) ?? Data())
            }
        }
        return Dictionary(rows.filter { row in !row.data.isEmpty }.map { row in (row.name, row.data) }) { first, _ in first }
    }
}
