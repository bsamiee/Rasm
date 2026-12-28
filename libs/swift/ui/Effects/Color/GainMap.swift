public import Color
internal import Darwin
internal import Encoding
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct GainMap: RenderedEffect {
    public enum Channels: String, Codable, Equatable, Sendable {
        case rgb
        case luminance
    }

    public var image: FieldPicture? = nil
    public var minimumLogGain: SIMD3<Float>
    public var maximumLogGain: SIMD3<Float>
    public var headroom: ClosedRange<Float>
    public var gamma: SIMD3<Float> = SIMD3(repeating: 1)
    public var standardOffset: SIMD3<Float> = SIMD3(repeating: 1 / 64)
    public var hdrOffset: SIMD3<Float> = SIMD3(repeating: 1 / 64)
    public var channels: Channels = .rgb

    public var drivers: EffectDriver { image?.drivers ?? [] }

    private var fault: RenderingError? {
        let isFinite = [minimumLogGain, maximumLogGain, gamma, standardOffset, hdrOffset].allSatisfy(\.isFinite)
        let isOrdered = (0..<3).allSatisfy { lane in
            minimumLogGain[lane] >= -126 && maximumLogGain[lane] <= 126 && minimumLogGain[lane] <= maximumLogGain[lane] && gamma[lane] > 0 && (1 / gamma[lane]).isFinite && standardOffset[lane] >= 0
                && hdrOffset[lane] >= 0
        }
        return switch (isFinite && isOrdered, headroom.lowerBound >= 1 && headroom.upperBound.isFinite && headroom.lowerBound < headroom.upperBound) {
        case (false, _): .unmet(.gainRange)
        case (true, false): .unmet(.headroom(headroom))
        case (true, true): nil
        }
    }

    private func lanes(_ value: SIMD3<Float>) -> packed_float3 { .init(channels == .rgb ? value : SIMD3(repeating: value.x)) }

    private func record(in gamut: Gamut = .sRGB, applied weight: Float? = nil) -> imaging_gain_map {
        imaging_gain_map(
            least: lanes(minimumLogGain), greatest: lanes(maximumLogGain), gamma: lanes(gamma), standard_offset: lanes(standardOffset), alternate_offset: lanes(hdrOffset),
            luminance: .init(channels == .rgb ? .zero : gamut.luminanceWeights), weight: weight ?? 0, applied: weight == nil ? 0 : 1, origin: .init(), whole: .init())
    }

    private func weight(on display: Float) -> Float {
        let (low, high) = (log2(headroom.lowerBound), log2(headroom.upperBound))
        return simd_clamp((log2(max(display, headroom.lowerBound)) - low) / (high - low), 0, 1)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        fault == nil ? EffectDraw(record(applied: weight(on: frame.context.headroom)), picture: image) : .unchanged
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try refuseFault()
        try RenderingError.require(image != nil, .requiredInput)
        try with { map in map.image = image?.holding(.data) }.draw(in: frame).encode(textures, in: frame, into: &graph)
    }

    public func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, in gamut: Gamut = .sRGB, to gain: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try refuseFault()
        try graph.encode(record(in: gamut).plan(of: standard, with: hdr, into: gain))
    }

    private func refuseFault() throws(RenderingError) {
        switch fault {
        case let fault?: throw fault
        case nil: ()
        }
    }
}
