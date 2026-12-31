internal import Effects
public import Foundation
public import Interface
public import Materials
internal import MaterialsLayout
internal import Observation
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialEditor: View {
    private enum Pane: Hashable {
        case controls
        case text
    }

    private struct Framing {
        static let angles: [(name: LocalizedStringResource, view: material_view)] = [
            (LocalizedStringResource("Face", bundle: .module), .face), (LocalizedStringResource("Grazing", bundle: .module), .grazing), (LocalizedStringResource("Close-up", bundle: .module), .close),
            (LocalizedStringResource("Corner", bundle: .module), .corner)
        ]

        var form: MaterialPreview.Form? = .tile
        var angle: Int? = 0
        var meters: Float?

        var views: [material_view] { angle.map { index in [Self.angles[index].view] } ?? Self.angles.map(\.view) }
    }

    private struct Spacing {
        let width: Float
        let patterns: [shading_pattern_steps]
    }

    @Environment(\.theme) private var theme
    @Binding private var history: History<MaterialDesign>
    @State private var session = MaterialEditing.Session()
    @State private var operation = MaterialExporter.Operation()
    @State private var framing = Framing()
    @State private var spacing: Result<Spacing, RenderingError>?
    @State private var pane = Pane.controls
    @FocusState private var isTyping: Bool
    @State private var isFinding = false
    @State private var isExporting = false
    private let search: MaterialSearch?
    private let studio: Studio?
    private var report: @MainActor (Result<[URL], RenderingError>) -> Void = { _ in }

    public init(_ history: Binding<History<MaterialDesign>>, finding search: MaterialSearch? = nil, by studio: Studio? = nil) { (_history, self.search, self.studio) = (history, search, studio) }

    public func onExport(_ action: @escaping @MainActor (Result<[URL], RenderingError>) -> Void) -> Self {
        var editor = self
        editor.report = action
        return editor
    }

    public var body: some View {
        let editing = MaterialEditing(session: session, history: $history)
        let shown = editing.shown
        VStack(alignment: .leading) {
            HStack {
                MaterialVariants(editing: editing)
                Spacer()
                commands(editing, for: shown).labelStyle(.iconOnly)
            }
            operation.receipt.map { receipt in MaterialReceipt(receipt: receipt) }
            HSplitView {
                VStack {
                    Picker(LocalizedStringResource("Editor", bundle: .module), selection: $pane) {
                        Text("Controls", bundle: .module).tag(Pane.controls)
                        Text("Text", bundle: .module).tag(Pane.text)
                    }.pickerStyle(.segmented).labelsHidden()
                    switch (pane, shown) {
                    case (.text, _): text(editing)
                    case (.controls, .success(let design)): MaterialInspector(design: design, editing: editing)
                    case (.controls, .failure(let error)): MaterialFailure(error: error)
                    }
                }.onChange(of: pane) { editing.settle() }.padding(theme.spacing.sm)
                switch shown {
                case .success(let design): stage(design)
                case .failure(let error): MaterialFailure(error: error)
                }
            }
        }.sheet(isPresented: $isFinding) {
            MaterialFinder(library: history.current.library, search: search, studio: studio) { design in
                let isOpen = editing.open(design)
                framing.meters = isOpen ? nil : framing.meters
                return isOpen
            }
        }
    }

    // --- [COMMANDS]

    @ContentBuilder private func commands(_ editing: MaterialEditing, for shown: Result<MaterialDesign, RenderingError>) -> some View {
        Button(LocalizedStringResource("Open a material", bundle: .module), systemImage: "magnifyingglass") { isFinding = true }
        Button(LocalizedStringResource("Undo", bundle: .module), systemImage: "arrow.uturn.backward") { editing.step { history in history.undo() } }.disabled(!history.canUndo)
        Button(LocalizedStringResource("Redo", bundle: .module), systemImage: "arrow.uturn.forward") { editing.step { history in history.redo() } }.disabled(!history.canRedo)
        Button(LocalizedStringResource("Reload images", bundle: .module), systemImage: "arrow.clockwise", action: editing.reload)
        Button(LocalizedStringResource("Export material", bundle: .module), systemImage: "square.and.arrow.up") { isExporting = true }.popover(isPresented: $isExporting) {
            switch shown {
            case .success(let design): MaterialExporter(design: design, meters: framing.meters, session: session, operation: operation, report: report)
            case .failure(let error): MaterialFailure(error: error, isBrief: true)
            }
        }
    }

    private func text(_ editing: MaterialEditing) -> some View {
        VStack(alignment: .leading) {
            CodeEditor(LocalizedStringResource("Material design with all variants", bundle: .module), text: editing.text, highlight: .standard.language("json")).id(session.document.source).focused(
                $isTyping
            ).onChange(of: isTyping) { editing.settle() }
            session.document.refusals[MaterialEditing.source].map { error in
                Group {
                    MaterialFailure(error: error, isBrief: true)
                    Text("The preview and export use the last valid document", bundle: .module).font(theme.typography.caption2)
                }
            }
        }
    }

    // --- [STAGE]

    private func stage(_ design: MaterialDesign) -> some View {
        let (subject, widths) = (MaterialSubject.design(design, session.revision), closingWidths(of: design))
        return VStack {
            HStack {
                Picker(LocalizedStringResource("Form", bundle: .module), selection: $framing.form) {
                    Text("Tile", bundle: .module).tag(MaterialPreview.Form?.some(.tile))
                    Text("Sphere", bundle: .module).tag(MaterialPreview.Form?.some(.sphere))
                    Text("Cube", bundle: .module).tag(MaterialPreview.Form?.some(.cube))
                    Text("Layer", bundle: .module).tag(MaterialPreview.Form?.none)
                }
                Picker(LocalizedStringResource("View", bundle: .module), selection: $framing.angle) {
                    ForEach(Framing.angles.enumerated(), id: \.offset) { index, angle in Text(angle.name).tag(Int?.some(index)) }
                    Text("Contact sheet", bundle: .module).tag(Int?.none)
                }.disabled(framing.form == nil)
            }
            HStack {
                let meters = Binding(get: { framing.meters }, set: { meters in framing.meters = meters.map { meters in meters > 0 && meters.isFinite } == false ? framing.meters : meters })
                let natural = (try? spacing?.get()).map { spacing in Text(spacing.width, format: .number) }
                TextField(value: meters, format: .number, prompt: natural) { Text("Width (m)", bundle: .module) }
                Button(LocalizedStringResource("Natural width", bundle: .module), systemImage: "xmark.circle") { framing.meters = nil }.labelStyle(.iconOnly).disabled(framing.meters == nil)
                Menu(LocalizedStringResource("Widths that close the pattern", bundle: .module), systemImage: "arrow.left.and.right") {
                    ForEach(widths, id: \.self) { width in
                        Button {
                            framing.meters = width
                        } label: {
                            Text(width, format: .number)
                        }
                    }
                }.labelStyle(.iconOnly).fixedSize().disabled(widths.isEmpty)
            }
            switch spacing {
            case .failure(let error)?: MaterialFailure(error: error, isBrief: true)
            case .success?, nil: EmptyView()
            }
            switch framing.form {
            case let form?: MaterialPreview(subject, as: form, spanning: framing.meters, seen: framing.views, by: studio)
            case nil: MaterialLayer(subject: subject, meters: framing.meters)
            }
        }.padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity).task(id: subject) { await measure(design) }
    }

    private func measure(_ design: MaterialDesign) async {
        session.observe(design)
        let found = await Result { () async throws(RenderingError) -> Spacing in
            let program = try await design.program
            return Spacing(width: program.width, patterns: try await program.spacings().map(\.steps))
        }
        spacing = Task.isCancelled ? spacing : design.library.device == nil ? nil : found
    }

    private func closingWidths(of design: MaterialDesign) -> [Float] {
        let known = (try? spacing?.get()).flatMap { spacing in spacing.patterns.isEmpty ? nil : spacing }
        let sizes = known.map { spacing in design.library.widths(closing: spacing.patterns, near: material_tile(width: framing.meters ?? spacing.width, height: 0, stretch: 0)) }
        return Set(sizes.map { sizes in [sizes.shorter, sizes.longer] } ?? []).filter { width in width > 0 && width.isFinite }.sorted()
    }
}

