internal import CoreGraphics
internal import CoreImage
internal import CoreVideo
internal import Encoding
internal import Foundation
internal import ImageIO
public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_gain_map {
    public var isShared: Bool { SIMD3<Float>(luminance) != .zero }

    public static func spanning(stops: ClosedRange<Float>, gamma: Float = 1, offset: Float = 1 / 64, luminance: SIMD3<Float> = .zero) -> Self {
        let lanes: (Float) -> packed_float3 = { value in .init(SIMD3(repeating: value)) }
        return Self(
            least: lanes(stops.lowerBound), greatest: lanes(stops.upperBound), gamma: lanes(gamma), standard_offset: lanes(offset), alternate_offset: lanes(offset), luminance: .init(luminance),
            weight: 1, applied: 0, origin: .init(), whole: .init())
    }

    public func plan(of standard: any MTLTexture, with other: any MTLTexture, into mapped: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_gain_map_plan, self, sampling: [imaging_gain_map_role.standard: standard, .other: other], writing: [.mapped: mapped])
    }

    fileprivate static let namespace = "http://ns.apple.com/HDRToneMap/1.0/"
    fileprivate static let channels = "ChannelMetadata"

    fileprivate static func fields(reversed: Bool) -> [(String, WritableKeyPath<Self, packed_float3>, Float)] {
        let sign: Float = reversed ? -1 : 1
        return [("GainMapMin", \.least, sign), ("GainMapMax", \.greatest, sign), ("Gamma", \.gamma, 1), ("BaseOffset", \.standard_offset, 1), ("AlternateOffset", \.alternate_offset, 1)]
    }

    fileprivate var hasValidChannels: Bool { [least, greatest, gamma, standard_offset, alternate_offset, luminance].allSatisfy { SIMD3<Float>($0).isFinite } && all(SIMD3<Float>(gamma) .> .zero) }

    fileprivate func metadata(headroom: (base: Float, alternate: Float)) throws(RenderingError) -> CGImageMetadata {
        let metadata = CGImageMetadataCreateMutable()
        let prefix = "HDRToneMap"
        let namespace = Self.namespace as CFString
        var failure: Unmanaged<CFError>?
        let registered = unsafe CGImageMetadataRegisterNamespaceForPrefix(metadata, namespace, prefix as CFString, &failure)
        let cause = unsafe failure?.takeRetainedValue()
        try RenderingError.require(registered, .renderFailed(cause.map { error in error as any Error as NSError }))
        let header = [("Version", "1"), ("BaseHeadroom", String(log2(Double(headroom.base)))), ("AlternateHeadroom", String(log2(Double(headroom.alternate)))), ("BaseColorIsWorkingColor", "True")]
        try header.forEach { name, value throws(RenderingError) in
            try RenderingError.require(CGImageMetadataSetValueWithPath(metadata, nil, "\(prefix):\(name)" as CFString, value as CFString), .renderFailed(nil))
        }
        let fields = Self.fields(reversed: headroom.base > headroom.alternate)
        let uniform =
            isShared
            && fields.allSatisfy { _, field, _ in
                let value = self[keyPath: field]
                return value.x.bitPattern == value.y.bitPattern && value.y.bitPattern == value.z.bitPattern
            }
        let rows = try (0..<(uniform ? 1 : SIMD3<Float>.scalarCount)).map { lane throws(RenderingError) in
            let values = Dictionary(uniqueKeysWithValues: fields.map { name, field, sign in (name, String(sign * SIMD3<Float>(self[keyPath: field])[lane])) })
            return try RenderingError.require(CGImageMetadataTagCreate(namespace, prefix as CFString, Self.channels as CFString, .structure, values as CFDictionary), or: .renderFailed(nil))
        }
        let channels = CGImageMetadataTagCreate(namespace, prefix as CFString, Self.channels as CFString, .arrayOrdered, rows as CFArray)
        let tag = try RenderingError.require(channels, or: .renderFailed(nil))
        try RenderingError.require(CGImageMetadataSetTagWithPath(metadata, nil, "\(prefix):\(Self.channels)" as CFString, tag), .renderFailed(nil))
        return metadata
    }
}

