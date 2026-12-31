internal import ColorUI
internal import Effects
internal import Encoding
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
        let scope = MaterialScope(design: design, fields: fields, editing: editing) { link in
            switch linking {
            case nil: (linking, isLinking) = (link, true)
            case .some: ()
            }
        }
        let seed = editing.binding(Double(design.seed), at: "seed", reading: { design in Double(design.seed) }, { number in UInt32(exactly: number).map(MaterialDesign.Edit.seed) })
        Form {
            NumberField(LocalizedStringResource("Seed", bundle: .module), value: seed, scale: NumericScale(in: 0...Double(UInt32.max), step: 1))
            editing.refusal(at: "seed").map { error in MaterialFailure(error: error, isBrief: true) }
            ForEach(design.steps + fields.filter { field in field.name != nil }) { step in
                MaterialPart(title: step.name ?? step.stage.title, place: step.place, stage: step.stage, controls: step.controls, step: step, scope: scope)
            }
        }.id(editing.document.identity).formStyle(.grouped).editCommit(.atEnd).undoable(nil).fileImporter(
            isPresented: $isLinking, allowedContentTypes: linking?.isColor == false ? [.image] : [.image, .pdf], allowsMultipleSelection: false,
            onCompletion: { outcome in
                switch (linking.take(), outcome) {
                case (let link?, .success(let files)) where link.editing.isCurrent:
                    switch files.first {
                    case let url?: link.editing.link(url, at: link.place)
                    case nil: ()
                    }
                case (let link?, .failure(let error)) where link.editing.isCurrent: link.editing.refuse(error, at: link.place)
                default: ()
                }
            }, onCancellation: { linking = nil })
    }
}

private struct MaterialScope {
    struct Link {
        let place: String
        let isColor: Bool
        let editing: MaterialEditing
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
        let chosen = editing.binding(field, at: place) { next in
            switch next {
            case let index? where fields.indices.contains(index): fields[index].name.map { name in assign(name) }
            case nil: assign(nil)
            default: nil
            }
        }
        DisclosureGroup {
            Picker(LocalizedStringResource("Field", bundle: .module), selection: chosen) {
                Text(verbatim: "–").tag(Int?.none)
                ForEach(fields.enumerated().filter { index, step in step.name != nil || index == field }, id: \.offset) { index, step in
                    Text(verbatim: step.name ?? "\(index + 1)").tag(Int?.some(index)).disabled(step.name == nil)
                }
            }
            MaterialChoice(title: LocalizedStringResource("Lane", bundle: .module), selection: editing.binding(lane, at: place) { lane in .source(place, lane: lane) })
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
    @Environment(\.theme.spacing.sm) private var cellSize
    @State private var chosen: Int?
    @State private var stroke: UUID?

    let drawing: MaterialDesign.Drawing
    let editing: MaterialEditing

    private var letter: Int {
        chosen.flatMap { letter in (0...drawing.letters.count).contains(letter) ? letter : nil } ?? drawing.raised.filter { mark in mark > 0 && mark <= drawing.letters.count }.min()
            ?? min(1, drawing.letters.count)
    }

    var body: some View {
        let maximum = Int(UInt32.max)
        let rows = drawing.columns > 0 ? drawing.rows : 0
        let minimum = max(1, drawing.across.limits.lowerBound.rounded(.up))
        let limit = min(Double(maximum / max(1, rows)), drawing.across.limits.upperBound.rounded(.down))
        let brush = letter
        Picker(LocalizedStringResource("Letter", bundle: .module), selection: Binding(get: { letter }, set: { letter in chosen = letter })) {
            Text(verbatim: "–").tag(0)
            ForEach(drawing.letters.enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1) }
        }
        Group {
            switch (Int(exactly: minimum), Int(exactly: limit)) {
            case (let low?, let high?) where low <= high && rows > 0:
                Stepper(value: count(drawing.columns) { columns in drawing.sized(columns: columns, rows: rows) }, in: low...high) { Text(verbatim: "\(drawing.across.title) \(drawing.columns)") }.help(
                    Text(verbatim: drawing.across.meaning))
            default: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
            }
            switch drawing.columns {
            case 1...maximum:
                Stepper(value: count(rows) { rows in drawing.sized(columns: drawing.columns, rows: rows) }, in: 1...(maximum / drawing.columns)) { Text("Rows \(rows)", bundle: .module) }
                CellEditor(Text(verbatim: drawing.parameter.title), columns: drawing.columns, marks: drawing.squares.map(mark), onEditingChanged: settle) { cells in
                    switch stroke {
                    case let id? where cells.contains(where: { cell in drawing.squares.indices.contains(cell) && drawing.squares[cell] != brush }):
                        editing.commit([drawing.painted(brush, at: cells)], at: drawing.place, in: id)
                    default: ()
                    }
                }.help(Text(verbatim: drawing.parameter.meaning))
            default: EmptyView()
            }
        }.contextMenu { drawing.isStated ? restoring(drawing.restored) : nil }
        ForEach(drawing.lines) { line in
            Group {
                Stepper(value: count(line.numbers.count) { count in drawing.counted(line, count) }, in: 0...Int(UInt32.max)) { Text(verbatim: "\(line.parameter.title) \(line.numbers.count)") }.help(
                    Text(verbatim: line.parameter.meaning))
                line.numbers.isEmpty || line.limit <= 0 || line.numbers.count > Int.max / line.limit ? nil : lane(line)
            }.contextMenu { line.isStated ? restoring(drawing.restored(line)) : nil }
        }
        let counts = drawing.lines.map { line in line.numbers.isEmpty ? max(line.limit, 1) : line.numbers.count }
        let cloth = counts.count == 2 && counts[0] <= Int.max / counts[1] ? drawing.cloth : nil
        cloth.map { cloth in CellEditor(Text("Cloth", bundle: .module), columns: cloth.ends, marks: cloth.isWarpUp.map { isUp in CellEditor.Mark(isFilled: isUp) }, side: cellSize) }
        editing.refusal(at: drawing.place).map { error in MaterialFailure(error: error, isBrief: true) }
    }

