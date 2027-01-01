internal import Canvas
internal import Foundation
public import Interface
public import Materials
internal import OrderedCollections
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialResponse: View {
    public struct Draft: Equatable, Sendable {
        public let lanes: Range<Int>
        public var blend: field_blend
        public var measure: field_measure

        fileprivate var knots: OrderedDictionary<Int, FieldResponse.Knot>
        fileprivate var ordered: [Int] = []
        fileprivate var next: Int

        public init(_ response: FieldResponse, over lanes: Range<Int>) {
            self.lanes = lanes.lowerBound >= 0 && lanes.upperBound <= SIMD4<Float>.scalarCount ? lanes : 0..<0
            let count = self.lanes.count
            let unused = SIMD4<Int32>(0, 1, 2, 3) .>= Int32(count)
            let rows = response.knots.lazy.map { knot in
                switch count {
                case 0, SIMD4<Float>.scalarCount: knot
                case 1: FieldResponse.Knot(knot.at, knot.value.x)
                default: FieldResponse.Knot(knot.at, knot.value.replacing(with: 0, where: unused))
                }
            }
            knots = OrderedDictionary(uniqueKeysWithValues: zip(response.knots.indices, rows))
            (blend, measure, next) = (response.blend, response.measure, response.knots.count)
            ordered = sorted
        }

        public var response: FieldResponse { FieldResponse(knots: ordered.compactMap { key in knots[key] }, blend: blend, measure: measure) }

        public var isFinite: Bool { !lanes.isEmpty && knots.values.allSatisfy { $0.at.isFinite && $0.value.isFinite } }

        fileprivate static func same<Number: FloatingPoint>(_ first: Number, _ second: Number) -> Bool { first == second || first.isNaN && second.isNaN }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.lanes == rhs.lanes && lhs.blend == rhs.blend && lhs.measure == rhs.measure && lhs.next == rhs.next
                && lhs.knots.elements.elementsEqual(rhs.knots.elements) { first, second in
                    let (left, right) = (first.value, second.value)
                    return first.key == second.key && same(left.at, right.at) && left.value.indices.allSatisfy { lane in same(left.value[lane], right.value[lane]) }
                }
        }

        private var sorted: [Int] { knots.elements.sorted { one, other in one.value.at < other.value.at || !one.value.at.isNaN && other.value.at.isNaN }.map(\.key) }

        fileprivate consuming func inserting(_ row: FieldResponse.Knot, after selected: Int?) -> Self {
            let index = selected.flatMap { key in knots.index(forKey: key) }.map { index in index + 1 } ?? knots.count
            knots.updateValue(row, forKey: next, insertingAt: index)
            next += 1
            ordered = sorted
            return self
        }

        fileprivate consuming func removing(_ key: Int) -> Self {
            knots.removeValue(forKey: key)
            ordered.removeAll { $0 == key }
            return self
        }

        fileprivate func editing(_ key: Int, over lanes: Range<Int>, _ change: (FieldResponse.Knot) -> FieldResponse.Knot?) -> Self {
            let index = self.lanes == lanes ? knots.index(forKey: key) : nil
            return index.flatMap { index in
                let previous = knots.values[index]
                return change(previous).map { knot in
                    var result = self
                    result.knots.values[index] = knot
                    result.ordered = Self.same(previous.at, knot.at) ? ordered : result.sorted
                    return result
                }
            } ?? self
        }

        fileprivate consuming func clearing(reset: Bool = false) -> Self {
            (knots, ordered) = ([:], [])
            let defaults = FieldResponse()
            (blend, measure) = reset ? (defaults.blend, defaults.measure) : (blend, measure)
            return self
        }
    }

    private struct Handle: Hashable, Sendable {
        let knot: Int
        let lane: Int
    }

    private struct Axis: Equatable {
        let title: LocalizedStringResource
        let scale: NumericScale
        let unit: String?
        var span: ClosedRange<Double>?

        static let format = FloatingPointFormatStyle<Double>.number.precision(.significantDigits(1...))
        var suffix: Text? { unit.flatMap { $0.isEmpty ? nil : Text(verbatim: $0) } }
        var track: AdjustableAxis { AdjustableAxis(title, on: scale, format: Self.format, unit: suffix) }
    }

    @Environment(\.theme) private var theme
    @Environment(\.chartStyle.marks) private var marks

    @Edited private var draft: Draft
    @State private var selected: Handle?
    @State private var hovered: Handle?
    @State private var active: Handle?
    @FocusState private var focused: Handle?

    private let parameter: MaterialLibrary.Parameter
    private let fallback: [Double]
    private let output: NumericScale
    private var target: (place: String, editing: MaterialEditing)?

    public init(_ draft: some EditSource<Draft>, of parameter: MaterialLibrary.Parameter, falling values: [Double] = []) {
        (_draft, self.parameter, fallback) = (Edited(draft), parameter, values)
        output = parameter.scale(at: values.first ?? parameter.listed.usual.lowerBound, keeping: Float.significandBitCount + 1)
    }

    init(_ response: FieldResponse, at place: String, of parameter: MaterialLibrary.Parameter, over lanes: Range<Int>, falling values: [Double]? = nil, editing: MaterialEditing) {
        self.init(editing.draft(of: response, at: place, over: lanes), of: parameter, falling: values ?? [])
        target = (place, editing)
    }

    public var body: some View {
        let current = draft
        let lanes = current.lanes
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            if lanes.isEmpty || lanes.upperBound > parameter.lanes {
                MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
            } else {
                let input = axis(for: current.measure)
                let titles = lanes.map(parameter.laneTitle)
                let rows = projection(of: current, across: input.track, titles: titles)
                let grips = rows.lazy.flatMap { $0.cells.lazy.map(\.grip) }
                let limits = output.isBounded && !output.isEmpty ? output.range : nil
                Plot(draft: current, parameter: parameter.listed, titles: titles, input: input, limits: limits, marks: marks).equatable().chartHandles(
                    grips, selection: $selected, hovered: $hovered, active: $active, onEdit: { (selected, focused) = ($0, $0) }
                ).frame(minHeight: theme.panels.fallbackSize.height)
                Grid(alignment: .leading) {
                    ForEach(rows, id: \.key) { row in
                        let anchor = row.cells.first { $0.grip.id == selected } ?? row.cells.first
                        GridRow {
                            anchor.map { field($0.grip.id, \.x, of: $0.edit, on: input) }
                            ForEach(row.cells, id: \.grip.id) { cell in field(cell.grip.id, \.y, of: cell.edit, on: cell.axis) }
                            Button(LocalizedStringResource("Remove", bundle: .module), systemImage: "minus") { $draft.set(draft.removing(row.key)) }.labelStyle(.iconOnly).disabled($draft.isActive)
                        }
                    }
                }
                commands(for: current, on: input).disabled($draft.isActive)
            }
            target.flatMap { place, editing in
                editing.refusal(at: place).map { error in
                    HStack {
                        MaterialFailure(error: error, isBrief: true)
                        Button(LocalizedStringResource("Discard", bundle: .module)) { editing.discard(at: place) }.disabled($draft.isActive)
                    }
                }
            }
        }.onChange(of: active) { _, handle in selected = handle ?? selected }.onChange(of: current.knots.keys) {
            func retained(_ handle: Handle) -> Handle? { current.knots[handle.knot] == nil ? nil : handle }
            (selected, hovered, focused) = (selected.flatMap(retained), hovered.flatMap(retained), focused.flatMap(retained))
        }.onChange(of: lanes) { (selected, hovered, focused) = (nil, nil, nil) }
    }

    private func commands(for current: Draft, on input: Axis) -> some View {
        let hasRoom = current.knots.count < Int(field_rows_limit)
        let add = hasRoom ? insertion(in: current, on: input) : nil
        return HStack {
            MaterialChoice(title: LocalizedStringResource("Blend", bundle: .module), selection: $draft.part(\.blend).binding)
            MaterialChoice(
                title: LocalizedStringResource("Measure", bundle: .module), selection: $draft.part(\.measure).binding,
                label: { $0 == .piece ? LocalizedStringResource("Share of pieces", bundle: .module) : nil })
            Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus") { (draft == current ? add : nil)?() }.labelStyle(.iconOnly).disabled(add == nil)
            Button(LocalizedStringResource("Clear", bundle: .module)) { $draft.set(draft.clearing()) }.disabled(current.knots.isEmpty)
            Button(LocalizedStringResource("Reset", bundle: .module)) { $draft.set(draft.clearing(reset: true)) }
            hasRoom && add == nil ? MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true) : nil
        }
    }

    private func insertion(in current: Draft, on input: Axis) -> (@MainActor () -> Void)? {
        let anchor = selected.flatMap { current.lanes.contains($0.lane) && current.knots[$0.knot] != nil ? $0 : nil }
        let adjacent = anchor.flatMap { current.ordered.firstIndex(of: $0.knot) }.map { current.ordered.suffix(from: $0) } ?? current.ordered.suffix(1)
        let beside = adjacent.first.flatMap { current.knots[$0] }
        let initial = Float(input.span?.lowerBound ?? 0)
        let position =
            beside.flatMap { $0.at.isFinite ? $0.at : nil }.map { at in
                let following = adjacent.dropFirst().first.flatMap { current.knots[$0]?.at }
                let candidate = Float(following.map { (Double(at) + Double($0)) / 2 } ?? input.scale.advance(Double(at), by: 1))
                let advances = candidate.isFinite && candidate > at && (following.map { candidate < $0 } ?? true)
                return advances ? candidate : following == nil && at.nextUp.isFinite ? at.nextUp : at
            } ?? (initial.isFinite ? initial : 0)
        let listed = parameter.listed
        lazy var usual =
            listed.ordinate(listed.usual.lowerBound, on: output) ?? listed.ordinate(listed.usual.upperBound, on: output)
            ?? listed.ordinate(listed.stored(output.nearestStop(to: listed.shown(0))), on: output)
        let values = (0..<current.lanes.count).compactMap { lane in
            let value = beside.map { Double($0.value[lane]) } ?? (fallback.indices.contains(lane) ? fallback[lane] : nil)
            return value.flatMap { listed.ordinate($0, on: output) } ?? usual
        }
        let row = values.count == current.lanes.count ? FieldResponse.Knot(at: position, numbers: values) : nil
        return row.map { row in
            { @MainActor in
                $draft.set(current.inserting(row, after: anchor?.knot))
                selected = Handle(knot: current.next, lane: anchor?.lane ?? current.lanes.lowerBound)
            }
        }
    }

    // --- [EDITS] -----------------------------------------------------------------------

    private func projection(of current: Draft, across x: AdjustableAxis, titles: [String]) -> [(key: Int, cells: [(grip: ChartHandle<Handle>, edit: EditSession<SIMD2<Double>>, axis: Axis)])] {
        let unit = parameter.listed.symbol
        let axes = zip(current.lanes, titles).map { lane, title in
            let axis = Axis(title: LocalizedStringResource(String.LocalizationValue(title)), scale: output, unit: unit)
            return (lane: lane, axis: axis, track: axis.track)
        }
        return current.ordered.map { key in
            let cells = axes.map { channel in
                let id = Handle(knot: key, lane: channel.lane)
                let edit = point(id, in: current)
                let grip = ChartHandle<Handle>(id: id, point: edit, x: x, y: channel.track)
                return (grip: grip, edit: edit.editing($active, as: id), axis: channel.axis)
            }
            return (key, cells)
        }
    }

    private func axis(for measure: field_measure) -> Axis {
        let span = measure == .value ? parameter.input?.span : 0...1
        let scale = NumericScale(step: span.map { NumericScale(in: $0).increment }, snaps: false)
        let title = measure == .value ? LocalizedStringResource("Field value", bundle: .module) : LocalizedStringResource("Share", bundle: .module)
        let unit = parameter.input.flatMap { $0.code.isEmpty || $0.unit == .one ? nil : $0.code }
        return Axis(title: title, scale: scale, unit: measure == .value ? unit : nil, span: span)
    }

    private func field(_ handle: Handle, _ coordinate: WritableKeyPath<SIMD2<Double>, Double>, of point: EditSession<SIMD2<Double>>, on axis: Axis) -> some View {
        let editable = output.canMove ? \SIMD2<Double>.y : \SIMD2<Double>.x
        let indicated = active ?? hovered
        let highlighted = coordinate == \SIMD2<Double>.x ? indicated?.knot == handle.knot : indicated == handle
        let entry = NumberField(axis.title, value: point.part(coordinate), scale: axis.scale, format: Axis.format, unit: axis.suffix, scrubbing: nil)
        return (coordinate == editable ? entry.numericEntry($focused, equals: handle) : entry).onHoverIntent(handle, tracking: $hovered).background {
            highlighted ? theme.surfaceShape(.control).fill(theme.colors.selected).padding(-theme.spacing.xxs) : nil
        }
    }

    private func point(_ handle: Handle, in current: Draft) -> EditSession<SIMD2<Double>> {
        let (lanes, listed, scale) = (current.lanes, parameter.listed, output)
        let lane = handle.lane - lanes.lowerBound
        func shown(_ knot: FieldResponse.Knot) -> SIMD2<Double> { SIMD2(Double(knot.at), listed.shown(Double(knot.value[lane]))) }
        func ordinate(_ y: Double) -> Float? {
            let number = listed.stored(y)
            return listed.ordinate(listed.isWhole ? number.rounded() : number, on: scale).map { Float($0) }
        }
        let start = current.knots[handle.knot].map(shown) ?? .zero
        return $draft.map(
            { $0.lanes == lanes ? $0.knots[handle.knot].map(shown) ?? start : start },
            { next, draft in
                draft.editing(handle.knot, over: lanes) { knot in
                    let now = shown(knot)
                    let level = Float(next.x)
                    let x = Draft.same(now.x, next.x) ? knot.at : level.isFinite ? level : nil
                    let y = Draft.same(now.y, next.y) ? knot.value[lane] : ordinate(next.y)
                    return x.flatMap { at in
                        y.map { value in
                            var vector = knot.value
                            vector[lane] = value
                            return FieldResponse.Knot(at, lanes.count == 1 ? SIMD4(repeating: value) : vector)
                        }
                    }
                }
            })
    }

    // --- [CHART] -----------------------------------------------------------------------

    private struct Plot: View, Equatable {
        let draft: Draft
        let parameter: RecordParameter
        let titles: [String]
        let input: Axis
        let limits: ClosedRange<Double>?
        let marks: ChartStyle.Marks

        var body: some View {
            let knots = draft.response.knots
            let budget = (marks.maximumVisibleMarks ?? marks.defaultMarkBudget) / draft.lanes.count
            let curved = knots.count > 1 && draft.blend != .step && draft.blend != .linear
            let valid = draft.isFinite && knots.count <= Int(field_rows_limit) && (!curved || marks.maximumCurveSegments > 1 && budget >= knots.count - 1)
            let rows = valid ? samples(through: knots, budget: curved ? budget : 0) : knots
            let symbols = ChartSeriesStyle.Symbol.allCases
            let data = ChartData<Double>(
                zip(draft.lanes, titles).map { lane, title in
                    let index = lane - draft.lanes.lowerBound
                    let samples = rows.map { knot in ChartSeries<Double>.Sample(Double(knot.at), parameter.shown(Double(knot.value[index]))) }
                    return ChartSeries(title, samples: samples, id: lane, style: ChartSeriesStyle(symbol: symbols[lane % symbols.count]))
                })
            let field = input.unit.map { LocalizedStringResource(String.LocalizationValue($0)) } ?? input.title
            let name = parameter.title.isEmpty ? String(localized: "Control value", bundle: .module) : parameter.title
            let label = [name, parameter.symbol].filter { !$0.isEmpty }.formatted()
            let jumps = zip(knots, knots.dropFirst()).contains { left, right in left.at == right.at }
            let span = jumps ? including(knots) : limits
            let style: SeriesPlotStyle = valid ? .line() : .points
            let values = ChartDimension<Double>(LocalizedStringResource(String.LocalizationValue(label)), span: span, format: Axis.format)
            SeriesChart(data, positions: ChartDimension(field, span: input.span, format: Axis.format), values: values, style: style)
        }

        private func including(_ knots: [FieldResponse.Knot]) -> ClosedRange<Double>? {
            let count = draft.lanes.count
            let values = knots.lazy.flatMap { knot in knot.value.indices.prefix(count).lazy.map { knot.value[$0] } }.filter(\.isFinite)
            return values.min().flatMap { low in
                values.max().map { high in min(limits?.lowerBound ?? .infinity, parameter.shown(Double(low)))...max(limits?.upperBound ?? -.infinity, parameter.shown(Double(high))) }
            } ?? limits
        }

        private func samples(through knots: [FieldResponse.Knot], budget: Int) -> [FieldResponse.Knot] {
            let low = Float(input.span?.lowerBound ?? knots.first.map { input.scale.advance(Double($0.at), by: -1) } ?? 0)
            let high = Float(input.span?.upperBound ?? knots.last.map { input.scale.advance(Double($0.at), by: 1) } ?? input.scale.increment)
            let width = Double(knots.last?.at ?? 0) - Double(knots.first?.at ?? 0)
            let before = low.isFinite && low < (knots.first?.at ?? .infinity) ? [low] : []
            let after = high.isFinite && high > (knots.last?.at ?? -.infinity) ? [high] : []
            func interior(_ from: Float, _ to: Float) -> [Float] {
                let extent = Double(to) - Double(from)
                let count = Int(exactly: (Double(budget) * (extent / width)).rounded(.up)) ?? marks.maximumCurveSegments
                let segments = max(2, min(marks.maximumCurveSegments, count))
                return (1..<segments).compactMap { index in
                    let level = Float(Double(from).addingProduct(extent, Double(index) / Double(segments)))
                    return level < to ? level : nil
                }
            }
            let positions = zip(knots, knots.dropFirst()).flatMap { from, to -> [Float] in
                let left = from.at < to.at ? [from.at] : []
                let inner = budget > 0 && from.at < to.at ? interior(from.at, to.at) : []
                let edge = from.at == to.at || draft.blend == .step
                return left + inner + (edge && to.at.nextDown.isFinite ? [to.at.nextDown] : [])
            }
            let tail = knots.suffix(1).map(\.at) + after
            let levels = OrderedSet(before + positions + tail)
            let values = draft.lanes.count == 1 ? knots.map { FieldResponse.Knot($0.at, SIMD4($0.value.x, 0, 0, 0)) } : knots
            let curve = FieldResponse(knots: values, blend: draft.blend, measure: draft.measure)
            return RecordArena.with { arena in
                let response = unsafe curve.record(in: arena)
                return levels.map { at in unsafe FieldResponse.Knot(at, field_response_at(response, SIMD4(repeating: at))) }
            }
        }
    }
}

