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

    fileprivate var isShared: Bool { [luminance.x, luminance.y, luminance.z].contains { share in share != 0 } }

    fileprivate func metadata(headroom: ClosedRange<Float>) -> CGImageMetadata? {
        func tag(_ name: String, _ value: Float) -> String { "<HDRToneMap:\(name)>\(unsafe String(format: "%.6f", value))</HDRToneMap:\(name)>" }
        let rows = [("GainMapMin", least), ("GainMapMax", greatest), ("Gamma", gamma), ("BaseOffset", standard_offset), ("AlternateOffset", alternate_offset)]
        let channels = [\packed_float3.x, \.y, \.z].prefix(isShared ? 1 : 3).map { lane in
            "<rdf:li rdf:parseType=\"Resource\">\(rows.map { name, lanes in tag(name, lanes[keyPath: lane]) }.joined())</rdf:li>"
        }
        let packet = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
            <rdf:Description rdf:about="" xmlns:HDRToneMap="http://ns.apple.com/HDRToneMap/1.0/"><HDRToneMap:Version>1</HDRToneMap:Version>\
            \(tag("BaseHeadroom", log2(headroom.lowerBound)))\(tag("AlternateHeadroom", log2(headroom.upperBound)))<HDRToneMap:BaseColorIsWorkingColor>True</HDRToneMap:BaseColorIsWorkingColor>\
            <HDRToneMap:ChannelMetadata><rdf:Seq>\(channels.joined())</rdf:Seq></HDRToneMap:ChannelMetadata></rdf:Description></rdf:RDF></x:xmpmeta>
            """
        return CGImageMetadataCreateFromXMPData(Data(packet.utf8) as CFData)
    }
}

extension Renderer {
    public func gainMap(
        from standard: RasterRevision, to alternate: RasterRevision, by map: imaging_gain_map, headroom: ClosedRange<Float>, subsampling: Int = 1
    ) async throws(RenderingError) -> AuxiliaryImage {
        try RenderingError.require(headroom.lowerBound >= 1 && headroom.upperBound.isFinite && headroom.lowerBound < headroom.upperBound, .headroom(headroom))
        try RenderingError.require(subsampling > 0, .parameters)
        let queue = try imageContext(color: PixelContract(prefersDisplayP3: standard.colorSpace?.isWideGamutRGB ?? true, isDeep: true))
        let shown = try await queue.picture(of: standard).texture
        let bright = try await queue.picture(of: alternate.edited { image in image.placed(in: standard.bounds, fit: .stretched) }).texture
        let (width, height) = (1 + (shown.width - 1) / subsampling, 1 + (shown.height - 1) / subsampling)
        let target = try queue.makeTexture(width: width, height: height, pixelFormat: map.isShared ? .r8Unorm : .bgra8Unorm, usage: [.shaderRead, .shaderWrite], storageMode: .shared)
        var measuring = map
        measuring.applied = 0
        _ = try await run([.plan(measuring.plan(of: shown, with: bright, into: target))])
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
        info[kCGImageAuxiliaryDataInfoMetadata] = map.metadata(headroom: headroom)
        switch AuxiliaryImage(info as CFDictionary) {
        case let gain?: return gain
        case nil: throw .renderFailed(nil)
        }
    }
}