    private func mark(_ letter: Int) -> CellEditor.Mark {
        let name = letter > 0 && drawing.letters.indices.contains(letter - 1) ? drawing.letters[letter - 1] ?? "\(letter)" : nil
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
            let assignments = Dictionary(cells.lazy.filter(marks.indices.contains).map(place), uniquingKeysWith: { _, latest in latest })
            let numbers = line.numbers.enumerated().map { index, original in assignments[index] ?? original }
            switch stroke {
            case let id? where numbers != line.numbers: editing.commit([drawing.numbered(line, numbers)], at: drawing.place, in: id)
            default: ()
            }
        }
    }

    private func restoring(_ edit: MaterialDesign.Edit) -> some View { Button(LocalizedStringResource("Back to preset", bundle: .module)) { editing.commit([edit], at: drawing.place) } }
    private func count(_ value: Int, _ edit: @escaping (Int) -> MaterialDesign.Edit) -> Binding<Int> { editing.binding(value, at: drawing.place, edit) }
    private func settle(_ isEditing: Bool) {
        editing.finish(stroke.take())
        stroke = isEditing && editing.isCurrent ? editing.begin(drawing.place) : nil
    }
}

private struct MaterialControlRow: View {
    let control: MaterialDesign.Control
    let step: MaterialDesign.Step
    let scope: MaterialScope

    private var editing: MaterialEditing { scope.editing }
    private var place: String { control.place }
    private var title: String { control.parameter.title }
    private var part: MaterialLibrary.Stage? { control.parameter.part.flatMap { part in scope.design.library.stages[part] } }
    private var lanes: Range<Int> { 0..<(1...4 ~= control.parameter.lanes ? control.parameter.lanes : 0) }

    private var starts: [Double] {
        let (usual, limits) = (control.parameter.listed.usual.lowerBound, control.parameter.listed.limits)
        return Array(repeating: usual.isFinite ? usual : min(max(0, limits.lowerBound), limits.upperBound), count: lanes.count)
    }

