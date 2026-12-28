internal import Color
internal import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FinishingFunction: String, EffectFunction {
    case gainMap = "effect_gain_decode"
    case deband = "effect_deband"
    case antialias = "effect_antialias"
    case engraving

    var name: String { textureName.map { kernel in "\(kernel)_view" } ?? rawValue }

    var textureName: String? {
        switch self {
        case .gainMap, .deband, .antialias: rawValue
        case .engraving: nil
        }
    }

    var usage: Shader.UsageType {
        switch self {
        case .gainMap, .engraving: .colorEffect
        case .deband, .antialias: .layerEffect
        }
    }
}

public enum FinishingEffect: Sendable {
    @MemberwiseInit(.public) public struct GainMap: RenderedEffect {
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

        private func record(weight: Float) -> Gain_decode {
            let lanes: (SIMD3<Float>) -> packed_float3 = { value in .init(channels == .rgb ? value : SIMD3(repeating: value.x)) }
            return Gain_decode(
                minimum: lanes(minimumLogGain), maximum: lanes(maximumLogGain), gamma: lanes(gamma), standard_offset: lanes(standardOffset), alternate_offset: lanes(hdrOffset), weight: weight,
                channels: channels == .rgb ? 3 : 1)
        }

        private func weight(on display: Float) -> Float {
            let shown = Double(simd_clamp(display, headroom.lowerBound, headroom.upperBound))
            let (low, high) = (log2(Double(headroom.lowerBound)), log2(Double(headroom.upperBound)))
            return Float(simd_clamp((log2(shown) - low) / (high - low), 0, 1))
        }

        public func draw(in frame: EffectFrame) -> EffectDraw { fault == nil ? EffectDraw(FinishingFunction.gainMap, record(weight: weight(on: frame.context.headroom)), images: [image]) : .unchanged }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try refuseFault()
            try RenderingError.require(textures.picture != nil, .requiredInput)
            try draw(in: frame).encode(source: source, destination: textures.destination, context: frame.context, into: &graph, image: textures.picture)
        }

