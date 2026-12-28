internal import Foundation
public import Interface
public import Materials
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialInspector: View {
    @Environment(\.theme) private var theme
    @Binding private var history: History<MaterialDesign>
    @Binding private var variant: String?
    @State private var joined: String?
    @State private var refusal: RenderingError?
    @State private var name = ""
    private let shown: MaterialDesign

    public init(_ history: Binding<History<MaterialDesign>>, in variant: Binding<String?>) {
        (_history, _variant) = (history, variant)
        shown = history.wrappedValue.current.shown(in: variant.wrappedValue)
    }

    public var body: some View {
        let editing = MaterialEditing(design: shown, refusal: refusal?.refusal, change: change) { joined = nil }
        Form {
            variants
            refusal.map { error in MaterialFailure(error: error, isBrief: true) }
            ForEach(shown.steps) { step in MaterialStepRows(step: step, editing: editing) }
            ForEach(shown.fields.filter { field in field.name != nil }) { field in MaterialStepRows(step: field, editing: editing) }
        }.formStyle(.grouped)
    }

    @ViewBuilder private var variants: some View {
        let known = history.current.variants
        Section {
            Picker(LocalizedStringResource("Variant", bundle: .module), selection: $variant) {
                Text("As designed", bundle: .module).tag(String?.none)
                ForEach(known, id: \.name) { held in Text(verbatim: held.name).tag(String?.some(held.name)) }
            }
            known.first { held in held.name == variant }.map { held in
                Toggle(isOn: Binding(get: { held.isApproved }, set: { isApproved in commit(.approve(variant: held.name, isApproved)) })) { Text("Approved", bundle: .module) }
            }
            HStack {
                TextField(text: $name) { Text("New variant", bundle: .module) }
                Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus") {
                    commit(.write("variants.\(name)", ["edits": [String: String]()]))
                    (variant, name) = (refusal == nil ? name : variant, "")
                }.labelStyle(.iconOnly).disabled(name.isEmpty || known.contains { held in held.name == name })
            }
        }
    }

    private func change(_ edit: MaterialDesign.Edit, at place: String) {
        let stated = variant.map(edit.within(variant:)) ?? edit
        apply(stated) { next in
            joined == place ? history.amend(next) : history.commit(next)
            joined = place
        }
    }

    private func commit(_ edit: MaterialDesign.Edit) { apply(edit) { next in history.commit(next) } }

    private func apply(_ edit: MaterialDesign.Edit, _ take: (MaterialDesign) -> Void) {
        do throws(RenderingError) {
            take(try history.current.applying(edit))
            refusal = nil
        } catch { refusal = error }
    }
}

extension MaterialDesign {
    func shown(in variant: String?) -> MaterialDesign { variant.flatMap { name in try? showing(variant: name) } ?? self }
}

private struct MaterialEditing {
    let design: MaterialDesign
    let refusal: RenderingError.Refusal?
    let change: (MaterialDesign.Edit, String) -> Void
    let settle: () -> Void

    func set(_ place: String, _ value: some Encodable & Sendable) {
        change(.write(place, value), place)
        settle()
    }

    func answer(_ place: String, _ response: FieldResponse) {
        change(.respond(place, response), place)
        settle()
    }

    func remove(_ place: String) {
        change(.restore(place), place)
        settle()
    }
}

private struct MaterialStepRows: View {
    let step: MaterialDesign.Step
    let editing: MaterialEditing

    var body: some View {
        DisclosureGroup {
            PresetRow(place: step.place, presets: step.stage.presets, preset: step.preset, editing: editing)
            MaterialControlRows(controls: step.controls, step: step, editing: editing)
        } label: { Text(verbatim: step.name ?? step.stage.title).help(Text(verbatim: step.stage.meaning)) }
    }
}

private struct PresetRow: View {
    let place: String
    let presets: OrderedDictionary<String, MaterialLibrary.Preset>
    let preset: String?
    let editing: MaterialEditing

    var body: some View {
        presets.isEmpty
            ? nil
            : Picker(LocalizedStringResource("Preset", bundle: .module), selection: Binding(get: { preset }, set: { name in editing.set("\(place).base", name ?? "") })) {
                Text(verbatim: "–").tag(String?.none)
                ForEach(presets.elements, id: \.key) { name, look in Text(verbatim: look.title).tag(String?.some(name)) }
            }
    }
}

