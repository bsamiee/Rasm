internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum InlineFunction: String, EffectFunction {
    case gauge = "radial_gauge"

    var usage: Shader.UsageType { .colorEffect }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GlyphRevealEffect: InlineSurfaceEffect, TextRenderer {
    public enum Axis: Equatable, Sendable {
        case horizontal
        case vertical
    }

    public struct Glyph: Equatable, Sendable {
        public let span: Range<Float>
        public let index: UInt32

        public init(span: Range<Float>, index: UInt32) {
            self.span = span
            self.index = index
        }
    }

    public struct Line: Equatable, Sendable {
        public let span: Range<Float>
        public let glyphs: [Glyph]

        public init(span: Range<Float>, glyphs: [Glyph]) {
            let ordered = glyphs.filter { glyph in !glyph.span.isEmpty && glyph.span.lowerBound.isFinite && glyph.span.upperBound.isFinite }.sorted { first, second in
                first.span.lowerBound < second.span.lowerBound
            }
            precondition(ordered.adjacentPairs().allSatisfy { first, second in first.span.upperBound <= second.span.lowerBound })
            self.span = span
            self.glyphs = ordered
        }
    }

    public enum Profile: Equatable, Sendable {
        case fade
        case rise(distance: Float)
        case blur(radius: Float)
        case ink(grain: Float, softness: Float = 0.16)
        case combined(rise: Float = 0, blur: Float = 0, grain: Float = 0, softness: Float = 0.16)

        internal var controls: (rise: Float, blur: Float, grain: Float, softness: Float) {
            let (rise, blur, grain, softness): (Float, Float, Float, Float) =
                switch self {
                case .fade: (0, 0, 0, 0)
                case .rise(let distance): (distance, 0, 0, 0)
                case .blur(let radius): (0, radius, 0, 0)
                case .ink(let grain, let softness): (0, 0, max(grain, Float.leastNormalMagnitude), softness)
                case .combined(let rise, let blur, let grain, let softness): (rise, blur, grain, softness)
                }
            return (rise.isFinite ? rise : 0, blur.isFinite ? max(0, blur) : 0, grain.isFinite ? max(0, grain) : 0, RasterVisualization.unit(softness))
        }
    }

    public let lines: [Line]
    public private(set) var elapsed: Float
    public let stagger: Float
    public let duration: Float
    public let axis: Axis
    public let profile: Profile

    public init(glyphs: [Glyph], elapsed: Float, stagger: Float, duration: Float, axis: Axis = .horizontal, profile: Profile = .fade) {
        self.init(
            elapsed: elapsed, stagger: stagger, duration: duration, lines: [Line(span: -Float.greatestFiniteMagnitude..<Float.greatestFiniteMagnitude, glyphs: glyphs)], axis: axis, profile: profile)
    }

    public init(elapsed: Float, stagger: Float, duration: Float, lines: [Line] = [], axis: Axis = .horizontal, profile: Profile = .fade) {
        let ordered = lines.filter { line in !line.span.isEmpty && !line.glyphs.isEmpty }.sorted { first, second in first.span.lowerBound < second.span.lowerBound }
        precondition(ordered.adjacentPairs().allSatisfy { first, second in first.span.upperBound <= second.span.lowerBound })
        self.lines = ordered
        self.elapsed = elapsed.isFinite ? elapsed : 0
        self.stagger = stagger.isFinite ? max(stagger, 0) : 0
        self.duration = duration.isFinite ? max(duration, Float.ulpOfOne) : Float.ulpOfOne
        self.axis = axis
        self.profile = profile
    }

    public var animatableData: Float {
        get { elapsed }
        set { elapsed = newValue.isFinite ? newValue : 0 }
    }

    internal static func ranks<Index: Comparable & Hashable>(_ ranges: some Sequence<ClosedRange<Index>>) -> [Index: Int] {
        let ordered = ranges.sorted { earlier, later in earlier.lowerBound < later.lowerBound }
        let ends = ordered.lazy.map(\.upperBound).reductions(max)
        let steps = zip(ends, ordered.dropFirst()).map { end, next in end < next.lowerBound ? 1 : 0 }
        return Dictionary(zip(ordered.lazy.map(\.lowerBound), steps.reductions(0, +)), uniquingKeysWith: { first, _ in first })
    }

    internal func progress(at rank: Int) -> Float {
        let time = Double(elapsed) - Double(stagger) * Double(rank)
        let t = Float(min(max(time / Double(duration), 0), 1))
        return t * t * t * (t * (t * 6 - 15) + 10)
    }

    internal static func groupShader(phase: Float, radius: Float, grain: Float, vertical: Bool, softness: Float = 0.16) -> Shader {
        Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "glyph_reveal_group"), arguments: [.float4(phase, radius, grain, vertical ? 1 : 0), .float(softness)])
    }

    public var displayPadding: EdgeInsets {
        let (rise, blur, _, _) = profile.controls
        let before = CGFloat(max(-rise, 0) + blur)
        let after = CGFloat(max(rise, 0) + blur)
        return axis == .vertical ? EdgeInsets(top: 0, leading: before, bottom: 0, trailing: after) : EdgeInsets(top: before, leading: 0, bottom: after, trailing: 0)
    }

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let placed = layout.flatMap { line in line.flatMap { run in run.map { slice in (slice: slice, range: slice.characterIndices.minAndMax().map { $0.min...$0.max }) } } }
        let ranks = Self.ranks(placed.lazy.compactMap(\.range))
        let slices = placed.map { item in (slice: item.slice, phase: item.range.flatMap { ranks[$0.lowerBound] }.map { progress(at: $0) } ?? 1) }
        let (rise, blur, grain, softness) = (context.environment.accessibilityReduceMotion ? Profile.fade : profile).controls
        let pixel = Float(1 / max(context.environment.displayScale, 1))
        let vertical = axis == .vertical
        switch slices.firstIndex(where: { $0.phase != 1 }) {
        case nil: layout.forEach { context.draw($0) }
        case .some:
            slices.chunked(on: \.phase).forEach { phase, slices in
                switch phase {
                case 0: ()
                case 1: slices.forEach { context.draw($0.slice) }
                default:
                    var group = context
                    let distance = CGFloat(rise * (1 - phase))
                    let radius = CGFloat(blur * (1 - phase))
                    let shader = blur > 0 || grain > 0 ? Self.groupShader(phase: phase, radius: Float(radius), grain: grain > 0 ? max(grain, pixel) : 0, vertical: vertical, softness: softness) : nil
                    group.translateBy(x: vertical ? distance : 0, y: vertical ? 0 : distance)
                    group.opacity *= shader == nil ? Double(phase) : 1
                    shader.map { effect in group.addFilter(.layerShader(effect, maxSampleOffset: vertical ? CGSize(width: radius, height: 0) : CGSize(width: 0, height: radius))) }
                    group.drawLayer { layer in slices.forEach { layer.draw($0.slice, options: rise == 0 ? [] : .disablesSubpixelQuantization) } }
                }
            }
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let (distance, radius, grain, softness) = budget.sampleScale == 1 && !budget.prefersTransitionCrossfade ? profile.controls : Profile.fade.controls
        let reach = CGFloat(abs(distance) + radius)
        let offsets = lines.map(\.glyphs.count).reductions(0, +)
        let rows = zip(lines, offsets.adjacentPairs()).flatMap { line, offset in [line.span.lowerBound, line.span.upperBound, Float(offset.0), Float(offset.1)] }
        let shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "glyph_reveal"),
            arguments: [
                .boundingRect, .floatArray(lines.flatMap { line in line.glyphs.flatMap { glyph in [glyph.span.lowerBound, glyph.span.upperBound, Float(glyph.index)] } }), .floatArray(rows),
                .float4(elapsed, stagger, duration, grain > 0 ? max(grain, Float(context.pixelLength)) : 0), .float4(distance, radius, axis == .vertical ? 1 : 0, softness)
            ])
        return .layer(shader, maxSampleOffset: axis == .vertical ? CGSize(width: reach, height: 0) : CGSize(width: 0, height: reach))
    }
}

