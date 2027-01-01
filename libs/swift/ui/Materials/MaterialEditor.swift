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

    @MemberwiseInit(.public) public struct Framing: Equatable, Sendable {
        public var form: MaterialPreview.Form? = .tile
        public var angle: material_view? = .face
        public var meters: Float? = nil

        fileprivate var hasInvalidWidth: Bool { meters.map { !$0.isFinite || $0 <= 0 } ?? false }
    }

    private struct Opening: Identifiable {
        let id = UUID()
        let history: History<MaterialDesign>
        let document: UUID
        let search: MaterialSearch?
    }

    private struct Shot: Hashable {
        let view: material_view

        func hash(into hasher: inout Hasher) { view.hash(into: &hasher) }
    }

    private struct ExportTarget: Equatable {
        let document: UUID
        let subject: MaterialSubject?
        let width: UInt32?
    }

    @Environment(\.theme) private var theme
    @Environment(\.materialPreviewAngles) private var angles

    @Binding private var history: History<MaterialDesign>
    private var selectedPane: Binding<Pane>?
    private var selectedFraming: Binding<Framing>?
    private var selection: (@MainActor (Result<MaterialViewport.Selection?, RenderingError>) -> Void)?

    @State private var session = MaterialEditing.Session()
    @State private var operation = MaterialExporter.Operation()
    @State private var localPane: Pane
    @State private var localFraming: Framing
    @State private var finding: Opening?
    @State private var isExporting = false
    @FocusState private var isTyping: Bool

    private let search: MaterialSearch?
    private let report: @MainActor (Result<[URL], RenderingError>) -> Void

    public init(
        _ history: Binding<History<MaterialDesign>>, finding search: MaterialSearch? = nil, pane: Pane = .controls, framing: Framing = Framing(),
        onExport report: @escaping @MainActor (Result<[URL], RenderingError>) -> Void = { _ in }
    ) {
        (_history, self.search, self.report) = (history, search, report)
        (_localPane, _localFraming) = (State(initialValue: pane), State(initialValue: framing))
    }

    public consuming func pane(_ selection: Binding<Pane>) -> Self {
        selectedPane = selection
        return self
    }

    public consuming func framing(_ selection: Binding<Framing>) -> Self {
        selectedFraming = selection
        return self
    }

    public consuming func onSelection(_ action: @escaping @MainActor (Result<MaterialViewport.Selection?, RenderingError>) -> Void) -> Self {
        selection = action
        return self
    }

    private var framing: Binding<Framing> { selectedFraming ?? $localFraming }

    public var body: some View {
        let pane = selectedPane ?? $localPane
        let editing = MaterialEditing(session: session, history: $history)
        let shown = editing.shown
        let target = ExportTarget(document: editing.document.identity, subject: shown.success.map(session.subject), width: framing.wrappedValue.meters?.bitPattern)
        VStack(alignment: .leading) {
            HStack {
                MaterialVariants(editing: editing).id(editing.document.identity)
                Spacer()
                commands(editing, for: shown).labelStyle(.iconOnly)
            }.focusSection()
            editing.document.refusals[MaterialEditing.variant].map { error in MaterialFailure(error: error, isBrief: true) }
            editing.document.declined.map { error in MaterialFailure(error: error, isBrief: true) }
            operation.receipt.map { receipt in MaterialReceipt(receipt: receipt) }
            HSplitView {
                VStack {
                    Picker(LocalizedStringResource("Editor", bundle: .module), selection: pane) {
                        Text("Controls", bundle: .module).tag(Pane.controls)
                        Text("Text", bundle: .module).tag(Pane.text)
                    }.pickerStyle(.segmented).labelsHidden()
                    switch (pane.wrappedValue, shown) {
                    case (.text, _): text(editing)
                    case (.controls, .success(let design)): MaterialControls(design: design, editing: editing)
                    case (.controls, .failure(let error)): MaterialFailure(error: error)
                    }
                }.focusSection().onChange(of: pane.wrappedValue) { session.settle() }.padding(theme.spacing.sm)
                switch target.subject {
                case let subject?: stage(subject).focusSection()
                case nil: shown.failure.map { error in MaterialFailure(error: error) }
                }
            }
        }.onChange(of: ObjectIdentifier(editing.root), initial: true) { editing.reconcile(shown) }.onChange(of: session.expired(in: history)) { _, expired in editing.finish(expired) }.onChange(
            of: target
        ) { operation.detach() }.onChange(of: finding.map(owns)) { _, current in (current == false ? $finding : nil)?.wrappedValue = nil }.onDisappear {
            session.settle()
            operation.detach()
            finding = nil
        }.sheet(item: $finding) { request in
            MaterialFinder(library: request.history.current.library, search: request.search) { design in
                let accepted = finding?.id == request.id && owns(request) && editing.open(design)
                (accepted ? framing.meters : nil)?.commit(nil)
                return accepted
            }
        }
    }

    private func owns(_ request: Opening) -> Bool { request.document == session.document.identity && request.search === search && request.history.matches(history) }

    @ContentBuilder private func commands(_ editing: MaterialEditing, for shown: Result<MaterialDesign, RenderingError>) -> some View {
        Button(LocalizedStringResource("Open a material", bundle: .module), systemImage: "magnifyingglass") { finding = Opening(history: history, document: editing.document.identity, search: search) }
        Button(LocalizedStringResource("Undo", bundle: .module), systemImage: "arrow.uturn.backward") { editing.step { history in history.undo() } }.disabled(!history.canUndo)
        Button(LocalizedStringResource("Redo", bundle: .module), systemImage: "arrow.uturn.forward") { editing.step { history in history.redo() } }.disabled(!history.canRedo)
        Button(LocalizedStringResource("Reload images", bundle: .module), systemImage: "arrow.clockwise", action: editing.reload).disabled(shown.success == nil)
        Button(LocalizedStringResource("Export material", bundle: .module), systemImage: "square.and.arrow.up") { isExporting = true }.popover(isPresented: $isExporting) {
            switch shown {
            case .success where framing.wrappedValue.hasInvalidWidth: MaterialFailure(error: RenderingError.unmet(.parameters), isBrief: true)
            case .success(let design): MaterialExporter(design: design, meters: framing.wrappedValue.meters, session: session, operation: operation, report: report)
            case .failure(let error): MaterialFailure(error: error, isBrief: true)
            }
        }
    }

    private func text(_ editing: MaterialEditing) -> some View {
        let source = editing.document.source
        return VStack(alignment: .leading) {
            CodeEditor(LocalizedStringResource("Material design with all variants", bundle: .module), text: editing.text, highlight: .standard.language("json")).id(source).focused($isTyping).onChange(
                of: isTyping
            ) { _, focused in (focused ? nil : editing.endTyping)?(source) }
            editing.document.refusals[MaterialEditing.source].map { error in
                Group {
                    MaterialFailure(error: error, isBrief: true)
                    Text("The preview and export use the last valid document", bundle: .module).font(theme.typography.caption2)
                }
            }
        }
    }

    private func stage(_ subject: MaterialSubject) -> some View {
        let current = framing.wrappedValue
        let views = current.angle.map { [$0] } ?? angles.map(\.view)
        return VStack {
            HStack {
                Picker(LocalizedStringResource("Form", bundle: .module), selection: framing.form) {
                    ForEach(MaterialPreview.Form.allCases, id: \.self) { form in Text(form.title).tag(form) }
                    Text("Layer", bundle: .module).tag(MaterialPreview.Form?.none)
                }
                anglePicker.disabled(current.form == nil || angles.isEmpty)
            }
            MaterialWidth(subject: subject, meters: framing.meters).id(session.document.identity)
            switch current.form {
            case _ where current.hasInvalidWidth: MaterialFailure(error: RenderingError.unmet(.parameters))
            case let form?: MaterialPreview(subject, stage: .init(form: form, meters: current.meters, views: views), session: session, selection: selection)
            case nil: MaterialLayer(subject: subject, meters: current.meters, session: session)
            }
        }.environment(session).padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity).modifier(MaterialImages(subject: subject) { design in await session.observe(design) }).task(
            id: session.selection?.shown.success.map(ObjectIdentifier.init)
        ) {
            switch subject {
            case .design(let design, nil) where design.library.device != nil && session.subject(design) == subject: await session.observe(design)
            default: ()
            }
        }
    }

    private var anglePicker: some View {
        let choices = OrderedDictionary(angles.map { (Shot(view: $0.view), $0.name) }, uniquingKeysWith: { first, _ in first })
        let selection = framing.angle
        let shot = Binding<Shot?>(get: { selection.wrappedValue.map(Shot.init) }, set: { next, transaction in selection.transaction(transaction).commit(next?.view) })
        return Picker(LocalizedStringResource.view, selection: shot) {
            ForEach(choices.elements, id: \.key) { _, name in Text(name) }
            if let custom = shot.wrappedValue, choices[custom] == nil { Text("Custom", bundle: .module).tag(custom) }
            Text(.contactSheet).tag(Shot?.none)
        }
    }
}

