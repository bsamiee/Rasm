internal import Effects
internal import Encoding
internal import Files
public import Foundation
public import Interface
public import Materials
public import MaterialsLayout
internal import MemberwiseInit
internal import Observation
internal import OrderedCollections
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialEditor: View {
    public enum Pane: Hashable, Sendable {
        case controls
        case text
    }

    @MemberwiseInit(.public) public struct Framing: Sendable {
        public var form: MaterialPreview.Form? = .tile
        public var angle: material_view? = .face
        public var meters: Float? = nil

        fileprivate var width: Double? {
            get { meters.map(Double.init) }
            set {
                let next = newValue.map(Float.init)
                meters = next.map { width in width > 0 && width.isFinite } == false ? meters : next
            }
        }
    }

    private struct Spacing {
        let subject: MaterialSubject
        let width: Float?
        let patterns: Result<[shading_pattern_steps], RenderingError>
    }

    @Environment(\.theme) private var theme
    @Environment(\.materialPreviewAngles) private var angles

    @Binding private var history: History<MaterialDesign>

    @State private var session = MaterialEditing.Session()
    @State private var operation = MaterialExporter.Operation()
    @State private var framing: Framing
    @State private var spacing: Spacing?
    @State private var pane: Pane

    @FocusState private var isTyping: Bool

    @State private var finding: MaterialEditing?
    @State private var isExporting = false

    private let search: MaterialSearch?
    private let report: @MainActor (Result<[URL], RenderingError>) -> Void

    public init(
        _ history: Binding<History<MaterialDesign>>, finding search: MaterialSearch? = nil, pane: Pane = .controls, framing: Framing = Framing(),
        onExport report: @escaping @MainActor (Result<[URL], RenderingError>) -> Void = { _ in }
    ) {
        (_history, self.search, self.report) = (history, search, report)
        (_pane, _framing) = (State(initialValue: pane), State(initialValue: framing))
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
        }.onChange(of: ObjectIdentifier(history.current), initial: true) {
            editing.reconcile()
            finding = finding?.isCurrent == true ? finding : nil
        }.onChange(of: shown.success.map(session.subject)) { _, subject in
            spacing = spacing.flatMap { held in held.subject == subject ? held : nil }
            operation.estimated = operation.estimated.flatMap { held in held.delivery.subject == subject ? held : nil }
            operation.detach()
        }.onChange(of: framing.meters) { operation.detach() }.onDisappear { editing.settle() }.sheet(item: $finding) { request in
            MaterialFinder(library: request.root.library, search: search) { design in
                let accepted = finding?.id == request.id && request.open(design)
                framing.meters = accepted ? nil : framing.meters
                return accepted
            }.id(search.map(ObjectIdentifier.init))
        }
    }

    @ContentBuilder private func commands(_ editing: MaterialEditing, for shown: Result<MaterialDesign, RenderingError>) -> some View {
        Button(LocalizedStringResource("Open a material", bundle: .module), systemImage: "magnifyingglass") { finding = editing }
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

    private func stage(_ design: MaterialDesign) -> some View {
        let subject = session.subject(design)
        let known = spacing.flatMap { spacing in spacing.subject == subject ? spacing : nil }
        let widths = closingWidths(of: design, with: known)
        let chosen = framing.angle.flatMap { requested in angles.firstIndex { $0.view == requested } ?? angles.indices.first }
        let angle = Binding(get: { chosen }, set: { [angles] selection in framing.angle = selection.map { index in angles[index].view } })
        let views = chosen.map { index in [angles[index].view] } ?? angles.map(\.view)
        return VStack {
            HStack {
                Picker(LocalizedStringResource("Form", bundle: .module), selection: $framing.form) {
                    Text("Tile", bundle: .module).tag(MaterialPreview.Form.tile)
                    Text("Sphere", bundle: .module).tag(MaterialPreview.Form.sphere)
                    Text("Cube", bundle: .module).tag(MaterialPreview.Form.cube)
                    Text("Layer", bundle: .module).tag(MaterialPreview.Form?.none)
                }
                Picker(LocalizedStringResource.view, selection: angle) {
                    ForEach(angles.enumerated(), id: \.element.name.key) { index, choice in Text(choice.name).tag(index) }
                    Text(.contactSheet).tag(Int?.none)
                }.disabled(framing.form == nil || angles.isEmpty)
            }
            HStack {
                let title = LocalizedStringResource("Width (m)", bundle: .module)
                let natural = known?.width.map { width in Text(width, format: .number) }
                NumberField(title, value: $framing.width, prompt: natural)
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
            known?.patterns.failure.map { error in MaterialFailure(error: error, isBrief: true) }
            switch framing.form {
            case let form?: MaterialPreview(subject, stage: .init(form: form, meters: framing.meters, views: views.isEmpty ? [.face] : views))
            case nil: MaterialLayer(design: design, meters: framing.meters)
            }
        }.environment(session).padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity).task(id: subject) { await measure(design, as: subject) }
    }

    private func measure(_ design: MaterialDesign, as subject: MaterialSubject) async {
        switch design.library.device {
        case nil: spacing = nil
        case .some where session.observe(design) == subject:
            let program = await Result { () async throws(RenderingError) in try await subject.program }
            let patterns = await Result { () async throws(RenderingError) in try await program.get().spacings().map(\.steps) }
            spacing = session.observe(design) == subject ? Spacing(subject: subject, width: program.success?.width, patterns: patterns) : spacing
        case .some: ()
        }
    }

    private func closingWidths(of design: MaterialDesign, with spacing: Spacing?) -> [Float] {
        let sizes = (framing.meters ?? spacing?.width).flatMap { width in
            spacing?.patterns.success.flatMap { patterns in patterns.isEmpty ? nil : design.library.widths(closing: patterns, near: material_tile(width: width, height: 0, stretch: 0)) }
        }
        return Set(sizes.map { sizes in [sizes.shorter, sizes.longer] } ?? []).filter { width in width > 0 && width.isFinite }.sorted()
    }
}

