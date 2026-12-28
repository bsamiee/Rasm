internal import AsyncAlgorithms
internal import Concurrency
public import Foundation
internal import Imaging
internal import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct PropertyBand {
    let lines: Range<Int>
    let width: Int
    let values: [material_property: [SIMD4<Float>]]
}

public enum MaterialFormat: CaseIterable, Sendable {
    case gltf
    case usd
    case materialX
    case properties

    public var extensions: [String] {
        switch self {
        case .gltf: ["glb", "gltf"]
        case .usd: ["usdz", "usda", "usdc"]
        case .materialX: ["mtlx"]
        case .properties: ["exr"]
        }
    }

    public var delivery: String {
        switch self {
        case .gltf: "gltf"
        case .usd: "preview_surface"
        case .materialX: "open_pbr"
        case .properties: "exr"
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {
    @concurrent public func outcomes(in delivery: MaterialDelivery) async throws(RenderingError) -> [MaterialDelivery.Outcome] { delivery.outcomes(for: try await findings()) }

    @concurrent public func write(to url: URL, on shape: MaterialShape = .sheet(), progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> [URL] {
        let kind = url.pathExtension.lowercased()
        let found = try await findings()
        let vertices = try ShapeVertices(shape, over: domain)
        switch MaterialFormat.allCases.first(where: { format in format.extensions.contains(kind) }) {
        case .gltf?: return try await writeGltf(to: url, on: vertices, from: found, progress: progress)
        case .usd?: return try await writeUsd(to: url, on: vertices, from: found, progress: progress)
        case .materialX?: return try await writeMaterialX(to: url, from: found, progress: progress)
        case .properties?: return try await writeProperties(to: url, from: found, progress: progress)
        case nil: throw .refused(RenderingError.Refusal(.unsupported, stating: "\(url.lastPathComponent) ends on \(kind), and a material is written as \(MaterialFormat.allCases.flatMap(\.extensions).formatted())"))
        }
    }

    @concurrent public func write(
        _ profile: TextureProfile, to folder: URL, named stem: String, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> [URL] {
        let found = try await findings()
        let isRaised = profile.holds(.height, lane: 0) && !profile.holds(.coat_height, lane: 0)
        let white = profile.holds(.emission, lane: 0) && !profile.holds(.emission, lane: 3) ? found.range(.emission, lane: 3).upperBound : nil
        @Sendable func read(_ property: material_property) -> material_property { isRaised && property == .height ? .coat_height : property }
        let constants = found.fields(over: domain, white: white)
        let endless = try await bounds(of: Set(profile.properties.map(read).filter(found.isEndless)))
        let pictures = profile.files.map { file in
            let ranges = file.packing.enumerated().map { place, lane -> ClosedRange<Float> in
                let property = read(lane.property)
                let known: ClosedRange<Float>? = found.limits(of: lane, isColor: file.isColor && place < 3) ?? endless[property]?.range(lane.index)
                return known ?? found.range(property, lane: lane.index)
            }
            return (file: file.stored(as: "\(stem)_\(file.suffix).png", in: ranges, stating: constants + found.fields(of: file, in: ranges)), lanes: file.packing)
        }
        return try await deliver(to: folder) { staging async throws(RenderingError) in
            let writers = try pictures.map { picture throws(RenderingError) in try picture.file.opened(in: staging, over: domain) }
            try await bands(of: profile.properties.map(read), progress: progress) { band async throws(RenderingError) in
                _ = try await pictures.indices.concurrentMap { index async throws(RenderingError) in
                    let (file, lanes) = pictures[index]
                    let planes = lanes.map { lane in band.values[read(lane.property)] ?? [] }
                    let samples = file.samples(band.lines.count * band.width) { texel in
                        lanes.indices.reduce(into: .zero) { value, place in
                            let (lane, held) = (lanes[place], planes[place][texel])
                            let light: Float = white.map { white in white > 0 ? held.w / white : 0 } ?? 1
                            value[place] = held[lane.index] * (lane.property == .emission && lane.index < 3 ? light : 1)
                        }
                    }
                    try await writers[index].append(samples)
                }
            }
            return pictures.map { picture in picture.file.name }
        }
    }

    private func writeProperties(to url: URL, from found: MaterialFindings, progress: (@Sendable (Double) async -> Void)?) async throws(RenderingError) -> [URL] {
        let varying = found.varying
        let properties = varying.isEmpty ? [.base] : varying
        let channels = properties.compactMap { property in library.properties[property] }
        let layers = channels.map { channel in
            OpenEXR.Layer(channel.exchange, channels: Array((channel.isColor ? ["R", "G", "B", "A"] : ["X", "Y", "Z", "W"]).prefix(channel.lanes)))
        }
        let described = try RenderingError.bridging(as: RenderingError.unwritten) { try JSONEncoder().encode(channels.map(MaterialFindings.Description.init)) }
        let stated: [(String, String)] = [("colorInteropID", "data"), ("material:properties", String(decoding: described, as: UTF8.self))] + found.fields(over: domain, white: nil) { property in !properties.contains(property) }
        let file = OpenEXR(width: domain.width, height: domain.height, layers: layers, attributes: OrderedDictionary(uniqueKeysWithValues: stated))
        try await file.write(to: url, linesAtOnce: linesAtOnce) { lines async throws(RenderingError) in
            let band = try await band(lines, of: properties)
            await progress?(Double(lines.upperBound) / Double(domain.height))
            return properties.map { property in band.values[property] ?? [] }
        }
        return [url]
    }

    // --- [READING]

    private func bounds(of endless: Set<material_property>) async throws(RenderingError) -> [material_property: MeasuredPicture.Bounds] {
        var bounds: [material_property: MeasuredPicture.Bounds] = [:]
        try await bands(over: 0..<(endless.isEmpty ? 0 : domain.height), progress: nil) { lines async throws(RenderingError) in
            let band = try await band(lines, of: endless)
            bounds = band.values.mapValues { values in
                values.lazy.filter { value in simd_reduce_max(simd_abs(value)) < .greatestFiniteMagnitude }.reduce(into: MeasuredPicture.Bounds()) { held, value in held.take(value) }
            }.merging(bounds) { one, other in one.joined(other) }
        }
        return bounds.filter { _, bounds in bounds.count > 0 }
    }

    func findings() async throws(RenderingError) -> MaterialFindings {
        let measure = try await measure()
        var seen: Set<MaterialDelivery.Condition> = []
        try await bands(of: [.base, .conductor, .conductor_weight, .transmission, .subsurface, .height, .coat_height]) { band in
            func values(_ property: material_property) -> [SIMD4<Float>] { band.values[property] ?? [] }
            func isPart(_ value: SIMD4<Float>) -> Bool { value.w > 0 && value.w < 1 }
            let (bodies, metals, weights) = (values(.base), values(.conductor), values(.conductor_weight))
            func isMixed(_ texel: Int) -> Bool {
                let apart: SIMD4<Float> = bodies[texel] * bodies[texel].w - metals[texel] * weights[texel].x
                return isPart(metals[texel]) && max(abs(apart.x), abs(apart.y), abs(apart.z)) > 1 / 255
            }
            let tests: [MaterialDelivery.Condition: () -> Bool] = [
                .mixed: { metals.indices.contains(where: isMixed) }, .partClear: { values(.transmission).contains(where: isPart) },
                .partScattering: { values(.subsurface).contains(where: isPart) }, .covered: { zip(values(.height), values(.coat_height)).contains { body, top in body.x != top.x } }
            ]
            let met = tests.filter { condition, holds in !seen.contains(condition) && holds() }.keys
            seen.formUnion(met)
        }
        return MaterialFindings(library: library, measure: measure, seen: seen)
    }

    func bands(
        of properties: some Collection<material_property>, progress: (@Sendable (Double) async -> Void)? = nil, _ body: (PropertyBand) async throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        try await bands(over: 0..<domain.height, progress: progress) { lines async throws(RenderingError) in try await body(try await band(lines, of: properties)) }
    }

    func bands(
        over height: Range<Int>, progress: (@Sendable (Double) async -> Void)?, _ body: (Range<Int>) async throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        try await stride(from: height.lowerBound, to: height.upperBound, by: linesAtOnce).async.forEach { start async throws(RenderingError) in
            let lines = start..<min(height.upperBound, start + linesAtOnce)
            try await body(lines)
            await progress?(Double(lines.upperBound) / Double(height.upperBound))
        }
    }

    func texture(of lines: Range<Int>, rows: Int? = nil) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: domain.width, height: lines.count, mipmapped: false)
        (descriptor.textureType, descriptor.arrayLength, descriptor.usage, descriptor.storageMode) = (rows == nil ? .type2D : .type2DArray, rows ?? 1, [.shaderRead, .shaderWrite], .shared)
        return try library.device.texture(descriptor)
    }

    private var linesAtOnce: Int { max(1, (1 << 20) / domain.width / 16) * 16 }

    private func band(_ lines: Range<Int>, of properties: some Collection<material_property>) async throws(RenderingError) -> PropertyBand {
        let textures = try Set(properties).map { property throws(RenderingError) in (property: property, texture: try texture(of: lines)) }
        try await write(Window(planes: textures.map { held in Plane(held.property, into: held.texture) }, first: .init(x: 0, y: UInt32(lines.lowerBound))))
        return PropertyBand(lines: lines, width: domain.width, values: Dictionary(uniqueKeysWithValues: textures.map { held in (held.property, held.texture.texels(slice: 0)) }))
    }
}

extension MTLTexture {
    func texels(slice: Int) -> [SIMD4<Float>] {
        var texels = [SIMD4<Float>](repeating: .zero, count: width * height)
        texels.withUnsafeMutableBytes { bytes in
            unsafe bytes.baseAddress.map { first in unsafe getBytes(first, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, bytesPerImage: 0, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, slice: slice) }
        }
        return texels
    }
}

// --- [FIELDS] --------------------------------------------------------------------------

extension MaterialFindings {
    fileprivate struct Description: Encodable {
        let name: String
        let exchange: String
        let meaning: String
        let code: String
        let lanes: Int

        init(_ channel: MaterialLibrary.Channel) { (name, exchange, meaning, code, lanes) = (channel.name, channel.exchange, channel.meaning, channel.code, channel.lanes) }
    }

    func limits(of lane: TextureProfile.Lane, isColor: Bool) -> ClosedRange<Float>? {
        library.properties[lane.property].flatMap { channel in
            let isBounded = channel.limits.lowerBound > -.greatestFiniteMagnitude && channel.limits.upperBound < .greatestFiniteMagnitude
            return switch (channel.isColor, isBounded) {
            case (true, true): 0...1
            case (true, false): isColor ? 0...1 : nil
            case (false, true): channel.limits
            case (false, false): nil
            }
        }
    }

    func fields(over domain: MaterialProgram.Domain, white: Float?, where isStated: (material_property) -> Bool = { _ in true }) -> [(String, String)] {
        let stated = stored.filter { channel in isStated(channel.property) }.map { channel in (channel: channel, lanes: (0..<channel.lanes).map { lane in constant(channel.property, lane: lane) }) }
        let whole = stated.filter { row in !row.lanes.contains(nil) }.map { row in "\"\(row.channel.exchange)\":[\(row.lanes.compactMap(\.self).map(\.json).joined(separator: ","))]" }
        let parts = stated.filter { row in row.lanes.contains(nil) }.flatMap { row in
            row.lanes.enumerated().compactMap { lane, value in value.map { value in "\"\(row.channel.exchange).\(lane)\":\(value.json)" } }
        }
        let texel = domain.placement.texel
        let rows: [(String, String?)] = [
            ("material:texel", "{\(whole.joined(separator: ","))}"), ("material:components", parts.isEmpty ? nil : "{\(parts.joined(separator: ","))}"),
            ("material:texel-meters", texel > 0 ? "\(Double(texel))" : nil), ("material:uaddressmode", domain.across.names.address), ("material:vaddressmode", domain.down.names.address),
            ("material:texcoord", domain.positions == nil ? nil : ""), ("material:emission_luminance", white.map(\.json))
        ]
        return rows.compactMap { name, text in text.map { text in (name, text) } }
    }

    fileprivate func fields(of file: TextureProfile.File, in ranges: [ClosedRange<Float>]) -> [(String, String)] {
        let names = file.lanes.map { lane in "\(library.properties[lane.property]?.exchange ?? "").\(lane.index)" }
        let addresses = zip(file.lanes, names).map { lane, name in "\"\(lane.isInverted ? "-" : "")\(name)\"" }.joined(separator: ",")
        let texture = "{\"suffix\":\"\(file.suffix)\",\"channels\":[\(addresses)],\"color\":\(file.isColor),\"depth\":\"\(file.depth.rawValue)\"}"
        return [("material:texture", texture)] + zip(names, ranges).map { name, range in ("material:\(name)", "[\(range.lowerBound), \(range.upperBound)]") }
    }
}

extension Float { fileprivate var json: String { isFinite ? "\(self)" : "\(sign == .minus ? -Float.greatestFiniteMagnitude : .greatestFiniteMagnitude)" } }

extension URL { var stem: String { deletingPathExtension().lastPathComponent } }