extension AuxiliaryImage {
    public var gainMap: (map: imaging_gain_map, baseHeadroom: Float, alternateHeadroom: Float, usesBaseColorSpace: Bool)? {
        metadata.flatMap { metadata in
            let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []
            let channels = tags.first { tag in CGImageMetadataTagCopyNamespace(tag) as String? == imaging_gain_map.namespace && CGImageMetadataTagCopyName(tag) as String? == imaging_gain_map.channels
            }
            let prefix = channels.flatMap { tag in CGImageMetadataTagCopyPrefix(tag) as String? }
            let count = channels.flatMap { tag in (CGImageMetadataTagCopyValue(tag) as? [Any])?.count }
            func value(_ name: String) -> String? { prefix.flatMap { nameSpace in CGImageMetadataCopyStringValueWithPath(metadata, nil, "\(nameSpace):\(name)" as CFString) as String? } }
            func headroom(_ name: String) -> Float? { value(name).flatMap { text in Double(text) }.map { stops in Float(exp2(stops)) } }
            let working: Bool? =
                switch value("BaseColorIsWorkingColor")?.lowercased() {
                case "true", "1": true
                case "false", "0": false
                default: nil
                }
            switch (prefix, count, headroom("BaseHeadroom"), headroom("AlternateHeadroom"), working) {
            case (let prefix?, let count?, let base?, let alternate?, let working?)
            where (count == 1 || count == SIMD3<Float>.scalarCount) && min(base, alternate) >= 1 && base.isFinite && alternate.isFinite && base != alternate:
                let format = layout[kCGImagePropertyPixelFormat as String].flatMap { code in UInt32(exactly: code) }.flatMap { CVPixelFormatType(rawValue: $0).plane(at: 0)?.format }
                let shared = format.map { format in format.layout.channels == 1 } ?? colorSpace.map { space in space.numberOfComponents == 1 } ?? (count == 1)
                let fields = imaging_gain_map.fields(reversed: base > alternate)
                let decoded = fields.compactMap { name, field, direction -> (WritableKeyPath<imaging_gain_map, packed_float3>, packed_float3)? in
                    func number(_ index: Int) -> Float? {
                        let row = "\(imaging_gain_map.channels)[\(index)]."
                        return (value(row + name) ?? value("\(row)\(prefix):\(name)")).flatMap { text in Float(text) }
                    }
                    let red = number(0)
                    return switch (red, count == 1 ? red : number(1), count == 1 ? red : number(2)) {
                    case (let red?, let green?, let blue?): (field, packed_float3(direction * SIMD3(red, green, blue)))
                    default: nil
                    }
                }
                var map = imaging_gain_map()
                map.applied = 1
                map.weight = 1
                map.luminance = shared ? .luminance : .init()
                decoded.forEach { field, lanes in map[keyPath: field] = lanes }
                let (least, greatest) = (SIMD3<Float>(map.least), SIMD3<Float>(map.greatest))
                let ordered = base > alternate ? all(least .>= greatest) : all(least .<= greatest)
                return decoded.count == fields.count && map.hasValidChannels && ordered ? (map, base, alternate, working) : nil
            default: return nil
            }
        }
    }
}

extension Renderer {
    public func gainMap(
        from base: RasterRevision, to alternate: RasterRevision, by map: imaging_gain_map, headroom: (base: Float, alternate: Float), subsampling: Int = 1
    ) async throws(RenderingError) -> AuxiliaryImage {
        try RenderingError.require(headroom.base.isFinite && headroom.alternate.isFinite, .parameters)
        let range = min(headroom.base, headroom.alternate)...max(headroom.base, headroom.alternate)
        try RenderingError.require(range.lowerBound >= 1 && range.lowerBound < range.upperBound, .headroom(range))
        try RenderingError.require(subsampling > 0, .parameters)
        try RenderingError.require(map.hasValidChannels, .gainRange)
        let queue = try imageContext(color: PixelContract(prefersDisplayP3: base.colorSpace?.isWideGamutRGB ?? true, isDeep: true))
        let shown = try await queue.picture(of: base).texture
        let other = try await queue.picture(of: alternate.edited { image in image.placed(in: base.bounds, fit: .stretched) }).texture
        let (width, height) = (1 + (shown.width - 1) / subsampling, 1 + (shown.height - 1) / subsampling)
        let (format, code): (MTLPixelFormat, OSType) = map.isShared ? (.r8Unorm, kCVPixelFormatType_OneComponent8) : (.bgra8Unorm, kCVPixelFormatType_32BGRA)
        let target = try queue.makeTexture(width: width, height: height, pixelFormat: format, usage: [.shaderRead, .shaderWrite], storageMode: .shared)
        var measuring = map
        let reversed = headroom.base > headroom.alternate
        let (least, greatest) = (SIMD3<Float>(map.least), SIMD3<Float>(map.greatest))
        let (low, high) = (packed_float3(simd_min(least, greatest)), packed_float3(simd_max(least, greatest)))
        (measuring.least, measuring.greatest) = reversed ? (high, low) : (low, high)
        measuring.applied = 0
        _ = try await run([.plan(measuring.plan(of: shown, with: other, into: target))])
        let row = width * format.layout.block.bytes
        var codes = Data(count: row * height)
        unsafe codes.withUnsafeMutableBytes { bytes in unsafe target.getBytes(bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: row, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        let layout: [CFString: Int] = [kCGImagePropertyWidth: width, kCGImagePropertyHeight: height, kCGImagePropertyBytesPerRow: row, kCGImagePropertyPixelFormat: Int(code)]
        let metadata = try measuring.metadata(headroom: headroom)
        let info: [CFString: Any] = [kCGImageAuxiliaryDataInfoData: codes, kCGImageAuxiliaryDataInfoDataDescription: layout, kCGImageAuxiliaryDataInfoMetadata: metadata]
        return try RenderingError.require(AuxiliaryImage(info as CFDictionary), or: .renderFailed(nil))
    }
}