private struct MaterialControlRows: View {
    let controls: [MaterialDesign.Control]
    let step: MaterialDesign.Step
    let editing: MaterialEditing

    var body: some View {
        ForEach(controls) { control in
            VStack(alignment: .leading) {
                MaterialControlRow(control: control, step: step, editing: editing)
                editing.refusal.flatMap { refusal in refusal.place == control.place ? Text(verbatim: refusal.description).font(.caption).foregroundStyle(.red) : nil }
            }.help(Text(verbatim: control.parameter.meaning)).contextMenu {
                control.isStated ? Button(LocalizedStringResource("Back to preset", bundle: .module)) { editing.remove(control.place) } : nil
            }
        }
    }
}

private struct MaterialControlRow: View {
    @State private var isChoosing = false
    let control: MaterialDesign.Control
    let step: MaterialDesign.Step
    let editing: MaterialEditing

    var body: some View {
        let title = control.parameter.title
        switch control.value {
        case .numbers(let numbers) where control.parameter.kind == .color && numbers.count >= 3: color(numbers)
        case .numbers(let numbers):
            ForEach(numbers.indices, id: \.self) { lane in
                MaterialNumber(control: control, lane: numbers.count == 1 ? nil : lane, editing: editing)
            }
        case .choice(let names):
            switch control.parameter.flags.contains(.combined) {
            case true:
                ForEach(control.parameter.cases.elements.filter { held in held.value != 0 }, id: \.key) { name, _ in
                    let isOn = Binding(get: { names.contains(name) }, set: { isOn in editing.set(control.place, isOn ? names + [name] : names.filter { held in held != name }) })
                    Toggle(isOn: isOn) { Text(verbatim: name) }
                }
            case false:
                Picker(selection: Binding(get: { names.first ?? "" }, set: { name in editing.set(control.place, name) })) {
                    ForEach(control.parameter.cases.keys, id: \.self) { name in Text(verbatim: name) }
                } label: { Text(verbatim: title) }
            }
        case .reference(let number):
            Picker(selection: Binding(get: { number }, set: { number in editing.set(control.place, number) })) {
                Text(verbatim: "–").tag(0)
                ForEach(step.names(for: control).enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1) }
            } label: { Text(verbatim: title) }
        case .word(let word):
            TextField(text: Binding(get: { word }, set: { word in editing.set(control.place, word) })) { Text(verbatim: title) }
        case .picture(let image):
            LabeledContent {
                Button { isChoosing = true } label: { Text(verbatim: image?.url?.lastPathComponent ?? "…") }.fileImporter(isPresented: $isChoosing, allowedContentTypes: [.image]) { outcome in
                    switch outcome {
                    case .success(let url): editing.set(control.place, url.path(percentEncoded: false))
                    case .failure: ()
                    }
                }
            } label: { Text(verbatim: title) }
        case .part(let controls):
            DisclosureGroup {
                PresetRow(place: control.place, presets: presets, preset: preset(at: control.place), editing: editing)
                MaterialControlRows(controls: controls, step: step, editing: editing)
            } label: { Text(verbatim: title) }
        case .rows(let rows):
            DisclosureGroup {
                ForEach(rows.enumerated(), id: \.offset) { index, controls in
                    let place = "\(control.place)[\(index)]"
                    DisclosureGroup {
                        PresetRow(place: place, presets: presets, preset: preset(at: place), editing: editing)
                        MaterialControlRows(controls: controls, step: step, editing: editing)
                        Button(LocalizedStringResource("Remove", bundle: .module), role: .destructive) { editing.remove(place) }
                    } label: { Text(verbatim: "\(title) \(index + 1)") }
                }
                Button(LocalizedStringResource("Add", bundle: .module)) { editing.set("\(control.place)[]", ["base": presets.keys.first].compactMapValues(\.self)) }
            } label: { Text(verbatim: title) }
        case .response(let response), .guide(let response, _, _, _):
            DisclosureGroup {
                MaterialResponse(response: response, lanes: max(1, control.parameter.lanes)) { response in editing.answer(control.place, response) }
            } label: { Text(verbatim: title) }
        }
    }

    private var presets: OrderedDictionary<String, MaterialLibrary.Preset> { control.parameter.part.flatMap { part in editing.design.library.stages[part]?.presets } ?? [:] }

    private func preset(at place: String) -> String? {
        let path = place.dropFirst(step.place.count + 1)
        return step.entries.first { entry in entry.place == path }?.preset
    }

    private func color(_ numbers: [Double]) -> some View {
        let lanes: [Float] = numbers.map { number in Float(number) }
        let color = Binding<SwiftUI.Color>(
            get: { SwiftUI.Color(SwiftUI.Color.Resolved(colorSpace: .sRGBLinear, red: lanes[0], green: lanes[1], blue: lanes[2])) },
            set: { color in
                let picked = color.resolve(in: EnvironmentValues())
                let light: [Double] = [Double(picked.linearRed), Double(picked.linearGreen), Double(picked.linearBlue)]
                editing.change(.set(control.place, light + numbers.dropFirst(3)), control.place)
            })
        let held = control.following.first { held in !held.isHeld }
        let value = SIMD4<Float>(lanes[0], lanes[1], lanes[2], lanes.count > 3 ? lanes[3] : 1)
        let knots = [FieldResponse.Knot(0, value), FieldResponse.Knot(1, value)]
        return MaterialFollower(place: control.place, held: held, knots: knots, numbers: numbers, editing: editing) {
            ColorPicker(selection: color, supportsOpacity: false) { Text(verbatim: control.parameter.title) }
        }
    }
}

