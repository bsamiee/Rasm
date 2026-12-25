public import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FinishingFunction: String, EffectFunction {
    case gainMap = "gain_map_rgb"
    case luminanceGainMap = "gain_map_luminance"
    case lightLeak = "light_leak"
    case deband
    case edgeAntialias = "edge_antialias"
    case protectedEdgeAntialias = "protected_edge_antialias"
    case engraving = "line_engraving"
    case heightEngraving = "height_line_engraving"
    case normalEngraving = "normal_line_engraving"

    var usage: Shader.UsageType {
        switch self {
        case .gainMap, .luminanceGainMap, .lightLeak, .engraving, .heightEngraving, .normalEngraving: .colorEffect
        case .deband, .edgeAntialias, .protectedEdgeAntialias: .layerEffect
        }
    }
}

public enum FinishingEffect: Sendable {
    @MemberwiseInit(.public) public struct GainMap: DrawnEffect {
        public enum Channels: Equatable, Sendable {
            case rgb
            case luminance
        }

        public var image: Image? = nil
        public var minimumLogGain: SIMD3<Float>
        public var maximumLogGain: SIMD3<Float>
        public var headroom: ClosedRange<Float>
        public var gamma: SIMD3<Float> = SIMD3(repeating: 1)
        public var standardOffset: SIMD3<Float> = SIMD3(repeating: 1 / 64)
        public var hdrOffset: SIMD3<Float> = SIMD3(repeating: 1 / 64)
        public var channels: Channels = .rgb

        private var fault: RenderingError? {
            let finite = [minimumLogGain, maximumLogGain, gamma, standardOffset, hdrOffset].allSatisfy(\.isFinite)
            let domains = (0..<3).allSatisfy { axis in
                minimumLogGain[axis] >= -126 && maximumLogGain[axis] <= 126 && minimumLogGain[axis] <= maximumLogGain[axis] && gamma[axis] > 0 && (1 / gamma[axis]).isFinite
                    && standardOffset[axis] >= 0 && hdrOffset[axis] >= 0
            }
            return switch (finite && domains, headroom.lowerBound >= 1 && headroom.upperBound.isFinite && headroom.lowerBound < headroom.upperBound) {
            case (false, _): .unmet(.gainRange)
            case (true, false): .unmet(.headroom(headroom))
            case (true, true): nil
            }
        }

        private func record(weight: Float) -> GainMapRecord {
            let lanes: (SIMD3<Float>) -> SIMD3<Float> = { value in channels == .rgb ? value : SIMD3(repeating: value.x) }
            return GainMapRecord(
                minimum: lanes(minimumLogGain), maximum: lanes(maximumLogGain), gamma: lanes(gamma), standardOffset: lanes(standardOffset), alternateOffset: lanes(hdrOffset), weight: weight)
        }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let display = Double(simd_clamp(context.headroom, headroom.lowerBound, headroom.upperBound))
            let (low, high) = (log2(Double(headroom.lowerBound)), log2(Double(headroom.upperBound)))
            let weight = Float(simd_clamp((log2(display) - low) / (high - low), 0, 1))
            return fault == nil ? EffectDraw(channels == .rgb ? FinishingFunction.gainMap : .luminanceGainMap, record(weight: weight), images: [image]) : .unchanged
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try refuseFault()
            try RenderingError.require(image != nil, .requiredInput)
            try draw(in: context.size(of: destination), context: context, budget: budget).encode(source: source, destination: destination, context: context, into: &graph, image: image)
        }

