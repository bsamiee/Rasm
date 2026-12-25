internal import Color
public import CoreGraphics
internal import Darwin
internal import EffectsLayout
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FinishingFunction: String, EffectFunction {
    case gainMap = "gain_decode"
    case lightLeak = "light_leak"
    case deband
    case antialias
    case engraving

    var usage: Shader.UsageType {
        switch self {
        case .gainMap, .lightLeak, .engraving: .colorEffect
        case .deband, .antialias: .layerEffect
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

        private func record(weight: Float) -> GainMapDecodingParameters {
            let lanes: (SIMD3<Float>) -> PackedFloat3 = { value in channels == .rgb ? .init(x: value.x, y: value.y, z: value.z) : .init(x: value.x, y: value.x, z: value.x) }
            return GainMapDecodingParameters(
                minimum: lanes(minimumLogGain), maximum: lanes(maximumLogGain), gamma: lanes(gamma), standardOffset: lanes(standardOffset), alternateOffset: lanes(hdrOffset), weight: weight,
                channels: channels == .rgb ? 3 : 1)
        }

        private func weight(on display: Float) -> Float {
            let shown = Double(simd_clamp(display, headroom.lowerBound, headroom.upperBound))
            let (low, high) = (log2(Double(headroom.lowerBound)), log2(Double(headroom.upperBound)))
            return Float(simd_clamp((log2(shown) - low) / (high - low), 0, 1))
        }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            fault == nil ? EffectDraw(FinishingFunction.gainMap, record(weight: weight(on: context.headroom)), images: [image]) : .unchanged
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try refuseFault()
            try RenderingError.require(image != nil, .requiredInput)
            let settings = record(weight: weight(on: context.headroom))
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ in
                [Pass("gain_decode", bindings: Pass.bindings([output, input, image], buffers: [.value(settings)]), library: .rendering)]
            }
        }

        public func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, to gain: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
            try refuseFault()
            try gain.requireExtent(of: [standard, hdr])
            let map = record(weight: 0)
            let weights = channels == .rgb ? .zero : Gamut.sRGB.luminanceWeights
            let settings = GainMapEncodingParameters(
                minimum: map.minimum, maximum: map.maximum, gamma: map.gamma, standardOffset: map.standardOffset, alternateOffset: map.alternateOffset,
                luminance: .init(x: weights.x, y: weights.y, z: weights.z))
            try EffectLibrary.encode([Pass("gain_encode", bindings: Pass.bindings([gain, standard, hdr], buffers: [.value(settings)]), library: .rendering)], into: &graph)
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
        public var peak: Float = 2
        public var transmission: Float = 0.29
        public var place: Float = 0
        public var scatter: Float = 1
        public var width: Float = 0.35
        public var distance: Float = 0.05
        public var reach: Float = 0.3
        public var variation: Float = 0.6
        public var drift: Float = 0.2
        public var rate: Double = 1
        public var openings: UInt8 = 3

        public var drivers: EffectDriver { rate > 0 && drift > 0 && strength > 0 && openings > 0 ? .clock : [] }
        public var authoredColors: Set<Color> { [color] }

        private func record(in context: EffectContext, color light: SIMD3<Float>) -> LightLeakParameters {
            let envelope = cutProgress.map { progress in sin(.pi * min(max(progress, 0), 1)) } ?? 1
            let turn = (context.time * max(rate, 0)).truncatingRemainder(dividingBy: 2 * .pi)
            return LightLeakParameters(
                color: .init(x: light.x, y: light.y, z: light.z), exposure: strength.held(from: 0, or: 0) * Float(envelope).held(from: 0, or: 1), peak: peak.held(from: 0, or: 2),
                transmission: min(transmission.held(from: 0, or: 0.29), 1), angle: angle.turned, place: place.held(from: -4, or: 0), scatter: scatter.held(from: 0, or: 1),
                width: width.held(from: 0, or: 0.35), distance: distance.held(from: 0.0001, or: 0.05), reach: reach.held(from: 0.0001, or: 0.3), variation: min(variation.held(from: 0, or: 0.6), 1),
                drift: drift.held(from: 0, or: 0.2), time: Float(turn), seed: seed, openings: UInt32(openings))
        }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            EffectDraw(FinishingFunction.lightLeak, record(in: context, color: .zero), colors: [context.resolveRGBA(color)])
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let light = EffectContext.convertLinearDisplayP3(context.resolveRGBA(color), to: context.destination.stored(in: source.pixelFormat).linear)
            let record = record(in: context, color: SIMD3(light.x, light.y, light.z) * light.w)
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ in
                [Pass("light_leak", bindings: Pass.bindings([output, input], buffers: [.value(record)]), library: .rendering)]
            }
        }
    }

    @MemberwiseInit(.public) public struct Deband: DrawnEffect {
        public var radius: Float = 16 / 1080
        public var threshold: Float = 2 / 255
        public var dither: Float = 1

        private func record(in size: CGSize) -> DebandParameters {
            let side = Float(max(1, min(size.width, size.height)))
            return DebandParameters(
                radius: min(radius.held(from: 0, or: 0) * side, Float(max(size.width, size.height))), threshold: threshold.held(from: 0, or: 0), dither: dither.held(from: 0, or: 0))
        }

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = record(in: size)
            return EffectDraw(FinishingFunction.deband, record, reach: .square(record.radius))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let record = record(in: CGSize(width: source.width, height: source.height))
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ in
                [Pass("deband", bindings: Pass.bindings([output, input], buffers: [.value(record)]), library: .rendering)]
            }
        }
    }

    @MemberwiseInit(.public) public struct EdgeAntialias: DrawnEffect {
        public var threshold: Float = 0.06
        public var searchLength: UInt8 = 12
        public var protection: Image? = nil

        private func record(budget: EffectBudget, encoded: Bool) -> AntialiasParameters {
            let weights = Gamut.sRGB.luminanceWeights
            return AntialiasParameters(
                luminance: .init(x: weights.x, y: weights.y, z: weights.z), threshold: min(threshold.held(from: 0, or: 0.06), 1), search: UInt32(max(1, Double(searchLength) * budget.sampleScale)),
                encoded: encoded ? 1 : 0)
        }

        public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(budget: budget, encoded: false)
            return EffectDraw(FinishingFunction.antialias, record, images: [protection], reach: .square(Float(record.search) * Float(context.pixelLength)))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            try RenderingError.require(protection == nil || image != nil, .requiredInput)
            let stored = context.destination.stored(in: source.pixelFormat)
            try RenderingError.require(stored == context.destination.stored(in: destination.pixelFormat), .pixelFormat(destination.pixelFormat))
            let settings = Pass.Argument.value(record(budget: budget, encoded: stored != stored.linear))
            let signal = try session.resources(of: Self.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: source.width, height: source.height, pixelFormat: .rg16Float, label: "Finishing.EdgeSignal")
            }
            let passes = [
                Pass("antialias_signal", bindings: Pass.bindings([signal, source], buffers: [settings]), library: .rendering),
                Pass("antialias", bindings: Pass.bindings([destination, source, signal, image], buffers: [settings]), library: .rendering)
            ]
            try EffectLibrary.encode(passes, into: &graph, label: "Effects.Antialias")
        }
    }

    @MemberwiseInit(.public) public struct LineEngraving: DrawnEffect {
        public enum Relief: Equatable, Sendable {
            case height
            case encodedNormal
        }

        public var spacing: Float
        public var first: EngravedLines = .first
        public var crossing: EngravedLines = .crossing
        public var bend: Float
        public var ink: Color
        public var paper: Color
        public var relief: Relief = .height
        public var map: Image? = nil

        public var authoredColors: Set<Color> { [ink, paper] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { draw(isBent: map != nil, context: context) }

        private func draw(isBent: Bool, context: EffectContext) -> EffectDraw {
            EffectDraw(FinishingFunction.engraving, record(isBent: isBent), colors: [context.resolveRGBA(ink), context.resolveRGBA(paper)], images: [map])
        }

        private func record(isBent: Bool) -> EngravingParameters {
            let kind: UInt32 =
                switch (isBent, relief) {
                case (false, _): 0
                case (true, .height): 1
                case (true, .encodedNormal): 2
                }
            return EngravingParameters(first: first, crossing: crossing, spacing: spacing.held(from: .ulpOfOne, or: 1), bend: bend.isFinite ? bend : 0, relief: kind)
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try RenderingError.require(map == nil || image != nil, .requiredInput)
            let record = record(isBent: image != nil)
            let space = context.destination.stored(in: source.pixelFormat).linear
            let palette = try EffectLibrary.table(.init([[ink, paper].map { color in EffectContext.convertLinearDisplayP3(context.resolveRGBA(color), to: space) }]), on: graph.commandQueue.device)
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, _ in
                [Pass("engraving", bindings: Pass.bindings([output, input, palette, image], buffers: [.value(record)]), library: .rendering)]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EngravedLines: @retroactive Equatable { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension Angle { internal var turned: Float { radians.isFinite ? Float(radians.truncatingRemainder(dividingBy: 2 * .pi)) : 0 } }

extension Float { fileprivate func held(from least: Float, or fallback: Float) -> Float { isFinite ? max(least, self) : fallback } }

extension SurfaceEffect where Self == FinishingEffect.Deband { public static var deband: Self { Self() } }
extension SurfaceEffect where Self == FinishingEffect.EdgeAntialias { public static var edgeAntialias: Self { Self() } }
extension SurfaceEffect where Self == FinishingEffect.LightLeak { public static func lightLeak(_ color: Color) -> Self { Self(color: color) } }