@MainActor struct MaterialEditing {
    fileprivate struct Change: Equatable {
        let id: UUID
        let place: String
        let origin: Double?
        let initialText: UTF8Key?
    }

    @MainActor @Observable final class Document {
        fileprivate(set) var variant: String?
        fileprivate(set) var identity = UUID()
        fileprivate(set) var refusals: [String: any Error] = [:]
        fileprivate(set) var source = UUID()
        fileprivate var typing = UUID()
        fileprivate var declined: RenderingError?
        fileprivate var draft: UTF8Key?
        fileprivate var responses: [String: (stored: FieldResponse, accepted: MaterialResponse.Draft, correction: MaterialResponse.Draft?)] = [:]

        fileprivate init(variant: String? = nil) { self.variant = variant }

        fileprivate func clear(_ place: String) { refusals.removeValue(forKey: place) }
    }

    @MainActor @Observable final class Session {
        fileprivate(set) var document = Document()
        private(set) var selection: (root: MaterialDesign, shown: Result<MaterialDesign, RenderingError>)?
        private var revision: MaterialDesign.Revision?

        @ObservationIgnored fileprivate var group: History<MaterialDesign>.Group<Change>?
        @ObservationIgnored fileprivate var reservation: UUID?
        @ObservationIgnored private var reading: Task<MaterialSubject?, Never>?

