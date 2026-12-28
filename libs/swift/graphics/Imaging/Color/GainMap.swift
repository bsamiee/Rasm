internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreVideo
internal import Foundation
internal import ImageIO
public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_gain_map {
    public static func spanning(stops: ClosedRange<Float>, gamma: Float = 1, offset: Float = 1 / 64, luminance: SIMD3<Float> = .zero) -> Self {
        let lanes: (Float) -> packed_float3 = { value in .init(SIMD3(repeating: value)) }
        return Self(
            least: lanes(stops.lowerBound), greatest: lanes(stops.upperBound), gamma: lanes(gamma), standard_offset: lanes(offset), alternate_offset: lanes(offset), luminance: .init(luminance),
            weight: 1, applied: 0, origin: .init(), whole: .init())
    }

    public func plan(of standard: any MTLTexture, with other: any MTLTexture, into mapped: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_gain_map_role: Pass.Plan.Resource?] = [.standard: .texture(standard), .other: .texture(other)]
        return Pass.Plan(unsafe imaging_gain_map_plan, self, reading: reading, writing: [.mapped: .texture(mapped)], library: .imaging)
    }

    fileprivate static func fields(reversed: Bool) -> [(String, WritableKeyPath<Self, packed_float3>, Float)] {
        let sign: Float = reversed ? -1 : 1
        return [("GainMapMin", \.least, sign), ("GainMapMax", \.greatest, sign), ("Gamma", \.gamma, 1), ("BaseOffset", \.standard_offset, 1), ("AlternateOffset", \.alternate_offset, 1)]
    }

    package var isShared: Bool { [luminance.x, luminance.y, luminance.z].contains { share in share != 0 } }

    fileprivate func metadata(headroom: (base: Float, alternate: Float)) -> CGImageMetadata? {
        func tag(_ name: String, _ value: Float) -> String { "<HDRToneMap:\(name)>\(value)</HDRToneMap:\(name)>" }
        let fields = Self.fields(reversed: headroom.base > headroom.alternate)
        let uniform = fields.allSatisfy { _, field, _ in
            let value = self[keyPath: field]
            return value.x == value.y && value.y == value.z
        }
        let channels = [\packed_float3.x, \.y, \.z].prefix(isShared && uniform ? 1 : 3).map { lane in
            "<rdf:li rdf:parseType=\"Resource\">\(fields.map { name, field, sign in tag(name, sign * self[keyPath: field][keyPath: lane]) }.joined())</rdf:li>"
        }
        let packet = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
            <rdf:Description rdf:about="" xmlns:HDRToneMap="http://ns.apple.com/HDRToneMap/1.0/"><HDRToneMap:Version>1</HDRToneMap:Version>\
            \(tag("BaseHeadroom", log2(headroom.base)))\(tag("AlternateHeadroom", log2(headroom.alternate)))<HDRToneMap:BaseColorIsWorkingColor>True</HDRToneMap:BaseColorIsWorkingColor>\
            <HDRToneMap:ChannelMetadata><rdf:Seq>\(channels.joined())</rdf:Seq></HDRToneMap:ChannelMetadata></rdf:Description></rdf:RDF></x:xmpmeta>
            """
        return CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData)
    }
}

extension AuxiliaryImage {
    public var gainMap: (map: imaging_gain_map, baseHeadroom: Float, alternateHeadroom: Float, usesBaseColorSpace: Bool)? {
        metadata.flatMap { metadata in
            let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []
            let channels = tags.first { tag in
                CGImageMetadataTagCopyNamespace(tag) as String? == "http://ns.apple.com/HDRToneMap/1.0/" && CGImageMetadataTagCopyName(tag) as String? == "ChannelMetadata"
            }
            let prefix = channels.flatMap { tag in CGImageMetadataTagCopyPrefix(tag) as String? }
            let count = channels.flatMap { tag in (CGImageMetadataTagCopyValue(tag) as? [Any])?.count }
            func value(_ name: String) -> String? { prefix.flatMap { nameSpace in CGImageMetadataCopyStringValueWithPath(metadata, nil, "\(nameSpace):\(name)" as CFString) as String? } }
            func headroom(_ name: String) -> Float? { value(name).flatMap { text in Float(text) }.map { stops in exp2(stops) } }
            let working = value("BaseColorIsWorkingColor")?.lowercased()
            switch (prefix, count, headroom("BaseHeadroom"), headroom("AlternateHeadroom"), working) {
            case let (prefix?, count?, base?, alternate?, working?) where (count == 1 || count == 3) && min(base, alternate) >= 1 && base.isFinite && alternate.isFinite && base != alternate && ["true", "false", "1", "0"].contains(working):
                let format = layout[kCGImagePropertyPixelFormat as String].flatMap { UInt32(exactly: $0) }.flatMap { metalFormat(for: $0, plane: 0) }
                let shared =
                    switch format {
                    case .r8Unorm, .r16Unorm, .r16Float, .r32Float: true
                    case nil: colorSpace.map { $0.numberOfComponents == 1 } ?? (count == 1)
                    default: false
                    }
                let fields = imaging_gain_map.fields(reversed: base > alternate)
                let decoded = fields.compactMap { name, field, direction -> (WritableKeyPath<imaging_gain_map, packed_float3>, packed_float3)? in
                    let numbers = (0..<count).compactMap { index -> Float? in
                        let row = "ChannelMetadata[\(index)]."
                        return (value(row + name) ?? value("\(row)\(prefix):\(name)")).flatMap { text in Float(text) }
                    }
                    return numbers.count == count && numbers.allSatisfy(\.isFinite) ? (field, packed_float3(direction * (count == 1 ? SIMD3(repeating: numbers[0]) : SIMD3(numbers)))) : nil
                }
                var map = imaging_gain_map()
                map.applied = 1
                map.weight = 1
                map.luminance = shared ? .luminance : .init()
                decoded.forEach { field, lanes in map[keyPath: field] = lanes }
                let valid = [\packed_float3.x, \.y, \.z].allSatisfy { lane in
                    let difference = map.greatest[keyPath: lane] - map.least[keyPath: lane]
                    return (base > alternate ? difference <= 0 : difference >= 0) && map.gamma[keyPath: lane] > 0
                }
                return decoded.count == fields.count && valid ? (map, base, alternate, working == "true" || working == "1") : nil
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
        let queue = try imageContext(color: PixelContract(prefersDisplayP3: base.colorSpace?.isWideGamutRGB ?? true, isDeep: true))
        let shown = try await queue.picture(of: base).texture
        let other = try await queue.picture(of: alternate.edited { image in image.placed(in: base.bounds, fit: .stretched) }).texture
        let (width, height) = (1 + (shown.width - 1) / subsampling, 1 + (shown.height - 1) / subsampling)
        let target = try queue.makeTexture(width: width, height: height, pixelFormat: map.isShared ? .r8Unorm : .bgra8Unorm, usage: [.shaderRead, .shaderWrite], storageMode: .shared)
        var measuring = map
        let reversed = headroom.base > headroom.alternate
        let lanes = [\packed_float3.x, \.y, \.z]
        let low = packed_float3(SIMD3(lanes.map { lane in min(map.least[keyPath: lane], map.greatest[keyPath: lane]) }))
        let high = packed_float3(SIMD3(lanes.map { lane in max(map.least[keyPath: lane], map.greatest[keyPath: lane]) }))
        (measuring.least, measuring.greatest) = reversed ? (high, low) : (low, high)
        measuring.applied = 0
        _ = try await run([.plan(measuring.plan(of: shown, with: other, into: target))])
        let row = width * (map.isShared ? 1 : 4)
        let codes = unsafe [UInt8](unsafeUninitializedCapacity: row * height) { bytes, count in
            unsafe target.getBytes(bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: row, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            count = row * height
        }
        let layout: [CFString: Int] = [
            kCGImagePropertyWidth: width, kCGImagePropertyHeight: height, kCGImagePropertyBytesPerRow: row,
            kCGImagePropertyPixelFormat: Int(map.isShared ? kCVPixelFormatType_OneComponent8 : kCVPixelFormatType_32BGRA)
        ]
        var info: [CFString: Any] = [kCGImageAuxiliaryDataInfoData: Data(codes), kCGImageAuxiliaryDataInfoDataDescription: layout]
        info[kCGImageAuxiliaryDataInfoMetadata] = measuring.metadata(headroom: headroom)
        switch AuxiliaryImage(info as CFDictionary) {
        case let gain?: return gain
        case nil: throw .renderFailed(nil)
        }
    }
}