    var body: some View {
        let parameter = control.parameter
        switch (parameter.kind, control.value) {
        case (.choice, .choice(let names)):
            let selected = parameter.listed.cases.filter { choice in names.contains(choice.name) }
            let number: Int128? = parameter.isCombined ? selected.mask : selected.first?.value
            choice(selected.count == names.count ? number : nil)
        case (.choice, .numbers(let numbers)): choice(numbers.first.flatMap { number in Int128(exactly: number) })
        case (_, .numbers(let numbers)) where control.accepts(numbers.count): MaterialNumbers(control: control, numbers: numbers, scope: scope)
        case (_, .choice), (_, .numbers): MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
        case (_, .reference(let number)): reference(number)
        case (_, .word(let word)): MaterialWord(title: title, word: editing.binding(word, at: place) { word in .write(place, word) }).id(ObjectIdentifier(scope.design))
        case (_, .picture(let image)): picture(image)
        case (_, .part(let controls)): MaterialPart(title: title, place: place, stage: part, controls: controls, step: step, scope: scope)
        case (_, .rows(let rows)):
            DisclosureGroup {
                ForEach(rows.enumerated(), id: \.offset) { index, controls in
                    MaterialPart(title: "\(title) \(index + 1)", place: "\(place)[\(index)]", stage: part, controls: controls, step: step, scope: scope, isEntry: true)
                }
                Button(LocalizedStringResource("Add", bundle: .module)) { editing.commit([.write("\(place)[]", ["base": part?.presets.keys.first].compactMapValues(\.self))], at: place) }
            } label: {
                Text(verbatim: title)
            }
        case (_, .response) where lanes.isEmpty, (_, .guide) where lanes.isEmpty: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
        case (_, .response(let response)):
            DisclosureGroup {
                MaterialResponse(response, at: place, of: control.parameter, over: lanes, falling: starts, editing: editing)
            } label: {
                Text(verbatim: title)
            }
        case (_, .guide(let response, let field, let lane, let extent)):
            MaterialSource(title: title, field: field, lane: lane, place: place, scope: scope) { name in
                .guide(place, field: name)
            } content: {
                ForEach(0..<2, id: \.self) { axis in
                    NumberField(
                        axis == 0 ? LocalizedStringResource("Width of the guide", bundle: .module) : LocalizedStringResource("Height of the guide", bundle: .module),
                        value: editing.binding(Double(extent[axis]), at: place) { number in .guide(place, extent: axis == 0 ? SIMD2(Float(number), extent.y) : SIMD2(extent.x, Float(number))) },
                        scale: NumericScale(in: 0...Double(Float.greatestFiniteMagnitude)))
                }
                MaterialResponse(response, at: place, of: control.parameter, over: lanes, falling: starts, editing: editing)
            }
        }
    }

    @ContentBuilder private func choice(_ value: Int128?) -> some View {
        switch value {
        case let value? where control.accepts(1):
            Group {
                switch UInt32(exactly: value) {
                case _ where !control.parameter.isCombined: cases(value)
                case let bits?: flags(bits)
                case nil: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
                }
            }.disabled(control.isFollowing(0))
            MaterialFollowers(control: control, numbers: [Double(value)], scope: scope)
        default: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
        }
    }

    private func flags(_ bits: UInt32) -> some View {
        let scale = control.parameter.scale(at: Double(bits))
        let held = editing.binding(Double(bits), at: place) { number in .set(place, number) }
        return VStack(alignment: .leading) {
            ForEach(control.parameter.listed.cases, id: \.name) { choice in
                UInt32(exactly: choice.value).map { mask in
                    let isOn = mask == 0 ? bits == 0 : bits & mask == mask
                    let next = Double(mask == 0 ? 0 : isOn ? bits & ~mask : bits | mask)
                    return Toggle(isOn: Binding(get: { isOn }, set: { enabled in held.wrappedValue = enabled == isOn ? Double(bits) : next })) { Text(verbatim: choice.title) }.help(
                        Text(verbatim: choice.meaning ?? "")
                    ).disabled(next == Double(bits) || scale.isEmpty || scale.nearestStop(to: next) != next)
                }
            }
            NumberField(LocalizedStringResource("\(title) as a number", bundle: .module), value: held, scale: scale)
        }
    }

    private func cases(_ value: Int128) -> some View {
        let choices = control.parameter.listed.cases
        let scale = control.parameter.scale(at: Double(value))
        let name = choices.first { choice in choice.value == value }?.name
        func number(_ choice: RecordParameter.Case) -> Double? { Double(exactly: choice.value).flatMap { number in !scale.isEmpty && scale.nearestStop(to: number) == number ? number : nil } }
        let chosen = editing.binding(name, at: place) { name in choices.first { choice in choice.name == name }.flatMap(number).map { number in .set(place, number) } }
        return Picker(selection: chosen) {
            name == nil ? Text(value, format: IntegerFormatStyle<Int128>()).tag(String?.none) : nil
            ForEach(choices, id: \.name) { choice in Text(verbatim: choice.title).tag(String?.some(choice.name)).disabled(number(choice) == nil) }
        } label: {
            Text(verbatim: title)
        }
    }

