internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
public import Foundation
internal import ImageIO
public import MaterialsLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import UniformTypeIdentifiers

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
                let shown = !source.isEncoded ? share : share <= 0.003_130_8 ? 12.92 * share : 1.055 * powf(share, 1 / 2.4) - 0.055
                samples[start + texel * count + place] = UInt16((shown * full).rounded())
            }
        }
    }

    func encoded(stating fields: [(String, String)], texel: Float) throws(RenderingError) -> Data {
        let (count, bits) = (sources.count, file.depth == .sixteen ? 16 : 8)
        let pixels = file.depth == .sixteen ? samples.withUnsafeBytes { bytes in unsafe Data(bytes) } : Data(samples.map(UInt8.init(truncatingIfNeeded:)))
        let alpha: CGImageAlphaInfo = count == 4 ? .last : .none
        let order: CGImageByteOrderInfo = file.depth == .sixteen ? .order16Little : .orderDefault
        let space = file.isColor ? CGColorSpace(name: CGColorSpace.sRGB) : count == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
        let image = space.flatMap { space in
            CGDataProvider(data: pixels as CFData).flatMap { provider in
                unsafe CGImage(
                    width: size.width, height: size.height, bitsPerComponent: bits, bitsPerPixel: count * bits, bytesPerRow: size.width * count * bits / 8, space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue | order.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            }
        }
        let written = NSMutableData()
        switch (image, CGImageDestinationCreateWithData(written, UTType.png.identifier as CFString, 1, nil)) {
        case (let image?, let destination?):
            CGImageDestinationAddImage(destination, image, nil)
            try RenderingError.require(CGImageDestinationFinalize(destination), .parameters)
            return (written as Data).stating(fields, pixelsPerMeter: texel > 0 ? UInt32(clamping: Int((1 / texel).rounded())) : 0)
        case (nil, _), (_, nil): throw .exportFailed(nil)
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
            let url = folder.appending(component: "\(stem)_\(picture.file.suffix).png")
            let data = try picture.encoded(stating: constants + found.fields(of: picture.file, in: picture.ranges), texel: domain.placement.texel)
            try RenderingError.bridging(as: { .exportFailed($0) }) { try data.write(to: url, options: .atomic) }
            return url
        }
    }

    // --- [READING]

    func findings() async throws(RenderingError) -> MaterialFindings {
        let measure = try await measure()
        let channels = Dictionary(uniqueKeysWithValues: library.channels.values.map { channel in (channel.property, channel) })
        var (isMixed, isCovered) = (false, false)
        try await bands(of: [.base, .conductor, .conductor_weight, .height, .coat_height]) { band in
            let (bodies, metals, weights) = (band.values[.base] ?? [], band.values[.conductor] ?? [], band.values[.conductor_weight] ?? [])
            isMixed = isMixed || metals.indices.contains { texel in
                let metal = metals[texel]
                let apart = bodies[texel] * bodies[texel].w - metal * weights[texel].x
                return metal.w > 0 && metal.w < 1 && max(abs(apart.x), abs(apart.y), abs(apart.z)) > 1 / 255
            }
            isCovered = isCovered || zip(band.values[.height] ?? [], band.values[.coat_height] ?? []).contains { body, top in body.x != top.x }
        }
        return MaterialFindings(channels: channels, measure: measure, isMixed: isMixed, isCovered: isCovered)
    }

    func bands(
        of properties: some Collection<material_property>, progress: (@Sendable (Double) async -> Void)? = nil, _ body: (PropertyBand) throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        let (width, height) = (domain.width, domain.height)
        let step = min(height, max(1, (1 << 20) / width))
        try await stride(from: 0, to: height, by: step).async.forEach { start async throws(RenderingError) in
            let lines = start..<min(height, start + step)
            let textures = try properties.map { property throws(RenderingError) in
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: width, height: lines.count, mipmapped: false)
                (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .shared)
                return (property: property, texture: try library.device.texture(descriptor))
            }
            try await write(Window(planes: textures.map { held in Plane(held.property, into: held.texture) }, first: .init(x: 0, y: UInt32(start))))
            let values = textures.map { held in (held.property, held.texture.texels) }
            try body(PropertyBand(lines: lines, width: width, values: Dictionary(uniqueKeysWithValues: values)))
            await progress?(Double(lines.upperBound) / Double(height))
        }
    }
}

extension MTLTexture {
    fileprivate var texels: [SIMD4<Float>] {
        var texels = [SIMD4<Float>](repeating: .zero, count: width * height)
        texels.withUnsafeMutableBytes { bytes in
            unsafe bytes.baseAddress.map { first in unsafe getBytes(first, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        }
        return texels
    }
}

// --- [FIELDS] --------------------------------------------------------------------------

extension MaterialFindings {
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

    fileprivate func fields(over domain: MaterialProgram.Domain, white: Float?) -> [(String, String)] {
        let stated = channels.values.filter(\.isStored).sorted { one, other in one.property.rawValue < other.property.rawValue }.map { channel in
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
        case .black: "black"
        }
    }
}

// --- [PNG] -----------------------------------------------------------------------------

extension Data {
    private static let checks: [UInt32] = (0..<256).map { seed in (0..<8).reduce(UInt32(seed)) { held, _ in held & 1 == 0 ? held >> 1 : 0xEDB8_8320 ^ (held >> 1) } }

    fileprivate func stating(_ fields: [(String, String)], pixelsPerMeter density: UInt32) -> Data {
        let header = 33
        let scale = density == 0 ? Data() : Self.chunk("pHYs", density.bytes + density.bytes + [1])
        let texts = fields.map { key, text in Self.chunk("tEXt", Array(key.utf8) + [0] + Array(text.utf8)) }
        return texts.reduce(prefix(header) + scale) { held, chunk in held + chunk } + dropFirst(header)
    }

    private static func chunk(_ type: String, _ content: [UInt8]) -> Data {
        let body = Array(type.utf8) + content
        let check = ~body.reduce(UInt32.max) { held, byte in checks[Int((held ^ UInt32(byte)) & 0xFF)] ^ (held >> 8) }
        return Data(UInt32(content.count).bytes + body + check.bytes)
    }
}

extension UInt32 { fileprivate var bytes: [UInt8] { Swift.withUnsafeBytes(of: bigEndian) { bytes in unsafe Array(bytes) } } }