        isolated deinit { reading?.cancel() }

        fileprivate func install(_ root: MaterialDesign, showing shown: Result<MaterialDesign, RenderingError>, reloading: Bool = false) {
            let previous = selection?.shown.success
            selection = (root, shown)
            switch shown {
            case .success(let design) where reloading: reload(design)
            case .success(let design) where design === previous: ()
            default:
                reading.take()?.cancel()
                revision = nil
            }
        }

        func subject(_ design: MaterialDesign) -> MaterialSubject { .design(design, selection?.shown.success === design ? revision : nil) }

        fileprivate var observed: MaterialSubject? { selection?.shown.success.flatMap { design in revision.map { .design(design, $0) } } }

        @discardableResult func observe(_ design: MaterialDesign) async -> MaterialSubject? {
            let current = !Task.isCancelled && selection?.shown.success === design
            switch revision {
            case .some where current && design.images.isEmpty: return observed
            case _ where current:
                let request = reading ?? read(design, reloading: false)
                let result = await request.value
                return !Task.isCancelled && result == observed ? result : nil
            default: return nil
            }
        }

        fileprivate func reload(_ design: MaterialDesign) {
            reading.take()?.cancel()
            revision = nil
            _ = read(design, reloading: true)
        }

        private func read(_ design: MaterialDesign, reloading: Bool) -> Task<MaterialSubject?, Never> {
            let task = Task<MaterialSubject?, Never> { @MainActor [weak self] in
                let next = await Self.revision(of: design, reloading: reloading)
                switch self {
                case let session? where !Task.isCancelled && session.selection?.shown.success === design:
                    session.reading = nil
                    session.revision = next
                    return session.subject(design)
                default: return nil
                }
            }
            reading = task
            return task
        }

        @concurrent private static func revision(of design: MaterialDesign, reloading: Bool) async -> MaterialDesign.Revision? {
            switch design {
            case _ where Task.isCancelled: nil
            case _ where reloading: design.reloadImages()
            default: await design.observedRevision()
            }
        }

        fileprivate func expired(in history: History<MaterialDesign>) -> UUID? { group.flatMap { active in active.accepted.matches(history) ? nil : active.key.id } }

        fileprivate func settle() {
            switch group?.key.initialText {
            case .some: document.typing = UUID()
            case nil: ()
            }
            (group, reservation) = (nil, nil)
        }
    }

    static let source = "source"
    static let variant = "variant"

    let session: Session
    private let opening: History<MaterialDesign>
    private let identity: UUID

    @Binding var history: History<MaterialDesign>

    init(session: Session, history: Binding<History<MaterialDesign>>) {
        (self.session, _history, opening) = (session, history, history.wrappedValue)
        identity = session.document.identity
    }

    var root: MaterialDesign { opening.current }
    var document: Document { session.document }
    private var currentSession: Session? { identity == document.identity && opening.matches(history) ? session : nil }
    var isCurrent: Bool { currentSession != nil }