        public func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, to gain: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
            try refuseFault()
            try gain.requireExtent(of: [standard, hdr])
            let kernel = channels == .rgb ? "encode_gain_rgb" : "encode_gain_luminance"
            try EffectLibrary.encode([EffectLibrary.pass(kernel, textures: [gain, standard, hdr], buffers: [.value(record(weight: 0))])], into: &graph)
        }

        private func refuseFault() throws(RenderingError) {
            switch fault {
            case let fault?: throw fault
            case nil: ()
            }
        }
    }

    @MemberwiseInit(.public) public struct LightLeak: DrawnEffect {
        public var color: Color
        public var angle: Angle = .zero
        public var strength: Float = 1
        public var seed: UInt32 = 0
        public var cutProgress: Float? = nil
        public var falloff: Float = 1
        public var spread: Float = 1
        public var drift: Float = 0.2
        public var rate: Double = 1
        public var lobes: UInt8 = 3

        public var drivers: EffectDriver { rate > 0 && drift > 0 && strength > 0 && lobes > 0 ? .clock : [] }
        public var authoredColors: Set<Color> { [color] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let envelope = cutProgress.map { progress in sin(.pi * min(max(progress, 0), 1)) } ?? 1
            let record = LightLeakParameters(
                angle: angle.turned, time: Float(context.time * max(rate, 0)).held(from: 0, or: 0), exposure: strength.held(from: 0, or: 0) * envelope.held(from: 0, or: 1), seed: seed,
                falloff: falloff.held(from: 0, or: 1), spread: spread.held(from: 0, or: 1), drift: drift.held(from: 0, or: 0.2), lobes: UInt32(lobes))
            return EffectDraw(FinishingFunction.lightLeak, record, colors: [context.resolveRGBA(color)])
        }
    }

    @MemberwiseInit(.public) public struct Deband: DrawnEffect {
        public var radius: Float = 16 / 1080
        public var threshold: Float = 2 / 255
        public var dither: Float = 1

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let side = Float(max(1, min(size.width, size.height)))
            let record = DebandRecord(
                radius: min(radius.held(from: 0, or: 0) * side, Float(max(size.width, size.height))), threshold: threshold.held(from: 0, or: 0), dither: dither.held(from: 0, or: 0))
            return EffectDraw(FinishingFunction.deband, record, reach: .square(record.radius))
        }
    }

    @MemberwiseInit(.public) public struct EdgeAntialias: DrawnEffect {
        public var threshold: Float = 0.06
        public var searchLength: UInt8 = 12
        public var protection: Image? = nil

        public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw { draw(isProtected: protection != nil, context: context, budget: budget) }

        private func draw(isProtected: Bool, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = EdgeAntialiasRecord(threshold: min(threshold.held(from: 0, or: 0.06), 1), search: UInt32(max(1, Double(searchLength) * budget.sampleScale)))
            let reach = Float(record.search) * Float(context.pixelLength)
            return EffectDraw(isProtected ? FinishingFunction.protectedEdgeAntialias : .edgeAntialias, record, images: [protection], reach: .square(reach))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try draw(isProtected: image != nil || protection != nil, context: context, budget: budget).encode(
                source: source, destination: destination, context: context, into: &graph, image: image)
        }
    }

    @MemberwiseInit(.public) public struct LineEngraving: DrawnEffect {
        public enum Relief: Equatable, Sendable {
            case height
            case encodedNormal
        }

        public var spacing: Float
        public var primaryAngle: Angle
        public var crossAngle: Angle
        public var bend: Float
        public var ink: Color
        public var paper: Color
        public var relief: Relief = .height
        public var map: Image? = nil

        public var authoredColors: Set<Color> { [ink, paper] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { draw(isBent: map != nil, context: context) }

        private func draw(isBent: Bool, context: EffectContext) -> EffectDraw {
            let function: FinishingFunction =
                switch (isBent, relief) {
                case (false, _): .engraving
                case (true, .height): .heightEngraving
                case (true, .encodedNormal): .normalEngraving
                }
            let record = EngravingRecord(angles: SIMD2(primaryAngle.turned, crossAngle.turned), spacing: spacing.held(from: .ulpOfOne, or: 1), bend: bend.isFinite ? bend : 0)
            return EffectDraw(function, record, colors: [context.resolveRGBA(ink), context.resolveRGBA(paper)], images: [map])
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try draw(isBent: image != nil || map != nil, context: context).encode(source: source, destination: destination, context: context, into: &graph, image: image)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Angle { internal var turned: Float { radians.isFinite ? Float(radians.truncatingRemainder(dividingBy: 2 * .pi)) : 0 } }

extension Float { fileprivate func held(from least: Float, or fallback: Float) -> Float { isFinite ? max(least, self) : fallback } }

extension SurfaceEffect where Self == FinishingEffect.Deband { public static var deband: Self { Self() } }
extension SurfaceEffect where Self == FinishingEffect.EdgeAntialias { public static var edgeAntialias: Self { Self() } }
extension SurfaceEffect where Self == FinishingEffect.LightLeak { public static func lightLeak(_ color: Color) -> Self { Self(color: color) } }
