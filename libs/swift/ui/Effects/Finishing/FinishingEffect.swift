internal import Color
public import CoreGraphics
internal import Darwin
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FinishingFunction: String, EffectFunction {
    case gainMap = "gain_map"
    case lightLeak = "light_leak"
    case deband
    case edgeAntialias = "edge_antialias"
    case protectedEdgeAntialias = "protected_edge_antialias"
    case engraving = "line_engraving"
    case heightEngraving = "height_line_engraving"
    case normalEngraving = "normal_line_engraving"

    var usage: Shader.UsageType {
        switch self {
        case .gainMap, .lightLeak, .engraving, .heightEngraving, .normalEngraving: .colorEffect
        case .deband, .edgeAntialias, .protectedEdgeAntialias: .layerEffect
        }
    }
}

public struct FinishingGainMap: Equatable, Sendable {
    public enum Channels: Equatable, Sendable {
        case rgb
        case luminance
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
    ) throws(RenderingError) {
        let finite = [minimumLogGain, maximumLogGain, gamma, standardOffset, hdrOffset].allSatisfy { value in (0..<3).allSatisfy { value[$0].isFinite } }
        let domains = (0..<3).allSatisfy { axis in
            minimumLogGain[axis] >= -126 && maximumLogGain[axis] <= 126 && minimumLogGain[axis] <= maximumLogGain[axis] && gamma[axis] > 0 && (1 / gamma[axis]).isFinite && standardOffset[axis] >= 0
                && hdrOffset[axis] >= 0
        }
        switch (finite && domains, headroom.lowerBound >= 1 && headroom.upperBound.isFinite && headroom.lowerBound < headroom.upperBound) {
        case (false, _): throw RenderingError(.unmet(.gainRange))
        case (true, false): throw RenderingError(.unmet(.headroom(headroom)))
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

    private func lanes(_ value: SIMD3<Float>) -> PackedFloat3 { channels == .rgb ? .init(x: value.x, y: value.y, z: value.z) : .init(x: value.x, y: value.x, z: value.x) }

    internal func record(weight: Float) -> GainMapDecodingParameters {
        GainMapDecodingParameters(
            minimum: lanes(minimumLogGain), maximum: lanes(maximumLogGain), gamma: lanes(gamma), standardOffset: lanes(standardOffset), alternateOffset: lanes(hdrOffset), weight: weight,
            channels: channels == .rgb ? 3 : 1)
    }

    fileprivate func draw(displayHeadroom: Float, image: Image?) -> EffectDraw {
        return EffectDraw(FinishingFunction.gainMap, record(weight: weight(at: displayHeadroom)), images: [image])
    }

    func weight(at displayHeadroom: Float) -> Float {
        let display = displayHeadroom.isNaN ? headroom.lowerBound : simd_clamp(displayHeadroom, headroom.lowerBound, headroom.upperBound)
        let low = log2(Double(headroom.lowerBound))
        let high = log2(Double(headroom.upperBound))
        return Float(simd_clamp((log2(Double(display)) - low) / (high - low), 0, 1))
    }

    public func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, to gain: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try gain.validateWrite(inputs: [standard, hdr], device: graph.commandQueue.device)
        let map = record(weight: 0)
        let weights = channels == .rgb ? .zero : PerceptualColor.rec709LuminanceWeightsFloat
        let settings = GainMapEncodingParameters(
            minimum: map.minimum, maximum: map.maximum, gamma: map.gamma, standardOffset: map.standardOffset, alternateOffset: map.alternateOffset,
            luminance: .init(x: weights.x, y: weights.y, z: weights.z))
        try EffectLibrary.encode([Pass("gain_encode", bindings: Pass.bindings([gain, standard, hdr], buffers: [.value(settings)]), library: .rendering)], into: &graph)
    }

    public func encode(standard: any MTLTexture, gain: any MTLTexture, displayHeadroom: Float, to output: any MTLTexture, context: EffectContext, into graph: inout PassGraph) throws(RenderingError) {
        try draw(displayHeadroom: displayHeadroom, image: nil).encode(source: standard, destination: output, context: context, into: &graph, image: gain)
    }
}

public struct FinishingLightLeak: Equatable, Sendable {
    public let color: Color
    public let angle: Angle
    public let strength: Float
    public let seed: UInt32
    public let cutProgress: Float?
    public let falloff: Float
    public let spread: Float
    public let drift: Float
    public let rate: Double
    public let lobes: UInt8

    public init(
        color: Color, angle: Angle = .zero, strength: Float = 1, seed: UInt32 = 0, cutProgress: Float? = nil, falloff: Float = 1, spread: Float = 1, drift: Float = 0.2, rate: Double = 1,
        lobes: UInt8 = 3
    ) {
        self.color = color
        self.angle = angle
        self.strength = strength.isFinite ? max(0, strength) : 0
        self.seed = seed
        self.cutProgress = cutProgress.flatMap { progress in progress.isFinite ? simd_clamp(progress, 0, 1) : nil }
        self.falloff = falloff.isFinite ? max(0, falloff) : 1
        self.spread = spread.isFinite ? max(0, spread) : 1
        self.drift = drift.isFinite ? max(0, drift) : 0.2
        self.rate = rate.isFinite ? max(0, rate) : 0
        self.lobes = lobes
    }