@MainActor struct MaterialEditing {
    struct Group<Value: Equatable> {
        let key: String
        let origin: AnyHashable?
        let opening: History<Value>
        private(set) var accepted: History<Value>

        init(_ key: String, from origin: AnyHashable? = nil, in history: History<Value>) { (self.key, self.origin, opening, accepted) = (key, origin, history, history) }

        func taking(_ next: Value) -> History<Value> {
            var history = opening
            history.commit(next)
            history.amend(next)
            return history
        }

        func accepting(_ history: History<Value>) -> Self {
            var group = self
            group.accepted = history
            return group
        }
    }

    struct Document {
        fileprivate(set) var variant: String? { didSet { (held, responses) = variant == oldValue ? (held, responses) : (nil, [:]) } }
        fileprivate(set) var refusals: [String: any Error] = [:]
        fileprivate(set) var source = UUID()
        fileprivate var draft: (text: String, root: MaterialDesign)?
        fileprivate var held: (root: MaterialDesign, shown: MaterialDesign)?
        fileprivate var responses: [String: (draft: MaterialResponse.Draft, accepted: MaterialResponse.Draft?)] = [:]
    }

    @Observable final class Session {
        fileprivate(set) var document = Document()
        fileprivate(set) var revision: MaterialDesign.Revision?
        @ObservationIgnored fileprivate var group: Group<MaterialDesign>?