@MainActor struct MaterialEditing: Identifiable {
    fileprivate struct Change: Equatable {
        let id = UUID()
        let place: String
        let origin: Double?
    }

    struct Document {
        fileprivate var root: MaterialDesign?
        fileprivate(set) var variant: String?
        fileprivate(set) var identity = UUID()
        fileprivate(set) var refusals: [String: any Error] = [:]
        fileprivate(set) var source = UUID()

        fileprivate var draft: (text: String, root: MaterialDesign)?
        fileprivate var responses: [String: (stored: FieldResponse, accepted: MaterialResponse.Draft, correction: MaterialResponse.Draft?)] = [:]
    }

    @MainActor @Observable final class Session {
        fileprivate(set) var document = Document()
        fileprivate var observation: MaterialSubject?

        @ObservationIgnored fileprivate var group: History<MaterialDesign>.Group<Change>?
        @ObservationIgnored fileprivate var reservation: UUID?
        @ObservationIgnored fileprivate var held: (root: MaterialDesign, variant: String?, result: Result<MaterialDesign, RenderingError>)?

        func subject(_ design: MaterialDesign) -> MaterialSubject {
            switch observation {
            case .design(let held, let revision)? where held === design: .design(held, revision)
            default: .design(design, nil)
            }
        }

        @discardableResult func observe(_ design: MaterialDesign) -> MaterialSubject? {
            switch held?.result {
            case .success(let current)? where current === design && !Task.isCancelled:
                observation = .design(current, current.compilationRevision)
                return observation
            default: return nil
            }
        }
    }

    static let source = "source"
    static let variant = "variant"

    nonisolated let id = UUID()
    let session: Session
    let root: MaterialDesign
    private let identity: UUID

    @Binding var history: History<MaterialDesign>

    init(session: Session, history: Binding<History<MaterialDesign>>) {
        (self.session, _history, root) = (session, history, history.wrappedValue.current)
        identity = session.document.identity
    }

    var document: Document { session.document }
    private var currentSession: Session? { root === history.current && identity == document.identity ? session : nil }
    var isCurrent: Bool { currentSession != nil }

    var shown: Result<MaterialDesign, RenderingError> {
        let root = history.current
        switch session.held {
        case let held? where held.root === root && held.variant == document.variant: return held.result
        default:
            let result = Result { () throws(RenderingError) in try projection(of: root, variant: document.variant) }
            session.held = (root, document.variant, result)
            return result
        }
    }