    private func reference(_ number: Int) -> some View {
        let names = step.names(for: control)
        let field = control.parameter.kind == .field
        let chosen = editing.binding(number, at: place) { next in
            switch next {
            case 0: field ? .write(place, "") : .write(place, 0)
            case 1... where next <= names.count: names[next - 1].map { name in .write(place, name) } ?? (field ? nil : .write(place, next))
            default: nil
            }
        }
        return Picker(selection: chosen) {
            Text(verbatim: "–").tag(0)
            ForEach(names.enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1).disabled(field && name == nil) }
            (0...names.count).contains(number) ? nil : Text(number, format: .number).tag(number).disabled(true)
        } label: {
            Text(verbatim: title)
        }
    }

    private func picture(_ image: MaterialDesign.Image?) -> some View {
        let name = image.map { image in
            switch image.picture?.source {
            case .file(let url)?: url.lastPathComponent
            case .image?, .texture?, .made?, .content?: String(localized: "Supplied picture", bundle: .module)
            case nil: image.path.isEmpty ? String(localized: "Supplied picture", bundle: .module) : image.path
            }
        }
        let page = image.flatMap { image in image.page >= 0 && image.page < Int.max ? String(localized: "Page \(image.page + 1)", bundle: .module) : nil }
        return LabeledContent {
            VStack(alignment: .trailing) {
                Button {
                    scope.link(MaterialScope.Link(place: place, isColor: image?.isColor ?? true, editing: editing))
                } label: {
                    Text(verbatim: name ?? "…")
                }
                let details = [page, image?.layer].compactMap(\.self)
                details.isEmpty ? nil : Text(verbatim: details.formatted())
                image.map { image in Text(image.isColor ? LocalizedStringResource("Read as color", bundle: .module) : LocalizedStringResource("Read as data", bundle: .module)) }
            }
        } label: {
            Text(verbatim: title)
        }
    }
}

private struct MaterialWord: View {
    @State private var draft: String?

    @FocusState private var isFocused: Bool

    let title: String

    @Binding var word: String

    var body: some View {
        TextField(text: Binding(get: { draft ?? word }, set: { value in draft = value })) { Text(verbatim: title) }.focused($isFocused).onSubmit(submit).onFieldKey([.escape]) { _ in
            let changed = draft != nil
            draft = nil
            return changed
        }.onChange(of: isFocused) { _, focused in (focused ? nil : submit)?() }
    }

    private func submit() {
        switch draft.take() {
        case let value? where !value.utf8.elementsEqual(word.utf8): word = value
        default: ()
        }
    }
}

// --- [NUMBERS]

private struct MaterialNumbers: View {
    let control: MaterialDesign.Control
    let numbers: [Double]
    let scope: MaterialScope

    private var editing: MaterialEditing { scope.editing }

    var body: some View {
        control.parameter.kind == .color && numbers.count >= 3
            ? MaterialWell(title: control.parameter.title, numbers: numbers, isFixed: (0..<3).allSatisfy(control.isFollowing)) { picked in
                switch control.live(in: editing)?.setting(picked) {
                case let edits? where editing.isCurrent && !edits.isEmpty: editing.commit(edits, at: control.place)
                default: ()
                }
            } : nil
        ForEach(numbers.indices, id: \.self) { lane in MaterialChannel(control: control, numbers: numbers, lane: lane, editing: editing) }
        MaterialFollowers(control: control, numbers: numbers, scope: scope)
    }
}

private struct MaterialChannel: View {
    @State private var group: UUID?

    let control: MaterialDesign.Control
    let numbers: [Double]
    let lane: Int
    let editing: MaterialEditing

    private var key: String { "\(control.place)[\(lane)]" }
    private var live: MaterialDesign.Control? { editing.isCurrent ? control : control.live(in: editing) }