    var shown: Result<MaterialDesign, RenderingError> {
        let current = history.current
        return session.selection.flatMap { $0.root === current ? $0.shown : nil } ?? projection(of: current, variant: document.variant)
    }

    func reconcile(_ proposed: Result<MaterialDesign, RenderingError>? = nil) {
        let current = history.current
        switch session.selection?.root {
        case let installed? where installed === current: finish(session.expired(in: history))
        default:
            let result = (current === root && identity == document.identity ? proposed : nil) ?? projection(of: current, variant: document.variant)
            session.settle()
            (session.selection == nil ? nil : session)?.document = Document(variant: document.variant)
            session.install(current, showing: result)
        }
    }

    // --- [REFUSALS] --------------------------------------------------------------------

    func refusal(at place: String) -> (any Error)? { document.refusals[place] ?? document.refusals.values.first { error in (error as? RenderingError)?.refusal?.place == place } }
    func refuse(_ error: any Error, at place: String) { currentSession?.document.refusals[place] = error }
    func discard(at place: String) {
        currentSession?.document.responses[place]?.correction = nil
        currentSession?.document.clear(place)
    }

    func discard(where matches: (String) -> Bool) {
        let current = currentSession?.document
        current?.responses = document.responses.filter { !matches($0.key) }
        current?.refusals = document.refusals.filter { !matches($0.key) }
    }

    // --- [EDITS] -----------------------------------------------------------------------

    @discardableResult func commit(
        _ edits: [MaterialDesign.Edit], at place: String, in group: UUID? = nil, returning value: Double? = nil, isShared: Bool = false, transaction: Transaction? = nil, renewing: Bool = false
    ) -> Result<MaterialDesign, RenderingError>? {
        let restores = value != nil && value == session.group?.key.origin && group != nil
        return take(place, in: group, restoring: restores, transaction: transaction, renewing: renewing) { root throws(RenderingError) in
            let variant = isShared ? nil : document.variant
            return try root.applying(variant.map { name in edits.map { edit in edit.within(variant: name) } } ?? edits)
        }
    }

    func binding<Value: Equatable>(_ value: Value, at place: String, reading read: ((MaterialDesign) -> Value?)? = nil, _ edit: @escaping (Value) -> MaterialDesign.Edit?) -> Binding<Value> {
        func current() -> Value? {
            switch read {
            case let read?: shown.success.flatMap(read)
            case nil: .some(value)
            }
        }
        return Binding(
            get: { current() ?? value },
            set: { next, transaction in
                let change = isCurrent ? current().flatMap { previous in previous != next ? edit(next) : nil } : nil
                switch change {
                case let change?: commit([change], at: place, transaction: transaction)
                case nil: ()
                }
            })
    }

    func begin(_ place: String, from origin: Double? = nil, initialText: UTF8Key? = nil) -> UUID {
        let change = Change(id: UUID(), place: place, origin: origin, initialText: initialText)
        switch currentSession {
        case let session?:
            reconcile()
            session.settle()
            session.group = .init(change, in: history)
        case nil: ()
        }
        return change.id
    }

    func finish(_ group: UUID?) { (group != nil && group == session.group?.key.id ? session.settle : nil)?() }
    func settle() { currentSession?.settle() }
    fileprivate func endTyping(_ source: UUID) { (document.source == source && session.group?.key.initialText != nil ? session.settle : nil)?() }

    private func publish(_ next: History<MaterialDesign>, over before: History<MaterialDesign>, at place: String, transaction: Transaction? = nil) throws(RenderingError) -> Bool {
        let (pending, owner) = (UUID(), document)
        session.reservation = pending
        _history.transaction(transaction ?? _history.transaction).wrappedValue = next
        let installed = history
        switch installed {
        case _ where session.reservation != pending || owner !== document || identity != document.identity: return false
        case _ where installed.matches(next):
            document.declined = nil
            return true
        case _ where installed.matches(before): throw .refused(.init(.unfit, at: place, stating: String(localized: "The document declined the change", bundle: .module)))
        default:
            session.settle()
            reconcile()
            return false
        }
    }