    func reconcile() {
        let current = history.current
        switch document.root {
        case nil: session.document.root = current
        case let root? where root !== current:
            settle()
            (session.document, session.observation) = (Document(root: current, variant: document.variant), nil)
        default: ()
        }
    }

    // --- [REFUSALS]

    func refusal(at place: String) -> (any Error)? { document.refusals[place] ?? document.refusals.values.first { error in (error as? RenderingError)?.refusal?.place == place } }
    func refuse(_ error: any Error, at place: String) { currentSession?.document.refusals[place] = error }
    func discard(at place: String) {
        currentSession?.document.responses[place]?.correction = nil
        currentSession?.document.refusals[place] = nil
    }

    // --- [EDITS]

    @discardableResult func commit(
        _ edits: [MaterialDesign.Edit], at place: String, in group: UUID? = nil, returning value: Double? = nil, isShared: Bool = false, transaction: Transaction? = nil, renewing: Bool = false
    ) -> Result<MaterialDesign, RenderingError>? {
        let restores = value != nil && value == session.group?.key.origin && group != nil
        return take(place, in: group, restoring: restores, transaction: transaction, renewing: renewing) { root throws(RenderingError) in
            let next = try root.applying(isShared ? edits : edits.map { edit in document.variant.map(edit.within(variant:)) ?? edit })
            return (next, try projection(of: next, variant: document.variant))
        }
    }

    func binding<Value: Equatable>(_ value: Value, at place: String, reading read: ((MaterialDesign) -> Value?)? = nil, _ edit: @escaping (Value) -> MaterialDesign.Edit?) -> Binding<Value> {
        Binding(
            get: { read.flatMap { read in shown.success.flatMap(read) } ?? value },
            set: { next, transaction in
                let change = isCurrent && next != value ? edit(next) : nil
                switch change {
                case let change?: commit([change], at: place, transaction: transaction)
                case nil: ()
                }
            })
    }

    func begin(_ place: String, from origin: Double? = nil) -> UUID {
        let key = Change(place: place, origin: origin)
        (session.reservation, session.group) = (nil, .init(key, in: history))
        return key.id
    }

    func finish(_ group: UUID?) { (group == session.group?.key.id && group != nil ? settle : nil)?() }

    func settle() { (session.group, session.reservation) = (nil, nil) }

    private func publish(_ next: History<MaterialDesign>, over before: History<MaterialDesign>, at place: String, transaction: Transaction? = nil) throws(RenderingError) -> Bool {
        let pending = UUID()
        session.reservation = pending
        _history.transaction(transaction ?? _history.transaction).wrappedValue = next
        let installed = history
        switch installed.current {
        case _ where session.reservation != pending || identity != document.identity: return false
        case let root where root === next.current && installed == next: return true
        case let root where root === before.current && installed == before: throw .refused(.init(.unfit, at: place, stating: String(localized: "The document declined the change", bundle: .module)))
        default:
            reconcile()
            return false
        }
    }

    private func take(
        _ key: String, in token: UUID? = nil, restoring: Bool = false, transaction: Transaction? = nil, renewing: Bool = false,
        _ make: (MaterialDesign) throws(RenderingError) -> (root: MaterialDesign, shown: MaterialDesign)
    ) -> Result<MaterialDesign, RenderingError>? {
        let before = history
        let active = session.group.flatMap { group in group.key.id == token && group.key.place == key && group.accepted.current === before.current && group.accepted == before ? group : nil }
        switch token {
        case nil where !isCurrent: return nil
        case .some where active == nil || identity != document.identity: return nil
        case nil: settle()
        case .some: ()
        }
        do throws(RenderingError) {
            let restored = restoring ? active?.opening : nil
            let made: (root: MaterialDesign, shown: MaterialDesign) =
                switch restored {
                case let opening?: (opening.current, try projection(of: opening.current, variant: document.variant))
                case nil: try make(before.current)
                }
            let equal = made.root == before.current
            let next = restored ?? active?.taking(made.root) ?? History<MaterialDesign>.Group(key, in: before).taking(made.root)
            let writes = renewing || !equal || restored != nil && next != before
            let installed = writes ? (try publish(next, over: before, at: key, transaction: transaction) ? next : nil) : before
            return installed.map { installed in
                let isTyping = key == Self.source && token != nil
                let replaces = writes && !equal && !isTyping
                session.group = active?.accepting(installed)
                session.document.root = installed.current
                session.document.refusals[key] = nil
                switch (replaces, renewing) {
                case (true, _): (session.document.source, session.document.draft, session.document.refusals[Self.source]) = (UUID(), nil, nil)
                case (false, true): session.document.draft?.root = installed.current
                default: ()
                }
                session.observation = writes ? nil : session.observation
                session.held = isTyping || !writes ? nil : (installed.current, document.variant, .success(made.shown))
                return .success(writes ? made.shown : shown.success ?? before.current)
            }
        } catch {
            session.document.refusals[key] = error
            return .failure(error)
        }
    }

