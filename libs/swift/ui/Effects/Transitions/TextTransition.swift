internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
public import Rendering
public import SwiftUI
public import Vector

// --- [TYPES] ---------------------------------------------------------------------------

public struct TextTransition: InlineSurfaceEffect, TextRenderer, UnkeptEffect {
    public enum Unit: Sendable {
        case letter
        case run
        case line
    }

    public enum Change: Equatable, Sendable {
        case fade
        case ink(grain: Float, softness: Float = 0.16)
        case picture(PictureTransition<FlatGeometry>)
    }

    @MemberwiseInit(.public) public struct Profile: Equatable, Sendable {
        public static let fade = Self()

        public var rise: Float = 0
        public var blur: Float = 0
        public var change: Change = .fade

        public static func rise(distance: Float) -> Self { Self(rise: distance) }

        public static func blur(radius: Float) -> Self { Self(blur: radius) }

        public static func ink(grain: Float, softness: Float = 0.16) -> Self { Self(change: .ink(grain: grain, softness: softness)) }

        public static func picture(_ transition: PictureTransition<FlatGeometry>) -> Self { Self(change: .picture(transition)) }
    }

    @MemberwiseInit(.public) public struct Slot: Equatable, Sendable {
        public let span: Range<Float>
        public let rank: Int
    }

    public struct Line: Equatable, Sendable {
        public let span: Range<Float>
        public let slots: [Slot]

        public init(span: Range<Float> = -Float.greatestFiniteMagnitude..<Float.greatestFiniteMagnitude, slots: [Slot]) {
            self.span = span
            self.slots = slots.separated(by: \.span).map { slot, span in Slot(span: span, rank: slot.rank) }
        }
    }

    private struct Letter {
        let slices: [Text.Layout.RunSlice]
        let shown: Float
        let line: Line
    }

    private struct Played {
        let side: Float?
        let reach: SIMD2<Float>
        let arguments: [Shader.Argument]
    }

    public let lines: [Line]
    public private(set) var elapsed: Float
    public let stagger: Float
    public let duration: Float
    public let axis: Axis
    public let unit: Unit
    public let leaves: Bool
    public let profile: Profile

    public init(elapsed: Float, stagger: Float, duration: Float, lines: [Line] = [], axis: Axis = .horizontal, unit: Unit = .letter, leaves: Bool = false, profile: Profile = .fade) {
        self.lines = lines.filter { line in !line.slots.isEmpty }.separated(by: \.span).map { line, span in Line(span: span, slots: line.slots) }
        (self.elapsed, self.stagger, self.duration) = (elapsed, stagger, duration)
        (self.axis, self.unit, self.leaves, self.profile) = (axis, unit, leaves, profile)
    }

    public var animatableData: Float {
        get { elapsed }
        set { elapsed = newValue }
    }

    public var drivers: EffectDriver { profile.change.picture?.drivers ?? [] }
    public var authoredColors: [EffectColor] { profile.change.picture?.authoredColors ?? [] }
    public var displayPadding: EdgeInsets {
        let held = record(of: profile).held
        let (before, after) = (CGFloat(max(-held.rise, 0) + held.blur), CGFloat(max(held.rise, 0) + held.blur))
        return axis == .vertical ? EdgeInsets(top: 0, leading: before, bottom: 0, trailing: after) : EdgeInsets(top: before, leading: 0, bottom: after, trailing: 0)
    }