    private func take(
        _ key: String, in token: UUID? = nil, restoring: Bool = false, transaction: Transaction? = nil, renewing: Bool = false, creating variant: String? = nil,
        _ make: (MaterialDesign) throws(RenderingError) -> MaterialDesign
    ) -> Result<MaterialDesign, RenderingError>? {
        let before = history
        let active = session.group.flatMap { group in group.key.id == token && group.key.place == key && group.accepted.matches(before) ? group : nil }
        switch token {
        case nil where !isCurrent: return nil
        case .some where active == nil || identity != document.identity:
            finish(token)
            return nil
        case nil:
            reconcile()
            session.settle()
        case .some: ()
        }
        do throws(RenderingError) {
            let restored = restoring ? active?.opening : nil
            let candidate =
                switch restored {
                case let history?: history.current
                case nil: try make(before.current)
                }
            let equal = candidate == before.current
            let writes = renewing || !equal || restored?.matches(before) == false
            let typing = active?.key.initialText != nil
            let projected = writes ? projection(of: candidate, variant: variant ?? document.variant) : shown
            let effective = try typing ? candidate : projected.get()
            let next = writes ? restored ?? active?.taking(candidate) ?? History<MaterialDesign>.Group(key, in: before).taking(candidate) : before
            let installed = try writes ? publish(next, over: before, at: key, transaction: transaction) : true
            switch (installed, writes) {
            case (false, _): return nil
            case (true, false): ()
            case (true, true):
                session.group = active?.accepting(next)
                switch (equal, typing) {
                case (false, false):
                    (document.source, document.draft) = (UUID(), nil)
                    document.clear(Self.source)
                default: ()
                }
                choose(variant ?? document.variant)
                session.install(next.current, showing: projected, reloading: renewing)
            }
            document.clear(key)
            return .success(effective)
        } catch {
            document.refusals[key] = error
            return .failure(error)
        }
    }

    // --- [RESPONSES] -------------------------------------------------------------------

    func draft(of response: FieldResponse, at place: String, over lanes: Range<Int>) -> Binding<MaterialResponse.Draft> {
        let held = document.responses[place].flatMap { held in session.selection?.root === root && held.accepted.lanes == lanes ? held : nil }
        let (accepted, stored): (MaterialResponse.Draft, FieldResponse)
        switch held {
        case let held? where held.stored == response: (accepted, stored) = (held.accepted, held.stored)
        default:
            let stated = MaterialResponse.Draft(response, over: lanes)
            stored = stated.response
            accepted = held.flatMap { held in held.stored == stored ? held.accepted : nil } ?? stated
        }
        return Binding(
            get: {
                let installed = history.current
                return switch document.responses[place] {
                case let current? where document.identity == identity && session.selection?.root === installed && current.accepted.lanes == lanes && (root !== installed || current.stored == stored):
                    current.correction ?? current.accepted
                default: accepted
                }
            },
            set: { draft, transaction in
                switch draft {
                case _ where !isCurrent || draft.lanes != lanes: ()
                case _ where !draft.isFinite:
                    reconcile()
                    session.document.responses[place] = (stored, accepted, draft)
                    session.document.refusals[place] = RenderingError.unmet(.parameters)
                default:
                    let response = draft.response
                    switch response {
                    case stored: discard(at: place)
                    default:
                        switch commit([.respond(place, response)], at: place, transaction: transaction) {
                        case .success?: document.responses[place] = (response, draft, nil)
                        case .failure?: document.responses[place] = (stored, accepted, draft)
                        case nil: ()
                        }
                    }
                }
            })
    }

    // --- [PICTURES] --------------------------------------------------------------------

    func link(_ url: URL, at place: String) { [url].withSecurityScope { () -> Void in commit([.picture(place, linking: url)], at: place, renewing: true) } }

    func reload() {
        switch shown {
        case .success(let design) where isCurrent:
            reconcile()
            session.reload(design)
        default: break
        }
    }

    // --- [VARIANTS] --------------------------------------------------------------------

    func select(_ name: String?) {
        settle()
        switch name {
        case _ where !isCurrent: ()
        case document.variant: document.clear(Self.variant)
        default:
            let selected = projection(of: root, variant: name)
            switch selected {
            case .success:
                choose(name)
                session.install(root, showing: selected)
            case .failure(let error): refuse(error, at: Self.variant)
            }
        }
    }

    private func choose(_ name: String?) {
        switch name {
        case document.variant: ()
        default:
            document.identity = UUID()
            document.responses.removeAll()
            document.refusals = document.refusals.filter { place, _ in place == Self.source }
            document.variant = name
        }
    }

    func canCreate(_ name: String) -> Bool { !name.isEmpty && !name.contains { character in ".[]".contains(character) } && !root.variants.contains { held in held.name == name } }

