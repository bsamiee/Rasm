internal import AppKit
internal import ColorUI
internal import CoreImage
internal import Effects
internal import Encoding
internal import Files
internal import Foundation
internal import Imaging
public import Interface
public import Materials
internal import OrderedCollections
internal import Rendering
internal import ShadingLayout
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialInspector: View {
    @Binding private var history: History<MaterialDesign>
    @State private var session = MaterialEditing.Session()
    private let variant: String?

    public init(_ history: Binding<History<MaterialDesign>>, in variant: String? = nil) { (_history, self.variant) = (history, variant) }

    public var body: some View {
        let editing = MaterialEditing(session: session, history: $history)
        let shown = editing.shown
        let title = LocalizedStringResource("Controls", bundle: .module)
        Group {
            switch shown {
            case _ where editing.document.variant != variant: if let error = editing.refusal(at: MaterialEditing.variant) { MaterialFailure(error: error, title: title) } else { ProgressView() }
            case .success(let design): MaterialControls(design: design, editing: editing)
            case .failure(let error): MaterialFailure(error: error, title: title)
            }
        }.onChange(of: ObjectIdentifier(editing.root), initial: true) {
            editing.reconcile(shown)
            let current = MaterialEditing(session: session, history: $history)
            (current.document.variant == variant ? nil : current.select)?(variant)
        }.onChange(of: variant) { editing.select(variant) }.onDisappear { editing.settle() }
    }
}

struct MaterialControls: View {
    let design: MaterialDesign
    let editing: MaterialEditing

    var body: some View {
        let fields = design.fields.enumerated().compactMap { index, step in step.name.map { (index: index, name: $0, step: step) } }
        let scope = MaterialScope(fields: fields[...], editing: editing)
        let seed = editing.binding(Double(design.seed), at: "seed", reading: { Double($0.seed) }, { UInt32(exactly: $0).map(MaterialDesign.Edit.seed) })
        return Form {
            let scale = NumericScale(in: 0...Double(UInt32.max), position: .linear, stops: .grid(1)) ?? .empty(at: seed.wrappedValue)
            NumberField(LocalizedStringResource("Seed", bundle: .module), value: seed, scale: scale, scrubbing: nil).id(editing.document.identity)
            editing.failure(at: "seed")
            ForEach(design.steps) { step in MaterialPart(title: step.name ?? step.stage.title, place: step.place, stage: step.stage, step: step, scope: scope) }
            ForEach(fields.enumerated(), id: \.element.name) { offset, field in
                MaterialPart(title: field.name, place: field.step.place, stage: field.step.stage, step: field.step, scope: scope.before(offset))
            }
        }.formStyle(.grouped).editCommit(.atEnd).undoable(nil)
    }
}

@MainActor private struct MaterialScope {
    let fields: ArraySlice<(index: Int, name: String, step: MaterialDesign.Step)>
    let editing: MaterialEditing

    func before(_ index: Int) -> Self { Self(fields: fields[..<index], editing: editing) }

    func source<Content: View>(
        title: String, field: Int?, lane: field_lane, place: String, clear: MaterialDesign.Edit? = nil, assign: @escaping (String) -> MaterialDesign.Edit,
        @ContentBuilder content: @escaping () -> Content
    ) -> some View {
        MaterialDisclosure(title: title, place: place, editing: editing, hasResponse: true) {
            let chosen = editing.replacing(field, at: place) { next in
                switch next {
                case let index?: fields.first { $0.index == index }.map { assign($0.name) }
                case nil: clear
                }
            }
            Picker(LocalizedStringResource("Field", bundle: .module), selection: chosen) {
                clear == nil ? nil : Text(verbatim: "–").tag(Int?.none)
                ForEach(fields, id: \.name) { source in Text(verbatim: source.name).tag(Int?.some(source.index)) }
                let inline = fields.contains { $0.index == field } ? nil : field
                inline.map { index in Text(verbatim: "\(Int128(index) + 1)").tag(field).disabled(true) }
            }
            MaterialChoice(title: LocalizedStringResource("Lane", bundle: .module), selection: editing.binding(lane, at: place) { lane in .source(place, lane: lane) })
            content()
        }
    }
}

private struct MaterialDisclosure<Content: View>: View {
    @State private var expanded = false

    let title: String
    let place: String
    let editing: MaterialEditing
    var hasResponse = false

    @ContentBuilder let content: () -> Content

    var body: some View {
        let visible = expanded ? (!hasResponse && editing.document.refusals[place] != nil ? [place] : []) : editing.document.refusals.keys.filter { $0.belongs(to: place) }.sorted()
        DisclosureGroup(title, isExpanded: $expanded) { expanded ? content() : nil }
        ForEach(visible, id: \.self) { key in editing.failure(at: key) }
    }
}