        @discardableResult func observe(_ design: MaterialDesign) -> MaterialSubject {
            revision = design.compilationRevision
            return .design(design, revision)
        }
    }

    static let source = "source"
    static let variant = "variant"

    let session: Session
    @Binding var history: History<MaterialDesign>

    var document: Document { session.document }

    var shown: Result<MaterialDesign, RenderingError> {
        switch document.held {
        case let held? where held.root === history.current: .success(held.shown)
        case .some, nil: Result { () throws(RenderingError) in try projection(of: history.current) }
        }
    }

    private func projection(of root: MaterialDesign) throws(RenderingError) -> MaterialDesign { try document.variant.map { name throws(RenderingError) in try root.showing(variant: name) } ?? root }

    // --- [REFUSALS]

    func refusal(at place: String) -> (any Error)? { document.refusals[place] ?? document.refusals.values.first { error in (error as? RenderingError)?.refusal?.place == place } }

    func refuse(_ error: any Error, at place: String) { session.document.refusals[place] = error }

    func discard(at place: String) { (session.document.responses[place], session.document.refusals[place]) = (nil, nil) }

    // --- [EDITS]

    @discardableResult func commit(
        _ edits: [MaterialDesign.Edit], at place: String, from old: AnyHashable? = nil, to new: AnyHashable? = nil, isContinuing: Bool = false, isShared: Bool = false
    ) -> MaterialDesign? {
        take(place, from: old, to: new, isContinuing: isContinuing) { root throws(RenderingError) in
            let next = try root.applying(isShared ? edits : edits.map { edit in document.variant.map(edit.within(variant:)) ?? edit })
            return (next, try projection(of: next))
        }
    }

    func binding<Value: Hashable>(_ value: Value, at place: String, _ edit: @escaping (Value) -> MaterialDesign.Edit) -> Binding<Value> {
        Binding(get: { value }, set: { next in commit([edit(next)], at: place, from: value, to: next) })
    }

    func settle(_ isEditing: Bool = false) { session.group = isEditing ? session.group : nil }

    @discardableResult private func take(
        _ key: String, from old: AnyHashable? = nil, to new: AnyHashable? = nil, isContinuing: Bool = false,
        _ make: (MaterialDesign) throws(RenderingError) -> (root: MaterialDesign, shown: MaterialDesign)
    ) -> MaterialDesign? {
        let (before, draft) = (history, document.draft)
        session.group = session.group.flatMap { group in isContinuing && group.key == key && group.accepted == before ? group : nil }
        let group = session.group ?? Group(key, from: old, in: before)
        do throws(RenderingError) {
            let made = try new != nil && new == group.origin ? nil : make(before.current)
            let next = made.map { made in group.taking(made.root) } ?? group.opening
            switch made {
            case nil where next == before: ()
            case _: (session.document.held, history) = (made, next)
            }
            try RenderingError.require(history == next || history != before, .unfit, at: key, stating: String(localized: "The document declined the change", bundle: .module))
            (session.group, session.document.refusals[key]) = (isContinuing && history == next ? group.accepting(next) : nil, nil)
            session.document.draft?.root = draft?.root === before.current && history.current == before.current ? history.current : draft?.root ?? history.current
            return made?.shown ?? history.current
        } catch {
            session.document.refusals[key] = error
            return nil
        }
    }