    // --- [RESPONSES]

    func draft(of response: FieldResponse, at place: String, over lanes: Range<Int>) -> Binding<MaterialResponse.Draft> {
        let held = document.responses[place].flatMap { held in held.accepted.lanes == lanes ? held : nil }
        let (accepted, stored): (MaterialResponse.Draft, FieldResponse)
        switch held {
        case let held? where held.stored == response: (accepted, stored) = (held.accepted, held.stored)
        default:
            let stated = MaterialResponse.Draft(response, over: lanes)
            stored = stated.response
            accepted = held.flatMap { held in held.stored == stored ? held.accepted : nil } ?? stated
        }
        return Binding(
            get: { document.responses[place].flatMap { held in held.accepted.lanes == lanes && held.stored == stored ? held.correction : nil } ?? accepted },
            set: { draft, transaction in
                let response = draft.response
                switch draft {
                case _ where !isCurrent || draft.lanes != lanes: ()
                case _ where !draft.isFinite:
                    session.document.responses[place] = (stored, accepted, draft)
                    refuse(RenderingError.unmet(.parameters), at: place)
                case _ where response == stored: discard(at: place)
                default:
                    switch commit([.respond(place, response)], at: place, transaction: transaction) {
                    case .success?: session.document.responses[place] = (response, draft, nil)
                    case .failure?: session.document.responses[place] = (stored, accepted, draft)
                    case nil: ()
                    }
                }
            })
    }

    // --- [PICTURES]

    func link(_ url: URL, at place: String) {
        [url].withSecurityScope {
            let linked = commit([.picture(place, linking: url)], at: place, renewing: true)
            reload(linked?.success)
        }
    }

    func reload() { reload(isCurrent ? shown.success : nil) }
    private func reload(_ design: MaterialDesign?) { session.observation = design.map { design in .design(design, design.reloadImages()) } ?? session.observation }

    // --- [VARIANTS]

    func select(_ name: String?) { (isCurrent ? selectVariant : nil)?(name) }

    private func selectVariant(_ name: String?) {
        settle()
        do throws(RenderingError) {
            let root = history.current
            let found = try projection(of: root, variant: name)
            switch name {
            case document.variant: ()
            default:
                session.document.identity = UUID()
                session.observation = nil
                session.document.responses.removeAll()
                session.document.refusals = document.refusals.filter { place, _ in place == Self.source }
                session.document.variant = name
            }
            session.document.refusals[Self.variant] = nil
            session.held = (root, name, .success(found))
        } catch { session.document.refusals[Self.variant] = error }
    }

    func canCreate(_ name: String) -> Bool { !name.isEmpty && !name.contains { character in ".[]".contains(character) } && !history.current.variants.contains { held in held.name == name } }

    func create(_ name: String) {
        switch name {
        case let name where canCreate(name):
            let created = commit([.write("variants.\(name)", ["edits": [String: String]()])], at: Self.variant, isShared: true)
            (created?.success != nil ? selectVariant : nil)?(name)
        default: refuse(RenderingError.unmet(.parameters), at: Self.variant)
        }
    }

    func approve(_ name: String, at date: Date?) { commit([.approve(variant: name, at: date)], at: Self.variant, isShared: true) }

    private func projection(of root: MaterialDesign, variant: String?) throws(RenderingError) -> MaterialDesign {
        try variant.map { name throws(RenderingError) in try root.showing(variant: name) } ?? root
    }

    // --- [DOCUMENT]