        public func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, to gain: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
            try refuseFault()
            try gain.requireExtent(of: [standard, hdr])
            let map = record(weight: 0)
            let weights = channels == .rgb ? .zero : Gamut.sRGB.luminanceWeights
            let settings = Gain_encode(
                minimum: map.minimum, maximum: map.maximum, gamma: map.gamma, standard_offset: map.standard_offset, alternate_offset: map.alternate_offset, luminance: .init(weights))
            try EffectLibrary.encode([Pass("gain_encode", bindings: Pass.bindings([gain, standard, hdr], buffers: [.value(settings)]), library: .imaging)], into: &graph)
        }

        private func refuseFault() throws(RenderingError) {
            switch fault {
            case let fault?: throw fault
            case nil: ()
            }
        }
    }

    @MemberwiseInit(.public) public struct Deband: DrawnEffect {
        public var radius: Float = 16 / 1080
        public var threshold: Float = 2 / 255
        public var dither: Float = 1

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let size = frame.bounds.size
            let side = Float(max(1, min(size.width, size.height)))
            let record = ImagingLayout.Deband(
                radius: min(radius.held(from: 0, or: 0) * side, Float(max(size.width, size.height))), threshold: threshold.held(from: 0, or: 0), dither: dither.held(from: 0, or: 0), step: 1 / 255)
            return EffectDraw(FinishingFunction.deband, record, reach: .square(record.radius))
        }
    }

    @MemberwiseInit(.public) public struct EdgeAntialias: RenderedEffect {
        public var threshold: Float = 0.06
        public var searchLength: UInt8 = 12
        public var protection: Image? = nil

        private func record(budget: EffectBudget, encoded: Bool) -> Antialias {
            Antialias(
                light: .init(Gamut.sRGB.luminanceWeights), threshold: min(threshold.held(from: 0, or: 0.06), 1), search: UInt32(max(1, Double(searchLength) * budget.sampleScale)),
                encoded: encoded ? 1 : 0)
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = record(budget: frame.budget, encoded: false)
            return EffectDraw(FinishingFunction.antialias, record, images: [protection], reach: .square(Float(record.search) * Float(frame.context.pixelLength)))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            try RenderingError.require(protection == nil || textures.picture != nil, .requiredInput)
            let stored = frame.context.destination.stored(in: source.pixelFormat)
            try RenderingError.require(stored == frame.context.destination.stored(in: textures.destination.pixelFormat), .pixelFormat(textures.destination.pixelFormat))
            let settings = Pass.Argument.value(record(budget: frame.budget, encoded: stored != stored.linear))
            let signal = try textures.session.resources(of: Self.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: source.width, height: source.height, pixelFormat: .rg16Float, label: "Finishing.EdgeSignal")
            }
            let passes = [
                Pass("imaging_antialias_signal", bindings: Pass.bindings([signal, source], buffers: [settings]), library: .imaging),
                Pass("imaging_antialias", bindings: Pass.bindings([textures.destination, source, signal, textures.picture], buffers: [settings]), library: .imaging)
            ]
            try EffectLibrary.encode(passes, into: &graph, label: "Effects.Antialias")
        }
    }

    @MemberwiseInit(.public) public struct LineEngraving: RenderedEffect {
        public enum Relief: Equatable, Sendable {
            case height
            case encodedNormal
        }

        public var spacing: Float
        public var first: Hatch_layer = .engraved
        public var crossing: Hatch_layer = .engravedCrossing
        public var bend: Float
        public var toning: Float = 0
        public var ink: Color
        public var paper: Color
        public var relief: Relief = .height
        public var map: Image? = nil

        public var authoredColors: Set<Color> { [ink, paper] }

        public func draw(in frame: EffectFrame) -> EffectDraw { draw(isBent: map != nil, context: frame.context) }

        private func draw(isBent: Bool, context: EffectContext) -> EffectDraw {
            EffectDraw(FinishingFunction.engraving, record(isBent: isBent), colors: [context.resolveRGBA(ink), context.resolveRGBA(paper)], images: [map])
        }

        private func record(isBent: Bool, ink: SIMD4<Float> = .zero, paper: SIMD4<Float> = .zero) -> Engraving {
            let kind: Hatch_relief =
                switch (isBent, relief) {
                case (false, _): hatch_relief_none
                case (true, .height): hatch_relief_height
                case (true, .encodedNormal): hatch_relief_normal
                }
            func spaced(_ layer: Hatch_layer) -> Hatch_layer {
                var spaced = layer
                spaced.spacing = spacing.held(from: 1, or: 1)
                return spaced
            }
            let hatching = ImagingLayout.Hatching(
                ink: ink, paper: paper, luminance: .init(Gamut.sRGB.luminanceWeights), hand: 0, following: 0, toning: toning.isFinite ? simd_clamp(toning, 0, 1) : 0, bend: bend.isFinite ? bend : 0,
                relief: kind, layers: 2, seed: 0)
            return Engraving(hatching: hatching, layers: (spaced(first), spaced(crossing)))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try RenderingError.require(map == nil || textures.picture != nil, .requiredInput)
            let engraving = record(
                isBent: textures.picture != nil, ink: FinishingEffect.light(ink, in: frame.context, for: source.pixelFormat),
                paper: FinishingEffect.light(paper, in: frame.context, for: source.pixelFormat))
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) { input, output, _ in
                [
                    Pass(
                        "imaging_hatching", bindings: Pass.bindings([output, input, textures.picture], buffers: [.value(engraving.hatching), .array([engraving.layers.0, engraving.layers.1])]),
                        library: .imaging)
                ]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Hatch_layer { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension Angle { internal var turned: Float { radians.isFinite ? Float(radians.truncatingRemainder(dividingBy: 2 * .pi)) : 0 } }

extension Float { fileprivate func held(from least: Float, or fallback: Float) -> Float { isFinite ? max(least, self) : fallback } }

extension SurfaceEffect where Self == FinishingEffect.Deband { public static var deband: Self { Self() } }
extension SurfaceEffect where Self == FinishingEffect.EdgeAntialias { public static var edgeAntialias: Self { Self() } }