    @discardableResult func create(_ name: String) -> Bool {
        switch name {
        case let name where canCreate(name):
            let created = take(Self.variant, creating: name) { root throws(RenderingError) in try root.applying(.create(variant: name)) }
            return created?.success != nil
        default:
            refuse(RenderingError.unmet(.parameters), at: Self.variant)
            return false
        }
    }

    func approve(_ name: String, at date: Date?, transaction: Transaction? = nil) { commit([.approve(variant: name, at: date)], at: Self.variant, isShared: true, transaction: transaction) }

    private func projection(of root: MaterialDesign, variant: String?) -> Result<MaterialDesign, RenderingError> {
        Result { () throws(RenderingError) in try variant.map { name throws(RenderingError) in try root.showing(variant: name) } ?? root }
    }

    // --- [DOCUMENT] --------------------------------------------------------------------

    var text: Binding<String> {
        let (source, typing) = (document.source, document.typing)
        func text(of current: MaterialDesign) -> String { session.selection?.root === current ? document.draft?.text ?? current.text : current.text }
        return Binding(
            get: { text(of: history.current) },
            set: { next, transaction in
                let installed = history
                let accepted = installed.current
                let active = session.group.flatMap { group in group.key.initialText != nil && group.accepted.matches(installed) ? group.key.id : nil }
                let proposed = UTF8Key(next)
                switch proposed {
                case _ where identity != document.identity || source != document.source || typing != document.typing || active == nil && !isCurrent: ()
                case _ where proposed == UTF8Key(text(of: accepted)): ()
                case _ where document.refusals[Self.source] != nil && proposed == UTF8Key(accepted.text):
                    document.draft = nil
                    document.clear(Self.source)
                default:
                    let group = active ?? begin(Self.source, initialText: UTF8Key(accepted.text))
                    let restores = session.group?.key.initialText == proposed
                    let result = take(Self.source, in: group, restoring: restores, transaction: transaction) { root throws(RenderingError) in try root.restated(as: next) }
                    switch result {
                    case .some: document.draft = proposed
                    case nil: ()
                    }
                }
            })
    }

    @discardableResult func step(_ move: (inout History<MaterialDesign>) -> Bool) -> Bool {
        var next = opening
        settle()
        return isCurrent && move(&next) && replace(with: next, variant: document.variant)
    }

    func open(_ design: MaterialDesign) -> Bool {
        settle()
        return isCurrent && replace(with: History<MaterialDesign>.Group(Self.source, in: opening).taking(design), variant: nil)
    }

    private func replace(with next: History<MaterialDesign>, variant: String?) -> Bool {
        do throws(RenderingError) {
            let installed = try publish(next, over: opening, at: Self.source)
            switch next.current {
            case let current where installed:
                session.document = Document(variant: variant)
                session.install(current, showing: projection(of: current, variant: variant))
            default: ()
            }
            return installed
        } catch {
            currentSession?.document.declined = error
            return false
        }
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
            }.accessibilityElement(children: .combine).padding(theme.spacing.sm).background(.regularMaterial, in: .rect(cornerRadius: theme.radii.control))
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
        let (document, known) = (editing.document, editing.root.variants)
        let names = OrderedSet(known.map(\.name) + [document.variant].compactMap(\.self))
        Picker(LocalizedStringResource("Variant", bundle: .module), selection: Binding(get: { document.variant }, set: editing.select)) {
            Text("As designed", bundle: .module).tag(String?.none)
            ForEach(names, id: \.self) { name in Text(verbatim: name).tag(name) }
        }.fixedSize()
        if let held = known.first(where: { $0.name == document.variant }) {
            let approved = Binding<Bool>(get: { held.approvedAt != nil }, set: { isApproved, transaction in editing.approve(held.name, at: isApproved ? .now : nil, transaction: transaction) })
            Toggle(isOn: approved) {
                Text("Approved", bundle: .module)
                held.approvedAt.map { date in Text(date, format: .dateTime) }
            }
        }
        TextField(text: $name) { Text("New variant", bundle: .module) }.frame(maxWidth: fieldWidth).onSubmit(add)
        Button(LocalizedStringResource("Add", bundle: .module), systemImage: "plus", action: add).labelStyle(.iconOnly).disabled(!editing.canCreate(name))
    }

    private func add() {
        switch name {
        case let proposed where editing.create(proposed) && proposed == name: name = ""
        default: ()
        }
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
                MaterialFailure(error: error, title: LocalizedStringResource("Search failed", bundle: .module))
                Button(LocalizedStringResource("Retry", bundle: .module)) { opened = nil }
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).task {
                    let found = await Self.search(of: library)
                    switch opened {
                    case nil where !Task.isCancelled: opened = found
                    default: ()
                    }
                }
            }
            Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(theme.spacing.md).frame(minWidth: theme.panels.commandPaletteSize.width, minHeight: theme.panels.commandPaletteSize.height)
    }

    @concurrent private static func search(of library: MaterialLibrary) async -> Result<MaterialSearch, RenderingError> { Result { () throws(RenderingError) in try MaterialSearch(of: library) } }
}

