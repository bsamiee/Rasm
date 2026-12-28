internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
public import Foundation
internal import ImageIO
internal import Imaging
public import MaterialsLayout
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
public import Rendering
internal import ShadingLayout
internal import UniformTypeIdentifiers
internal import zlib

// --- [TYPES] ---------------------------------------------------------------------------

struct PropertyBand {
    let lines: Range<Int>
    let width: Int
    let values: [material_property: [SIMD4<Float>]]
}

private struct PackedPicture {
    private struct Source {
        let property: material_property
        let index: Int
        let gain: Float
        let offset: Float
        let isEncoded: Bool
    }

    let file: TextureProfile.File
    let ranges: [ClosedRange<Float>]
    private let sources: [Source]
    private let white: Float?
    private let size: (width: Int, height: Int)
    private var samples: [UInt16]

    init(_ file: TextureProfile.File, reading properties: [material_property], in ranges: [ClosedRange<Float>], white: Float?, width: Int, height: Int) {
        (self.file, self.ranges, self.white, size) = (file, ranges, white, (width, height))
        sources = (Array(file.lanes.indices) + (file.lanes.count == 2 ? [1] : [])).map { index in
            let (lane, range) = (file.lanes[index], ranges[index])
            let span = range.upperBound - range.lowerBound
            let gain = span > 0 ? (lane.isInverted ? -1 : 1) / span : 0
            return Source(
                property: properties[index], index: lane.index, gain: gain, offset: (lane.isInverted ? 1 : 0) - range.lowerBound * gain, isEncoded: file.isColor && index < 3)
        }
        samples = Array(repeating: 0, count: width * height * sources.count)
    }

    mutating func take(_ band: PropertyBand) {
        let (count, full) = (sources.count, Float(file.depth == .sixteen ? UInt16.max : UInt16(UInt8.max)))
        let start = band.lines.lowerBound * band.width * count
        sources.enumerated().forEach { place, source in
            let values = band.values[source.property] ?? []
            values.indices.forEach { texel in
                let light = source.property == .emission && source.index < 3 ? white.map { white in white > 0 ? values[texel].w / white : 0 } ?? 1 : 1
                let share = min(max(values[texel][source.index] * light * source.gain + source.offset, 0), 1)
                let shown = source.isEncoded ? share.encodedSRGB : share
                samples[start + texel * count + place] = UInt16((shown * full).rounded())
            }
        }
    }

    func encoded(stating fields: [(String, String)], texel: Float) throws(RenderingError) -> Data {
        let isDeep = file.depth == .sixteen
        let pixels = isDeep ? samples.withUnsafeBytes { bytes in unsafe Data(bytes) } : Data(samples.map(UInt8.init(truncatingIfNeeded:)))
        return try PackedRaster(pixels: pixels, width: size.width, height: size.height, channels: sources.count, bits: isDeep ? 16 : 8, isColor: file.isColor).png(stating: fields, texel: texel)
    }
}

struct PackedRaster {
    let pixels: Data
    let width: Int
    let height: Int
    let channels: Int
    let bits: Int
    let isColor: Bool