    public func appearance(at rank: Int) -> GlyphField.Appearance {
        let held = record(of: profile).held
        let shown = held.shown(at: rank)
        let way: SIMD2<Float> = (1 - shown) * across
        return GlyphField.Appearance(shown: shown, shift: held.rise * way, blur: held.blur * way, grain: held.grain, softness: held.softness)
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { record(of: profile).refusals }

    private func record(of look: Profile, pixel: Float = 1) -> effect_text_transition {
        let (grain, softness): (Float, Float) =
            switch look.change {
            case .ink(let grain, let softness): (max(grain, pixel), softness)
            case .fade, .picture: (0, 0)
            }
        return effect_text_transition(
            elapsed: elapsed, stagger: stagger, duration: duration, rise: look.rise, blur: look.blur, grain: grain, softness: softness, vertical: axis == .vertical ? 1 : 0, leaving: leaves ? 1 : 0,
            lines: 0)
    }

    private var across: SIMD2<Float> { axis == .vertical ? SIMD2(1, 0) : SIMD2(0, 1) }

    // --- [DRAWING]

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let spanned = { (indices: [Text.Layout.CharacterIndex]) in indices.minAndMax().map { ends in ends.min...ends.max } }
        let placed = layout.flatMap { line -> [(slice: Text.Layout.RunSlice, range: ClosedRange<Text.Layout.CharacterIndex>?)] in
            let whole = unit == .line ? spanned(line.flatMap(\.characterIndices)) : nil
            return line.flatMap { run -> [(slice: Text.Layout.RunSlice, range: ClosedRange<Text.Layout.CharacterIndex>?)] in
                let part = unit == .run ? spanned(run.characterIndices) : whole
                return run.map { slice in (slice: slice, range: part ?? spanned(slice.characterIndices)) }
            }
        }
        let ranks = GlyphField.ranks(placed.lazy.compactMap(\.range))
        let last = ranks.values.max() ?? 0
        let held = record(of: profile).held
        let pieces = placed.map { piece in
            let rank = piece.range.flatMap { range in ranks[range.lowerBound] } ?? last
            return (slice: piece.slice, rank: rank, shown: held.shown(at: rank))
        }
        let look = context.environment.accessibilityReduceMotion ? .fade : profile
        let picture = look.change.picture
        let pixel = context.environment.pixelLength
        let settled = pieces.allSatisfy { piece in piece.shown == 1 }
        let moving = settled ? [] : pieces
        let runs = moving.chunked { first, second in first.shown == second.shown && (picture == nil || first.rank == second.rank) }
        let letters: [Letter] = runs.compactMap { pieces in
            pieces.first.map { first in
                let frame = pieces.reduce(CGRect.null) { frame, piece in frame.union(piece.slice.typographicBounds.rect) }
                return Letter(slices: pieces.map(\.slice), shown: first.shown, line: line(around: frame, rank: first.rank, pixel: pixel))
            }
        }
        let played = (settled ? nil : picture).map { picture in
            self.played(
                picture, over: letters.map(\.line), in: EffectFrame(size: .zero, context: EffectContext(resolving: context.environment, authoredColors: picture.authoredColors, time: Double(elapsed))))
        }
        (settled ? Array(layout) : []).forEach { line in context.draw(line) }
        letters.forEach { letter in
            switch letter.shown {
            case 0: ()
            case 1: letter.slices.forEach { slice in context.draw(slice) }
            default: draw(letter, look: look, played: played, pixel: Float(pixel), in: context)
            }
        }
    }

