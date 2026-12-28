public import Foundation
internal import Imaging
public import MaterialsLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialImport: Sendable {
    public let maps: MaterialMaps
    public let across: metal_wrap_mode_code
    public let down: metal_wrap_mode_code
    public let unread: [String]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @concurrent public func material(contentsOf url: URL, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> MaterialImport {
        let source = try OpenEXRSource(contentsOf: url)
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
        return MaterialImport(maps: maps, across: edges.0 ?? .periodic, down: edges.1 ?? .periodic, unread: unread)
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
    fileprivate init?(address: String) {
        switch address {
        case "periodic": self = .periodic
        case "clamp": self = .clamp
        case "mirror": self = .mirror
        case "black", "constant": self = .transparentBlack
        default: return nil
        }
    }
}