// --- [CONTROLS] ------------------------------------------------------------------------

private struct MaterialPart: View {
    let title: String
    let place: String
    let stage: MaterialLibrary.Stage?
    var controls: [MaterialDesign.Control]?
    let step: MaterialDesign.Step
    let scope: MaterialScope
    var remove: (() -> Void)?

    var body: some View {
        let editing = scope.editing
        MaterialDisclosure(title: title, place: place, editing: editing) {
            let members = controls ?? step.controls
            let drawing = stage.flatMap { stage in step.drawing(of: members, in: stage, at: place) }
            let entry = step.entry(at: place)
            presets(entry)
            drawing.map { drawing in MaterialDrawingRows(drawing: drawing, editing: editing).id(editing.document.identity) }
            ForEach(members.filter { control in !(drawing?.holds(control) ?? false) }) { control in
                let help = Text(verbatim: control.parameter.meaning)
                MaterialControlRow(control: control, step: step, scope: scope).help(help).accessibilityHint(help).restoring(control.isStated) {
                    editing.replace(.restore(control.place), at: control.place)
                }
            }.id(entry?.preset)
            remove.map { remove in Button(LocalizedStringResource("Remove", bundle: .module), role: .destructive, action: remove) }
        }.help(Text(verbatim: stage?.meaning ?? ""))
    }

    @ContentBuilder private func presets(_ entry: MaterialDesign.Entry?) -> some View {
        let preset = entry?.preset ?? ""
        let presets = stage?.presets ?? [:]
        let chosen = scope.editing.replacing(preset, at: place) { name in .preset(place, name) }
        presets.isEmpty && preset.isEmpty
            ? nil
            : Picker(LocalizedStringResource("Preset", bundle: .module), selection: chosen) {
                Text(verbatim: "–").tag("")
                preset.isEmpty || presets[preset] != nil ? nil : Text(verbatim: preset).tag(preset).disabled(true)
                ForEach(presets.elements, id: \.key) { name, look in Text(verbatim: look.title).tag(name) }
            }
        entry?.source.map { source in Text(verbatim: source).textSelection(.enabled) }
    }
}

private struct MaterialRows: View {
    @State private var order: [Int] = []

    let title: String
    let place: String
    let rows: [[MaterialDesign.Control]]
    let stage: MaterialLibrary.Stage?
    let step: MaterialDesign.Step
    let scope: MaterialScope

    var body: some View {
        let editing = scope.editing
        MaterialDisclosure(title: title, place: place, editing: editing) {
            let next = order.last.map { $0 + 1 } ?? 0
            let occurrences = rows.enumerated().map { index, row in (id: index < order.count ? order[index] : next + (index - order.count), controls: row) }
            ForEach(occurrences.enumerated(), id: \.element.id) { index, occurrence in
                let path = "\(place)[\(index)]"
                let name = step.entry(at: path)?.name ?? "\(title) \(index + 1)"
                MaterialPart(title: name, place: path, stage: stage, controls: occurrence.controls, step: step, scope: scope) {
                    switch editing.commit([.restore(path)], at: path) {
                    case .success?:
                        let prefix = "\(place)["
                        MaterialEditing(session: editing.session, history: editing.$history).discard { key in
                            key.hasPrefix(prefix) && Int(key.dropFirst(prefix.count).prefix { $0 != "]" }).map { $0 >= index } == true
                        }
                        order = occurrences.compactMap { $0.id == occurrence.id ? nil : $0.id }
                    default: ()
                    }
                }.id(path)
            }
            Button(LocalizedStringResource("Add", bundle: .module)) { editing.commit([.append(to: place, preset: stage?.presets.keys.first)], at: place) }
        }
    }
}

private struct MaterialDrawingRows: View {
    @Environment(\.theme.spacing.sm) private var cellSize
    @State private var chosen: Int?
    @State private var stroke: (id: UUID, assigned: [Int]?)?

    let drawing: MaterialDesign.Drawing
    let editing: MaterialEditing

