internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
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

        fileprivate var picture: PictureTransition<FlatGeometry>? {
            switch self {
            case .picture(let transition): transition
            case .fade, .ink: nil
            }
        }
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

    private struct Letter {
        let slices: [Text.Layout.RunSlice]
        let shown: Float
        let line: Line?
    }

    private struct Played {
        let side: Float?
        let reach: SIMD2<Float>
        let arguments: [Shader.Argument]
    }

    private static let still: [Shader.Argument] = [.data(Data())] + TransitionFieldGrid.arguments(nil, nil, image: EffectDraw.blank, cell: .zero)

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
        let shown = held.shown(at: held.time(of: rank)).unitClamped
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

    private func playback(in budget: EffectBudget, pixel: CGFloat) -> (record: effect_text_transition, picture: PictureTransition<FlatGeometry>?) {
        let stopped = budget.transitionDuration == 0
        let look = stopped || budget.prefersTransitionCrossfade ? Profile.fade : profile
        var held = record(of: look, pixel: Float(pixel)).held
        held.stagger = stopped ? 0 : held.stagger
        held.elapsed = stopped ? (held.elapsed < held.duration / 2 ? 0 : held.duration) : held.elapsed
        return (held, look.change.picture)
    }

    // --- [DRAWING]

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let environment = context.environment
        let budget = EffectBudget.resolve(activity: environment.renderActivity, motionPolicy: environment.motionPolicy, configuration: environment.effectBudgets)
        let pixel = environment.pixelLength
        let (held, picture) = playback(in: budget, pixel: pixel)
        let shaded = picture != nil || held.blur > 0 || held.grain > 0
        func ranked<Part, Slices: Collection<Text.Layout.RunSlice>>(_ parts: some Sequence<Part>, slices: (Part) -> Slices, characters: (Part) -> [Text.Layout.CharacterIndex]) -> [Letter]? {
            let ordered = held.stagger > 0 || picture != nil
            let groups = parts.compactMap { part -> (slices: Slices, indices: [Text.Layout.CharacterIndex])? in
                let drawn = slices(part)
                return drawn.isEmpty ? nil : (drawn, ordered ? characters(part) : [])
            }
            let ranks = ordered && held.time(of: groups.count - 1) < 1 ? GlyphField.ranks(groups.lazy.map(\.indices)) : [:]
            let last = ranks.values.max() ?? 0
            lazy var pieces = groups.map { slices, indices in
                let rank = indices.first.flatMap { index in ranks[index] } ?? last
                return (slices: slices, rank: rank, time: held.time(of: rank))
            }
            return held.time(of: last) >= 1
                ? (leaves ? [] : nil)
                : pieces.lazy.chunked { first, second in first.time == second.time && (picture == nil || first.rank == second.rank) }.compactMap { chunk in
                    let first = chunk[chunk.startIndex]
                    let shown = held.shown(at: first.time).unitClamped
                    lazy var slices = chunk.flatMap(\.slices)
                    lazy var bounds = slices.reduce(CGRect.null) { frame, slice in frame.union(slice.typographicBounds.rect) }
                    let line = shaded && shown > 0 && shown < 1 ? line(around: bounds, rank: first.rank, pixel: pixel) : nil
                    return shown > 0 ? Letter(slices: slices, shown: shown, line: line) : nil
                }
        }
        let letters: [Letter]? =
            switch unit {
            case _ where held.elapsed <= 0: leaves ? nil : []
            case _ where held.stagger == 0 && held.elapsed >= held.duration: leaves ? [] : nil
            case .letter: ranked(layout.joined().joined(), slices: CollectionOfOne.init, characters: \.characterIndices)
            case .run: ranked(layout.joined(), slices: \.self, characters: \.characterIndices)
            case .line: ranked(layout, slices: { line in line.joined() }, characters: { line in line.flatMap(\.characterIndices) })
            }
        switch letters {
        case nil: layout.forEach { line in context.draw(line) }
        case let letters?: draw(letters, using: held, picture: picture, budget: budget, in: context)
        }
    }

    private func draw(_ letters: [Letter], using ink: consuming effect_text_transition, picture: PictureTransition<FlatGeometry>?, budget: EffectBudget, in context: GraphicsContext) {
        let scene = picture.flatMap { picture -> Played? in
            let moving = letters.lazy.map(\.line).compacted()
            lazy var frame = EffectFrame(size: .zero, context: .init(resolving: context.environment, authoredColors: picture.authoredColors), budget: budget)
            do throws(RenderingError) { return try moving.isEmpty ? nil : resolved(picture, over: moving, in: frame) } catch {
                context.environment.effectFailures?.found([error])
                return nil
            }
        }
        let rise = scene == nil ? exchange(&ink.rise, with: 0) : 0
        letters.forEach { letter in
            switch letter.shown {
            case 1: letter.slices.forEach { slice in context.draw(slice) }
            case let shown:
                let moved = rise * (1 - shown) * across
                var group = context
                group.translateBy(x: CGFloat(moved.x), y: CGFloat(moved.y))
                switch letter.line {
                case let line? where scene != nil || picture == nil:
                    let (filter, reach) = shader(of: CollectionOfOne(line), using: ink, played: scene)
                    group.addFilter(.layerShader(filter, maxSampleOffset: reach))
                default: group.opacity *= Double(shown)
                }
                let options: Text.Layout.DrawingOptions = moved == .zero ? [] : .disablesSubpixelQuantization
                group.drawLayer { layer in letter.slices.forEach { slice in layer.draw(slice, options: options) } }
            }
        }
    }

    public func inlinePass(in frame: EffectFrame) -> InlinePass {
        let within = 0..<max(0, Float(axis == .vertical ? frame.bounds.width : frame.bounds.height))
        let first = lines.partitioningIndex { $0.span.upperBound > within.lowerBound }
        let seen = lines[first...].prefix { $0.span.overlaps(within) }.map { line in Line(line, spanning: line.span.clamped(to: within)) }
        func layer() throws(RenderingError) -> InlinePass {
            let size = seen.reduce(Int128(MemoryLayout<effect_text_transition>.stride)) { size, line in
                size + Int128(MemoryLayout<effect_text_line>.stride) + Int128(line.slots.count) * Int128(MemoryLayout<effect_text_slot>.stride)
            }
            try RenderingError.require(size <= Int32.max, .capacity(Int(clamping: size), limit: Int(Int32.max)))
            let (record, picture) = playback(in: frame.budget, pixel: frame.pixelSpan)
            let played = try picture.flatMap { picture throws(RenderingError) -> Played? in
                let moving = seen.lazy.flatMap(\.slots).map { record.time(of: $0.rank) }.contains { $0 > 0 && $0 < 1 }
                return try moving ? resolved(picture, over: seen, in: frame) : nil
            }
            var held = record
            held.lines = UInt32(seen.count)
            let (shader, reach) = shader(of: seen, using: held, played: played)
            return .layer(shader, maxSampleOffset: reach)
        }
        do throws(RenderingError) { return try seen.isEmpty ? .disabled : layer() } catch .unmet(.measuredField(let name)) { return .awaitingField(name) } catch { return .unsupported(error) }
    }

    // --- [SHADERS]

    private func line(around frame: CGRect, rank: Int, pixel: CGFloat) -> Line {
        let whole = frame.insetBy(dx: min(0, 0.5 * (frame.width - pixel)), dy: min(0, 0.5 * (frame.height - pixel)))
        let (right, down) = (Float(whole.minX)..<Float(whole.maxX), Float(whole.minY)..<Float(whole.maxY))
        return axis == .vertical ? Line(span: right, slots: [Slot(span: down, rank: rank)]) : Line(span: down, slots: [Slot(span: right, rank: rank)])
    }

    private func resolved(_ transition: PictureTransition<FlatGeometry>, over lines: some Collection<Line>, in frame: EffectFrame) throws(RenderingError) -> Played {
        let height = lines.lazy.map(\.span.length).max() ?? 1
        let width = lines.lazy.flatMap(\.slots).map(\.span.length).max() ?? 1
        let extent = pointwiseMax(axis == .vertical ? SIMD2(height, width) : SIMD2(width, height), frame.pixelSize.extent)
        let size = CGSize(width: CGFloat(extent.x), height: CGFloat(extent.y))
        var local = EffectFrame(size: size, context: frame.context, budget: frame.budget).at(Double(elapsed))
        local.grids = frame.grids
        let posed = try transition.posed(in: TransitionStage(progress: 0.5, frame: local))
        let stated = posed.record.scene.frame.side
        let side: Float? = transition.measuresPoints ? nil : stated > 0 ? stated : 1
        var record = posed.record
        record.scene.frame.side = side.map { side in side * extent.min() / max(height, .leastNormalMagnitude) } ?? extent.min()
        let reach = withUnsafePointer(to: record) { transition in unsafe effect_transition_reach(transition, extent) }
        let fields = TransitionFieldGrid.arguments(transition.motion, transition.guide?.input.grid, image: posed.field ?? EffectDraw.blank, cell: posed.field == nil ? .zero : .square(1))
        return Played(side: side, reach: SIMD2(reach.x, reach.y), arguments: [.data(RecordRows([record.scene]).bytes)] + fields)
    }

    private func shader(of lines: some Collection<Line>, using record: effect_text_transition, played: Played?) -> (shader: Shader, reach: CGSize) {
        let text = record.rows(lines, side: played?.side)
        let reach = (abs(record.rise) + record.blur) * across + (played?.reach ?? .zero)
        let origin: Shader.Argument = record.lines == 0 ? .float4(0, 0, 0, 0) : .boundingRect
        let function = ShaderFunction(library: EffectLibrary.shaderLibrary, name: "\(effect_text_transition.self)_view")
        let shader = Shader(function: function, arguments: [origin, .data(text.bytes)] + (played?.arguments ?? Self.still))
        return (shader, CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_text_transition {
    fileprivate func time(of rank: Int) -> Float { Float((Double(elapsed) - Double(stagger) * Double(rank)) / Double(duration)).unitClamped }

    func rows(_ lines: some Collection<TextTransition.Line>, side: Float?) -> RecordRows {
        let firsts = lines.lazy.reductions(0) { first, line in first + line.slots.count }
        let rows = zip(lines, firsts).map { line, first in
            effect_text_line(start: line.span.lowerBound, end: line.span.upperBound, side: side ?? line.span.length, first: UInt32(first), last: UInt32(first + line.slots.count))
        }
        let slots: [effect_text_slot] = lines.lazy.flatMap(\.slots).map { slot in
            effect_text_slot(start: slot.span.lowerBound, end: slot.span.upperBound, time: self.time(of: slot.rank), seed: UInt32(truncatingIfNeeded: slot.rank))
        }
        return RecordRows([self]) + RecordRows(rows) + RecordRows(slots)
    }
}

extension Range<Float> { fileprivate var length: Float { upperBound - lowerBound } }

extension Array {
    func separated(by span: (Element) -> Range<Float>) -> [(element: Element, span: Range<Float>)] {
        let ordered = compactMap { element -> (element: Element, span: Range<Float>)? in
            let range = span(element)
            return range.lowerBound.isFinite && range.upperBound.isFinite && !range.isEmpty ? (element, range) : nil
        }.sorted { first, second in first.span.lowerBound < second.span.lowerBound }
        let ends = ordered.lazy.reductions(-Float.greatestFiniteMagnitude) { end, entry in Swift.max(end, entry.span.upperBound) }
        return zip(ordered, ends).compactMap { entry, end in
            let start = Swift.max(entry.span.lowerBound, end)
            return start < entry.span.upperBound ? (entry.element, start..<entry.span.upperBound) : nil
        }
    }
}