    // --- [RESPONSES]

    func draft(of response: FieldResponse, at place: String, over lanes: Range<Int>) -> Binding<MaterialResponse.Draft> {
        let (root, stated) = (history.current, MaterialResponse.Draft(response, over: lanes))
        return Binding(
            get: { document.responses[place].flatMap { held in held.accepted == nil || held.accepted == stated ? held.draft : nil } ?? stated },
            set: { draft in respond(draft, replacing: stated, in: root, at: place, over: lanes) })
    }

    private func respond(_ draft: MaterialResponse.Draft, replacing stated: MaterialResponse.Draft, in root: MaterialDesign, at place: String, over lanes: Range<Int>) {
        switch MaterialResponse.Draft(draft.response, over: lanes) {
        case _ where history.current !== root: ()
        case let next where next == MaterialResponse.Draft(stated.response, over: lanes): discard(at: place)
        case _ where !draft.isFinite:
            session.document.responses[place] = (draft, nil)
            refuse(RenderingError.unmet(.parameters), at: place)
        case let next: session.document.responses[place] = (draft, commit([.respond(place, draft.response)], at: place) == nil ? nil : next)
        }
    }

    // --- [PICTURES]

    func link(_ url: URL?, at place: String) { session.revision = url.flatMap { url in commit([.picture(place, linking: url)], at: place) }?.reloadImages() ?? session.revision }

    func reload() { session.revision = (try? shown.get())?.reloadImages() ?? session.revision }

    // --- [VARIANTS]

    func select(_ name: String?) {
        settle()
        do throws(RenderingError) {
            let root = history.current
            let found = try name.map { name throws(RenderingError) in try root.showing(variant: name) } ?? root
            (session.document.variant, session.document.refusals[Self.variant]) = (name, nil)
            session.document.held = (root, found)
        } catch { session.document.refusals[Self.variant] = error }
    }

    func create(_ name: String) {
        let isMade = commit([.write("variants.\(name)", ["edits": [String: String]()])], at: Self.variant, isShared: true) != nil
        session.document.variant = isMade ? name : document.variant
    }

    func approve(_ name: String, at date: Date?) { commit([.approve(variant: name, at: date)], at: Self.variant, isShared: true) }

    // --- [DOCUMENT]

    var text: Binding<String> {
        Binding(
            get: { document.draft.flatMap { draft in draft.root === history.current ? draft.text : nil } ?? history.current.text },
            set: { next in
                let opening = Data(history.current.text.utf8)
                take(Self.source, from: opening, to: Data(next.utf8), isContinuing: true) { root throws(RenderingError) in
                    let made = try root.restated(as: next)
                    return (made, made)
                }
                (session.document.held, session.document.draft) = (nil, (next, history.current))
            })
    }

    func step(_ move: (inout History<MaterialDesign>) -> Bool) {
        var next = history
        history = move(&next) ? next : history
        (session.document, session.group) = (Document(variant: document.variant), nil)
    }

    func open(_ design: MaterialDesign) -> Bool {
        let isOpen = take(Self.source) { _ in (design, design) } != nil
        session.document = isOpen ? Document() : document
        return isOpen
    }
}

private struct MaterialVariants: View {
    @State private var name = ""
    let editing: MaterialEditing

    var body: some View {
        let (document, known) = (editing.document, editing.history.current.variants)
        let names = known.map(\.name) + [document.variant].compactMap(\.self).filter { name in !known.contains { held in held.name == name } }
        Picker(LocalizedStringResource("Variant", bundle: .module), selection: Binding(get: { document.variant }, set: editing.select)) {
            Text("As designed", bundle: .module).tag(String?.none)
            ForEach(names, id: \.self) { name in Text(verbatim: name).tag(String?.some(name)) }
        }.fixedSize()
        known.first { held in held.name == document.variant }.map { held in
            Toggle(isOn: Binding(get: { held.approvedAt != nil }, set: { isApproved in editing.approve(held.name, at: isApproved ? .now : nil) })) {
                Text("Approved", bundle: .module)
                held.approvedAt.map { date in Text(date, format: .dateTime) }
            }
        }
        TextField(text: $name) { Text("New variant", bundle: .module) }.frame(maxWidth: 160)
        Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus") {
            editing.create(name)
            name = editing.document.refusals[MaterialEditing.variant] == nil ? "" : name
        }.labelStyle(.iconOnly).disabled(name.isEmpty || name.contains { character in ".[]".contains(character) } || names.contains(name))
        editing.document.refusals[MaterialEditing.variant].map { error in MaterialFailure(error: error, isBrief: true) }
    }
}