    func png(stating fields: [(String, String)], texel: Float) throws(RenderingError) -> Data {
        let alpha: CGImageAlphaInfo = channels == 4 ? .last : .none
        let order: CGImageByteOrderInfo = bits == 16 ? .order16Little : .orderDefault
        let space = isColor ? CGColorSpace(name: CGColorSpace.sRGB) : channels == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let image = space.flatMap { space in
            CGDataProvider(data: pixels as CFData).flatMap { provider in
                unsafe CGImage(
                    width: width, height: height, bitsPerComponent: bits, bitsPerPixel: channels * bits, bytesPerRow: width * channels * bits / 8, space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue | order.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            }
        }
        let written = NSMutableData()
        switch (image, CGImageDestinationCreateWithData(written, UTType.png.identifier as CFString, 1, nil)) {
        case (let image?, let destination?):
            CGImageDestinationAddImage(destination, image, nil)
            try RenderingError.require(CGImageDestinationFinalize(destination), .parameters)
            return (written as Data).stating(fields, pixelsPerMeter: texel > 0 ? UInt32(clamping: Int((1 / texel).rounded())) : 0)
        case (nil, _), (_, nil): throw .unwritten(nil)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialBake {
    @concurrent public func outcomes(in delivery: MaterialDelivery) async throws(RenderingError) -> [MaterialDelivery.Outcome] { delivery.outcomes(for: try await findings()) }

    @concurrent public func write(
        _ profile: TextureProfile, to folder: URL, named stem: String, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> [URL] {
        let found = try await findings()
        let isRaised = profile.holds(.height, lane: 0) && !profile.holds(.coat_height, lane: 0)
        let white = profile.holds(.emission, lane: 0) && !profile.holds(.emission, lane: 3) ? found.range(.emission, lane: 3).upperBound : nil
        func read(_ property: material_property) -> material_property { isRaised && property == .height ? .coat_height : property }
        var pictures = profile.files.map { file in
            let ranges = file.lanes.enumerated().map { place, lane in found.limits(of: lane, isColor: file.isColor && place < 3) ?? found.range(read(lane.property), lane: lane.index) }
            return PackedPicture(file, reading: file.lanes.map { lane in read(lane.property) }, in: ranges, white: white, width: domain.width, height: domain.height)
        }
        try await bands(of: profile.properties.map(read), progress: progress) { band in pictures.indices.forEach { index in pictures[index].take(band) } }
        let constants = found.fields(over: domain, white: white)
        return try pictures.map { picture throws(RenderingError) in
            let data = try picture.encoded(stating: constants + found.fields(of: picture.file, in: picture.ranges), texel: domain.placement.texel)
            return try data.written(to: folder.appending(component: "\(stem)_\(picture.file.suffix).png"))
        }
    }

    @concurrent public func writeProperties(to url: URL, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) {
        let found = try await findings()
        let varying = found.varying
        let properties = varying.isEmpty ? [.base] : varying
        let channels = properties.compactMap { property in found.channels[property] }
        let layers = channels.map { channel in
            OpenEXR.Layer(channel.exchange, channels: Array((channel.isColor ? ["R", "G", "B", "A"] : ["X", "Y", "Z", "W"]).prefix(channel.lanes)))
        }
        let described = try RenderingError.bridging(as: RenderingError.unwritten) { try JSONEncoder().encode(channels.map(MaterialFindings.Description.init)) }
        let stated = [("colorInteropID", "data"), ("material:properties", String(decoding: described, as: UTF8.self))] + found.fields(over: domain, white: nil) { property in !properties.contains(property) }
        let file = OpenEXR(width: domain.width, height: domain.height, layers: layers, attributes: OrderedDictionary(uniqueKeysWithValues: stated))
        try await file.write(to: url, linesAtOnce: linesAtOnce) { lines async throws(RenderingError) in
            let band = try await band(lines, of: properties)
            await progress?(Double(lines.upperBound) / Double(domain.height))
            return properties.map { property in band.values[property] ?? [] }
        }
    }

    // --- [READING]

    func findings() async throws(RenderingError) -> MaterialFindings {
        let measure = try await measure()
        let channels = Dictionary(uniqueKeysWithValues: library.channels.values.map { channel in (channel.property, channel) })
        var seen: Set<MaterialDelivery.Condition> = []
        try await bands(of: [.base, .conductor, .conductor_weight, .transmission, .subsurface, .height, .coat_height]) { band in
            func values(_ property: material_property) -> [SIMD4<Float>] { band.values[property] ?? [] }
            func isPart(_ value: SIMD4<Float>) -> Bool { value.w > 0 && value.w < 1 }
            let (bodies, metals, weights) = (values(.base), values(.conductor), values(.conductor_weight))
            func isMixed(_ texel: Int) -> Bool {
                let apart = bodies[texel] * bodies[texel].w - metals[texel] * weights[texel].x
                return isPart(metals[texel]) && max(abs(apart.x), abs(apart.y), abs(apart.z)) > 1 / 255
            }
            let tests: [MaterialDelivery.Condition: () -> Bool] = [
                .mixed: { metals.indices.contains(where: isMixed) }, .partClear: { values(.transmission).contains(where: isPart) },
                .partScattering: { values(.subsurface).contains(where: isPart) }, .covered: { zip(values(.height), values(.coat_height)).contains { body, top in body.x != top.x } }
            ]
            let met = tests.filter { condition, holds in !seen.contains(condition) && holds() }.keys
            seen.formUnion(met)
        }
        return MaterialFindings(channels: channels, measure: measure, seen: seen)
    }

    func bands(
        of properties: some Collection<material_property>, progress: (@Sendable (Double) async -> Void)? = nil, _ body: (PropertyBand) throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        try await bands(over: 0..<domain.height, progress: progress) { lines async throws(RenderingError) in try body(try await band(lines, of: properties)) }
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

    fileprivate func limits(of lane: TextureProfile.Lane, isColor: Bool) -> ClosedRange<Float>? {
        channels[lane.property].flatMap { channel in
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
        let kept = channels.values.filter { channel in channel.isStored && isStated(channel.property) }
        let stated = kept.sorted { one, other in one.property.rawValue < other.property.rawValue }.map { channel in
            (channel: channel, lanes: (0..<channel.lanes).map { lane in constant(channel.property, lane: lane) })
        }
        let whole = stated.filter { row in !row.lanes.contains(nil) }.map { row in "\"\(row.channel.exchange)\":[\(row.lanes.compactMap(\.self).map(\.json).joined(separator: ","))]" }
        let parts = stated.filter { row in row.lanes.contains(nil) }.flatMap { row in
            row.lanes.enumerated().compactMap { lane, value in value.map { value in "\"\(row.channel.exchange).\(lane)\":\(value.json)" } }
        }
        let texel = domain.placement.texel
        return [("material:texel", "{\(whole.joined(separator: ","))}")] + (parts.isEmpty ? [] : [("material:components", "{\(parts.joined(separator: ","))}")])
            + (texel > 0 ? [("material:texel-meters", "\(Double(texel))")] : [])
            + [("material:uaddressmode", domain.across.address), ("material:vaddressmode", domain.down.address)] + (white.map { white in [("material:emission_luminance", white.json)] } ?? [])
    }

    fileprivate func fields(of file: TextureProfile.File, in ranges: [ClosedRange<Float>]) -> [(String, String)] {
        let names = file.lanes.map { lane in "\(channels[lane.property]?.exchange ?? "").\(lane.index)" }
        let addresses = zip(file.lanes, names).map { lane, name in "\"\(lane.isInverted ? "-" : "")\(name)\"" }.joined(separator: ",")
        let texture = "{\"suffix\":\"\(file.suffix)\",\"channels\":[\(addresses)],\"color\":\(file.isColor),\"depth\":\"\(file.depth.rawValue)\"}"
        return [("material:texture", texture)] + zip(names, ranges).map { name, range in ("material:\(name)", "[\(range.lowerBound), \(range.upperBound)]") }
    }
}

extension Float { fileprivate var json: String { isFinite ? "\(self)" : "\(sign == .minus ? -Float.greatestFiniteMagnitude : .greatestFiniteMagnitude)" } }

extension metal_wrap_mode_code {
    fileprivate var address: String {
        switch self {
        case .periodic: "periodic"
        case .clamp: "clamp"
        case .mirror: "mirror"
        case .transparentBlack: "black"
        }
    }
}

// --- [PNG] -----------------------------------------------------------------------------

extension Data {
    func written(to url: URL) throws(RenderingError) -> URL {
        try RenderingError.bridging(as: RenderingError.unwritten) { try write(to: url, options: .atomic) }
        return url
    }

    fileprivate func stating(_ fields: [(String, String)], pixelsPerMeter density: UInt32) -> Data {
        let header = 33
        let scale = density == 0 ? Data() : Self.chunk("pHYs", density.bytes + density.bytes + [1])
        let texts = fields.map { key, text in Self.chunk("tEXt", Array(key.utf8) + [0] + Array(text.utf8)) }
        return texts.reduce(prefix(header) + scale) { held, chunk in held + chunk } + dropFirst(header)
    }

    private static func chunk(_ type: String, _ content: [UInt8]) -> Data {
        let body = Array(type.utf8) + content
        let check = unsafe crc32(0, body, uInt(body.count))
        return Data(UInt32(content.count).bytes + body + UInt32(truncatingIfNeeded: check).bytes)
    }
}

extension UInt32 { fileprivate var bytes: [UInt8] { Swift.withUnsafeBytes(of: bigEndian) { bytes in unsafe Array(bytes) } } }