private struct MaterialWidth: View {
    private struct Spacing: Sendable {
        let subject: MaterialSubject
        let width: Float?
        let patterns: Result<[shading_pattern_steps], RenderingError>

        @concurrent static func measure(_ subject: MaterialSubject) async -> Self {
            let program = await Result { () async throws(RenderingError) in try await subject.program }
            let patterns = await Result { () async throws(RenderingError) in try await program.get().spacings().map(\.steps) }
            return Self(subject: subject, width: program.success?.width, patterns: patterns)
        }

        var natural: Float? { width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }

        @concurrent func widths(near meters: Float) async -> [Float] {
            patterns.success.map { subject.library.widths(closing: $0, near: material_tile(width: meters, height: 0, stretch: 0)).lengths } ?? []
        }
    }

    private struct Request: Equatable {
        let subject: MaterialSubject
        let meters: Float
    }

    @Environment(MaterialEditing.Session.self) private var session
    @State private var spacing: Spacing?
    @State private var choices: (request: Request, values: [Float])?
    @State private var neutral: Float?
    @FocusState private var entry: UUID?

    let subject: MaterialSubject
    @Binding var meters: Float?

    var body: some View {
        let document = session.document.identity
        let known = spacing.flatMap { $0.subject == subject ? $0 : nil }
        let natural = known?.natural
        let request = (meters ?? natural).flatMap { width in width > 0 && width.isFinite && known?.patterns.success?.isEmpty == false ? Request(subject: subject, meters: width) : nil }
        let widths = choices.flatMap { $0.request == request ? $0.values : nil } ?? []
        let width = Binding<Double?>(
            get: { meters.map(Double.init) },
            set: { value, transaction in
                switch value.map(Float.init) {
                case _ where session.document.identity != document: ()
                case let next? where !next.isFinite || next <= 0: ()
                case let next: $meters.transaction(transaction).commit(next)
                }
            })
        HStack {
            let title = LocalizedStringResource("Width (m)", bundle: .module)
            let prompt = natural.map { width in Text(width, format: .number.precision(.significantDigits(1...))) }
            NumberField(title, value: width, scale: NumericScale(neutral: neutral.map(Double.init)), prompt: prompt, scrubbing: meters == nil && neutral == nil ? nil : .horizontal).numericEntry(
                $entry, equals: document
            ).accessibilityValue(prompt ?? Text("Natural width", bundle: .module), isEnabled: meters == nil && entry == nil).onChange(of: entry == nil ? natural : neutral) { _, width in
                neutral = width
            }
            Button(LocalizedStringResource("Natural width", bundle: .module), systemImage: "xmark.circle") { width.wrappedValue = nil }.labelStyle(.iconOnly).disabled(meters == nil)
            Menu(LocalizedStringResource("Widths that close the pattern", bundle: .module), systemImage: "arrow.left.and.right") {
                ForEach(widths, id: \.self) { choice in
                    Button {
                        (session.observed == subject && request?.meters == (meters ?? natural) ? width : nil)?.commit(Double(choice))
                    } label: {
                        Text(choice, format: .number.precision(.significantDigits(1...)))
                    }
                }
            }.labelStyle(.iconOnly).fixedSize().disabled(widths.isEmpty).task(id: request) {
                switch (request, known) {
                case (let request?, let known?) where request != choices?.request:
                    let found = await known.widths(near: request.meters)
                    (!Task.isCancelled && session.observed == request.subject ? $choices : nil)?.wrappedValue = (request, found)
                default: ()
                }
            }
        }.onChange(of: subject) { (spacing, choices) = (nil, nil) }
        switch (subject, known) {
        case (.design(let design, .some), nil) where design.library.device != nil:
            ProgressView { Text("Preparing material", bundle: .module) }.controlSize(.small).task(id: subject) {
                let measured = await Spacing.measure(subject)
                (!Task.isCancelled && session.observed == subject ? $spacing : nil)?.wrappedValue = measured
            }
        case (_, let known?):
            known.patterns.failure.map { error in
                HStack {
                    MaterialFailure(error: error, isBrief: true)
                    if !error.refusesResubmission { Button(LocalizedStringResource("Retry", bundle: .module)) { spacing = nil } }
                }
            }
        default: EmptyView()
        }
    }
}

