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

        init(_ response: FieldResponse, over lanes: Range<Int>) {
            let rows = response.knots.map { knot in [Double(knot.at)] + lanes.indices.map { lane in Double(knot.value[lane - lanes.lowerBound]) } }
            knots = OrderedDictionary(uniqueKeysWithValues: rows.enumerated().map { index, row in (index, row) })
            (blend, measure) = (response.blend, response.measure)
        }

        var response: FieldResponse {
            let rows = ordered.compactMap { key in knots[key]?.map { number in Float(number) } }
            let entries = rows.map { row in
                row.count == 2 ? FieldResponse.Knot(row[0], row[1]) : FieldResponse.Knot(row[0], row.dropFirst().enumerated().reduce(into: .zero) { value, lane in value[lane.offset] = lane.element })
            }
            return FieldResponse(knots: entries, blend: blend, measure: measure)
        }

        var isFinite: Bool { knots.values.allSatisfy { row in row.allSatisfy { number in Float(number).isFinite } } }

        fileprivate var ordered: [Int] {
            knots.elements.enumerated().sorted { one, other in (Float(one.element.value[0]), one.offset) < (Float(other.element.value[0]), other.offset) }.map(\.element.key)
        }

        fileprivate func editing(_ edit: (inout Self) -> Void) -> Self {
            var draft = self
            edit(&draft)
            return draft
        }
    }

    private struct Handle: Hashable, Identifiable, Sendable {
        let knot: Int
        let lane: Int

        var id: Self { self }
    }

    @Environment(\.theme) private var theme

    @Edited private var draft: Draft

    @State private var pinned: Double?
    @State private var active: Handle?
    @State private var hovered: Handle?

    @FocusState private var focused: Handle?

    private let place: String
    private let parameter: MaterialLibrary.Parameter
    private let lanes: Range<Int>
    private let fallback: [Double]
    private let editing: MaterialEditing

    init(_ response: FieldResponse, at place: String, of parameter: MaterialLibrary.Parameter, over lanes: Range<Int>, falling fallback: [Double], editing: MaterialEditing) {
        _draft = Edited(editing.draft(of: response, at: place, over: lanes))
        (self.place, self.parameter, self.lanes, self.fallback, self.editing) = (place, parameter, lanes, fallback, editing)
    }

    var body: some View {
        let keys = draft.ordered
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            keys.isEmpty ? nil : chart(of: keys).frame(minHeight: 160)
            Grid(alignment: .leading) {
                ForEach(keys, id: \.self) { key in
                    GridRow {
                        field(input.title, Handle(knot: key, lane: active.flatMap { active in active.knot == key ? active.lane : nil } ?? 0), \.x, on: NumericScale(), in: unit)
                        ForEach(lanes.indices, id: \.self) { lane in
                            field(title(of: lane), Handle(knot: key, lane: lane - lanes.lowerBound), \.y, on: output, in: parameter.listed.symbol).disabled(output.isEmpty)
                        }
                        Button(LocalizedStringResource("Remove", bundle: .module), systemImage: "minus") {
                            (active, hovered) = (active?.knot == key ? nil : active, hovered?.knot == key ? nil : hovered)
                            $draft.set(draft.editing { draft in draft.knots[key] = nil })
                        }.labelStyle(.iconOnly)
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
            MaterialChoice(LocalizedStringResource("Blend", bundle: .module), selection: changing(\.blend))
            MaterialChoice(LocalizedStringResource("Measure", bundle: .module), selection: changing(\.measure))
            Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus") {
                let key = (draft.knots.keys.max() ?? -1) + 1
                let beside = active.flatMap { active in draft.knots[active.knot] } ?? draft.ordered.last.flatMap { key in draft.knots[key] }
                let row = beside.map { row in [row[0] + 1] + row.dropFirst() } ?? [input.span?.lowerBound ?? 0] + fallback
                $draft.set(draft.editing { draft in draft.knots[key] = row })
                active = Handle(knot: key, lane: 0)
            }.labelStyle(.iconOnly)
            Button(LocalizedStringResource("Clear", bundle: .module)) { $draft.set(draft.editing { draft in draft.knots = [:] }) }.disabled(draft.knots.isEmpty)
            Button(LocalizedStringResource("Reset", bundle: .module)) { $draft.set(Draft(FieldResponse(), over: lanes)) }
        }
    }

    // --- [AXES]

    private var input: ChartDimension<Double> {
        var dimension = ChartDimension<Double>(draft.measure == .value ? LocalizedStringResource("Field value", bundle: .module) : LocalizedStringResource("Share", bundle: .module))
        dimension.span = draft.measure == .value ? parameter.input?.span : 0...1
        return dimension
    }

    private var unit: String? { draft.measure == .value ? parameter.input?.code : nil }
    private var output: NumericScale { parameter.scale(keeping: Float.significandBitCount + 1) }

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
        let data = ChartData<Double>(
            lanes.indices.map { lane in
                let index = lane - lanes.lowerBound + 1
                let samples = keys.compactMap { key in draft.knots[key].map { row in ChartSeries<Double>.Sample(row[0], parameter.listed.shown(row[index])) } }
                return ChartSeries(String(localized: title(of: lane)), samples: samples, id: lane, style: ChartSeriesStyle(symbol: symbols[lane % symbols.count]))
            })
        let handles = keys.flatMap { key in lanes.indices.map { lane in Handle(knot: key, lane: lane - lanes.lowerBound) } }
        let across = AdjustableAxis(input.title, on: NumericScale(), unit: unit.map { unit in Text(verbatim: unit) })
        return SeriesChart(
            data, positions: input, values: ChartDimension(LocalizedStringResource("Control value", bundle: .module)), style: .points, valueDomain: output.isBounded ? output.range : nil,
            selection: $pinned
        ).chartHandles(
            handles, selection: $active, hovered: $hovered,
            editing: { handle in (point(handle), across, AdjustableAxis(title(of: handle.lane + lanes.lowerBound), on: output, unit: Text(verbatim: parameter.listed.symbol))) },
            onClick: { handle, modifiers, clicks in focused = clicks == 2 && modifiers.isEmpty ? handle : focused })
    }

    // --- [EDITS]

    private func point(_ handle: Handle) -> EditSession<SIMD2<Double>> {
        let listed = parameter.listed
        func read(_ draft: Draft) -> SIMD2<Double>? { draft.knots[handle.knot].map { row in SIMD2(row[0], listed.shown(row[handle.lane + 1])) } }
        let start = read(draft) ?? .zero
        return $draft.map(
            { draft in read(draft) ?? start },
            { next, draft in
                let now = read(draft) ?? next
                let row = draft.knots[handle.knot].map { row in
                    row.enumerated().map { index, number in index == 0 && next.x != now.x ? next.x : index == handle.lane + 1 && next.y != now.y ? listed.stored(next.y) : number }
                }
                return draft.editing { draft in draft.knots[handle.knot] = row }
            })
    }

    private func changing<Value>(_ member: WritableKeyPath<Draft, Value>) -> Binding<Value> {
        Binding(get: { draft[keyPath: member] }, set: { value in $draft.set(draft.editing { draft in draft[keyPath: member] = value }) })
    }
}

