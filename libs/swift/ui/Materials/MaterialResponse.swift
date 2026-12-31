internal import Canvas
internal import Foundation
internal import Interface
internal import Materials
internal import MaterialsLayout
internal import OrderedCollections
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MaterialResponse: View {
    struct Draft: Equatable {
        fileprivate(set) var knots: OrderedDictionary<Int, [Double]>
        fileprivate(set) var blend: field_blend
        fileprivate(set) var measure: field_measure

        fileprivate var ordered: [Int] = []
        fileprivate var next = 0
        private let valid: Bool

        init(_ response: FieldResponse, over lanes: Range<Int>) {
            let fits = lanes.lowerBound >= 0 && lanes.upperBound <= SIMD4<Float>.scalarCount && !lanes.isEmpty
            valid = fits
            let rows = response.knots.enumerated().map { index, knot in
                let values = fits ? lanes.map { lane in Double(knot.value[lane - lanes.lowerBound]) } : []
                return (index, [Double(knot.at)] + values)
            }
            knots = OrderedDictionary(uniqueKeysWithValues: rows)
            (blend, measure, next) = (response.blend, response.measure, rows.count)
            sort()
        }

        var response: FieldResponse {
            let entries = ordered.compactMap { key in knots[key].flatMap { row in FieldResponse.Knot(at: Float(row[0]), numbers: row.dropFirst()) } }
            return FieldResponse(knots: entries, blend: blend, measure: measure)
        }

        var isFinite: Bool { valid && knots.values.allSatisfy { row in row.allSatisfy { number in Float(number).isFinite } } }

        private mutating func sort() { ordered = knots.elements.sorted { one, other in Float(one.value[0]) < Float(other.value[0]) }.map(\.key) }

        consuming func stored() -> Self {
            knots = knots.mapValues { row in row.map { number in Double(Float(number)) } }
            return self
        }

        fileprivate consuming func inserting(_ row: [Double], after selected: Int?) -> Self {
            let index = selected.flatMap { key in knots.index(forKey: key) }.map { index in index + 1 } ?? knots.count
            knots.updateValue(row, forKey: next, insertingAt: index)
            next += 1
            sort()
            return self
        }

        fileprivate consuming func storing(_ row: [Double]?, at key: Int) -> Self {
            let previous = knots[key]
            knots[key] = row
            switch (previous, row) {
            case (let old?, let new?) where Float(old[0]) == Float(new[0]): ()
            default: sort()
            }
            return self
        }

        fileprivate consuming func clearing() -> Self {
            (knots, ordered) = ([:], [])
            return self
        }
    }

    private final class Plot {
        private var source: (knots: OrderedDictionary<Int, [Double]>, parameter: RecordParameter, lanes: Range<Int>, data: ChartData<Double>)?

        func series(for draft: Draft, parameter: RecordParameter, lanes: Range<Int>, build: () -> ChartData<Double>) -> ChartData<Double> {
            switch source {
            case let held? where held.knots == draft.knots && held.parameter == parameter && held.lanes == lanes: return held.data
            default:
                let data = build()
                source = (draft.knots, parameter, lanes, data)
                return data
            }
        }
    }

    private struct Handle: Hashable, Identifiable, Sendable {
        let knot: Int
        let lane: Int

        var id: Self { self }
    }

    @Environment(\.theme) private var theme

    @Edited private var draft: Draft

    @State private var plot = Plot()
    @State private var clicked: Handle?
    @State private var pinned: Double?
    @State private var active: Handle?
    @State private var hovered: Handle?

    @FocusState private var focused: Handle?

    private let place: String
    private let parameter: MaterialLibrary.Parameter
    private let lanes: Range<Int>
    private let fallback: [Double]
    private let output: NumericScale
    private let editing: MaterialEditing

    init(_ response: FieldResponse, at place: String, of parameter: MaterialLibrary.Parameter, over lanes: Range<Int>, falling fallback: [Double], editing: MaterialEditing) {
        let current = response.knots.first.map { knot in Double(knot.value.x) } ?? fallback.first ?? parameter.listed.usual.lowerBound
        output = parameter.scale(at: current, keeping: Float.significandBitCount + 1)
        _draft = Edited(editing.draft(of: response, at: place, over: lanes))
        (self.place, self.parameter, self.lanes, self.fallback, self.editing) = (place, parameter, lanes, fallback, editing)
    }

    var body: some View {
        let keys = draft.ordered
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            chart(of: keys).frame(minHeight: theme.panels.fallbackSize.height)
            Grid(alignment: .leading) {
                ForEach(keys, id: \.self) { key in
                    GridRow {
                        field(input.title, Handle(knot: key, lane: active.flatMap { active in active.knot == key ? active.lane : nil } ?? lanes.lowerBound), \.x, on: NumericScale(), in: unit)
                        ForEach(lanes.indices, id: \.self) { lane in field(title(of: lane), Handle(knot: key, lane: lane), \.y, on: output, in: parameter.listed.symbol).disabled(output.isEmpty) }
                        Button(LocalizedStringResource("Remove", bundle: .module), systemImage: "minus") { $draft.set(draft.storing(nil, at: key)) }.labelStyle(.iconOnly).disabled($draft.isActive)
                    }
                }
            }
            commands.disabled($draft.isActive)
            editing.refusal(at: place).map { error in
                HStack {
                    MaterialFailure(error: error, isBrief: true)
                    Button(LocalizedStringResource("Discard", bundle: .module)) { editing.discard(at: place) }
                }
            }
        }
    }

    private var commands: some View {
        HStack {
            MaterialChoice(title: LocalizedStringResource("Blend", bundle: .module), selection: $draft.part(\.blend).binding)
            MaterialChoice(title: LocalizedStringResource("Measure", bundle: .module), selection: $draft.part(\.measure).binding)
            let row = insertion
            Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus") {
                switch row {
                case let row?:
                    let key = draft.next
                    $draft.set(draft.inserting(row, after: active?.knot))
                    active = Handle(knot: key, lane: lanes.lowerBound)
                case nil: ()
                }
            }.labelStyle(.iconOnly).disabled(row == nil)
            Button(LocalizedStringResource("Clear", bundle: .module)) { $draft.set(draft.clearing()) }.disabled(draft.knots.isEmpty)
            Button(LocalizedStringResource("Reset", bundle: .module)) { $draft.set(Draft(FieldResponse(), over: lanes)) }
            row == nil ? MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true) : nil
        }
    }

    private var insertion: [Double]? {
        let selected = active.flatMap { active in draft.knots[active.knot] } ?? draft.ordered.last.flatMap { key in draft.knots[key] }
        let start = Float(input.span?.lowerBound ?? 0)
        let x =
            selected.map { row in
                let old = Float(row[0])
                let step = Float(row[0] + NumericScale().increment)
                return step.isFinite && step > old ? step : old.nextUp.isFinite ? old.nextUp : old
            } ?? (start.isFinite ? start : 0)
        let listed = parameter.listed
        let answers = selected.map { row in Array(row.dropFirst()) } ?? fallback
        let values = answers.compactMap { number in
            [number, listed.usual.lowerBound, listed.usual.upperBound, listed.stored(output.nearestStop(to: listed.shown(0)))].lazy.compactMap { value in listed.ordinate(value, on: output) }.first
        }
        return x.isFinite && values.count == lanes.count ? [Double(x)] + values : nil
    }

    // --- [AXES]

    private var input: ChartDimension<Double> {
        let label = unit.map { code in LocalizedStringResource(String.LocalizationValue(code)) } ?? LocalizedStringResource("Field value", bundle: .module)
        var dimension = ChartDimension<Double>(draft.measure == .value ? label : LocalizedStringResource("Share", bundle: .module))
        dimension.span = draft.measure == .value ? parameter.input?.span : 0...1
        return dimension
    }

    private var unit: String? { draft.measure == .value ? parameter.input?.code : nil }

    private func title(of lane: Int) -> LocalizedStringResource {
        let title: String = parameter.lanes > 1 ? "\(parameter.listed.title) \(lane + 1)" : parameter.listed.title
        return LocalizedStringResource(String.LocalizationValue(title))
    }

    private func field(_ title: LocalizedStringResource, _ handle: Handle, _ part: WritableKeyPath<SIMD2<Double>, Double>, on scale: NumericScale, in unit: String?) -> some View {
        let isOrdinate = part == \SIMD2<Double>.y
        return NumberField(title, value: point(handle).part(part), scale: scale, unit: unit.map { unit in Text(verbatim: unit) }, scrubbing: nil).focused(
            $focused, equals: isOrdinate ? handle : Handle(knot: handle.knot, lane: -1)
        ).onHoverIntent(handle, tracking: $hovered)
    }

    private func chart(of keys: [Int]) -> some View {
        let symbols = ChartSeriesStyle.Symbol.allCases
        let data = plot.series(for: draft, parameter: parameter.listed, lanes: lanes) {
            ChartData<Double>(
                lanes.map { lane in
                    let index = lane - lanes.lowerBound + 1
                    let samples = keys.compactMap { key in draft.knots[key].map { row in ChartSeries<Double>.Sample(row[0], parameter.listed.shown(row[index])) } }
                    return ChartSeries(String(localized: title(of: lane)), samples: samples, id: lane, style: ChartSeriesStyle(symbol: symbols[lane % symbols.count]))
                })
        }
        let handles = keys.flatMap { key in lanes.indices.map { lane in Handle(knot: key, lane: lane) } }
        let across = AdjustableAxis(input.title, on: NumericScale(), unit: unit.map { unit in Text(verbatim: unit) })
        let label = [parameter.title.isEmpty ? String(localized: "Control value", bundle: .module) : parameter.title, parameter.listed.symbol].filter { text in !text.isEmpty }.formatted()
        return SeriesChart(
            data, positions: input, values: ChartDimension(LocalizedStringResource(String.LocalizationValue(label))), style: .points, valueDomain: output.isBounded ? output.range : nil,
            selection: $pinned
        ).chartHandles(
            handles, selection: $active, hovered: $hovered,
            editing: { handle in (point(handle), across, AdjustableAxis(title(of: handle.lane), on: output, unit: Text(verbatim: parameter.listed.symbol))) },
            onClick: { handle, modifiers, clicks in
                focused = clicks == 2 && modifiers.isEmpty && clicked == handle && draft.knots[handle.knot] != nil ? handle : focused
                clicked = clicks == 1 && modifiers.isEmpty ? handle : nil
            }
        ).onChange(of: draft) { _, current in
            clicked = nil
            func retained(_ handle: Handle) -> Handle? { current.knots[handle.knot] == nil ? nil : handle }
            active = active.flatMap(retained)
            hovered = hovered.flatMap(retained)
            pinned = current.knots.isEmpty ? nil : pinned
        }
    }

    // --- [EDITS]

    private func point(_ handle: Handle) -> EditSession<SIMD2<Double>> {
        let listed = parameter.listed
        let index = handle.lane - lanes.lowerBound + 1
        func read(_ draft: Draft) -> SIMD2<Double>? { draft.knots[handle.knot].flatMap { row in row.indices.contains(index) ? SIMD2(row[0], listed.shown(row[index])) : nil } }
        let start = read(draft) ?? .zero
        return $draft.map(
            { draft in read(draft) ?? start },
            { next, draft in
                switch (read(draft), draft.knots[handle.knot]) {
                case (let now?, var row?) where Float(next.x).isFinite:
                    let value = next.y != now.y ? listed.stored(next.y) : row[index]
                    (row[0], row[index]) = (next.x, value)
                    return Float(value).isFinite && (listed.kind != .choice || Float(exactly: value) != nil) ? draft.storing(row, at: handle.knot) : draft
                default: return draft
                }
            })
    }
}