public struct MaterialLayer: View {
    private struct Request: Equatable, Sendable {
        let subject: MaterialSubject
        let meters: Float?
        let side: Float
        let cellLength: Float

        @concurrent func form() async -> Result<MaterialTile, RenderingError> {
            await Result { () async throws(RenderingError) in
                let program = try await subject.program
                let width = meters ?? program.width
                try RenderingError.require(width > 0 && width.isFinite, .parameters)
                return try await program.tile(spanning: width, pointsPerMeter: side / width, cellLength: cellLength)
            }
        }
    }

    @Environment(\.theme.radii.control) private var radius
    @Environment(\.pixelLength) private var pixelLength
    @State private var tile: (request: Request, result: Result<MaterialTile, RenderingError>)?
    @State private var observed: MaterialSubject?
    @State private var side: Float = 0

    private let subject: MaterialSubject
    private let meters: Float?
    private let session: MaterialEditing.Session?

    public init(_ program: MaterialProgram, spanning meters: Float? = nil) { self.init(subject: .program(program), meters: meters, session: nil) }
    public init(_ design: MaterialDesign, spanning meters: Float? = nil) { self.init(subject: .design(design, nil), meters: meters, session: nil) }

    fileprivate init(subject: MaterialSubject, meters: Float?, session: MaterialEditing.Session?) { (self.subject, self.meters, self.session) = (subject, meters, session) }

    public var body: some View {
        let source = session == nil && observed?.design === subject.design && subject.design != nil ? observed ?? subject : subject
        let request = Request(subject: source, meters: meters, side: side, cellLength: Float(pixelLength))
        ZStack {
            switch tile.flatMap({ tile in tile.request == request ? tile.result : nil }) {
            case _ where subject.library.device == nil: MaterialFailure(error: RenderingError.unavailable(.commandQueue))
            case _ where !request.cellLength.isFinite || request.cellLength <= 0 || meters.map({ !$0.isFinite || $0 <= 0 }) == true: MaterialFailure(error: RenderingError.unmet(.parameters))
            case .success(let tile)?:
                RoundedRectangle(cornerRadius: radius).surfaceEffect { LayerBody(surface: LayerSurface(material: LayerMaterial(surface: tile.surface, tile: tile.bytes))) }.accessibilityLabel(
                    Text("Rendered material", bundle: .module)
                ).accessibilityIgnoresInvertColors()
            case .failure(let error)?:
                VStack {
                    MaterialFailure(error: error)
                    if !error.refusesResubmission { Button(LocalizedStringResource("Retry", bundle: .module)) { tile = nil } }
                }
            case nil where side > 0:
                ProgressView { Text("Rendering material", bundle: .module) }.task(id: request) {
                    let owner = session == nil || session?.observed == request.subject ? request : nil
                    let formed = await owner?.form()
                    let live = !Task.isCancelled && request.side == side && request.cellLength == Float(pixelLength) && (session == nil || session?.observed == request.subject)
                    (live ? $tile : nil)?.wrappedValue = formed.map { (request, $0) }
                }
            case nil: EmptyView()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).aspectRatio(1, contentMode: .fit).modifier(
            MaterialImages(subject: session == nil ? subject : nil) { design in
                let revision = await design.observedRevision()
                observed = Task.isCancelled ? observed : .design(design, revision)
            }
        ).onChange(of: request) { _, current in tile = tile.flatMap { $0.request == current ? $0 : nil } }.onGeometryChange(for: Float.self) { geometry in
            let side = Float(min(geometry.size.width, geometry.size.height))
            return side.isFinite && side > 0 ? side : 0
        } action: { next in
            side = next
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
                ForEach(files.enumerated(), id: \.offset) { _, file in
                    Text(verbatim: file.lastPathComponent).font(typography.caption2).textSelection(.enabled).help(Text(verbatim: file.path(percentEncoded: false)))
                }
            }
            cause.map { error in MaterialFailure(error: error, isBrief: true) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension History where Value == MaterialDesign { fileprivate func matches(_ other: Self) -> Bool { current === other.current && self == other } }
