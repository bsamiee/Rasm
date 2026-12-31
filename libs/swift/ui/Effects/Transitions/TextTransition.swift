internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Interface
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

        fileprivate init(_ line: Self, spanning span: Range<Float>) { (self.span, slots) = (span, line.slots) }
    }

    private struct Piece {
        let slice: Text.Layout.RunSlice
        let rank: Int
        let time: Float
    }

    private struct Letter {
        let slices: [Text.Layout.RunSlice]
        let time: Float
        let line: Line
    }

    private struct Played {
        let side: Float?
        let reach: SIMD2<Float>
        let arguments: [Shader.Argument]
    }

    private static let still: [Shader.Argument] = [.data(Data())] + TransitionFieldGrid.arguments(nil, nil, image: EffectDraw.blank, layout: .float2(CGSize.zero))

    public let lines: [Line]
    public private(set) var elapsed: Float
    public let stagger: Float
    public let duration: Float
    public let axis: Axis
    public let unit: Unit
    public let leaves: Bool
    public let profile: Profile

    public init(elapsed: Float, stagger: Float, duration: Float, lines: [Line] = [], axis: Axis = .horizontal, unit: Unit = .letter, leaves: Bool = false, profile: Profile = .fade) {
        self.lines = lines.filter { line in !line.slots.isEmpty }.separated(by: \.span).map(Line.init(_:spanning:))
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
        let (before, after, aside) = (CGFloat(max(-held.rise, 0) + held.blur), CGFloat(max(held.rise, 0) + held.blur), CGFloat(abs(held.rise) + held.blur))
        return axis == .vertical ? EdgeInsets(top: 0, leading: aside, bottom: 0, trailing: aside) : EdgeInsets(top: before, leading: 0, bottom: after, trailing: 0)
    }

    private var across: SIMD2<Float> { axis == .vertical ? SIMD2(1, 0) : SIMD2(0, 1) }

    public func appearance(at rank: Int) -> GlyphField.Appearance {
        let held = record(of: profile).held
        let shown = held.shown(at: held.time(of: rank))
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

    // --- [DRAWING]

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let policy = context.environment.motionPolicy
        let look: Profile = policy.permitsMotion ? profile : .fade
        let held = record(of: look).held
        let slices: [Text.Layout.RunSlice] = layout.flatMap { line in line.flatMap(Array.init) }
        let characters: [[Text.Layout.CharacterIndex]] = layout.flatMap { line -> [[Text.Layout.CharacterIndex]] in
            let whole: [Text.Layout.CharacterIndex] = line.flatMap(\.characterIndices)
            return line.flatMap { run in run.map { slice in characters(of: slice, in: run, along: whole) } }
        }
        let ranks: [Text.Layout.CharacterIndex: Int] = policy == .disabled ? [:] : GlyphField.ranks(characters)
        let (last, cut) = (ranks.values.max() ?? 0, elapsed >= held.duration / 2 ? Float(1) : 0)
        let pieces: [Piece] = zip(slices, characters).map { slice, characters in
            let rank = characters.first.flatMap { character in ranks[character] } ?? last
            return Piece(slice: slice, rank: rank, time: policy == .disabled ? cut : held.time(of: rank))
        }
        let isSettled = pieces.allSatisfy { piece in held.shown(at: piece.time) == 1 }
        let picture = look.change.picture
        let joined = (isSettled ? [] : pieces).chunked { first, second in first.time == second.time && (picture == nil || first.rank == second.rank) }
        let pixel = context.environment.pixelLength
        let letters: [Letter] = joined.compactMap { pieces -> Letter? in
            pieces.first.map { first in
                let frame = pieces.reduce(CGRect.null) { frame, piece in frame.union(piece.slice.typographicBounds.rect) }
                return Letter(slices: pieces.map(\.slice), time: first.time, line: line(around: frame, rank: first.rank, pixel: pixel))
            }
        }
        let moving = letters.filter { letter in letter.time > 0 && letter.time < 1 }
        let played: Result<Played, RenderingError>? = (moving.isEmpty ? nil : picture).map { picture in
            let own = EffectContext(resolving: context.environment, authoredColors: picture.authoredColors, time: Double(elapsed))
            return Result { () throws(RenderingError) in try resolved(picture, over: moving.map(\.line), in: EffectFrame(size: .zero, context: own)) }
        }
        let fault = played?.failure
        context.environment.effectFailures?.found([fault].compactMap(\.self))
        let settled: [Text.Layout.Line] = isSettled ? Array(layout) : []
        settled.forEach { line in context.draw(line) }
        letters.forEach { letter in
            switch held.shown(at: letter.time) {
            case 0: break
            case 1: letter.slices.forEach { slice in context.draw(slice) }
            case let shown: draw(letter, shown: shown, look: fault == nil ? look : .fade, played: played?.success, pixel: Float(pixel), in: context)
            }
        }
    }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        let look = frame.budget.prefersTransitionCrossfade ? .fade : profile
        let within = 0..<max(0, Float(axis == .vertical ? frame.bounds.width : frame.bounds.height))
        let seen = lines.map { line in Line(line, spanning: line.span.clamped(to: within)) }.filter { line in !line.span.isEmpty }
        do throws(RenderingError) {
            let size = seen.reduce(Int128(MemoryLayout<effect_text_transition>.stride)) { size, line in
                size + Int128(MemoryLayout<effect_text_line>.stride) + Int128(line.slots.count) * Int128(MemoryLayout<effect_text_slot>.stride)
            }
            try RenderingError.require(size <= Int32.max, .capacity(Int(clamping: size), limit: Int(Int32.max)))
            return try seen.first.map { _ throws(RenderingError) in
                let played = try look.change.picture.map { picture throws(RenderingError) in try resolved(picture, over: seen, in: frame) }
                let (shader, reach) = shader(of: seen, alone: false, look: look, played: played, from: .boundingRect, pixel: Float(frame.pixelSpan))
                return InlinePass.layer(shader, maxSampleOffset: reach)
            } ?? .disabled
        } catch { return .unsupported(error) }
    }

    private func characters(of slice: Text.Layout.RunSlice, in run: Text.Layout.Run, along line: [Text.Layout.CharacterIndex]) -> [Text.Layout.CharacterIndex] {
        switch unit {
        case .letter: slice.characterIndices
        case .run: run.characterIndices
        case .line: line
        }
    }

    private func draw(_ letter: Letter, shown: Float, look: Profile, played: Played?, pixel: Float, in context: GraphicsContext) {
        let held = record(of: look, pixel: pixel).held
        let moved = played == nil ? held.rise * (1 - shown) * across : .zero
        let shaded = played != nil || held.blur > 0 || held.grain > 0
        var group = context
        group.translateBy(x: CGFloat(moved.x), y: CGFloat(moved.y))
        group.opacity *= shaded ? 1 : Double(shown)
        switch shaded ? shader(of: [letter.line], alone: true, look: look, played: played, from: .float4(0, 0, 0, 0), pixel: pixel) : nil {
        case (let shader, let reach)?: group.addFilter(.layerShader(shader, maxSampleOffset: reach))
        case nil: break
        }
        group.drawLayer { layer in letter.slices.forEach { slice in layer.draw(slice, options: moved == .zero ? [] : .disablesSubpixelQuantization) } }
    }

    // --- [SHADERS]

    private func line(around frame: CGRect, rank: Int, pixel: CGFloat) -> Line {
        let whole = frame.insetBy(dx: min(0, 0.5 * (frame.width - pixel)), dy: min(0, 0.5 * (frame.height - pixel)))
        let (right, down) = (Float(whole.minX)..<Float(whole.maxX), Float(whole.minY)..<Float(whole.maxY))
        return axis == .vertical ? Line(span: right, slots: [Slot(span: down, rank: rank)]) : Line(span: down, slots: [Slot(span: right, rank: rank)])
    }

    private func resolved(_ transition: PictureTransition<FlatGeometry>, over lines: [Line], in frame: EffectFrame) throws(RenderingError) -> Played {
        let height = lines.lazy.map(\.span.length).max() ?? 1
        let width = lines.lazy.flatMap(\.slots).map(\.span.length).max() ?? 1
        let extent = pointwiseMax(axis == .vertical ? SIMD2(height, width) : SIMD2(width, height), frame.pixelSize.extent)
        let size = CGSize(width: CGFloat(extent.x), height: CGFloat(extent.y))
        let posed = try transition.posed(in: TransitionStage(progress: 0.5, frame: EffectFrame(size: size, context: frame.context, budget: frame.budget)))
        let stated = posed.record.scene.frame.side
        let side: Float? = transition.measuresPoints ? nil : stated > 0 ? stated : 1
        var record = posed.record
        record.scene.frame.side = side.map { side in side * extent.min() / max(height, .leastNormalMagnitude) } ?? extent.min()
        let reach = withUnsafePointer(to: record) { transition in unsafe effect_transition_reach(transition, extent) }
        let fields = TransitionFieldGrid.arguments(transition.motion, transition.guide?.input.grid, image: posed.field ?? EffectDraw.blank, layout: .float2(posed.field == nil ? .zero : size))
        return Played(side: side, reach: SIMD2(reach.x, reach.y), arguments: [.data(RecordRows([record.scene]).bytes)] + fields)
    }

    private func shader(of lines: [Line], alone: Bool, look: Profile, played: Played?, from origin: Shader.Argument, pixel: Float) -> (shader: Shader, reach: CGSize) {
        var record = record(of: look, pixel: pixel).held
        (record.rise, record.lines) = (alone && played == nil ? 0 : record.rise, alone ? 0 : UInt32(lines.count))
        let firsts = lines.reductions(0) { first, line in first + line.slots.count }
        let rows = zip(lines, firsts.adjacentPairs()).map { line, ends in
            effect_text_line(start: line.span.lowerBound, end: line.span.upperBound, side: played?.side ?? line.span.length, first: UInt32(ends.0), last: UInt32(ends.1))
        }
        let slots = lines.flatMap { line in
            line.slots.map { slot in effect_text_slot(start: slot.span.lowerBound, end: slot.span.upperBound, time: record.time(of: slot.rank), seed: UInt32(truncatingIfNeeded: slot.rank)) }
        }
        let reach = (abs(record.rise) + record.blur) * across + (played?.reach ?? .zero)
        let text = RecordRows([record]) + RecordRows(rows) + RecordRows(slots)
        let function = ShaderFunction(library: EffectLibrary.shaderLibrary, name: "effect_text_transition_view")
        let shader = Shader(function: function, arguments: [origin, .data(text.bytes)] + (played?.arguments ?? Self.still))
        return (shader, CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
    }
}

extension TextTransition.Change {
    fileprivate var picture: PictureTransition<FlatGeometry>? {
        switch self {
        case .picture(let transition): transition
        case .fade, .ink: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_text_transition { fileprivate func time(of rank: Int) -> Float { Float(min(max((Double(elapsed) - Double(stagger) * Double(rank)) / Double(duration), 0), 1)) } }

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