    var body: some View {
        let maximum = Int(field_rows_limit)
        let rows = drawing.rows
        let minimum = max(1, drawing.across.limits.lowerBound.rounded(.up))
        let limit = min(Double(maximum / max(1, rows)), drawing.across.limits.upperBound.rounded(.down))
        let letters = 0...drawing.letters.count
        let brush = chosen.flatMap { letters.contains($0) ? $0 : nil } ?? drawing.raised.filter(letters.contains).min() ?? min(1, letters.upperBound)
        Picker(LocalizedStringResource("Letter", bundle: .module), selection: Binding(get: { brush }, set: { letter in chosen = letter })) {
            Text(verbatim: "–").tag(0)
            ForEach(drawing.letters.enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1) }
        }.onDisappear { settle(false) }
        Group {
            switch (Int(exactly: minimum), Int(exactly: limit)) {
            case (let low?, let high?) where low <= high:
                Stepper(value: count(drawing.columns) { columns in drawing.sized(columns: columns, rows: rows) }, in: low...high) { Text(verbatim: "\(drawing.across.title) \(drawing.columns)") }.help(
                    Text(verbatim: drawing.across.meaning))
            default: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
            }
            switch drawing.columns {
            case 1...maximum:
                Stepper(value: count(rows) { rows in drawing.sized(columns: drawing.columns, rows: rows) }, in: 1...(maximum / drawing.columns)) { Text("Rows \(rows)", bundle: .module) }
                let marks = drawing.squares.map { letter in
                    let name = letter > 0 && drawing.letters.indices.contains(letter - 1) ? drawing.letters[letter - 1] ?? "\(letter)" : nil
                    return CellEditor.Mark(name, isFilled: drawing.raised.isEmpty ? letter == brush && letter > 0 : drawing.raised.contains(letter))
                }
                CellEditor(Text(verbatim: drawing.parameter.title), columns: drawing.columns, marks: marks, onEditingChanged: settle) { cells in
                    let changed = OrderedSet(cells.lazy.filter { drawing.squares.indices.contains($0) && drawing.squares[$0] != brush }).elements
                    paint(changed, over: []) { drawing.painted(brush, at: changed) }
                }.help(Text(verbatim: drawing.parameter.meaning))
            default: EmptyView()
            }
        }.restoring(drawing.isStated) { editing.commit([drawing.restored], at: drawing.place) }
        ForEach(drawing.lines) { line in
            Group {
                Stepper(value: count(line.numbers.count) { count in drawing.counted(line, count) }, in: 0...maximum) { Text(verbatim: "\(line.parameter.title) \(line.numbers.count)") }.help(
                    Text(verbatim: line.parameter.meaning))
                line.numbers.isEmpty || line.limit <= 0 || line.numbers.count > Int.max / line.limit ? nil : lane(line)
            }.restoring(line.isStated) { editing.commit([drawing.restored(line)], at: drawing.place) }
        }
        drawing.cloth.map { cloth in
            CellEditor(Text("Cloth", bundle: .module), columns: cloth.ends, marks: cloth.isWarpUp.map { CellEditor.Mark(isFilled: $0) }, side: cellSize).accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Cloth", bundle: .module)).accessibilityValue(Text("\(cloth.ends) × \(cloth.picks)", bundle: .module))
        }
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
            paint(numbers, over: line.numbers) { drawing.numbered(line, numbers) }
        }
    }

    private func paint(_ values: [Int], over origin: [Int], _ edit: () -> MaterialDesign.Edit) {
        switch stroke {
        case let current? where values != (current.assigned ?? origin):
            let restored = values == origin
            let result = editing.commit(restored ? [] : [edit()], at: drawing.place, in: current.id, returning: restored ? 0 : nil)
            stroke?.assigned = result?.success == nil ? current.assigned : values
        default: ()
        }
    }

    private func count(_ value: Int, _ edit: @escaping (Int) -> MaterialDesign.Edit) -> Binding<Int> { editing.binding(value, at: drawing.place, edit) }

    private func settle(_ isEditing: Bool) {
        editing.finish(stroke.take()?.id)
        stroke = isEditing && editing.isCurrent ? (editing.begin(drawing.place, from: 0), nil) : nil
    }
}

private struct MaterialControlRow: View {
    let control: MaterialDesign.Control
    let step: MaterialDesign.Step
    let scope: MaterialScope

    private var editing: MaterialEditing { scope.editing }
    private var place: String { control.place }
    private var title: String { control.parameter.title }
    private var part: MaterialLibrary.Stage? { control.parameter.part.flatMap { part in editing.root.library.stages[part] } }