struct MaterialChoice<Value: NativeChoice & Hashable>: View {
    let title: LocalizedStringResource
    @Binding var selection: Value

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(Value.cases, id: \.value) { choice in
                Value.RawValue(exactly: choice.value).flatMap { raw in Value(rawValue: raw) }.map { value in Text(LocalizedStringKey(choice.title), bundle: .module).tag(value) }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldResponse.Knot {
    init?(at position: Float, numbers: some Collection<Double>) {
        switch numbers.count {
        case 1: self.init(position, Float(numbers[numbers.startIndex]))
        case 2...4:
            let values = numbers.map { number in Float(number) }
            self.init(position, SIMD4(values[0], values[1], values.count > 2 ? values[2] : 0, values.count > 3 ? values[3] : 0))
        default: return nil
        }
    }
}

extension RecordParameter {
    func ordinate(_ number: Double, on scale: NumericScale) -> Double? {
        let displayed = shown(number)
        let fits = !scale.isEmpty && Float(number).isFinite && limits.contains(number) && scale.range.contains(displayed)
        return fits && (!isWhole || number.rounded() == number) && (kind != .choice || Float(exactly: number) != nil && scale.nearestStop(to: displayed) == displayed) ? number : nil
    }
}

extension MaterialLibrary.Parameter {
    private var significantBits: Int {
        switch scalar {
        case .float16: Float16.significandBitCount + 1
        case .float32: Float.significandBitCount + 1
        case .uint32, .int32, .uint16, .uint8: UInt32.bitWidth
        }
    }

    func scale(at current: Double, keeping precision: Int = UInt32.bitWidth) -> NumericScale {
        let bits = min(precision, significantBits)
        let limits = listed.shown(listed.limits)
        func admitted() -> NumericScale? {
            switch listed.kind {
            case .choice where listed.isCombined:
                return listed.mask.flatMap { UInt32(exactly: $0) }.flatMap { mask in
                    let wide = UInt64(mask)
                    let stops: NumericScale.Stops = wide & (wide + 1) == 0 && wide <= 1 << bits ? .grid(1) : .subsets(of: mask, significantBits: bits)
                    return NumericScale(in: 0...Double(mask), position: .linear, stops: stops)?.restricted(to: listed.limits)
                }
            case .choice:
                let numbers = listed.cases.compactMap { choice in Double(exactly: choice.value) }.filter { number in
                    let exact = bits == Float16.significandBitCount + 1 ? Float16(exactly: number) != nil : bits > Float.significandBitCount + 1 || Float(exactly: number) != nil
                    return exact && listed.limits.contains(number)
                }
                return NumericScale(in: listed.limits, position: .linear, stops: .values(Set(numbers).sorted()))
            case _ where listed.isWhole:
                let first = listed.limits.lowerBound.rounded(.up)
                let last = listed.limits.upperBound.rounded(.down)
                return first <= last ? listed.shownStep.flatMap { NumericScale(in: listed.shown(first...last), position: .linear, stops: .grid($0)) } : nil
            default: return NumericScale(in: limits, position: .linear)
            }
        }
        return admitted() ?? .empty(at: listed.shown(current))
    }
}
