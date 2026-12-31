internal import ColorUI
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
    @State private var linking: MaterialScope.Link?
    @State private var isLinking = false

    let design: MaterialDesign
    let editing: MaterialEditing

    var body: some View {
        let fields = design.fields
        let scope = MaterialScope(design: design, fields: fields, editing: editing) { link in (linking, isLinking) = (link, true) }
        let seed = editing.binding(Double(design.seed), at: "seed") { number in .seed(UInt32(clamping: Int(number))) }
        Form {
            NumberField(LocalizedStringResource("Seed", bundle: .module), value: seed, scale: NumericScale(in: 0...Double(UInt32.max), step: 1))
            ForEach(design.steps + fields.filter { field in field.name != nil }) { step in
                MaterialPart(title: step.name ?? step.stage.title, place: step.place, stage: step.stage, controls: step.controls, step: step, scope: scope)
            }
        }.formStyle(.grouped).editCommit(.atEnd).undoable(nil).fileImporter(
            isPresented: $isLinking, allowedContentTypes: linking?.isColor == false ? [.image] : [.image, .pdf], allowsMultipleSelection: false,
            onCompletion: { outcome in
                switch (linking.take(), outcome) {
                case (let link?, .success(let files)): editing.link(files.first, at: link.place)
                case (let link?, .failure(let error)): editing.refuse(error, at: link.place)
                case (nil, _): ()
                }
            }, onCancellation: { linking = nil })
    }
}

private struct MaterialScope {
    struct Link {
        let place: String
        let isColor: Bool
    }

    let design: MaterialDesign
    let fields: [MaterialDesign.Step]
    let editing: MaterialEditing
    let link: (Link) -> Void
}

private struct MaterialSource<Content: View>: View {
    let title: String
    let field: Int?
    let lane: field_lane
    let place: String
    let scope: MaterialScope
    let assign: (_ name: String?) -> MaterialDesign.Edit

    @ContentBuilder let content: () -> Content

    var body: some View {
        let (editing, fields) = (scope.editing, scope.fields)
        let chosen = editing.binding(field, at: place) { next in assign(next.flatMap { next in fields[next].name }) }
        DisclosureGroup {
            Picker(LocalizedStringResource("Field", bundle: .module), selection: chosen) {
                Text(verbatim: "–").tag(Int?.none)
                ForEach(fields.enumerated().filter { index, step in step.name != nil || index == field }, id: \.offset) { index, step in
                    Text(verbatim: step.name ?? "\(index + 1)").tag(Int?.some(index))
                }
            }
            MaterialChoice(LocalizedStringResource("Lane", bundle: .module), selection: editing.binding(lane, at: place) { lane in .source(place, lane: lane) })
            content()
        } label: {
            Text(verbatim: title)
        }
    }
}

// --- [CONTROLS]

private struct MaterialPart: View {
    let title: String
    let place: String
    let stage: MaterialLibrary.Stage?
    let controls: [MaterialDesign.Control]
    let step: MaterialDesign.Step
    let scope: MaterialScope
    var isEntry = false

    var body: some View {
        let (editing, drawing) = (scope.editing, stage.flatMap { stage in step.drawing(of: controls, in: stage, at: place) })
        DisclosureGroup {
            presets
            drawing.map { drawing in MaterialDrawingRows(drawing: drawing, editing: editing) }
            ForEach(controls.filter { control in !(drawing?.holds(control) ?? false) }) { control in
                VStack(alignment: .leading) {
                    MaterialControlRow(control: control, step: step, scope: scope)
                    editing.refusal(at: control.place).map { error in MaterialFailure(error: error, isBrief: true) }
                }.help(Text(verbatim: control.parameter.meaning)).contextMenu {
                    control.isStated ? Button(LocalizedStringResource("Back to preset", bundle: .module)) { editing.commit([.restore(control.place)], at: control.place) } : nil
                }
            }
            isEntry ? Button(LocalizedStringResource("Remove", bundle: .module), role: .destructive) { editing.commit([.restore(place)], at: place) } : nil
        } label: {
            Text(verbatim: title).help(Text(verbatim: stage?.meaning ?? ""))
        }
    }