    var body: some View {
        let parameter = control.parameter
        let lanes = 0..<((1...SIMD4<Float>.scalarCount).contains(parameter.lanes) ? parameter.lanes : 0)
        switch (parameter.kind, control.value) {
        case (.choice, .choice), (.choice, .numbers): choice(control.choice)
        case (_, .numbers(let numbers)) where control.accepts(numbers.count):
            parameter.kind == .color && numbers.count >= SIMD3<Float>.scalarCount
                ? LabeledContent {
                    MaterialWell(control: control, numbers: numbers, editing: editing).fixedSize().id(editing.document.identity)
                } label: {
                    Text(verbatim: title)
                } : nil
            ForEach(numbers.enumerated(), id: \.offset) { lane, number in MaterialChannel(control: control, number: number, lane: lane, editing: editing) }.id(editing.document.identity)
            MaterialFollowers(control: control, numbers: numbers, scope: scope)
        case (_, .choice), (_, .numbers): MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
        case (_, .reference(let number)):
            reference(number)
            editing.failure(at: place)
        case (_, .word(let word)):
            MaterialWord(title: Text(verbatim: title), place: place, word: word, editing: editing) { .write(place, $0) }.id(editing.document.identity)
            editing.failure(at: place)
        case (_, .picture(let image)):
            MaterialPictureSlot(title: title, place: place, image: image, editing: editing).id(editing.document.identity)
            editing.failure(at: place)
        case (_, .part(let controls)): MaterialPart(title: title, place: place, stage: part, controls: controls, step: step, scope: scope)
        case (_, .rows(let rows)): MaterialRows(title: title, place: place, rows: rows, stage: part, step: step, scope: scope)
        case (_, .response) where lanes.isEmpty, (_, .guide) where lanes.isEmpty: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
        case (_, .response(let response)):
            MaterialDisclosure(title: title, place: place, editing: editing, hasResponse: true) {
                MaterialResponse(response, at: place, of: parameter, over: lanes, editing: editing).id(lanes).id(editing.document.identity)
            }
        case (_, .guide(let response, let field, let lane, let extent)):
            scope.source(title: title, field: field, lane: lane, place: place, clear: .guide(place, field: nil)) { name in
                .guide(place, field: name)
            } content: {
                let size = editing.binding(
                    extent, at: place,
                    reading: { design in
                        switch design.control(at: place)?.value {
                        case .guide(_, _, _, let extent)?: extent
                        default: nil
                        }
                    }
                ) { size in .guide(place, extent: size) }
                let scale = NumericScale(in: 0...Double(Float.greatestFiniteMagnitude), step: 1, snaps: false)
                Group {
                    NumberField(LocalizedStringResource("Width of the guide", bundle: .module), value: size.x.real, scale: scale)
                    NumberField(LocalizedStringResource("Height of the guide", bundle: .module), value: size.y.real, scale: scale)
                    MaterialResponse(response, at: place, of: parameter, over: lanes, editing: editing).id(lanes).id(field)
                }.id(editing.document.identity)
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
            }.disabled(control.isFollowing(0)).id(editing.document.identity)
            Double(exactly: value).map { number in MaterialFollowers(control: control, numbers: [number], scope: scope) }
        default: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
        }
    }

    private func flags(_ bits: UInt32) -> some View {
        let value = Double(bits)
        let scale = control.parameter.scale(at: value)
        let held = editing.binding(value, at: place, reading: { $0.control(at: place)?.choice.flatMap(Double.init(exactly:)) }, { number in scale.admits(number) ? .set(place, number) : nil })
        return VStack(alignment: .leading) {
            Text(verbatim: title)
            ForEach(control.parameter.listed.cases, id: \.name) { choice in
                UInt32(exactly: choice.value).map { mask in
                    let isOn = mask == 0 ? bits == 0 : bits & mask == mask
                    let next = Double(mask == 0 ? 0 : isOn ? bits & ~mask : bits | mask)
                    let enabled = Binding(get: { isOn }, set: { enabled, transaction in held.transaction(transaction).wrappedValue = enabled == isOn ? value : next })
                    return Toggle(isOn: enabled) { Text(verbatim: choice.title) }.help(Text(verbatim: choice.meaning ?? "")).disabled(next == value || !scale.admits(next))
                }
            }
            NumberField(LocalizedStringResource("\(title) as a number", bundle: .module), value: held, scale: scale)
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(verbatim: title))
    }

    private func cases(_ value: Int128) -> some View {
        let choices = control.parameter.listed.cases
        let scale = control.parameter.scale(at: Double(value))
        func number(_ choice: RecordParameter.Case) -> Double? { Double(exactly: choice.value).flatMap { scale.admits($0) ? $0 : nil } }
        let chosen = editing.binding(value, at: place, reading: { $0.control(at: place)?.choice }, { raw in choices.first { $0.value == raw }.flatMap(number).map { .set(place, $0) } })
        return Picker(selection: chosen) {
            if !choices.contains(where: { $0.value == value }) { Text(value, format: IntegerFormatStyle<Int128>()).tag(value).disabled(true) }
            ForEach(choices, id: \.name) { choice in Text(verbatim: choice.title).tag(choice.value).disabled(number(choice) == nil).help(Text(verbatim: choice.meaning ?? "")) }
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
            (control.parameter.kind == .surface ? Text("Implicit surface", bundle: .module) : Text(verbatim: "–")).tag(0)
            ForEach(names.enumerated(), id: \.offset) { index, name in Text(verbatim: name ?? "\(index + 1)").tag(index + 1).disabled(field && name == nil) }
            (0...names.count).contains(number) ? nil : Text(number, format: .number).tag(number).disabled(true)
        } label: {
            Text(verbatim: title)
        }
    }
}