struct MaterialChoice<Value: NativeChoice & Hashable>: View {
    let title: LocalizedStringResource
    @Binding var selection: Value
    var label: (Value) -> LocalizedStringResource? = { _ in nil }

    var body: some View {
        let choices = Value.cases
        let current = selection
        Picker(title, selection: $selection) {
            choices.contains { $0.value == current.rawValue } ? nil : Text(verbatim: String(current.rawValue)).tag(current).disabled(true)
            ForEach(choices, id: \.name) { choice in
                Value.RawValue(exactly: choice.value).flatMap { Value(rawValue: $0) }.map { value in
                    let text = label(value).map { Text($0) } ?? Text(LocalizedStringKey(choice.title), bundle: .module)
                    return text.tag(value).help(Text(verbatim: choice.meaning ?? ""))
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldResponse.Knot {
    init?(at position: Float, numbers: some Collection<Double>) {
        switch numbers.count {
        case 1: self.init(position, Float(numbers[numbers.startIndex]))
        case 2...SIMD4<Float>.scalarCount: self.init(position, SIMD4(numbers.map { Float($0) } + repeatElement(0, count: SIMD4<Float>.scalarCount - numbers.count)))
        default: return nil
        }
    }
}

extension RecordParameter {
    func ordinate(_ number: Double, on scale: NumericScale) -> Double? {
        let displayed = shown(number)
        let fits = !scale.isEmpty && Float(number).isFinite && limits.contains(number) && scale.range.contains(displayed)
        let exact = !(isWhole || kind == .choice) || Float(exactly: number) != nil
        let allowed = kind != .choice || scale.nearestStop(to: displayed) == displayed
        return fits && exact && allowed && (!isWhole || number.rounded() == number) ? number : nil
    }
}

extension MaterialLibrary.Parameter {
    func laneTitle(_ lane: Int) -> String { lanes > 1 ? "\(listed.title) \(lane + 1)" : listed.title }

    private var significantBits: Int {
        switch scalar {
        case .float16: Float16.significandBitCount + 1
        case .float32: Float.significandBitCount + 1
        case .uint32, .int32, .uint16, .uint8: UInt32.bitWidth
        }
    }

    func scale(at current: Double, keeping precision: Int = UInt32.bitWidth) -> NumericScale {
        let bits = min(precision, significantBits)
        let limits = listed.limits
        let scale: NumericScale?
        switch (listed.kind, listed.mask) {
        case (.choice, let union?):
            scale = UInt32(exactly: union).flatMap { mask in
                let wide = UInt64(mask)
                let stops: NumericScale.Stops = wide & (wide + 1) == 0 && wide <= 1 << bits ? .grid(1) : .subsets(of: mask, significantBits: bits)
                return NumericScale(in: 0...Double(mask), position: .linear, stops: stops)?.restricted(to: limits)
            }
        case (.choice, nil):
            func represented(_ choice: RecordParameter.Case) -> Double? {
                switch bits {
                case Float16.significandBitCount + 1: Float16(exactly: choice.value).map { Double($0) }
                case Float.significandBitCount + 1: Float(exactly: choice.value).map { Double($0) }
                default: Double(exactly: choice.value)
                }
            }
            let numbers = listed.cases.compactMap(represented).filter { limits.contains($0) }
            scale = NumericScale(in: limits, position: .linear, stops: .values(Set(numbers).sorted()))
        case _ where listed.isWhole:
            let first = limits.lowerBound.rounded(.up)
            let last = limits.upperBound.rounded(.down)
            scale = first <= last ? listed.shownStep.flatMap { NumericScale(in: listed.shown(first...last), position: .linear, stops: .grid($0)) } : nil
        default:
            let travel = NumericScale(in: listed.shown(listed.usual))
            scale = NumericScale(in: listed.shown(limits), step: travel.canMove && travel.isBounded ? travel.increment : nil, snaps: false)
        }
        return scale ?? .empty(at: listed.shown(current))
    }
}