struct MaterialChoice<Value: NativeChoice & Hashable>: View {
    @Binding private var selection: Value

    private let title: LocalizedStringResource

    init(_ title: LocalizedStringResource, selection: Binding<Value>) { (_selection, self.title) = (selection, title) }

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(Value.cases, id: \.value) { choice in
                Value(rawValue: Value.RawValue(truncatingIfNeeded: choice.value)).map { value in Text(LocalizedStringKey(choice.title), bundle: .module).tag(value) }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary.Parameter {
    var mask: UInt32 { listed.cases.compactMap { choice in UInt32(exactly: choice.value) }.reduce(0) { held, bits in held | bits } }

    private var significantBits: Int {
        switch scalar {
        case parameter_scalar_float16: Float16.significandBitCount + 1
        case parameter_scalar_float32: Float.significandBitCount + 1
        default: UInt32.bitWidth
        }
    }

    func scale(keeping precision: Int = UInt32.bitWidth) -> NumericScale {
        let bits = min(precision, significantBits)
        let limits = listed.shown(listed.limits)
        let made: NumericScale? =
            switch listed.kind {
            case .choice where flags.contains(.combined):
                NumericScale(
                    in: 0...Double(mask), position: .linear, stops: UInt64(mask) & (UInt64(mask) + 1) == 0 && UInt64(mask) <= 1 << bits ? .grid(1) : .subsets(of: mask, significantBits: bits))?
                    .restricted(to: listed.limits)
            case .choice:
                NumericScale(in: listed.limits, position: .linear, stops: .values(Set(listed.cases.compactMap { choice in Double(exactly: choice.value) }.filter(listed.limits.contains)).sorted()))
            case _ where listed.isWhole: NumericScale(in: limits, position: .linear, stops: .grid(1))
            default: NumericScale(in: limits, position: .linear)
            }
        return made ?? NumericScale(in: 0...0).restricted(to: 1...1)
    }
}