// --- [PICTURES] ------------------------------------------------------------------------

extension MaterialImage {
    private static let samples = CIContext(options: [
        .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .outputPremultiplied: false, .workingFormat: CIFormat.RGBAf.rawValue, .cacheIntermediates: false
    ])

    @concurrent fileprivate func read(_ policy: FileDropPolicy, at place: String, as content: field_picture_content) async throws(any Error) -> FieldPicture {
        let source = try image.get()
        switch source.url {
        case let url?:
            let files = [url]
            let accepted = files.withSecurityScope { !policy.accepted(files).isEmpty }
            try RenderingError.require(accepted, .unsupported, at: place, stating: policy.selectableTypes.compactMap(\.localizedDescription).formatted())
            return .file(url, holds: content)
        case nil:
            let revision = try await source.revision(at: nil, holds: content)
            let image = revision.image()
            switch (image.cgImage, content) {
            case (let original?, _): return .image(original, holds: content)
            case (nil, .data): return .image(try await Self.samples.cgImage(of: image, in: revision.bounds, format: revision.layout.ciFormat, colorSpace: nil), holds: content)
            case (nil, .color): return .image(try await revision.preview(longestSide: .max), holds: content)
            }
        }
    }
}

private struct MaterialPictureSlot: View {

    private struct Request {
        let id = UUID()
        let editing: MaterialEditing
        let input: MaterialImage?
    }

    @State private var request: Request?
    @State private var drop: (id: DropSession.ID, editing: MaterialEditing)?
    @State private var isChoosing = false

    let title: String
    let place: String
    let image: MaterialDesign.Image?
    let editing: MaterialEditing

    var body: some View {
        let pending = request
        let policy = FileDropPolicy(allowedContentTypes: image?.isColor == false ? [.image] : [.image, .pdf], allowsMultiple: false)
        let name = image.map { image in image.url?.lastPathComponent ?? (image.picture == nil && !image.path.isEmpty ? image.path : String(localized: "Supplied picture", bundle: .module)) }
        LabeledContent {
            Button {
                (request, isChoosing) = (Request(editing: editing, input: nil), true)
            } label: {
                name.map { Text(verbatim: $0) } ?? Text("Choose image…", bundle: .module)
            }.pasteDestination(for: MaterialImage.self) { inputs in
                request = inputs.first.map { Request(editing: editing, input: $0) }
            } validator: { inputs in
                Array(inputs.prefix(1))
            }
        } label: {
            Text(verbatim: title)
        }.dropDestination(for: MaterialImage.self) { inputs, session in
            switch drop {
            case let origin? where origin.id == session.id && origin.editing.isCurrent:
                drop = nil
                request = inputs.first.map { Request(editing: origin.editing, input: $0) }
            default: ()
            }
        }.dropConfiguration { $0.fileDropConfiguration(allowedOperationWhenLocal: .copy, policy: policy) }.onDropSessionUpdated { session in
            switch session.phase {
            case .entering: drop = (session.id, editing)
            case .exiting, .ended(.cancel), .ended(.forbidden): drop = drop?.id == session.id ? nil : drop
            default: ()
            }
        }.fileImporter(
            isPresented: $isChoosing, allowedContentTypes: policy.selectableTypes, allowsMultipleSelection: policy.allowsMultiple, onCompletion: { result in finish(pending, with: result) },
            onCancellation: { finish(pending, with: .success([])) }
        ).fileDialogDefaultDirectory(image?.url?.deletingLastPathComponent()).task(id: pending?.id) { await receive(pending, using: policy) }.onChange(of: request?.editing.isCurrent) { _, current in
            (current == false ? retire : nil)?()
        }.onDisappear(perform: retire)
        image.map { image in
            let page = editing.binding(
                Double(image.page) + 1, at: place,
                reading: { design in
                    switch design.control(at: place)?.value {
                    case .picture(let image?)?: Double(image.page) + 1
                    default: nil
                    }
                }
            ) { value in Int(exactly: value - 1).map { .picture(place, page: $0) } }
            let scale = NumericScale(in: 1...(Double(Int32.max) + 1), position: .linear, stops: .grid(1)) ?? .empty(at: page.wrappedValue)
            let color = editing.binding(image.isColor, at: place) { .picture(place, content: $0 ? .color : .data) }
            return DisclosureGroup {
                image.url.map { _ in NumberField(LocalizedStringResource("Page", bundle: .module), value: page, scale: scale) }
                MaterialWord(title: Text("Layer", bundle: .module), place: place, word: image.layer ?? "", editing: editing) { layer in .picture(place, layer: layer.isEmpty ? nil : layer) }
                Picker(LocalizedStringResource("Read", bundle: .module), selection: color) {
                    Text("Read as color", bundle: .module).tag(true)
                    Text("Read as data", bundle: .module).tag(false)
                }
            } label: {
                Text("Page \(image.page + 1)", bundle: .module)
                image.layer.map { Text(verbatim: $0) }
                Text(image.isColor ? LocalizedStringResource("Read as color", bundle: .module) : LocalizedStringResource("Read as data", bundle: .module))
            }.id(image.path)
        }
    }