private struct MaterialFinder: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var opened: Result<MaterialSearch, RenderingError>?
    @State private var chosen: MaterialSearch.Match?
    @State private var attempt = 0
    @State private var isOpened = false
    let library: MaterialLibrary
    let search: MaterialSearch?
    let studio: Studio?
    let open: @MainActor (MaterialDesign) -> Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: theme.spacing.sm) {
            switch opened {
            case .success(let search)?:
                MaterialPicker(LocalizedStringResource("Open a material", bundle: .module), selection: $chosen, in: search, by: studio) { design in
                    isOpened = open(design)
                    return isOpened
                }
            case .failure(let error)?:
                MaterialFailure(error: error)
                Button(LocalizedStringResource("Retry", bundle: .module)) { attempt += 1 }
            case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(theme.spacing.md).frame(minWidth: 720, minHeight: 480).onChange(of: isOpened) { dismiss() }.task(id: attempt) {
            opened =
                switch search {
                case let search?: .success(search)
                case nil: await Self.search(of: library)
                }
        }
    }

    @concurrent private static func search(of library: MaterialLibrary) async -> Result<MaterialSearch, RenderingError> { Result { () throws(RenderingError) in try MaterialSearch(of: library) } }
}

private struct MaterialLayer: View {
    private struct Request: Equatable {
        let subject: MaterialSubject
        let meters: Float?
        let side: Float
    }

    @Environment(\.theme) private var theme
    @State private var tile: Result<MaterialTile, RenderingError>?
    let subject: MaterialSubject
    let meters: Float?

    var body: some View {
        GeometryReader { geometry in
            let side = Float(min(geometry.size.width, geometry.size.height))
            ZStack {
                switch tile {
                case .success(let tile)?:
                    RoundedRectangle(cornerRadius: theme.radii.control).surfaceEffect { LayerBody(surface: LayerSurface(material: LayerMaterial(surface: tile.surface, tile: tile.bytes))) }
                        .accessibilityIgnoresInvertColors()
                case .failure(let error)?: MaterialFailure(error: error)
                case nil: ProgressView { Text("Rendering material", bundle: .module) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).task(id: Request(subject: subject, meters: meters, side: side)) { await form(filling: side) }
        }.aspectRatio(1, contentMode: .fit)
    }

    private func form(filling side: Float) async {
        let formed = await Result { () async throws(RenderingError) -> MaterialTile in
            let program = try await subject.program
            let width = meters ?? program.width
            return try await program.tile(spanning: width, pointsPerMeter: side / width)
        }
        tile = Task.isCancelled || side <= 0 ? tile : formed
    }
}

private struct MaterialReceipt: View {
    @Environment(\.theme) private var theme
    let receipt: MaterialExporter.Operation.Receipt

    var body: some View {
        let (files, cause): ([URL], RenderingError?) =
            switch receipt.outcome {
            case .success(let files): (files, nil)
            case .failure(.partialDelivery(let files, let cause)): (files, cause)
            case .failure(let error): ([], error)
            }
        HStack(alignment: .top) {
            VStack(alignment: .leading) {
                Text(verbatim: [receipt.variant, receipt.destination.lastPathComponent].compactMap(\.self).joined(separator: " · ")).font(theme.typography.callout)
                ForEach(files, id: \.self) { file in Text(verbatim: file.lastPathComponent).font(theme.typography.caption2).textSelection(.enabled) }
            }
            cause.map { error in MaterialFailure(error: error, isBrief: true) }
        }
    }
}

struct MaterialFailure: View {
    @Environment(\.theme) private var theme
    let error: any Error
    var title = LocalizedStringResource("Material preview unavailable", bundle: .module)
    var isBrief = false

    var body: some View {
        let description = Text(verbatim: (error as? RenderingError)?.refusal?.description ?? error.localizedDescription)
        isBrief
            ? Label {
                description.textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }.padding(theme.spacing.sm).background(.regularMaterial, in: .rect(cornerRadius: theme.radii.control)) : nil
        isBrief ? nil : ContentUnavailableView(title, systemImage: "exclamationmark.triangle", description: description)
    }
}
