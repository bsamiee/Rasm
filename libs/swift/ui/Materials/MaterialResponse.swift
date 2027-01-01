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
        let lanes: Range<Int>
        fileprivate(set) var knots: OrderedDictionary<Int, FieldResponse.Knot>
        fileprivate(set) var blend: field_blend
        fileprivate(set) var measure: field_measure

        fileprivate var ordered: [Int] = []
        fileprivate var next = 0

        init(_ response: FieldResponse, over lanes: Range<Int>) {
            self.lanes = lanes.lowerBound >= 0 && lanes.upperBound <= SIMD4<Float>.scalarCount ? lanes : 0..<0
            let count = self.lanes.count
            let unused = SIMD4<Int32>(0, 1, 2, 3) .>= Int32(count)
            knots = OrderedDictionary(
                uniqueKeysWithValues: response.knots.lazy.enumerated().map { index, knot in
                    let value = count == 1 ? SIMD4(repeating: knot.value.x) : knot.value.replacing(with: 0, where: unused)
                    return (index, FieldResponse.Knot(knot.at, value))
                })
            (blend, measure, next) = (response.blend, response.measure, response.knots.count)
            ordered = sorted
        }

        var response: FieldResponse { FieldResponse(knots: ordered.compactMap { key in knots[key] }, blend: blend, measure: measure) }

        var isFinite: Bool { !lanes.isEmpty && knots.values.allSatisfy { knot in knot.at.isFinite && knot.value.indices.allSatisfy { index in knot.value[index].isFinite } } }

        private var sorted: [Int] { knots.elements.sorted { one, other in one.value.at < other.value.at }.map(\.key) }

        fileprivate consuming func inserting(_ row: FieldResponse.Knot, after selected: Int?) -> Self {
            let index = selected.flatMap { key in knots.index(forKey: key) }.map { index in index + 1 } ?? knots.count
            knots.updateValue(row, forKey: next, insertingAt: index)
            next += 1
            ordered = sorted
            return self
        }

        fileprivate consuming func storing(_ row: FieldResponse.Knot?, at key: Int) -> Self {
            let previous = knots[key]?.at
            knots[key] = row
            ordered = previous == row?.at ? ordered : sorted
            return self
        }

        fileprivate consuming func clearing() -> Self {
            (knots, ordered) = ([:], [])
            return self
        }
    }

    private final class Plot {
        private var source: (draft: Draft, parameter: RecordParameter, data: ChartData<Double>)?

        func series(for draft: Draft, parameter: MaterialLibrary.Parameter) -> ChartData<Double> {
            switch source {
            case let held? where held.draft.lanes == draft.lanes && held.draft.knots == draft.knots && held.parameter == parameter.listed: return held.data
            default:
                let symbols = ChartSeriesStyle.Symbol.allCases
                let data = ChartData<Double>(
                    draft.lanes.enumerated().map { index, lane in
                        let samples = draft.ordered.compactMap { key in draft.knots[key].map { knot in ChartSeries<Double>.Sample(Double(knot.at), parameter.listed.shown(Double(knot.value[index]))) }
                        }
                        return ChartSeries(parameter.laneTitle(lane), samples: samples, id: lane, style: ChartSeriesStyle(symbol: symbols[lane % symbols.count]))
                    })
                source = (draft, parameter.listed, data)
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
    private var lanes: Range<Int> { draft.lanes }
    private let fallback: [Double]
    private let output: NumericScale
    private let editing: MaterialEditing

    init(_ response: FieldResponse, at place: String, of parameter: MaterialLibrary.Parameter, over lanes: Range<Int>, falling values: [Double]? = nil, editing: MaterialEditing) {
        let (usual, limits) = (parameter.listed.usual.lowerBound, parameter.listed.limits)
        let start = usual.isFinite ? usual : min(max(0, limits.lowerBound), limits.upperBound)
        let current = response.knots.first.map { knot in Double(knot.value.x) } ?? values?.first ?? start
        fallback = values ?? Array(repeating: start, count: lanes.count)
        output = parameter.scale(at: current, keeping: Float.significandBitCount + 1)
        _draft = Edited(editing.draft(of: response, at: place, over: lanes))
        (self.place, self.parameter, self.editing) = (place, parameter, editing)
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

    private var insertion: FieldResponse.Knot? {
        let selected = active.flatMap { active in draft.knots[active.knot] } ?? draft.ordered.last.flatMap { key in draft.knots[key] }
        let start = Float(input.span?.lowerBound ?? 0)
        let x =
            selected.map { knot in
                let step = Float(Double(knot.at) + NumericScale().increment)
                return step.isFinite && step > knot.at ? step : knot.at.nextUp.isFinite ? knot.at.nextUp : knot.at
            } ?? (start.isFinite ? start : 0)
        let listed = parameter.listed
        let answers = selected.map { knot in (0..<lanes.count).map { index in Double(knot.value[index]) } } ?? fallback
        let values = answers.compactMap { number in
            [number, listed.usual.lowerBound, listed.usual.upperBound, listed.stored(output.nearestStop(to: listed.shown(0)))].lazy.compactMap { value in listed.ordinate(value, on: output) }.first
        }
        return x.isFinite && values.count == lanes.count ? FieldResponse.Knot(at: x, numbers: values) : nil
    }

    // --- [AXES]

    private var input: ChartDimension<Double> {
        let label = unit.map { code in LocalizedStringResource(String.LocalizationValue(code)) } ?? LocalizedStringResource("Field value", bundle: .module)
        return draft.measure == .value ? ChartDimension(label, span: parameter.input?.span) : ChartDimension(LocalizedStringResource("Share", bundle: .module), span: 0...1)
    }

    private var unit: String? { draft.measure == .value ? parameter.input?.code : nil }

    private func title(of lane: Int) -> LocalizedStringResource { LocalizedStringResource(String.LocalizationValue(parameter.laneTitle(lane))) }

    private func field(_ title: LocalizedStringResource, _ handle: Handle, _ part: WritableKeyPath<SIMD2<Double>, Double>, on scale: NumericScale, in unit: String?) -> some View {
        let isOrdinate = part == \SIMD2<Double>.y
        return NumberField(title, value: point(handle).part(part), scale: scale, unit: unit.map { unit in Text(verbatim: unit) }, scrubbing: nil).focused(
            $focused, equals: isOrdinate ? handle : Handle(knot: handle.knot, lane: -1)
        ).onHoverIntent(handle, tracking: $hovered)
    }

    private func chart(of keys: [Int]) -> some View {
        let data = plot.series(for: draft, parameter: parameter)
        let handles = keys.flatMap { [lanes] key in lanes.map { lane in Handle(knot: key, lane: lane) } }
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
            func retained(_ handle: Handle) -> Handle? { current.lanes.contains(handle.lane) && current.knots[handle.knot] != nil ? handle : nil }
            active = active.flatMap(retained)
            hovered = hovered.flatMap(retained)
            pinned = current.knots.isEmpty ? nil : pinned
        }
    }

    // --- [EDITS]

    private func point(_ handle: Handle) -> EditSession<SIMD2<Double>> {
        let listed = parameter.listed
        let index = handle.lane - lanes.lowerBound
        func read(_ draft: Draft) -> SIMD2<Double>? {
            draft.lanes.contains(handle.lane) ? draft.knots[handle.knot].map { knot in SIMD2(Double(knot.at), listed.shown(Double(knot.value[index]))) } : nil
        }
        let start = read(draft) ?? .zero
        return $draft.map(
            { draft in read(draft) ?? start },
            { next, draft in
                switch (read(draft), draft.knots[handle.knot]) {
                case (let now?, var knot?) where Float(next.x).isFinite:
                    let value = next.y != now.y ? listed.stored(next.y) : Double(knot.value[index])
                    knot.at = Float(next.x)
                    knot.value[index] = Float(value)
                    let next = draft.lanes.count == 1 ? FieldResponse.Knot(knot.at, knot.value.x) : knot
                    return Float(value).isFinite && (listed.kind != .choice || Float(exactly: value) != nil) ? draft.storing(next, at: handle.knot) : draft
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
        case 2...SIMD4<Float>.scalarCount: self.init(position, SIMD4(numbers.map { Float($0) } + repeatElement(0, count: SIMD4<Float>.scalarCount - numbers.count)))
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
