internal import Effects
internal import Foundation
internal import Interface
internal import Materials
internal import MaterialsLayout
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct MaterialInspector: View {
    @Binding private var history: History<MaterialDesign>
    @Binding private var variant: String?
    @State private var joined: String?
    @State private var refusal: RenderingError?
    @State private var name = ""
    private let shown: MaterialDesign

    init(_ history: Binding<History<MaterialDesign>>, in variant: Binding<String?>) {
        (_history, _variant) = (history, variant)
        shown = history.wrappedValue.current.shown(in: variant.wrappedValue)
    }

    var body: some View {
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
                Toggle(isOn: Binding(get: { held.approvedAt != nil }, set: { approved in commit(.approve(variant: held.name, at: approved ? .now : nil)) })) {
                    Text("Approved", bundle: .module)
                    held.approvedAt.map { date in Text(date, format: .dateTime) }
                }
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

@MainActor private struct MaterialEditing {
    let design: MaterialDesign
    let refusal: RenderingError.Refusal?
    let change: (MaterialDesign.Edit, String) -> Void
    let settle: () -> Void

    func commit(_ place: String, _ edit: MaterialDesign.Edit) {
        change(edit, place)
        settle()
    }

    func binding<Value: Encodable & Sendable>(_ value: Value, at place: String) -> Binding<Value> { Binding(get: { value }, set: { value in commit(place, .write(place, value)) }) }
}

private struct MaterialStepRows: View {
    let step: MaterialDesign.Step
    let editing: MaterialEditing

    var body: some View {
        MaterialPart(title: step.name ?? step.stage.title, place: step.place, stage: step.stage, controls: step.controls, step: step, editing: editing).help(Text(verbatim: step.stage.meaning))
    }
}

private struct MaterialPart: View {
    let title: String
    let place: String
    let stage: MaterialLibrary.Stage?
    let controls: [MaterialDesign.Control]
    let step: MaterialDesign.Step
    let editing: MaterialEditing
    var isEntry = false

    var body: some View {
        let drawing = stage.flatMap { stage in step.drawing(of: controls, in: stage, at: place) }
        DisclosureGroup {
            presets
            drawing.map { drawing in MaterialDrawingRows(drawing: drawing, editing: editing) }
            ForEach(controls.filter { control in !(drawing?.holds(control) ?? false) }) { control in
                VStack(alignment: .leading) {
                    MaterialControlRow(control: control, step: step, editing: editing)
                    editing.refusal.flatMap { refusal in refusal.place == control.place ? Text(verbatim: refusal.description).font(.caption).foregroundStyle(.red) : nil }
                }.help(Text(verbatim: control.parameter.meaning)).contextMenu {
                    control.isStated ? Button(LocalizedStringResource("Back to preset", bundle: .module)) { editing.commit(control.place, .restore(control.place)) } : nil
                }
            }
            isEntry ? Button(LocalizedStringResource("Remove", bundle: .module), role: .destructive) { editing.commit(place, .restore(place)) } : nil
        } label: {
            Text(verbatim: title)
        }
    }

    @ViewBuilder private var presets: some View {
        switch stage?.presets {
        case let presets? where !presets.isEmpty:
            let path = place == step.place ? "" : String(place.dropFirst(step.place.count + 1))
            let preset = step.entries.first { entry in entry.place == path }?.preset ?? ""
            Picker(LocalizedStringResource("Preset", bundle: .module), selection: editing.binding(preset, at: "\(place).base")) {
                Text(verbatim: "–").tag("")
                ForEach(presets.elements, id: \.key) { name, look in Text(verbatim: look.title).tag(name) }
            }
        case .some, nil: EmptyView()
        }
    }
}

private struct MaterialDrawingRows: View {
    @State private var chosen: Int?
    let drawing: MaterialDesign.Drawing
    let editing: MaterialEditing

    private var letter: Int { chosen ?? drawing.raised.min() ?? 1 }

    var body: some View {
        Picker(LocalizedStringResource("Letter", bundle: .module), selection: Binding(get: { letter }, set: { letter in chosen = letter })) {
            Text(verbatim: "–").tag(0)
            ForEach(drawing.letters.enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1) }
        }
        Group {
            Stepper(
                value: count(drawing.columns) { columns in drawing.sized(columns: columns, rows: drawing.rows) }, in: 1...min(Int(drawing.across.limits.upperBound), Int(UInt32.max) / drawing.rows)
            ) { Text(verbatim: "\(drawing.across.title) \(drawing.columns)") }.help(Text(verbatim: drawing.across.meaning))
            Stepper(value: count(drawing.rows) { rows in drawing.sized(columns: drawing.columns, rows: rows) }, in: 1...(Int(UInt32.max) / drawing.columns)) {
                Text("Rows \(drawing.rows)", bundle: .module)
            }
            CellEditor(Text(verbatim: drawing.parameter.title), columns: drawing.columns, marks: drawing.squares.map(mark), onEditingChanged: settle) { cells in
                editing.change(drawing.painted(letter, at: cells), drawing.place)
            }.help(Text(verbatim: drawing.parameter.meaning))
        }.contextMenu { drawing.isStated ? restoring(drawing.restored) : nil }
        ForEach(drawing.lines) { line in
            Group {
                Stepper(value: count(line.numbers.count) { count in drawing.counted(line, count) }, in: 0...Int(UInt32.max)) { Text(verbatim: "\(line.parameter.title) \(line.numbers.count)") }.help(
                    Text(verbatim: line.parameter.meaning))
                line.numbers.isEmpty ? nil : lane(line)
            }.contextMenu { line.isStated ? restoring(drawing.restored(line)) : nil }
        }
        drawing.cloth.map { cloth in CellEditor(Text("Cloth", bundle: .module), columns: cloth.ends, marks: cloth.isWarpUp.map { isUp in CellEditor.Mark(isFilled: isUp) }, side: 8) }
    }

    private func mark(_ letter: Int) -> CellEditor.Mark {
        let name = drawing.letters.indices.contains(letter - 1) ? drawing.letters[letter - 1] ?? "\(letter)" : nil
        return CellEditor.Mark(name, isFilled: drawing.raised.isEmpty ? letter == self.letter && letter > 0 : drawing.raised.contains(letter))
    }

    private func lane(_ line: MaterialDesign.Drawing.Line) -> some View {
        let columns = line.isWarp ? line.numbers.count : line.limit
        func place(_ cell: Int) -> (index: Int, number: Int) { line.isWarp ? (cell % columns, cell / columns + 1) : (cell / columns, cell % columns + 1) }
        let marks = (0..<line.numbers.count * line.limit).map { cell -> CellEditor.Mark in
            let (index, number) = place(cell)
            return CellEditor.Mark(isFilled: line.numbers[index] == number)
        }
        return CellEditor(Text(verbatim: line.parameter.title), columns: columns, marks: marks, onEditingChanged: settle) { cells in
            let numbers = cells.map(place).reduce(into: line.numbers) { numbers, found in numbers[found.index] = found.number }
            editing.change(drawing.numbered(line, numbers), drawing.place)
        }
    }

    private func restoring(_ edit: MaterialDesign.Edit) -> some View { Button(LocalizedStringResource("Back to preset", bundle: .module)) { editing.commit(drawing.place, edit) } }

    private func count(_ value: Int, _ edit: @escaping (Int) -> MaterialDesign.Edit) -> Binding<Int> { Binding(get: { value }, set: { value in editing.commit(drawing.place, edit(value)) }) }

    private func settle(_ isEditing: Bool) {
        switch isEditing {
        case true: ()
        case false: editing.settle()
        }
    }
}

private struct MaterialControlRow: View {
    @State private var isChoosing = false
    let control: MaterialDesign.Control
    let step: MaterialDesign.Step
    let editing: MaterialEditing

    var body: some View {
        let (title, place, part) = (control.parameter.title, control.place, control.parameter.part.flatMap { part in editing.design.library.stages[part] })
        switch control.value {
        case .numbers(let numbers) where control.parameter.kind == .color && numbers.count >= 3: color(numbers)
        case .numbers(let numbers): ForEach(numbers.indices, id: \.self) { lane in number(numbers, lane) }
        case .choice(let names) where control.parameter.flags.contains(.combined):
            ForEach(control.parameter.cases.filter { choice in choice.value != 0 }, id: \.name) { choice in
                let isOn = Binding(
                    get: { names.contains(choice.name) }, set: { isOn in editing.commit(place, .write(place, isOn ? names + [choice.name] : names.filter { held in held != choice.name })) })
                Toggle(isOn: isOn) { Text(verbatim: choice.title) }
            }
        case .choice(let names):
            Picker(selection: editing.binding(names.first ?? "", at: place)) {
                ForEach(control.parameter.cases, id: \.name) { choice in Text(verbatim: choice.title) }
            } label: {
                Text(verbatim: title)
            }
        case .reference(let number):
            Picker(selection: editing.binding(number, at: place)) {
                Text(verbatim: "–").tag(0)
                ForEach(step.names(for: control).enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1) }
            } label: {
                Text(verbatim: title)
            }
        case .word(let word): TextField(text: editing.binding(word, at: place)) { Text(verbatim: title) }
        case .picture(let image):
            LabeledContent {
                Button {
                    isChoosing = true
                } label: {
                    Text(verbatim: image?.url?.lastPathComponent ?? "…")
                }.fileImporter(isPresented: $isChoosing, allowedContentTypes: [.image]) { outcome in
                    switch outcome {
                    case .success(let url): editing.commit(place, .write(place, url.path(percentEncoded: false)))
                    case .failure: ()
                    }
                }
            } label: {
                Text(verbatim: title)
            }
        case .part(let controls): MaterialPart(title: title, place: place, stage: part, controls: controls, step: step, editing: editing)
        case .rows(let rows):
            DisclosureGroup {
                ForEach(rows.enumerated(), id: \.offset) { index, controls in
                    MaterialPart(title: "\(title) \(index + 1)", place: "\(place)[\(index)]", stage: part, controls: controls, step: step, editing: editing, isEntry: true)
                }
                Button(LocalizedStringResource("Add", bundle: .module)) { editing.commit(place, .write("\(place)[]", ["base": part?.presets.keys.first].compactMapValues(\.self))) }
            } label: {
                Text(verbatim: title)
            }
        case .response(let response), .guide(let response, _, _, _):
            DisclosureGroup {
                MaterialResponse(response: response, lanes: max(1, control.parameter.lanes)) { response in editing.commit(place, .respond(place, response)) }
            } label: {
                Text(verbatim: title)
            }
        }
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
        let value = SIMD4<Float>(lanes[0], lanes[1], lanes[2], lanes.count > 3 ? lanes[3] : 1)
        return MaterialFollower(place: control.place, held: control.following.first { held in !held.isHeld }, knots: [.init(0, value), .init(1, value)], numbers: numbers, editing: editing) {
            ColorPicker(selection: color, supportsOpacity: false) { Text(verbatim: control.parameter.title) }
        }
    }

    private func number(_ numbers: [Double], _ lane: Int) -> some View {
        let (parameter, isSingle) = (control.parameter, numbers.count == 1)
        let place = isSingle ? control.place : "\(control.place)[\(lane)]"
        let held = control.following.first { held in held.lanes.contains(lane) && !held.isHeld }
        let isWhole = held.map { held in held.lanes.count > 1 } ?? false
        let ends: [Float] = [parameter.usual.lowerBound, parameter.usual.upperBound].map { end in Float(min(max(end, -1e6), 1e6)) }
        let value = Binding(get: { numbers[lane] }, set: { value in editing.change(.set(place, value), place) })
        return MaterialFollower(place: isWhole ? control.place : place, held: held, knots: [.init(0, ends[0]), .init(1, ends[1])], numbers: isWhole ? numbers : [numbers[lane]], editing: editing) {
            ParameterControl(parameter.listed, titled: isSingle ? parameter.title : "\(parameter.title) \(lane + 1)", value: value) { isEditing in
                switch isEditing {
                case true: ()
                case false: editing.settle()
                }
            }
        }
    }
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
                    Button {
                        editing.commit(place, .follow(place, name, lane: numbers.count > 1 ? .each : .x, response: FieldResponse(knots: knots, blend: .linear)))
                    } label: {
                        Text(verbatim: name)
                    }
                }
                held.map { _ in Button(LocalizedStringResource("Stop following", bundle: .module)) { editing.commit(place, .set(place, numbers)) } }
            } label: {
                Label {
                    Text(verbatim: held.flatMap { held in editing.design.fields.dropFirst(held.field).first?.name } ?? "")
                } icon: {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                }
            }.menuStyle(.button).fixedSize().accessibilityLabel(Text("Follow a field", bundle: .module))
        }
        held.map { held in MaterialResponse(response: held.response, lanes: held.lanes.count) { response in editing.commit(place, .respond(place, response)) } }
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
                    ForEach(0..<min(lanes, 4), id: \.self) { lane in TextField(value: number(at: index, lane), format: .number) { Text("Control value", bundle: .module) } }
                    Button(LocalizedStringResource("Remove", bundle: .module), systemImage: "minus") { store(response.knots.enumerated().filter { place, _ in place != index }.map(\.element)) }
                        .labelStyle(.iconOnly)
                }
            }
        }
        HStack {
            Picker(LocalizedStringResource("Blend", bundle: .module), selection: changing(\.blend)) {
                Text("Smooth", bundle: .module).tag(field_blend.smooth)
                Text("Linear", bundle: .module).tag(field_blend.linear)
                Text("Steps", bundle: .module).tag(field_blend.step)
                Text("Pigment", bundle: .module).tag(field_blend.pigment)
                Text("Perceptual", bundle: .module).tag(field_blend.perceptual)
            }
            Picker(LocalizedStringResource("Measure", bundle: .module), selection: changing(\.measure)) {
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
                let lanes: SIMD4<Float> = lane.map { lane in lanes == 1 ? SIMD4(repeating: Float(value)) : knot.value.replacing(lane, with: Float(value)) } ?? knot.value
                let next = FieldResponse.Knot(lane == nil ? Float(value) : knot.at, lanes)
                store(response.knots.enumerated().map { place, held in place == index ? next : held })
            })
    }

    private func store(_ knots: [FieldResponse.Knot]) { changing(\.knots).wrappedValue = knots.sorted { one, other in one.at < other.at } }

    private func changing<Value: Sendable>(_ member: any WritableKeyPath<FieldResponse, Value> & Sendable) -> Binding<Value> {
        Binding(
            get: { response[keyPath: member] },
            set: { value in
                var changed = response
                changed[keyPath: member] = value
                write(changed)
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialDesign { func shown(in variant: String?) -> MaterialDesign { variant.flatMap { name in try? showing(variant: name) } ?? self } }

extension SIMD4 {
    fileprivate func replacing(_ lane: Int, with value: Scalar) -> Self {
        var lanes = self
        lanes[lane] = value
        return lanes
    }
}