    var body: some View {
        let title = numbers.count == 1 ? control.parameter.title : "\(control.parameter.title) \(lane + 1)"
        let value = Binding<Double>(
            get: { live?.number(at: lane) ?? numbers[lane] },
            set: { number, transaction in
                let edits = live?.setting([lane: number]) ?? []
                switch group {
                case let group? where !edits.isEmpty: editing.commit(edits, at: key, in: group, returning: number, transaction: transaction)
                default: ()
                }
            })
        ParameterControl(control.parameter.listed, titled: title, value: value) { isEditing in
            editing.finish(group.take())
            group = isEditing && editing.isCurrent ? editing.begin(key, from: value.wrappedValue) : nil
        }.editCommit(.continuously).disabled(control.isFollowing(lane)).onDisappear { editing.finish(group.take()) }
        editing.refusal(at: key).map { error in MaterialFailure(error: error, isBrief: true) }
    }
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
        let scale = control.parameter.scale(at: numbers[lanes.lowerBound], keeping: Float.significandBitCount + 1)
        let knots = [parameter.usual.lowerBound, parameter.usual.upperBound].enumerated().compactMap { index, end in
            let values = lanes.compactMap { lane in parameter.ordinate(end, on: scale) ?? parameter.ordinate(numbers[lane], on: scale) }
            return values.count == lanes.count ? FieldResponse.Knot(at: Float(index), numbers: values) : nil
        }
        return ForEach(scope.fields.compactMap(\.name), id: \.self) { name in
            Button {
                editing.commit([.follow(place, name, lane: lanes.count > 1 ? .each : .x, response: FieldResponse(knots: knots, blend: .linear))], at: place)
            } label: {
                Text(verbatim: name)
            }.disabled(knots.isEmpty)
        }
    }

    @ContentBuilder private func follower(_ held: MaterialDesign.Following, at place: String, over numbers: [Double]) -> some View {
        Button(held.isHeld ? LocalizedStringResource("Resume following", bundle: .module) : LocalizedStringResource("Stop following", bundle: .module)) {
            editing.commit([held.isHeld ? .resume(place) : .set(place, numbers)], at: place)
        }
        MaterialSource(
            title: scope.fields.indices.contains(held.field) ? scope.fields[held.field].name ?? "\(held.field + 1)" : "\(held.field)", field: held.field, lane: held.lane, place: place, scope: scope
        ) { name in
            name.map { name in .follow(place, name, lane: held.lane, reach: held.reach, response: held.response) } ?? .set(place, numbers)
        } content: {
            MaterialChoice(title: LocalizedStringResource("Read", bundle: .module), selection: editing.binding(held.reach, at: place) { reach in .source(place, reach: reach) })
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
                (lanes.isEmpty ? nil : change)?(Dictionary(uniqueKeysWithValues: lanes.map { lane, light in (lane, Double(light)) }))
            })
        ColorPicker(selection: color, supportsOpacity: false) { Text(verbatim: title) }.disabled(isFixed)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialDesign.Control {
    @MainActor fileprivate func live(in editing: MaterialEditing) -> Self? {
        let latest = editing.shown.success?.control(at: place)
        return latest?.parameter.listed == parameter.listed && latest?.following == following ? latest : nil
    }

    fileprivate func isFollowing(_ lane: Int) -> Bool { following.contains { held in held.lanes.contains(lane) && !held.isHeld } }

    fileprivate func accepts(_ count: Int) -> Bool {
        let domain = 0..<count
        let ranges = following.map(\.lanes)
        return (1...4).contains(count) && parameter.lanes == count && ranges.allSatisfy { range in range.lowerBound >= 0 && range.upperBound <= count && (range.count == 1 || range == domain) }
            && Set(ranges.joined()).count == ranges.reduce(0) { total, range in total + range.count }
    }

    fileprivate func number(at lane: Int) -> Double? {
        switch value {
        case .numbers(let numbers) where numbers.indices.contains(lane): numbers[lane]
        default: nil
        }
    }

    fileprivate func setting(_ changes: [Int: Double]) -> [MaterialDesign.Edit] {
        switch value {
        case .numbers(let numbers) where accepts(numbers.count):
            let changed = changes.filter { lane, number in numbers.indices.contains(lane) && !isFollowing(lane) && number.isFinite && numbers[lane] != number }
            let whole = numbers.count == 1 || following.contains { held in held.isHeld && held.lanes == numbers.indices }
            return switch (changed.isEmpty, whole) {
            case (true, _): []
            case (false, true): [.set(place, numbers.enumerated().map { lane, number in changed[lane] ?? number })]
            case (false, false): changed.sorted { one, other in one.key < other.key }.map { lane, number in .set("\(place)[\(lane)]", number) }
            }
        default: return []
        }
    }
}