    @ContentBuilder private var presets: some View {
        let path = place == step.place ? "" : String(place.dropFirst(step.place.count + 1))
        let preset = step.entries.first { entry in entry.place == path }?.preset ?? ""
        stage.map(\.presets).flatMap { presets in presets.isEmpty ? nil : presets }.map { presets in
            Picker(LocalizedStringResource("Preset", bundle: .module), selection: scope.editing.binding(preset, at: place) { name in .write("\(place).base", name) }) {
                Text(verbatim: "–").tag("")
                ForEach(presets.elements, id: \.key) { name, look in Text(verbatim: look.title).tag(name) }
            }
        }
    }
}

private struct MaterialDrawingRows: View {
    @State private var chosen: Int?

    let drawing: MaterialDesign.Drawing
    let editing: MaterialEditing

    private var letter: Int { chosen.flatMap { letter in letter <= drawing.letters.count ? letter : nil } ?? drawing.raised.min() ?? min(1, drawing.letters.count) }

    var body: some View {
        let columns = max(1, drawing.across.limits.lowerBound.rounded(.up))...min(drawing.across.limits.upperBound.rounded(.down), Double(Int(UInt32.max) / drawing.rows))
        Picker(LocalizedStringResource("Letter", bundle: .module), selection: Binding(get: { letter }, set: { letter in chosen = letter })) {
            Text(verbatim: "–").tag(0)
            ForEach(drawing.letters.enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1) }
        }
        Group {
            Stepper(value: count(drawing.columns) { columns in drawing.sized(columns: columns, rows: drawing.rows) }, in: Int(columns.lowerBound)...Int(columns.upperBound)) {
                Text(verbatim: "\(drawing.across.title) \(drawing.columns)")
            }.help(Text(verbatim: drawing.across.meaning))
            Stepper(value: count(drawing.rows) { rows in drawing.sized(columns: drawing.columns, rows: rows) }, in: 1...(Int(UInt32.max) / drawing.columns)) {
                Text("Rows \(drawing.rows)", bundle: .module)
            }
            CellEditor(Text(verbatim: drawing.parameter.title), columns: drawing.columns, marks: drawing.squares.map(mark), onEditingChanged: settle) { cells in
                editing.commit([drawing.painted(letter, at: cells)], at: drawing.place, isContinuing: true)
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
        editing.refusal(at: drawing.place).map { error in MaterialFailure(error: error, isBrief: true) }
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
            editing.commit([drawing.numbered(line, numbers)], at: drawing.place, isContinuing: true)
        }
    }

    private func restoring(_ edit: MaterialDesign.Edit) -> some View { Button(LocalizedStringResource("Back to preset", bundle: .module)) { editing.commit([edit], at: drawing.place) } }
    private func count(_ value: Int, _ edit: @escaping (Int) -> MaterialDesign.Edit) -> Binding<Int> { editing.binding(value, at: drawing.place, edit) }
    private func settle(_ isEditing: Bool) { editing.settle(isEditing) }
}

private struct MaterialControlRow: View {
    let control: MaterialDesign.Control
    let step: MaterialDesign.Step
    let scope: MaterialScope

    private var editing: MaterialEditing { scope.editing }
    private var place: String { control.place }
    private var title: String { control.parameter.title }
    private var part: MaterialLibrary.Stage? { control.parameter.part.flatMap { part in scope.design.library.stages[part] } }
    private var lanes: Range<Int> { 0..<max(1, control.parameter.lanes) }

    private var starts: [Double] {
        let (usual, limits) = (control.parameter.listed.usual.lowerBound, control.parameter.listed.limits)
        return Array(repeating: usual.isFinite ? usual : min(max(0, limits.lowerBound), limits.upperBound), count: lanes.count)
    }

