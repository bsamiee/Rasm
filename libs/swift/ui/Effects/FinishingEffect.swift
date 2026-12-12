internal import simd
public import CoreGraphics
internal import Darwin
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FinishingGainMap: Equatable, Sendable {
    public enum Channels: Equatable, Sendable {
        case rgb
        case luminance
    }

    public enum MetadataError: Error {
        case invalidGainRange
        case invalidHeadroom
    }

    public let minimumLogGain: SIMD3<Float>
    public let maximumLogGain: SIMD3<Float>
    public let gamma: SIMD3<Float>
    public let standardOffset: SIMD3<Float>
    public let hdrOffset: SIMD3<Float>
    public let headroom: ClosedRange<Float>
    public let channels: Channels

    public init(
        minimumLogGain: SIMD3<Float>, maximumLogGain: SIMD3<Float>, headroom: ClosedRange<Float>, gamma: SIMD3<Float> = SIMD3(repeating: 1), standardOffset: SIMD3<Float> = SIMD3(repeating: 1 / 64),
        hdrOffset: SIMD3<Float> = SIMD3(repeating: 1 / 64), channels: Channels = .rgb
    ) throws(MetadataError) {
        let finite = [minimumLogGain, maximumLogGain, gamma, standardOffset, hdrOffset].allSatisfy { value in (0..<3).allSatisfy { value[$0].isFinite } }
        let domains = (0..<3).allSatisfy { axis in
            minimumLogGain[axis] >= -126 && maximumLogGain[axis] <= 126 && minimumLogGain[axis] <= maximumLogGain[axis] && gamma[axis] > 0 && (1 / gamma[axis]).isFinite && standardOffset[axis] >= 0
                && hdrOffset[axis] >= 0
        }
        let _: Void =
            switch (finite && domains, headroom.lowerBound >= 1 && headroom.upperBound.isFinite && headroom.lowerBound < headroom.upperBound) {
            case (false, _): throw MetadataError.invalidGainRange
            case (true, false): throw MetadataError.invalidHeadroom
            case (true, true): ()
            }
        self.minimumLogGain = minimumLogGain
        self.maximumLogGain = maximumLogGain
        self.gamma = gamma
        self.standardOffset = standardOffset
        self.hdrOffset = hdrOffset
        self.headroom = headroom
        self.channels = channels
    }

    var coefficients: [SIMD3<Float>] {
        let values = [minimumLogGain, maximumLogGain, gamma, standardOffset, hdrOffset]
        return channels == .rgb ? values : values.map { value in SIMD3(repeating: value.x) }
    }

    func weight(at displayHeadroom: Float) -> Float {
        let display = displayHeadroom.isNaN ? headroom.lowerBound : simd_clamp(displayHeadroom, headroom.lowerBound, headroom.upperBound)
        let low = log2(Double(headroom.lowerBound))
        let high = log2(Double(headroom.upperBound))
        return Float(simd_clamp((log2(Double(display)) - low) / (high - low), 0, 1))
    }
}

public struct FinishingLightLeak: Equatable, Sendable {
    public let color: Color
    public let angle: Angle
    public let strength: Float
    public let seed: UInt32
    public let cutProgress: Float?

    public init(color: Color, angle: Angle = .zero, strength: Float = 1, seed: UInt32 = 0, cutProgress: Float? = nil) {
        self.color = color
        self.angle = angle
        self.strength = strength.isFinite ? max(0, strength) : 0
        self.seed = seed
        self.cutProgress = cutProgress.flatMap { progress in progress.isFinite ? simd_clamp(progress, 0, 1) : nil }
    }

    func animation(at time: Double) -> SIMD4<Float> {
        let radians = angle.radians.isFinite ? angle.radians.truncatingRemainder(dividingBy: 2 * Double.pi) : 0
        let tick = Float(time)
        return SIMD4(Float(radians), tick.isFinite ? tick : 0, strength, cutProgress ?? -1)
    }
}

public struct FinishingAntialiasing: Equatable, Sendable {
    public enum Encoding: Equatable, Sendable {
        case displayEncoded
        case linear
    }

    public let threshold: Float
    public let searchLength: UInt8
    public let encoding: Encoding

    public init(encoding: Encoding, threshold: Float = 0.06, searchLength: UInt8 = 12) {
        self.threshold = threshold.isFinite ? simd_clamp(threshold, 0, 1) : 0.06
        self.searchLength = max(1, searchLength)
        self.encoding = encoding
    }
}

public struct FinishingDeband: Equatable, Sendable {
    public let radius: Float
    public let threshold: Float
    public let dither: Float