    fileprivate func draw(context: EffectContext) -> EffectDraw {
        let envelope = cutProgress.map { progress in sin(.pi * progress) } ?? 1
        let time = Float(context.time * rate)
        let record = LightLeakParameters(
            angle: angle.turned, time: time.isFinite ? time : 0, exposure: strength * envelope, seed: seed, falloff: falloff, spread: spread, drift: drift, lobes: UInt32(lobes))
        return EffectDraw(FinishingFunction.lightLeak, record, colors: [context.resolveRGBA(color)])
    }
}

public struct FinishingAntialiasing: Equatable, Sendable {
    public let threshold: Float
    public let searchLength: UInt8

    public init(threshold: Float = 0.06, searchLength: UInt8 = 12) {
        self.threshold = threshold.isFinite ? simd_clamp(threshold, 0, 1) : 0.06
        self.searchLength = max(1, searchLength)
    }

    fileprivate func draw(function: FinishingFunction, protection: Image?, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let weights = PerceptualColor.rec709LuminanceWeightsFloat
        let record = AntialiasParameters(
            luminance: .init(x: weights.x, y: weights.y, z: weights.z), threshold: threshold, search: UInt32(max(1, Double(searchLength) * budget.sampleScale)), encoded: 0)
        let reach = CGFloat(record.search) * context.pixelLength
        return EffectDraw(function, record, images: [protection], reach: CGSize(width: reach, height: reach))
    }

    public func encode(source: any MTLTexture, protection: any MTLTexture, to output: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    { try draw(function: .protectedEdgeAntialias, protection: nil, context: context, budget: budget).encode(source: source, destination: output, context: context, into: &graph, image: protection) }
}

public struct FinishingDeband: Equatable, Sendable {
    public let radius: Float
    public let threshold: Float
    public let dither: Float

    public init(radius: Float = 16 / 1080, threshold: Float = 2 / 255, dither: Float = 1) {
        self.radius = radius.isFinite ? max(0, radius) : 0
        self.threshold = threshold.isFinite ? max(0, threshold) : 0
        self.dither = dither.isFinite ? max(0, dither) : 0
    }

    fileprivate func draw(in size: CGSize, budget: EffectBudget) -> EffectDraw {
        let side = Float(max(1, min(size.width, size.height)))
        let record = DebandParameters(radius: min(radius * side * Float(budget.sampleScale), Float(max(size.width, size.height))), threshold: threshold, dither: dither)
        return EffectDraw(FinishingFunction.deband, record, reach: CGSize(width: CGFloat(record.radius), height: CGFloat(record.radius)))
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

    fileprivate func draw(function: FinishingFunction, relief: Image?, context: EffectContext) -> EffectDraw {
        EffectDraw(
            function, EngravingParameters(angles: .init(x: primaryAngle.turned, y: crossAngle.turned), spacing: spacing, bend: bend, relief: 0), colors: [context.resolveRGBA(ink), context.resolveRGBA(paper)],
            images: [relief])
    }

    public func encode(source: any MTLTexture, relief: FinishingRelief<any MTLTexture>, to output: any MTLTexture, context: EffectContext, into graph: inout PassGraph) throws(RenderingError) {
        try draw(function: relief.function, relief: nil, context: context).encode(source: source, destination: output, context: context, into: &graph, image: relief.map)
    }
}

public enum FinishingRelief<Map: Sendable>: Sendable {
    case height(Map)
    case encodedNormal(Map)

    fileprivate var map: Map {
        switch self {
        case .height(let map), .encodedNormal(let map): map
        }
    }

    fileprivate var function: FinishingFunction {
        switch self {
        case .height: .heightEngraving
        case .encodedNormal: .normalEngraving
        }
    }
}

extension FinishingRelief: Equatable where Map: Equatable {}

public enum FinishingEffect: DrawnEffect {
    case gainMap(Image, FinishingGainMap, displayHeadroom: Float)
    case lightLeak(FinishingLightLeak)
    case deband(FinishingDeband)
    case edgeAntialias(FinishingAntialiasing, protection: Image? = nil)
    case lineEngraving(FinishingEngraving, relief: FinishingRelief<Image>? = nil)

    public var drivers: EffectDriver {
        switch self {
        case .lightLeak(let effect): effect.rate > 0 && effect.drift > 0 && effect.strength > 0 && effect.lobes > 0 ? .clock : []
        case .gainMap, .deband, .edgeAntialias, .lineEngraving: []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .lightLeak(let leak): [leak.color]
        case .lineEngraving(let engraving, _): [engraving.ink, engraving.paper]
        case .gainMap, .deband, .edgeAntialias: []
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        switch self {
        case .gainMap(let image, let map, let displayHeadroom): map.draw(displayHeadroom: displayHeadroom, image: image)
        case .lightLeak(let leak): leak.draw(context: context)
        case .deband(let settings): settings.draw(in: size, budget: budget)
        case .edgeAntialias(let settings, let protection):
            settings.draw(function: protection == nil ? .edgeAntialias : .protectedEdgeAntialias, protection: protection, context: context, budget: budget)
        case .lineEngraving(let settings, let relief): settings.draw(function: relief?.function ?? .engraving, relief: relief?.map, context: context)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Angle { internal var turned: Float { radians.isFinite ? Float(radians.truncatingRemainder(dividingBy: 2 * .pi)) : 0 } }