    var body: some View {
        switch control.value {
        case .choice(let names): choice(control.parameter.listed.cases.filter { choice in names.contains(choice.name) }.reduce(0) { bits, choice in bits | choice.value })
        case .numbers(let numbers) where control.parameter.kind == .choice: choice(Int64(numbers[0]))
        case .numbers(let numbers): MaterialNumbers(control: control, numbers: numbers, scope: scope)
        case .reference(let number): reference(number)
        case .word(let word): MaterialWord(title: title, word: editing.binding(word, at: place) { word in .write(place, word) })
        case .picture(let image): picture(image)
        case .part(let controls): MaterialPart(title: title, place: place, stage: part, controls: controls, step: step, scope: scope)
        case .rows(let rows):
            DisclosureGroup {
                ForEach(rows.enumerated(), id: \.offset) { index, controls in
                    MaterialPart(title: "\(title) \(index + 1)", place: "\(place)[\(index)]", stage: part, controls: controls, step: step, scope: scope, isEntry: true)
                }
                Button(LocalizedStringResource("Add", bundle: .module)) { editing.commit([.write("\(place)[]", ["base": part?.presets.keys.first].compactMapValues(\.self))], at: place) }
            } label: {
                Text(verbatim: title)
            }
        case .response(let response):
            DisclosureGroup {
                MaterialResponse(response, at: place, of: control.parameter, over: lanes, falling: starts, editing: editing)
            } label: {
                Text(verbatim: title)
            }
        case .guide(let response, let field, let lane, let extent):
            MaterialSource(title: title, field: field, lane: lane, place: place, scope: scope) { name in
                .guide(place, field: name)
            } content: {
                ForEach(0..<2, id: \.self) { axis in
                    NumberField(
                        axis == 0 ? LocalizedStringResource("Width of the guide", bundle: .module) : LocalizedStringResource("Height of the guide", bundle: .module),
                        value: editing.binding(Double(extent[axis]), at: place) { number in .guide(place, extent: axis == 0 ? SIMD2(Float(number), extent.y) : SIMD2(extent.x, Float(number))) },
                        scale: NumericScale(in: 0 ... .infinity))
                }
                MaterialResponse(response, at: place, of: control.parameter, over: lanes, falling: starts, editing: editing)
            }
        }
    }

    @ContentBuilder private func choice(_ bits: Int64) -> some View {
        let isCombined = control.parameter.flags.contains(.combined)
        Group {
            isCombined ? flags(bits) : nil
            isCombined ? nil : cases(bits)
        }.disabled(control.isFollowing(0))
        MaterialFollowers(control: control, numbers: [Double(bits)], scope: scope)
    }

    private func flags(_ bits: Int64) -> some View {
        let scale = control.parameter.scale()
        let held = editing.binding(Double(bits), at: place) { number in .set(place, number) }
        return VStack(alignment: .leading) {
            ForEach(control.parameter.listed.cases.filter { choice in choice.value != 0 }, id: \.name) { choice in
                let isOn = bits & choice.value == choice.value
                let next = Double(isOn ? bits & ~choice.value : bits | choice.value)
                Toggle(isOn: Binding(get: { isOn }, set: { _ in held.wrappedValue = next })) { Text(verbatim: choice.title) }.help(Text(verbatim: choice.meaning ?? "")).disabled(
                    scale.isEmpty || scale.nearestStop(to: next) != next)
            }
            NumberField(LocalizedStringResource("\(title) as a number", bundle: .module), value: held, scale: scale)
        }
    }

    private func cases(_ value: Int64) -> some View {
        let cases = control.parameter.listed.cases
        let name = cases.first { choice in choice.value == value }?.name
        let chosen = editing.binding(name, at: place) { name in .set(place, Double(cases.first { choice in choice.name == name }?.value ?? value)) }
        return Picker(selection: chosen) {
            name == nil ? Text(value, format: .number).tag(String?.none) : nil
            ForEach(cases, id: \.name) { choice in Text(verbatim: choice.title).tag(String?.some(choice.name)) }
        } label: {
            Text(verbatim: title)
        }
    }