    private func retire() { (request, drop, isChoosing) = (nil, nil, false) }

    private func finish(_ pending: Request?, with result: Result<[URL], any Error>) {
        switch pending {
        case let pending? where pending.id == request?.id && pending.input == nil && pending.editing.isCurrent:
            switch result {
            case .success(let urls): request = urls.first.map { Request(editing: pending.editing, input: MaterialImage($0)) }
            case .failure(let error):
                request = nil
                pending.editing.refuse(error, at: place)
            }
        default: ()
        }
    }

    private func receive(_ pending: Request?, using policy: FileDropPolicy) async {
        switch (pending, pending?.input) {
        case (let pending?, let input?) where !Task.isCancelled && pending.editing.isCurrent && request?.id == pending.id:
            let result = await Result { () async throws(any Error) in try await input.read(policy, at: place, as: image?.isColor == false ? .data : .color) }
            switch result {
            case _ where Task.isCancelled || request?.id != pending.id || !pending.editing.isCurrent: ()
            case .success(let picture):
                request = nil
                switch picture.source {
                case .file(let url): pending.editing.link(url, at: place)
                default: pending.editing.commit([.picture(place, picture, layer: image?.layer)], at: place, renewing: true)
                }
            case .failure(let error):
                request = nil
                pending.editing.refuse(error, at: place)
            }
        default: ()
        }
    }
}

private struct MaterialWord: View {
    @State private var draft: (origin: UTF8Key, value: String, refused: Bool)?

    @FocusState private var isFocused: Bool

    let title: Text
    let place: String
    let word: String
    let editing: MaterialEditing
    let edit: (String) -> MaterialDesign.Edit

    private var pending: String? { draft.flatMap { $0.origin == UTF8Key(word) ? $0.value : nil } }

    var body: some View {
        let value = Binding(get: { pending ?? word }, set: { draft = (UTF8Key(word), $0, false) })
        TextField(text: value) { title }.textFieldStyle(.framed).autocorrectionDisabled().focused($isFocused).onSubmit(submit).submitScope().onFieldKey([.escape], phases: .down) { key in
            let cancel = key.heldModifiers.isEmpty && pending != nil
            (cancel ? discard : nil)?()
            return cancel
        }.onChange(of: isFocused) { _, focused in (!focused && draft?.refused == false ? submit : nil)?() }.onChange(of: UTF8Key(word)) { draft = nil }
    }

    private func discard() {
        draft = nil
        editing.discard(at: place)
    }

    private func submit() {
        switch pending {
        case nil: ()
        case .some where NSTextInputContext.isComposing: ()
        case let value? where UTF8Key(value) == UTF8Key(word): discard()
        case let value?:
            switch editing.commit([edit(value)], at: place) {
            case .failure?: draft?.refused = true
            case .success?, nil: draft = nil
            }
        }
    }
}

// --- [NUMBERS] -------------------------------------------------------------------------

private struct MaterialChannel: View {
    @State private var group: UUID?

    let control: MaterialDesign.Control
    let number: Double
    let lane: Int
    let editing: MaterialEditing

    private var key: String { control.parameter.lanes == 1 ? control.place : "\(control.place)[\(lane)]" }
    private var live: MaterialDesign.Control? { editing.isCurrent ? control : control.live(in: editing) }

    var body: some View {
        let value = Binding<Double>(
            get: { live?.number(at: lane) ?? number },
            set: { number, transaction in
                let edits = live?.setting([lane: number]) ?? []
                switch group {
                case let group? where !edits.isEmpty: editing.commit(edits, at: key, in: group, returning: number, transaction: transaction)
                default: ()
                }
            })
        ParameterControl(control.parameter.listed, titled: control.parameter.laneTitle(lane), value: value) { isEditing in
            editing.finish(group.take())
            group = isEditing && editing.isCurrent ? editing.begin(key, from: value.wrappedValue) : nil
        }.editCommit(.continuously).disabled(control.isFollowing(lane)).onDisappear { editing.finish(group.take()) }
        control.parameter.lanes > 1 && !control.following.contains { $0.lanes == lane..<(lane + 1) } ? editing.failure(at: key) : nil
    }
}