private struct MaterialNumber: View {
    let control: MaterialDesign.Control
    let lane: Int?
    let editing: MaterialEditing

    var body: some View {
        let parameter = control.parameter
        let place = lane.map { lane in "\(control.place)[\(lane)]" } ?? control.place
        let title = LocalizedStringResource(String.LocalizationValue(lane.map { lane in "\(parameter.title) \(lane + 1)" } ?? parameter.title))
        let scale = NumericScale(in: shown(parameter.usual.lowerBound)...shown(parameter.usual.upperBound), step: parameter.scalar == parameter_scalar_float32 ? nil : 1)
        let value = Binding(get: { shown(number) }, set: { value in editing.change(.set(place, stored(value)), place) })
        let held = control.following.first { held in held.lanes.contains(lane ?? 0) && !held.isHeld }
        let unit = Text(verbatim: parameter.displayUnit?.symbol ?? (parameter.code == "1" ? "" : parameter.code))
        let ends: [Float] = [parameter.usual.lowerBound, parameter.usual.upperBound].map { end in Float(min(max(end, -1e6), 1e6)) }
        let knots = [FieldResponse.Knot(0, ends[0]), FieldResponse.Knot(1, ends[1])]
        let isWhole = held.map { held in held.lanes.count > 1 } ?? false
        MaterialFollower(place: isWhole ? control.place : place, held: held, knots: knots, numbers: isWhole ? numbers : [number], editing: editing) {
            switch scale.isBounded && !parameter.flags.contains(.seed) {
            case true: ValueSlider(title, value: value, scale: scale, limits: shown(parameter.limits.lowerBound)...shown(parameter.limits.upperBound), unit: unit, onEditingChanged: settle)
            case false: LabeledContent { NumberField(title, value: value, scale: scale, unit: unit, onEditingChanged: settle) } label: { Text(title) }
            }
        }
    }

    private var numbers: [Double] {
        switch control.value {
        case .numbers(let numbers): numbers
        case .choice, .reference, .picture, .word, .part, .rows, .response, .guide: []
        }
    }

    private var number: Double { numbers.dropFirst(lane ?? 0).first ?? 0 }

    private func settle(_ isEditing: Bool) {
        switch isEditing {
        case true: ()
        case false: editing.settle()
        }
    }

    private func shown(_ number: Double) -> Double {
        let measurement = control.parameter.displayUnit.flatMap { unit in number.isFinite ? control.parameter.measurement(number)?.converted(to: unit) : nil }
        return measurement?.value ?? number
    }

    private func stored(_ value: Double) -> Double { control.parameter.displayUnit.flatMap { unit in control.parameter.number(Measurement(value: value, unit: unit)) } ?? value }
}