    private func reference(_ number: Int) -> some View {
        let names = step.names(for: control)
        let chosen = editing.binding(number, at: place) { next in
            switch (next, names.dropFirst(max(0, next - 1)).first) {
            case (1..., let name??): .write(place, name)
            case (0, _) where control.parameter.kind == .field: .write(place, "")
            case (_, _): .write(place, next)
            }
        }
        return Picker(selection: chosen) {
            Text(verbatim: "–").tag(0)
            ForEach(names.enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1) }
        } label: {
            Text(verbatim: title)
        }
    }

    private func picture(_ image: MaterialDesign.Image?) -> some View {
        let name = image.map { image in image.url?.lastPathComponent ?? (image.path.isEmpty ? String(localized: "Supplied picture", bundle: .module) : image.path) }
        let page = image.flatMap { image in image.page > 0 ? String(localized: "Page \(image.page + 1)", bundle: .module) : nil }
        return LabeledContent {
            VStack(alignment: .trailing) {
                Button {
                    scope.link(MaterialScope.Link(place: place, isColor: image?.isColor ?? true))
                } label: {
                    Text(verbatim: name ?? "…")
                }
                Text(verbatim: [page, image?.layer].compactMap(\.self).formatted())
                image.map { image in Text(image.isColor ? LocalizedStringResource("Read as color", bundle: .module) : LocalizedStringResource("Read as data", bundle: .module)) }
            }
        } label: {
            Text(verbatim: title)
        }
    }
}

private struct MaterialWord: View {
    @State private var draft = ""

    @FocusState private var isFocused: Bool

    let title: String

    @Binding var word: String

    var body: some View {
        TextField(text: $draft) { Text(verbatim: title) }.focused($isFocused).onSubmit { word = draft }.onFieldKey([.escape]) { _ in
            draft = word
            return true
        }.onChange(of: isFocused) { word = draft }.onChange(of: word, initial: true) { draft = word }
    }
}

// --- [NUMBERS]

private struct MaterialNumbers: View {
    let control: MaterialDesign.Control
    let numbers: [Double]
    let scope: MaterialScope

    private var editing: MaterialEditing { scope.editing }

    var body: some View {
        let isSingle = numbers.count == 1
        control.parameter.kind == .color && numbers.count >= 3
            ? MaterialWell(title: control.parameter.title, numbers: numbers, isFixed: (0..<3).allSatisfy(control.isFollowing)) { picked in
                let changed = picked.filter { lane, _ in !control.isFollowing(lane) }
                editing.commit(setting(changed), at: control.place, from: numbers, to: replacing(changed))
            } : nil
        ForEach(numbers.enumerated(), id: \.offset) { lane, held in
            let title = isSingle ? control.parameter.title : "\(control.parameter.title) \(lane + 1)"
            let key = "\(control.place)[\(lane)]"
            let value = Binding(get: { held }, set: { number in editing.commit(setting([lane: number]), at: key, from: held, to: number, isContinuing: true) })
            ParameterControl(control.parameter.listed, titled: title, value: value) { isEditing in editing.settle(isEditing) }.editCommit(.continuously).disabled(control.isFollowing(lane))
            editing.refusal(at: key).map { error in MaterialFailure(error: error, isBrief: true) }
        }
        MaterialFollowers(control: control, numbers: numbers, scope: scope)
    }

    private func setting(_ changed: [Int: Double]) -> [MaterialDesign.Edit] {
        let isWhole = numbers.count == 1 || control.following.contains { held in held.lanes.count > 1 }
        return isWhole ? [.set(control.place, replacing(changed))] : changed.sorted { one, other in one.key < other.key }.map { lane, number in .set("\(control.place)[\(lane)]", number) }
    }

    private func replacing(_ changed: [Int: Double]) -> [Double] { numbers.enumerated().map { lane, number in changed[lane] ?? number } }
}

private struct MaterialFollowers: View {
    let control: MaterialDesign.Control
    let numbers: [Double]
    let scope: MaterialScope

    private var editing: MaterialEditing { scope.editing }

