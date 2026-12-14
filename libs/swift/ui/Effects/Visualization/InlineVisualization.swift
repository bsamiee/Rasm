internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
public import SwiftUI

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
            precondition(zip(ordered, ordered.dropFirst()).allSatisfy { first, second in first.span.upperBound <= second.span.lowerBound })
            self.span = span
            self.glyphs = ordered
        }
    }

    public enum Profile: Equatable, Sendable {
        case fade
        case rise(distance: Float)
        case blur(radius: Float)
        case ink(grain: Float)

        internal var controls: (rise: Float, blur: Float, grain: Float) {
            switch self {
            case .fade: (0, 0, 0)
            case .rise(let distance): (distance.isFinite ? distance : 0, 0, 0)
            case .blur(let radius): (0, radius.isFinite ? max(radius, 0) : 0, 0)
            case .ink(let grain): (0, 0, grain.isFinite ? max(grain, Float.leastNormalMagnitude) : Float.leastNormalMagnitude)
            }
        }
    }

    public let lines: [Line]
    public private(set) var elapsed: Float
    public let stagger: Float
    public let duration: Float
    public let axis: Axis
    public let profile: Profile

    public init(elapsed: Float, stagger: Float, duration: Float, axis: Axis = .horizontal, profile: Profile = .fade) {
        self.init(lines: [], elapsed: elapsed, stagger: stagger, duration: duration, axis: axis, profile: profile)
    }

    public init(glyphs: [Glyph], elapsed: Float, stagger: Float, duration: Float, axis: Axis = .horizontal, profile: Profile = .fade) {
        self.init(
            lines: [Line(span: -Float.greatestFiniteMagnitude..<Float.greatestFiniteMagnitude, glyphs: glyphs)], elapsed: elapsed, stagger: stagger, duration: duration, axis: axis, profile: profile)
    }

    public init(lines: [Line], elapsed: Float, stagger: Float, duration: Float, axis: Axis = .horizontal, profile: Profile = .fade) {
        let ordered = lines.filter { line in !line.span.isEmpty && !line.glyphs.isEmpty }.sorted { first, second in first.span.lowerBound < second.span.lowerBound }
        precondition(zip(ordered, ordered.dropFirst()).allSatisfy { first, second in first.span.upperBound <= second.span.lowerBound })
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

    internal static func groupShader(phase: Float, radius: Float, grain: Float, vertical: Bool) -> Shader {
        Shader(function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "glyph_reveal_group"), arguments: [.float4(phase, radius, grain, vertical ? 1 : 0)])
    }

    public var displayPadding: EdgeInsets {
        let (rise, blur, _) = profile.controls
        let before = CGFloat(max(-rise, 0) + blur)
        let after = CGFloat(max(rise, 0) + blur)
        return axis == .vertical ? EdgeInsets(top: 0, leading: before, bottom: 0, trailing: after) : EdgeInsets(top: before, leading: 0, bottom: after, trailing: 0)
    }

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let placed = layout.flatMap { line in line.flatMap { run in run.map { slice in (slice: slice, range: slice.characterIndices.minAndMax().map { $0.min...$0.max }) } } }
        let ranks = Self.ranks(placed.lazy.compactMap(\.range))
        let slices = placed.map { item in (slice: item.slice, phase: item.range.flatMap { ranks[$0.lowerBound] }.map { progress(at: $0) } ?? 1) }
        let (rise, blur, grain) = (context.environment.accessibilityReduceMotion ? Profile.fade : profile).controls
        let pixel = Float(1 / max(context.environment.displayScale, 1))
        let vertical = axis == .vertical
        switch slices.firstIndex(where: { $0.phase != 1 }) {
        case nil: layout.forEach { context.draw($0) }
        case .some:
            slices.chunked(on: \.phase).forEach { phase, slices in
                switch phase {
                case 0: ()
                case 1: slices.forEach { context.draw($0.slice) }
                case _ where blur > 0 || grain > 0:
                    var group = context
                    let radius = CGFloat(blur * (1 - phase))
                    let shader = Self.groupShader(phase: phase, radius: Float(radius), grain: grain > 0 ? max(grain, pixel) : 0, vertical: vertical)
                    group.addFilter(.layerShader(shader, maxSampleOffset: vertical ? CGSize(width: radius, height: 0) : CGSize(width: 0, height: radius)))
                    group.drawLayer { layer in slices.forEach { layer.draw($0.slice) } }
                default:
                    var group = context
                    let distance = CGFloat(rise * (1 - phase))
                    group.opacity *= Double(phase)
                    group.translateBy(x: vertical ? distance : 0, y: vertical ? 0 : distance)
                    group.drawLayer { layer in slices.forEach { layer.draw($0.slice, options: rise == 0 ? [] : .disablesSubpixelQuantization) } }
                }
            }
        }
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass {
        let (distance, radius, grain) = budget == .full ? profile.controls : Profile.fade.controls
        let reach = CGFloat(abs(distance) + radius)
        let offsets = lines.map(\.glyphs.count).reductions(0, +)
        let rows = zip(lines, offsets.adjacentPairs()).flatMap { line, offset in [line.span.lowerBound, line.span.upperBound, Float(offset.0), Float(offset.1)] }
        let shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "glyph_reveal"),
            arguments: [
                .boundingRect, .floatArray(lines.flatMap { line in line.glyphs.flatMap { glyph in [glyph.span.lowerBound, glyph.span.upperBound, Float(glyph.index)] } }), .floatArray(rows),
                .float4(elapsed, stagger, duration, max(grain, Float(context.pixelLength))), .float4(distance, radius, axis == .vertical ? 1 : 0, grain > 0 ? 1 : 0)
            ])
        return .layer(shader, maxSampleOffset: axis == .vertical ? CGSize(width: reach, height: 0) : CGSize(width: 0, height: reach))
    }
}

public struct RadialGaugeEffect: InlineSurfaceEffect {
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

    public init(
        value: Float, range: ClosedRange<Float>, width: Float, ramp: [Color], start: Angle = .degrees(-90), track: Color = .clear, tickCount: UInt16 = 0, tickLength: Float = 0,
        tickColor: Color = .primary, glowRadius: Float = 0, glowOpacity: Float = 0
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
        self.glowOpacity = glowOpacity.isFinite ? min(max(glowOpacity, 0), 1) : 0
    }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        let progress = Float(min(max((Double(value) - Double(range.lowerBound)) / (Double(range.upperBound) - Double(range.lowerBound)), 0), 2))
        let turn = Float(start.radians.truncatingRemainder(dividingBy: 2 * Double.pi) / (2 * Double.pi))
        return .color(
            Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "radial_gauge"),
                arguments: [
                    .boundingRect, .float4(progress, width, turn, glowOpacity), .float4(Float(tickCount), tickLength, glowRadius, Float(context.pixelLength)), .color(track), .color(tickColor),
                    .colorArray(ramp)
                ]))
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
        let radius = min(traits.radius, budget == .full ? 12 : 4)
        let pixel = Float(context.pixelLength)
        let flags = traits.mode.rawValue | (traits.axis << 2) | (radius << 3)
        let reach = CGFloat(radius) * context.pixelLength
        let style = traits.style
        return .layer(
            Shader(
                function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "image_compare_layer"),
                arguments: [
                    .boundingRect, .image(candidate), .float4(alignment.a, alignment.c, alignment.b, alignment.d), .float4(Float(alignment.tx), Float(alignment.ty), pixel, Float(flags)),
                    .float4(style.x, style.y, style.z, style.w), .colorArray(ramp)
                ]), maxSampleOffset: CGSize(width: reach, height: reach))
    }
}