private struct MaterialFollowers: View {
    let control: MaterialDesign.Control
    let numbers: [Double]
    let scope: MaterialScope

    private var editing: MaterialEditing { scope.editing }

    var body: some View {
        let whole = numbers.indices
        control.following.contains { $0.lanes == whole }
            ? nil
            : Group {
                Menu(LocalizedStringResource("Follow a field", bundle: .module), systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                    whole.count == 1 ? sources(for: whole) : nil
                    whole.count > 1
                        ? Group {
                            Menu(LocalizedStringResource("All lanes", bundle: .module)) { sources(for: whole) }
                            let free = whole.filter { lane in !control.following.contains { $0.lanes.contains(lane) } }
                            ForEach(free, id: \.self) { lane in
                                Menu {
                                    sources(for: lane..<(lane + 1))
                                } label: {
                                    Text(verbatim: control.parameter.laneTitle(lane))
                                }
                            }
                        } : nil
                }.fixedSize().disabled(scope.fields.isEmpty)
                editing.failure(at: control.place)
            }
        ForEach(control.following, id: \.lanes) { held in follower(held, at: place(of: held.lanes), over: Array(numbers[held.lanes])) }
    }

    @ContentBuilder private func sources(for lanes: Range<Int>) -> some View {
        let (parameter, place) = (control.parameter.listed, place(of: lanes))
        let scale = control.parameter.scale(at: numbers[lanes.lowerBound], keeping: Float.significandBitCount + 1)
        let knots = [parameter.usual.lowerBound, parameter.usual.upperBound].enumerated().compactMap { index, end in
            let values = lanes.compactMap { lane in
                let current = parameter.ordinate(numbers[lane], on: scale)
                return parameter.kind == .color ? current : parameter.ordinate(end, on: scale) ?? current
            }
            return values.count == lanes.count ? FieldResponse.Knot(at: Float(index), numbers: values) : nil
        }
        let response = FieldResponse(knots: knots, blend: .linear)
        knots.isEmpty ? Text("No representable response", bundle: .module) : nil
        ForEach(scope.fields, id: \.name) { source in
            Button {
                editing.replace(.follow(place, source.name, lane: lanes.count > 1 ? .each : .x, response: response), at: place)
            } label: {
                Text(verbatim: source.name)
            }.disabled(knots.isEmpty)
        }
    }

    @ContentBuilder private func follower(_ held: MaterialDesign.Following, at place: String, over numbers: [Double]) -> some View {
        let field = scope.fields.first { $0.index == held.field }?.name
        let source = field ?? "\(Int128(held.field) + 1)"
        let destination = held.lanes.count == 1 ? control.parameter.laneTitle(held.lanes.lowerBound) : control.parameter.title
        let name = [destination, source].formatted()
        Button(held.isHeld ? LocalizedStringResource("Resume following", bundle: .module) : LocalizedStringResource("Stop following", bundle: .module)) {
            editing.commit([held.isHeld ? .resume(place) : .set(place, numbers)], at: place)
        }.accessibilityValue(Text(verbatim: name))
        scope.source(title: name, field: held.field, lane: held.lane, place: place) { name in
            .follow(place, name, lane: held.lane, reach: held.reach, response: held.response)
        } content: {
            MaterialChoice(title: LocalizedStringResource("Read", bundle: .module), selection: editing.binding(held.reach, at: place) { reach in .source(place, reach: reach) })
            MaterialResponse(held.response, at: place, of: control.parameter, over: held.lanes, falling: numbers, editing: editing).id(held.field).id(editing.document.identity)
        }
    }

    private func place(of lanes: Range<Int>) -> String { lanes.count == numbers.count ? control.place : "\(control.place)[\(lanes.lowerBound)]" }
}

struct MaterialWell: NSViewRepresentable {
    final class Well: NSColorWell {
        var accept: ((NSColor) -> NSColor)?

        @objc func choose() { color = accept?(color) ?? color }
    }

    let control: MaterialDesign.Control
    let numbers: [Double]
    let editing: MaterialEditing

    func makeNSView(context _: Context) -> Well {
        let well = Well()
        well.supportsAlpha = false
        well.isContinuous = false
        well.target = well
        well.action = #selector(Well.choose)
        return well
    }