    var text: Binding<String> {
        let source = document.source
        func text(of root: MaterialDesign) -> String { document.draft.flatMap { draft in draft.root === root ? draft.text : nil } ?? root.text }
        return Binding(
            get: { text(of: history.current) },
            set: { next, transaction in
                let accepted = history.current
                switch next {
                case _ where identity != document.identity || source != document.source || root !== accepted && document.draft?.root !== accepted || next.utf8.elementsEqual(text(of: accepted).utf8):
                    ()
                case _ where next.utf8.elementsEqual(accepted.text.utf8): (session.document.draft, session.document.refusals[Self.source]) = ((next, accepted), nil)
                default:
                    let active =
                        session.group.flatMap { group in group.key.place == Self.source && group.accepted.current === accepted && group.accepted == history ? group.key.id : nil } ?? begin(Self.source)
                    let restores = session.group?.opening.current.text.utf8.elementsEqual(next.utf8) == true
                    let result = take(Self.source, in: active, restoring: restores, transaction: transaction) { root throws(RenderingError) in
                        let made = try root.restated(as: next)
                        return (made, made)
                    }
                    session.document.draft = result == nil ? document.draft : (next, history.current)
                }
            })
    }

    func step(_ move: (inout History<MaterialDesign>) -> Bool) {
        let before = history
        var next = before
        (isCurrent ? settle : nil)?()
        do throws(RenderingError) {
            let accepted = isCurrent && move(&next) ? try publish(next, over: before, at: Self.source) : false
            (accepted ? reconcile : nil)?()
        } catch { refuse(error, at: Self.source) }
    }

    func open(_ design: MaterialDesign) -> Bool {
        let opened = take(Self.source, renewing: true) { _ in (design, design) }?.success != nil
        session.document = opened ? Document(root: design) : document
        return opened
    }
}

struct MaterialFailure: View {
    @Environment(\.theme) private var theme

    let error: any Error
    var title = LocalizedStringResource("Material preview unavailable", bundle: .module)
    var isBrief = false

    var body: some View {
        let description = Text(verbatim: (error as? RenderingError)?.refusal.map(details) ?? error.localizedDescription)
        if isBrief {
            Label {
                description.textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            }.padding(theme.spacing.sm).background(.regularMaterial, in: .rect(cornerRadius: theme.radii.control))
        } else {
            ContentUnavailableView(title, systemImage: "exclamationmark.triangle", description: description)
        }
    }

    private func details(_ refusal: RenderingError.Refusal) -> String {
        let row = refusal.row.flatMap { row in row >= 0 && row < Int.max ? String(localized: "Row \(row + 1)", bundle: .module) : nil }
        let value = refusal.approvedAt?.formatted() ?? refusal.value?.formatted()
        let range: String? =
            switch refusal.reason {
            case .outside(let bounds): "\(bounds.lowerBound.formatted())…\(bounds.upperBound.formatted())"
            default: nil
            }
        let context = [refusal.place, row, value, range].compactMap(\.self)
        return context.isEmpty ? refusal.description : refusal.description + "\n" + context.formatted()
    }
}

private struct MaterialVariants: View {
    @Environment(\.theme.panels.sidebarWidth) private var fieldWidth
    @State private var name = ""

    let editing: MaterialEditing

    var body: some View {
        let (document, known) = (editing.document, editing.history.current.variants)
        let names = OrderedSet(known.map(\.name) + [document.variant].compactMap(\.self))
        Picker(LocalizedStringResource("Variant", bundle: .module), selection: Binding(get: { document.variant }, set: editing.select)) {
            Text("As designed", bundle: .module).tag(String?.none)
            ForEach(names, id: \.self) { name in Text(verbatim: name) }
        }.fixedSize()
        known.first { held in held.name == document.variant }.map { held in
            Toggle(isOn: Binding(get: { held.approvedAt != nil }, set: { isApproved in editing.approve(held.name, at: isApproved ? .now : nil) })) {
                Text("Approved", bundle: .module)
                held.approvedAt.map { date in Text(date, format: .dateTime) }
            }
        }
        TextField(text: $name) { Text("New variant", bundle: .module) }.frame(maxWidth: fieldWidth)
        Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus") {
            editing.create(name)
            name = editing.document.refusals[MaterialEditing.variant] == nil ? "" : name
        }.labelStyle(.iconOnly).disabled(!editing.canCreate(name))
        editing.document.refusals[MaterialEditing.variant].map { error in MaterialFailure(error: error, isBrief: true) }
    }
}

