public import Color
internal import Darwin
internal import Encoding
public import Imaging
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
    public var isHDRBase: Bool = false

    public init?(_ auxiliary: AuxiliaryImage, image: FieldPicture) {
        switch auxiliary.gainMap {
        case let gain? where gain.usesBaseColorSpace:
            let map = gain.map
            let reversed = gain.baseHeadroom > gain.alternateHeadroom
            let direction: Float = reversed ? -1 : 1
            self.init(
                image: image, minimumLogGain: direction * SIMD3<Float>(map.least), maximumLogGain: direction * SIMD3<Float>(map.greatest),
                headroom: min(gain.baseHeadroom, gain.alternateHeadroom)...max(gain.baseHeadroom, gain.alternateHeadroom), gamma: SIMD3<Float>(map.gamma),
                standardOffset: SIMD3<Float>(map.standard_offset), hdrOffset: SIMD3<Float>(map.alternate_offset), channels: map.isShared ? .luminance : .rgb, isHDRBase: reversed)
        default: return nil
        }
    }

    public var drivers: EffectDriver { image?.drivers ?? [] }
    public var authoredColors: [EffectColor] { image?.authoredColors ?? [] }

    private var fault: RenderingError? {
        let isFinite = [minimumLogGain, maximumLogGain, gamma, standardOffset, hdrOffset].allSatisfy(\.isFinite)
        let isOrdered = (0..<3).allSatisfy { lane in
            minimumLogGain[lane] >= -126 && maximumLogGain[lane] <= 126 && minimumLogGain[lane] <= maximumLogGain[lane] && gamma[lane] > 0 && (1 / gamma[lane]).isFinite
        }
        return switch (isFinite && isOrdered, headroom.lowerBound >= 1 && headroom.upperBound.isFinite && headroom.lowerBound < headroom.upperBound) {
        case (false, _): .unmet(.gainRange)
        case (true, false): .unmet(.headroom(headroom))
        case (true, true): nil
        }
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        switch fault ?? (image == nil ? .unmet(.requiredInput) : nil) {
        case let fault?: EffectDraw.unchanged.refused(by: fault)
        case nil: EffectDraw(record(applied: weight(on: frame.context.headroom)), picture: image?.holding(.data))
        }
    }

    public func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, in gamut: Gamut = .sRGB, to gain: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try fault?.raise()
        let (base, alternate) = isHDRBase ? (hdr, standard) : (standard, hdr)
        try graph.encode(record(in: gamut).plan(of: base, with: alternate, into: gain))
    }

    private func record(in gamut: Gamut = .sRGB, applied weight: Float? = nil) -> imaging_gain_map {
        let direction: Float = isHDRBase ? -1 : 1
        func lanes(_ value: SIMD3<Float>) -> packed_float3 { .init(channels == .rgb || weight != nil ? value : SIMD3(repeating: value.x)) }
        return imaging_gain_map(
            least: lanes(direction * minimumLogGain), greatest: lanes(direction * maximumLogGain), gamma: lanes(gamma), standard_offset: lanes(standardOffset), alternate_offset: lanes(hdrOffset),
            luminance: .init(channels == .rgb ? .zero : gamut.luminanceWeights), weight: weight ?? 0, applied: weight == nil ? 0 : 1, origin: .init(), whole: .init())
    }

    private func weight(on display: Float) -> Float {
        let (low, high) = (log2(headroom.lowerBound), log2(headroom.upperBound))
        let share = simd_clamp((log2(max(display, headroom.lowerBound)) - low) / (high - low), 0, 1)
        return isHDRBase ? 1 - share : share
    }
}