private struct MaterialFollower<Content: View>: View {
    let place: String
    let held: MaterialDesign.Following?
    let knots: [FieldResponse.Knot]
    let numbers: [Double]
    let editing: MaterialEditing
    @ContentBuilder let content: Content

    var body: some View {
        HStack {
            content.disabled(held != nil)
            Menu {
                ForEach(editing.design.fields.compactMap(\.name), id: \.self) { name in
                    Button { change(.follow(place, name, lane: numbers.count > 1 ? .each : .x, response: FieldResponse(knots: knots, blend: .linear))) } label: { Text(verbatim: name) }
                }
                held.map { _ in Button(LocalizedStringResource("Stop following", bundle: .module)) { change(.set(place, numbers)) } }
            } label: {
                Label { Text(verbatim: held.flatMap { held in editing.design.fields.dropFirst(held.field).first?.name } ?? "") } icon: {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                }
            }.menuStyle(.button).fixedSize().accessibilityLabel(Text("Follow a field", bundle: .module))
        }
        held.map { held in MaterialResponse(response: held.response, lanes: held.lanes.count) { response in change(.respond(place, response)) } }
    }

    private func change(_ edit: MaterialDesign.Edit) {
        editing.change(edit, place)
        editing.settle()
    }
}

private struct MaterialResponse: View {
    let response: FieldResponse
    let lanes: Int
    let write: (FieldResponse) -> Void

    var body: some View {
        Grid(alignment: .leading) {
            ForEach(response.knots.indices, id: \.self) { index in
                GridRow {
                    TextField(value: number(at: index, nil), format: .number) { Text("Field value", bundle: .module) }
                    ForEach(0..<min(lanes, 4), id: \.self) { lane in
                        TextField(value: number(at: index, lane), format: .number) { Text("Control value", bundle: .module) }
                    }
                    Button(LocalizedStringResource("Remove", bundle: .module), systemImage: "minus") {
                        store(response.knots.enumerated().filter { place, _ in place != index }.map(\.element))
                    }.labelStyle(.iconOnly)
                }
            }
        }
        HStack {
            Picker(LocalizedStringResource("Blend", bundle: .module), selection: Binding(get: { response.blend }, set: { blend in write(FieldResponse(knots: response.knots, blend: blend, measure: response.measure)) })) {
                Text("Smooth", bundle: .module).tag(field_blend.smooth)
                Text("Linear", bundle: .module).tag(field_blend.linear)
                Text("Steps", bundle: .module).tag(field_blend.step)
                Text("Pigment", bundle: .module).tag(field_blend.pigment)
                Text("Perceptual", bundle: .module).tag(field_blend.perceptual)
            }
            Picker(LocalizedStringResource("Measure", bundle: .module), selection: Binding(get: { response.measure }, set: { measure in write(FieldResponse(knots: response.knots, blend: response.blend, measure: measure)) })) {
                Text("Value", bundle: .module).tag(field_measure.value)
                Text("Area", bundle: .module).tag(field_measure.area)
                Text("Pieces", bundle: .module).tag(field_measure.piece)
            }
            Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus") {
                let last = response.knots.last ?? .init(0, 0)
                store(response.knots + [.init(last.at + 1, last.value)])
            }.labelStyle(.iconOnly)
        }
    }

    private func number(at index: Int, _ lane: Int?) -> Binding<Double> {
        let knot = response.knots[index]
        return Binding(
            get: { Double(lane.map { lane in knot.value[lane] } ?? knot.at) },
            set: { value in
                let lanes = lane.map { lane in lanes == 1 ? SIMD4(repeating: Float(value)) : knot.value.replacing(lane, with: Float(value)) } ?? knot.value
                let next = FieldResponse.Knot(lane == nil ? Float(value) : knot.at, lanes)
                store(response.knots.enumerated().map { place, held in place == index ? next : held })
            })
    }

    private func store(_ knots: [FieldResponse.Knot]) {
        write(FieldResponse(knots: knots.sorted { one, other in one.at < other.at }, blend: response.blend, measure: response.measure))
    }
}

extension SIMD4 {
    fileprivate func replacing(_ lane: Int, with value: Scalar) -> Self {
        var lanes = self
        lanes[lane] = value
        return lanes
    }
}