private struct MaterialFinder: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    @State private var opened: Result<MaterialSearch, RenderingError>?
    @State private var chosen: MaterialSearch.Match?

    let library: MaterialLibrary
    let search: MaterialSearch?
    let open: @MainActor (MaterialDesign) -> Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: theme.spacing.sm) {
            switch search.map({ search in Result<MaterialSearch, RenderingError>.success(search) }) ?? opened {
            case .success(let search)?:
                MaterialPicker(LocalizedStringResource("Open a material", bundle: .module), selection: $chosen, in: search) { design in
                    let accepted = open(design)
                    (accepted ? dismiss.callAsFunction : nil)?()
                    return accepted
                }
            case .failure(let error)?:
                MaterialFailure(error: error)
                Button(LocalizedStringResource("Retry", bundle: .module)) { opened = nil }
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).task {
                    let found = await Self.search(of: library)
                    opened = Task.isCancelled ? opened : found
                }
            }
            Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(theme.spacing.md).frame(minWidth: theme.panels.commandPaletteSize.width, minHeight: theme.panels.commandPaletteSize.height)
    }

    @concurrent private static func search(of library: MaterialLibrary) async -> Result<MaterialSearch, RenderingError> { Result { () throws(RenderingError) in try MaterialSearch(of: library) } }
}

private struct MaterialLayer: View {
    private struct Request: Equatable {
        let subject: MaterialSubject
        let meters: Float?
        let side: Float
    }

    @Environment(\.theme.radii.control) private var radius

    @Environment(MaterialEditing.Session.self) private var session
    @State private var tile: (request: Request, result: Result<MaterialTile, RenderingError>)?
    @State private var side: Float = 0

    let design: MaterialDesign
    let meters: Float?

    var body: some View {
        let request = Request(subject: session.subject(design), meters: meters, side: side)
        ZStack {
            switch tile.flatMap({ tile in tile.request == request ? tile.result : nil }) {
            case _ where design.library.device == nil: MaterialFailure(error: RenderingError.unavailable(.commandQueue))
            case .success(let tile)?:
                RoundedRectangle(cornerRadius: radius).surfaceEffect { LayerBody(surface: LayerSurface(material: LayerMaterial(surface: tile.surface, tile: tile.bytes))) }.accessibilityLabel(
                    Text("Rendered material", bundle: .module)
                ).accessibilityIgnoresInvertColors()
            case .failure(let error)?: MaterialFailure(error: error)
            case nil where side > 0: ProgressView { Text("Rendering material", bundle: .module) }
            case nil: EmptyView()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).aspectRatio(1, contentMode: .fit).onGeometryChange(for: Float.self) { geometry in
            let side = Float(min(geometry.size.width, geometry.size.height))
            return side.isFinite && side > 0 ? side : 0
        } action: { next in
            side = next
        }.task(id: request) { await form(request) }
    }

    private func form(_ request: Request) async {
        switch request.side {
        case _ where Task.isCancelled: ()
        case let side where side > 0 && design.library.device != nil:
            let formed = await Result { () async throws(RenderingError) -> MaterialTile in
                let program = try await request.subject.program
                let width = request.meters ?? program.width
                let density = side / width
                try RenderingError.require(width > 0 && width.isFinite && density > 0 && density.isFinite, .parameters)
                return try await program.tile(spanning: width, pointsPerMeter: density)
            }
            switch session.observe(design) {
            case let subject? where subject == request.subject: tile = (request, formed)
            default: ()
            }
        default: tile = nil
        }
    }
}

private struct MaterialReceipt: View {
    @Environment(\.theme.typography) private var typography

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
                Text(verbatim: [receipt.variant, receipt.destination?.lastPathComponent].compactMap(\.self).formatted()).font(typography.callout)
                ForEach(files, id: \.self) { file in Text(verbatim: file.lastPathComponent).font(typography.caption2).textSelection(.enabled) }
            }
            cause.map { error in MaterialFailure(error: error, isBrief: true) }
        }
    }
}