    private func draw(_ letter: Letter, look: Profile, played: Played?, pixel: Float, in context: GraphicsContext) {
        let held = record(of: look, pixel: pixel).held
        let moved = played == nil ? held.rise * (1 - letter.shown) * across : .zero
        let shaded = played != nil || held.blur > 0 || held.grain > 0
        let filters = (shaded ? [letter.line] : []).map { line in
            let (shader, reach) = shader(of: [line], alone: true, look: look, played: played, from: .float4(0, 0, 0, 0), pixel: pixel)
            return GraphicsContext.Filter.layerShader(shader, maxSampleOffset: reach)
        }
        var group = context
        group.translateBy(x: CGFloat(moved.x), y: CGFloat(moved.y))
        group.opacity *= shaded ? 1 : Double(letter.shown)
        filters.forEach { filter in group.addFilter(filter) }
        group.drawLayer { layer in letter.slices.forEach { slice in layer.draw(slice, options: moved == .zero ? [] : .disablesSubpixelQuantization) } }
    }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        let look = frame.budget.prefersTransitionCrossfade ? .fade : profile
        let within = 0..<Float(axis == .vertical ? frame.bounds.width : frame.bounds.height)
        let seen = lines.map { line in Line(span: line.span.clamped(to: within), slots: line.slots) }
        let played = look.change.picture.map { picture in self.played(picture, over: seen, in: frame) }
        let (shader, reach) = shader(of: seen, alone: false, look: look, played: played, from: .boundingRect, pixel: Float(frame.context.pixelLength))
        return seen.isEmpty ? .disabled : .layer(shader, maxSampleOffset: reach)
    }

    // --- [SHADERS]

    private func line(around frame: CGRect, rank: Int, pixel: CGFloat) -> Line {
        let whole = frame.insetBy(dx: min(0, 0.5 * (frame.width - pixel)), dy: min(0, 0.5 * (frame.height - pixel)))
        let (right, down) = (Float(whole.minX)..<Float(whole.maxX), Float(whole.minY)..<Float(whole.maxY))
        return axis == .vertical ? Line(span: right, slots: [Slot(span: down, rank: rank)]) : Line(span: down, slots: [Slot(span: right, rank: rank)])
    }

    private func played(_ transition: PictureTransition<FlatGeometry>, over lines: [Line], in frame: EffectFrame) -> Played {
        let height = lines.lazy.map(\.span.length).max() ?? 1
        let width = lines.lazy.flatMap(\.slots).map(\.span.length).max() ?? 1
        let extent = pointwiseMax(axis == .vertical ? SIMD2(height, width) : SIMD2(width, height), SIMD2(repeating: Float(frame.context.pixelLength)))
        let size = CGSize(width: CGFloat(extent.x), height: CGFloat(extent.y))
        let posed = transition.posed(in: TransitionStage(progress: 0.5, frame: EffectFrame(size: size, context: frame.context, budget: frame.budget)))
        let stated = posed.record.scene.frame.side
        let side: Float? = transition.measuresPoints ? nil : stated > 0 ? stated : 1
        var record = posed.record
        record.scene.frame.side = side.map { side in side * extent.min() / max(height, .leastNormalMagnitude) } ?? extent.min()
        let reach = withUnsafePointer(to: record) { transition in unsafe effect_transition_reach(transition, extent) }
        let fields = TransitionFieldGrid.arguments(transition.motion) + TransitionFieldGrid.arguments(transition.guide?.grid)
        let guide: [Shader.Argument] = [.image(posed.field ?? EffectDraw.blank), .float2(posed.field == nil ? .zero : size)]
        let parts: [[Shader.Argument]] = [[record.scene.data], fields, Self.probes, guide]
        return Played(side: side, reach: SIMD2(reach.x, reach.y), arguments: Array(parts.joined()))
    }

    private static let probes = EffectDraw.destinationColorProbes.map(Shader.Argument.color)
    private static let still: [Shader.Argument] = {
        let parts: [[Shader.Argument]] = [[.data(Data())], TransitionFieldGrid.arguments(nil), TransitionFieldGrid.arguments(nil), probes, [.image(EffectDraw.blank), .float2(CGSize.zero)]]
        return Array(parts.joined())
    }()

    private func shader(of lines: [Line], alone: Bool, look: Profile, played: Played?, from origin: Shader.Argument, pixel: Float) -> (shader: Shader, reach: CGSize) {
        var record = record(of: look, pixel: pixel).held
        (record.rise, record.lines) = (alone && played == nil ? 0 : record.rise, alone ? 0 : UInt32(lines.count))
        let firsts = lines.reductions(0) { first, line in first + line.slots.count }
        let rows = zip(lines, firsts.adjacentPairs()).map { line, ends in
            effect_text_line(start: line.span.lowerBound, end: line.span.upperBound, side: played?.side ?? line.span.length, first: UInt32(ends.0), last: UInt32(ends.1))
        }
        let slots = lines.flatMap(\.slots).map { slot in effect_text_slot(start: slot.span.lowerBound, end: slot.span.upperBound, rank: Float(slot.rank)) }
        let reach = (abs(record.rise) + record.blur) * across + (played?.reach ?? .zero)
        let stated: [Shader.Argument] = [origin, .data(RecordRows([record]).bytes), .data(RecordRows(rows).bytes), .data(RecordRows(slots).bytes)]
        let function = ShaderFunction(library: EffectLibrary.shaderLibrary, name: "effect_text_transition_view")
        return (Shader(function: function, arguments: stated + (played?.arguments ?? Self.still)), CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TextTransition.Change {
    fileprivate var picture: PictureTransition<FlatGeometry>? {
        switch self {
        case .picture(let transition): transition
        case .fade, .ink: nil
        }
    }
}

extension effect_text_transition {
    fileprivate func shown(at rank: Int) -> Float {
        let time = Double(elapsed) - Double(stagger) * Double(rank)
        let t = Float(min(max(time / Double(duration), 0), 1))
        let phase = t * t * t * (t * (t * 6 - 15) + 10)
        return leaving == 1 ? 1 - phase : phase
    }
}

extension Range<Float> { fileprivate var length: Float { upperBound - lowerBound } }

extension Array {
    func separated(by span: (Element) -> Range<Float>) -> [(element: Element, span: Range<Float>)] {
        let entries: [(element: Element, span: Range<Float>)] = map { element in (element: element, span: span(element)) }
        let ordered = entries.filter { entry in entry.span.lowerBound.isFinite && entry.span.upperBound.isFinite }.sorted { first, second in first.span.lowerBound < second.span.lowerBound }
        let ends: [Float] = ordered.reductions(-Float.greatestFiniteMagnitude) { end, entry in Swift.max(end, entry.span.upperBound) }
        return zip(ordered, ends).compactMap { entry, end in
            let start = Swift.max(entry.span.lowerBound, end)
            return start < entry.span.upperBound ? (entry.element, start..<entry.span.upperBound) : nil
        }
    }
}
