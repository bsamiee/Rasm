internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
internal import ShadingLayout
public import SwiftUI
public import Vector

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlyphRevealEffect: InlineSurfaceEffect, TextRenderer {
    @MemberwiseInit(.public) public struct Glyph: Equatable, Sendable {
        public let span: Range<Float>
        public let index: UInt32
    }

    public struct Line: Equatable, Sendable {
        public let span: Range<Float>
        public let glyphs: [Glyph]

        public init(span: Range<Float>, glyphs: [Glyph]) {
            self.span = span
            self.glyphs = glyphs.separated(by: \.span).map { glyph, span in Glyph(span: span, index: glyph.index) }
        }
    }

    public enum Profile: Equatable, Sendable {
        case fade
        case rise(distance: Float)
        case blur(radius: Float)
        case ink(grain: Float, softness: Float = 0.16)
        case combined(rise: Float = 0, blur: Float = 0, grain: Float = 0, softness: Float = 0.16)

        internal func controls(pixel: Float = 1) -> (rise: Float, blur: Float, grain: Float, softness: Float) {
            let (rise, blur, grain, softness): (Float, Float, Float, Float) =
                switch self {
                case .fade: (0, 0, 0, 0)
                case .rise(let distance): (distance, 0, 0, 0)
                case .blur(let radius): (0, radius, 0, 0)
                case .ink(let grain, let softness): (0, 0, max(grain, Float.leastNormalMagnitude), softness)
                case .combined(let rise, let blur, let grain, let softness): (rise, blur, grain, softness)
                }
            let size = grain.isFinite && grain > 0 ? max(grain, pixel) : 0
            return (rise.isFinite ? rise : 0, blur.isFinite ? max(blur, 0) : 0, size, softness.isFinite ? min(max(softness, 0), 1) : 0)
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
        self.lines = lines.filter { line in !line.glyphs.isEmpty }.separated(by: \.span).map { line, span in Line(span: span, glyphs: line.glyphs) }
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

    public var displayPadding: EdgeInsets {
        let (rise, blur, _, _) = profile.controls()
        let before = CGFloat(max(-rise, 0) + blur)
        let after = CGFloat(max(rise, 0) + blur)
        return axis == .vertical ? EdgeInsets(top: 0, leading: before, bottom: 0, trailing: after) : EdgeInsets(top: before, leading: 0, bottom: after, trailing: 0)
    }

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let placed = layout.flatMap { line in line.flatMap { run in run.map { slice in (slice: slice, range: slice.characterIndices.minAndMax().map { $0.min...$0.max }) } } }
        let ranks = GlyphField.ranks(placed.lazy.compactMap(\.range))
        let slices = placed.map { item in (slice: item.slice, phase: item.range.flatMap { ranks[$0.lowerBound] }.map { progress(at: $0) } ?? 1) }
        let pixel = Float(1 / max(context.environment.displayScale, 1))
        let (rise, blur, grain, softness) = (context.environment.accessibilityReduceMotion ? Profile.fade : profile).controls(pixel: pixel)
        let vertical = axis == .vertical
        let direction = vertical ? CGSize(width: 1, height: 0) : CGSize(width: 0, height: 1)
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
                    let radius = blur * (1 - phase)
                    let reach = CGSize(width: direction.width * CGFloat(radius), height: direction.height * CGFloat(radius))
                    let (opacity, filters): (Double, [GraphicsContext.Filter]) =
                        switch (blur, grain) {
                        case (0, 0): (Double(phase), [])
                        default: (1, [.layerShader(Self.groupShader(phase: phase, radius: radius, grain: grain, vertical: vertical, softness: softness), maxSampleOffset: reach)])
                        }
                    group.translateBy(x: direction.width * distance, y: direction.height * distance)
                    group.opacity *= opacity
                    filters.forEach { group.addFilter($0) }
                    group.drawLayer { layer in slices.forEach { layer.draw($0.slice, options: rise == 0 ? [] : .disablesSubpixelQuantization) } }
                }
            }
        }
    }

    public func appearance(at rank: Int) -> GlyphField.Appearance {
        let (shown, (rise, blur, grain, softness)) = (progress(at: rank), profile.controls())
        let way: SIMD2<Float> = (1 - shown) * (axis == .vertical ? SIMD2(1, 0) : SIMD2(0, 1))
        return GlyphField.Appearance(shown: shown, shift: rise * way, blur: blur * way, grain: grain, softness: softness)
    }

    internal func progress(at rank: Int) -> Float {
        let time = Double(elapsed) - Double(stagger) * Double(rank)
        let t = Float(min(max(time / Double(duration), 0), 1))
        return t * t * t * (t * (t * 6 - 15) + 10)
    }

    internal static func groupShader(phase: Float, radius: Float, grain: Float, vertical: Bool, softness: Float = 0.16) -> Shader {
        Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "glyph_reveal_group"),
            arguments: [.data(Data(elements: [shader_group_reveal(phase: phase, blur: radius, grain: grain, softness: softness, vertical: vertical ? 1 : 0)]))])
    }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        let (distance, radius, grain, softness) = (frame.budget.prefersTransitionCrossfade ? Profile.fade : profile).controls(pixel: Float(frame.context.pixelLength))
        let reach = CGFloat(abs(distance) + radius)
        let offsets = lines.lazy.reductions(0) { first, line in first + line.glyphs.count }
        let rows = zip(lines, offsets.adjacentPairs()).map { line, offset in shader_reveal_line(start: line.span.lowerBound, end: line.span.upperBound, first: UInt32(offset.0), last: UInt32(offset.1))
        }
        let slots: [shader_reveal_slot] = lines.lazy.flatMap(\.glyphs).map { glyph in shader_reveal_slot(start: glyph.span.lowerBound, end: glyph.span.upperBound, rank: Float(glyph.index)) }
        let record = shader_glyph_reveal(
            elapsed: elapsed, stagger: stagger, duration: duration, grain: grain, rise: distance, blur: radius, softness: softness, vertical: axis == .vertical ? 1 : 0, lines: UInt32(rows.count))
        let shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: "glyph_reveal"),
            arguments: [.boundingRect, .data(Data(elements: [record])), .data(Data(elements: rows)), .data(Data(elements: slots))])
        return .layer(shader, maxSampleOffset: axis == .vertical ? CGSize(width: reach, height: 0) : CGSize(width: 0, height: reach))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    func separated(by span: (Element) -> Range<Float>) -> [(element: Element, span: Range<Float>)] {
        let ordered = map { element in (element: element, span: span(element)) }.filter { entry in entry.span.lowerBound.isFinite && entry.span.upperBound.isFinite }.sorted { first, second in
            first.span.lowerBound < second.span.lowerBound
        }
        let ends = ordered.lazy.reductions(-Float.greatestFiniteMagnitude) { end, entry in Swift.max(end, entry.span.upperBound) }
        return zip(ordered, ends).compactMap { entry, end in
            let start = Swift.max(entry.span.lowerBound, end)
            return start < entry.span.upperBound ? (entry.element, start..<entry.span.upperBound) : nil
        }
    }
}