    public init(radius: Float = 16, threshold: Float = 2 / 255, dither: Float = 1) {
        self.radius = radius.isFinite ? max(0, radius) : 0
        self.threshold = threshold.isFinite ? max(0, threshold) : 0
        self.dither = dither.isFinite ? max(0, dither) : 0
    }
}

public struct FinishingEngraving: Equatable, Sendable {
    public let spacing: Float
    public let primaryAngle: Angle
    public let crossAngle: Angle
    public let bend: Float
    public let ink: Color
    public let paper: Color

    public init(spacing: Float, primaryAngle: Angle, crossAngle: Angle, bend: Float, ink: Color, paper: Color) {
        self.spacing = spacing.isFinite ? max(Float.ulpOfOne, spacing) : 1
        self.primaryAngle = primaryAngle
        self.crossAngle = crossAngle
        self.bend = bend.isFinite ? bend : 0
        self.ink = ink
        self.paper = paper
    }

    var settings: SIMD4<Float> {
        let radians: (Angle) -> Float = { angle in angle.radians.isFinite ? Float(angle.radians.truncatingRemainder(dividingBy: 2 * Double.pi)) : 0 }
        return SIMD4(spacing, radians(primaryAngle), radians(crossAngle), bend)
    }
}

public enum FinishingRelief<Map: Sendable>: Sendable {
    case height(Map)
    case encodedNormal(Map)

    var binding: (map: Map, encoding: Float) {
        switch self {
        case .height(let image): (image, 1)
        case .encodedNormal(let image): (image, 2)
        }
    }
}

extension FinishingRelief: Equatable where Map: Equatable {}

public enum FinishingEffect: InlineSurfaceEffect {
    case gainMap(Image, FinishingGainMap, displayHeadroom: Float)
    case lightLeak(FinishingLightLeak)
    case deband(FinishingDeband)
    case edgeAntialias(FinishingAntialiasing, protection: Image? = nil)
    case lineEngraving(FinishingEngraving, relief: FinishingRelief<Image>? = nil)

    public var drivers: EffectDriver {
        switch self {
        case .lightLeak: .clock
        case .gainMap, .deband, .edgeAntialias, .lineEngraving: []
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let makeShader: (String, [Shader.Argument]) -> Shader = { name, arguments in
            Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: name), arguments: [.boundingRect] + arguments)
        }
        let footprint = Float(context.pixelLength)
        return switch self {
        case .gainMap(let image, let map, let displayHeadroom):
            .color(
                makeShader(
                    "finishing_gain_map",
                    map.coefficients.map { value in .float3(value.x, value.y, value.z) } + [.float2(map.weight(at: displayHeadroom), map.channels == .luminance ? 1 : 0), .image(image)]))
        case .lightLeak(let leak):
            .color(
                makeShader(
                    "finishing_light_leak", [.finishingVector(leak.animation(at: context.time)), .float2(Float(UInt16(truncatingIfNeeded: leak.seed)), Float(leak.seed >> 16)), .color(leak.color)]))
        case .deband(let settings):
            {
                let radius = min(settings.radius * Float(budget.sampleScale), Float(max(size.width, size.height)))
                let shader = makeShader("finishing_deband", [.float4(radius, settings.threshold, settings.dither, footprint)])
                return .layer(shader, maxSampleOffset: CGSize(width: CGFloat(radius), height: CGFloat(radius)))
            }()
        case .edgeAntialias(let settings, let protection):
            {
                let steps = max(1, Float(settings.searchLength) * Float(budget.sampleScale))
                let shaders: [Shader.Argument] = [.float4(settings.threshold, steps, footprint, settings.encoding == .linear ? 1 : 0)]
                let binding = protection.map { [.image($0)] as [Shader.Argument] } ?? []
                let shader = makeShader(protection == nil ? "finishing_edge_antialias" : "finishing_edge_antialias_mask", shaders + binding)
                let reach = CGFloat(steps * footprint)
                return .layer(shader, maxSampleOffset: CGSize(width: reach, height: reach))
            }()
        case .lineEngraving(let settings, let relief):
            {
                let options: [Shader.Argument] = [.finishingVector(settings.settings), .color(settings.ink), .color(settings.paper)]
                let binding = relief.map { data in [.float(data.binding.encoding), .image(data.binding.map)] as [Shader.Argument] } ?? []
                return .color(makeShader(relief == nil ? "finishing_line_engraving" : "finishing_line_engraving_relief", options + binding))
            }()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Shader.Argument { fileprivate static func finishingVector(_ value: SIMD4<Float>) -> Self { .float4(value.x, value.y, value.z, value.w) } }