public struct RadialGaugeEffect: DrawnEffect {
    public let value: Float
    public let range: ClosedRange<Float>
    public let start: Angle
    public let width: Float
    public let ramp: [Color]
    public let track: Color
    public let tickCount: UInt16
    public let tickLength: Float
    public let tickColor: Color
    public let glowRadius: Float
    public let glowOpacity: Float
    public let glowFalloff: Float
    public let overflowTrackOpacity: Float
    public let widthLimit: SIMD2<Float>

    public init(
        value: Float, range: ClosedRange<Float>, width: Float, ramp: [Color], start: Angle = .degrees(-90), track: Color = .clear, tickCount: UInt16 = 0, tickLength: Float = 0,
        tickColor: Color = .primary, glowRadius: Float = 0, glowOpacity: Float = 0, glowFalloff: Float = 3, overflowTrackOpacity: Float = 0.7,
        widthLimit: (oneTurn: Float, twoTurns: Float) = (0.5, 0.22)
    ) {
        precondition(range.lowerBound.isFinite && range.upperBound.isFinite && range.upperBound > range.lowerBound && !ramp.isEmpty)
        self.value = value.isFinite ? value : range.lowerBound
        self.range = range
        self.start = start.radians.isFinite ? start : .zero
        self.width = width.isFinite ? max(width, 0) : 0
        self.ramp = ramp
        self.track = track
        self.tickCount = tickCount
        self.tickLength = tickLength.isFinite ? max(tickLength, 0) : 0
        self.tickColor = tickColor
        self.glowRadius = glowRadius.isFinite ? max(glowRadius, 0) : 0
        self.glowOpacity = RasterVisualization.unit(glowOpacity)
        self.glowFalloff = glowFalloff.isFinite ? max(glowFalloff, 0) : 0
        self.overflowTrackOpacity = RasterVisualization.unit(overflowTrackOpacity)
        self.widthLimit = SIMD2(RasterVisualization.unit(widthLimit.oneTurn), min(0.25, RasterVisualization.unit(widthLimit.twoTurns)))
    }