    var body: some View {
        let isSingle = numbers.count == 1
        Menu(LocalizedStringResource("Follow a field", bundle: .module), systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
            isSingle ? nil : Menu(LocalizedStringResource("All lanes", bundle: .module)) { sources(for: 0..<numbers.count) }
            ForEach(numbers.indices.filter { lane in !control.following.contains { held in held.lanes.contains(lane) } }, id: \.self) { lane in
                Menu {
                    sources(for: lane..<(lane + 1))
                } label: {
                    Text(verbatim: isSingle ? control.parameter.title : "\(control.parameter.title) \(lane + 1)")
                }
            }
        }.fixedSize()
        ForEach(control.following, id: \.lanes) { held in follower(held, at: place(of: held.lanes), over: Array(numbers[held.lanes])) }
    }

    private func sources(for lanes: Range<Int>) -> some View {
        let (parameter, place) = (control.parameter.listed, place(of: lanes))
        let ends = [parameter.usual.lowerBound, parameter.usual.upperBound].filter(\.isFinite).map { end in lanes.map { _ in end } }
        let knots = (ends.isEmpty ? [Array(numbers[lanes])] : ends).enumerated().map { index, values in
            FieldResponse.Knot(Float(index), values.count == 1 ? SIMD4(repeating: Float(values[0])) : values.enumerated().reduce(into: .zero) { knot, lane in knot[lane.offset] = Float(lane.element) })
        }
        return ForEach(scope.fields.compactMap(\.name), id: \.self) { name in
            Button {
                editing.commit([.follow(place, name, lane: lanes.count > 1 ? .each : .x, response: FieldResponse(knots: knots, blend: .linear))], at: place)
            } label: {
                Text(verbatim: name)
            }
        }
    }

    @ContentBuilder private func follower(_ held: MaterialDesign.Following, at place: String, over numbers: [Double]) -> some View {
        Button(held.isHeld ? LocalizedStringResource("Resume following", bundle: .module) : LocalizedStringResource("Stop following", bundle: .module)) {
            editing.commit([held.isHeld ? .resume(place) : .set(place, numbers)], at: place)
        }
        MaterialSource(title: scope.fields.dropFirst(held.field).first?.name ?? "\(held.field + 1)", field: held.field, lane: held.lane, place: place, scope: scope) { name in
            name.map { name in .follow(place, name, lane: held.lane, reach: held.reach, response: held.response) } ?? .set(place, numbers)
        } content: {
            MaterialChoice(LocalizedStringResource("Read", bundle: .module), selection: editing.binding(held.reach, at: place) { reach in .source(place, reach: reach) })
            MaterialResponse(held.response, at: place, of: control.parameter, over: held.lanes, falling: numbers, editing: editing)
        }
    }

    private func place(of lanes: Range<Int>) -> String { lanes.count == numbers.count ? control.place : "\(control.place)[\(lanes.lowerBound)]" }
}

private struct MaterialWell: View {
    @Environment(\.self) private var environment

    let title: String
    let numbers: [Double]
    let isFixed: Bool
    let change: ([Int: Double]) -> Void

    var body: some View {
        let shown = numbers.prefix(3).map { number in Float(number) }
        let color = Binding<SwiftUI.Color>(
            get: { SwiftUI.Color(SwiftUI.Color.Resolved(colorSpace: .sRGBLinear, red: shown[0], green: shown[1], blue: shown[2])) },
            set: { color in
                let picked = color.resolvedHDR(in: environment)
                let lanes = [picked.linearRed, picked.linearGreen, picked.linearBlue].enumerated().filter { lane, light in light != shown[lane] }
                change(Dictionary(uniqueKeysWithValues: lanes.map { lane, light in (lane, Double(light)) }))
            })
        ColorPicker(selection: color, supportsOpacity: false) { Text(verbatim: title) }.disabled(isFixed)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialDesign.Control { fileprivate func isFollowing(_ lane: Int) -> Bool { following.contains { held in held.lanes.contains(lane) && !held.isHeld } } }