    func updateNSView(_ well: Well, context: Context) {
        let environment = context.environment
        let limit = control.parameter.limits.upperBound
        let shown = Self.color(numbers)
        well.isEnabled = environment.isEnabled && !(0..<SIMD3<Float>.scalarCount).allSatisfy(control.isFollowing)
        well.setAccessibilityLabel(control.parameter.title)
        well.maximumLinearExposure = limit > 1 ? max(2, CGFloat(limit.isFinite ? limit : control.parameter.usual.upperBound)) : 1
        well.color = shown
        let original = SwiftUI.Color(resolving: shown).resolvedHDR(in: environment).linearRGB
        well.accept = { color in
            let rgb = SwiftUI.Color(resolving: color).resolvedHDR(in: environment).linearRGB
            let changes = Dictionary(uniqueKeysWithValues: rgb.indices.compactMap { lane in rgb[lane] == original[lane] ? nil : (lane, Double(rgb[lane])) })
            let edits = control.live(in: editing)?.setting(changes) ?? []
            let accepted = edits.isEmpty ? nil : editing.commit(edits, at: control.place)?.success?.control(at: control.place)
            return switch accepted?.value {
            case .numbers(let numbers)? where numbers.count >= SIMD3<Float>.scalarCount: Self.color(numbers)
            default: shown
            }
        }
    }

    static func dismantleNSView(_ well: Well, coordinator _: Void) {
        (well.accept, well.action, well.target) = (nil, nil, nil)
        well.deactivate()
    }

    private static func color(_ numbers: [Double]) -> NSColor { NSColor(SwiftUI.Color(pigment(numbers))) }

    static func pigment(_ numbers: [Double]) -> SwiftUI.Color.ResolvedHDR {
        let rgb = SIMD3<Float>(numbers.prefix(SIMD3<Float>.scalarCount).lazy.map { Float($0) })
        return .init(linearRGBA: SIMD4(rgb, 1))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String { fileprivate func belongs(to place: String) -> Bool { self == place || hasPrefix("\(place).") || hasPrefix("\(place)[") } }

extension MaterialDesign.Step {
    fileprivate func entry(at path: String) -> MaterialDesign.Entry? {
        let relative = path.dropFirst(place.count + 1)
        return entries.first { $0.place == relative }
    }
}

extension MaterialDesign.Control {
    @MainActor fileprivate func live(in editing: MaterialEditing) -> Self? {
        let latest = editing.shown.success?.control(at: place)
        return latest?.parameter.listed == parameter.listed && latest?.following == following ? latest : nil
    }

    fileprivate var choice: Int128? {
        switch value {
        case .choice(let names):
            let selected = parameter.cases.filter { names.contains($0.name) }
            return selected.count == names.count && (parameter.isCombined || names.count == 1) ? selected.mask : nil
        case .numbers(let values) where values.count == 1: return Int128(exactly: values[0])
        default: return nil
        }
    }

    fileprivate func accepts(_ count: Int) -> Bool {
        let domain = 0..<count
        return (1...SIMD4<Float>.scalarCount).contains(count) && parameter.lanes == count
            && following.allSatisfy { source in source.lanes == domain || source.lanes.count == 1 && domain.contains(source.lanes.lowerBound) }
            && domain.allSatisfy { lane in following.lazy.filter { $0.lanes.contains(lane) }.dropFirst().isEmpty }
    }

    fileprivate func number(at lane: Int) -> Double? {
        switch value {
        case .numbers(let numbers) where numbers.indices.contains(lane): numbers[lane]
        default: nil
        }
    }
}

extension NumericScale { fileprivate func admits(_ number: Double) -> Bool { !isEmpty && nearestStop(to: number) == number } }

extension MaterialEditing {
    fileprivate func replacing<Value: Equatable>(_ value: Value, at place: String, _ edit: @escaping (Value) -> MaterialDesign.Edit?) -> Binding<Value> {
        Binding(
            get: { value },
            set: { next, transaction in
                switch next == value ? nil : edit(next) {
                case let change?: replace(change, at: place, transaction: transaction)
                case nil: ()
                }
            })
    }

    fileprivate func replace(_ edit: MaterialDesign.Edit, at place: String, transaction: Transaction? = nil) {
        switch commit([edit], at: place, transaction: transaction) {
        case .success?: MaterialEditing(session: session, history: $history).discard { $0.belongs(to: place) }
        default: ()
        }
    }

    fileprivate func failure(at place: String) -> MaterialFailure? { document.refusals[place].map { error in MaterialFailure(error: error, isBrief: true) } }
}

extension View {
    fileprivate func restoring(_ stated: Bool, _ action: @escaping @MainActor () -> Void) -> some View {
        let restore = stated ? Button(LocalizedStringResource("Back to preset", bundle: .module), action: action) : nil
        return contextMenu { restore }.accessibilityActions { restore }
    }
}