    public var authoredColors: Set<Color> { Set(ramp + [track, tickColor]) }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let progress = Float(min(max((Double(value) - Double(range.lowerBound)) / (Double(range.upperBound) - Double(range.lowerBound)), 0), 2))
        let turn = Float(start.radians.truncatingRemainder(dividingBy: 2 * Double.pi) / (2 * Double.pi))
        let pixel = Float(context.pixelLength)
        let available = max(0, Float(min(size.width, size.height)) * 0.5 - tickLength - max(pixel, glowRadius))
        let halfWidth = min(width * 0.5, available * (progress > 1 ? widthLimit.y : widthLimit.x))
        let outer = available - halfWidth
        let inner = max(0, outer - 2 * halfWidth - min(pixel, halfWidth * 0.5))
        let trackOpacity: Float = progress > 1 && inner > 0 ? overflowTrackOpacity : 1
        let begin = turn * 2 * Float.pi
        let end = (turn + progress) * 2 * Float.pi
        let geometry = simd_float4x4(
            SIMD4(progress, halfWidth, turn, glowOpacity), SIMD4(Float(tickCount), tickLength, glowRadius, Float(ramp.count)), SIMD4(outer, inner, trackOpacity, glowFalloff),
            SIMD4(cos(begin), sin(begin), cos(end), sin(end)))
        return EffectDraw(InlineFunction.gauge, geometry, colors: ([track, tickColor] + ramp).map(context.resolveRGBA))
    }
}

public struct ImageComparisonEffect: InlineSurfaceEffect {
    public let candidate: Image
    public let mode: RasterVisualization.Comparison
    public let alignment: CGAffineTransform
    public let ramp: [Color]

    public init(candidate: Image, mode: RasterVisualization.Comparison, ramp: [Color], normalizedAlignment: CGAffineTransform = .identity) {
        precondition(!ramp.isEmpty)
        self.candidate = candidate
        self.mode = mode
        alignment = normalizedAlignment
        self.ramp = ramp
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let traits = mode.traits
        let radius = min(traits.radius, UInt32(budget.maxBlurTaps))
        let pixel = Float(context.pixelLength)
        let flags = traits.mode.rawValue | (traits.axis << 2) | (radius << 3)
        let reach = CGFloat(radius) * context.pixelLength
        let style = traits.style
        return .layer(
            Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "image_compare_layer"),
                arguments: [
                    .boundingRect, .image(candidate), .float4(alignment.a, alignment.c, alignment.b, alignment.d), .float4(Float(alignment.tx), Float(alignment.ty), pixel, Float(flags)),
                    .float4(style.x, style.y, style.z, style.w)
                ] + EffectDraw.destinationColorProbes.map(Shader.Argument.color) + [.colorArray(ramp)]), maxSampleOffset: CGSize(width: reach, height: reach))
    }
}
