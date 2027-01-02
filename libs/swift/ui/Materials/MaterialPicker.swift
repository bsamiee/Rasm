internal import AppKit
internal import Canvas
internal import Color
internal import Concurrency
internal import CoreTransferable
internal import Encoding
internal import Files
public import Foundation
internal import Imaging
public import Interface
public import Materials
internal import MaterialsLayout
internal import MemberwiseInit
internal import Observation
internal import Rendering
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension EnvironmentValues { @Entry public var materialPickerOptions = MaterialPicker.Options() }

public struct MaterialPicker: View {
    public enum MissingSelection: Hashable, Sendable { case clear, retain }

    @MemberwiseInit(.public) public struct Options: Equatable, Sendable {
        public var threshold: Float? = nil
        public var hover: HoverDwell? = nil
        public var preview: MaterialPreview.Stage = MaterialPreview.Stage()
        public var missingSelection: MissingSelection = .clear
        public var searchDelay: Duration? = nil
    }

    @Binding private var selection: MaterialSearch.Match?
    @State private var text = ""

    private let title: LocalizedStringResource
    private let search: MaterialSearch
    private let open: (@MainActor (MaterialDesign) -> Bool)?

    public init(_ title: LocalizedStringResource, selection: Binding<MaterialSearch.Match?>, in search: MaterialSearch, opening open: (@MainActor (MaterialDesign) -> Bool)? = nil) {
        (_selection, self.title, self.search, self.open) = (selection, title, search, open)
    }

    public var body: some View {
        MaterialBrowser(text: $text, selection: $selection, search: search, open: open).id(ObjectIdentifier(search)).accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }
}

struct MaterialImage: Transferable {
    let image: Result<ImageSource, FileError>

    init(_ url: URL) { image = .success(.file(url)) }
    private init(_ data: Result<Data, FileError>) { image = data.map(ImageSource.data) }

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (url: URL) in Self(url) })
        DataRepresentation(importedContentType: .image) { Self(.success($0)) }
        FileRepresentation(importedContentType: .image) { @concurrent file in
            let url = file.file
            return Self(Result { () throws(FileError) in try [url].withSecurityScope { () throws(FileError) in try FileError.catching(at: url.localPath) { try Data(contentsOf: url) } } })
        }
    }
}

private struct MaterialBrowser: View {
    private struct Photograph: Identifiable, Sendable {
        let id = UUID()
        let source: ImageSource

        @concurrent func measured(in library: MaterialLibrary) async -> Result<(ImageSourceFamily?, MaterialAppearance), RenderingError>? {
            let files = [source.url].compactMap(\.self)
            return await files.withSecurityScope { () async -> Result<(ImageSourceFamily?, MaterialAppearance), RenderingError>? in
                let family: ImageSourceFamily?
                switch source.url {
                case let url? where Self.policy.accepted(files).isEmpty:
                    return .failure(.refused(.init(.unsupported, at: url.lastPathComponent, stating: Self.policy.selectableTypes.compactMap(\.localizedDescription).formatted())))
                case let url?: family = await ImageSourceFamily.sampled(url)
                case nil: family = nil
                }
                let result = await Result { () async throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    return try await library.appearance(of: source)
                }
                return family?.isReusable == true && family?.isCurrent == false ? nil : result.map { (family, $0) }
            }
        }

        static let policy = FileDropPolicy(allowedContentTypes: [.image], allowsMultiple: false)
    }

    private struct Query: Equatable, Sendable {
        let terms: UTF8Key
        let photograph: UUID?
        let isUpright: Bool
        let threshold: Float?
        let attempt: UUID

        @concurrent func matches(in search: MaterialSearch, appearance: MaterialAppearance?, family: ImageSourceFamily?) async -> Result<MaterialSearch.Matches, RenderingError>? {
            let comparison = appearance.map { material_likeness($0, isUpright: isUpright) }
            let answer: Result<MaterialSearch.Matches, RenderingError> = Result { () throws(RenderingError) in
                try RenderingError.checkCancellation()
                return switch threshold {
                case let share?: try search.matches(terms.text, like: comparison, keeping: share)
                case nil: try search.matches(terms.text, like: comparison)
                }
            }
            return family?.isReusable == true && family?.isCurrent == false ? nil : answer
        }
    }

    @Environment(\.theme) private var theme
    @Environment(\.materialPickerOptions) private var options
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.focusRingWidth) private var focusRingWidth

    @Binding var text: String
    @Binding var selection: MaterialSearch.Match?
    let search: MaterialSearch
    let open: (@MainActor (MaterialDesign) -> Bool)?

    @FocusState private var isSearching: Bool
    @State private var candidate: Photograph?
    @State private var likeness: (photo: Photograph, family: ImageSourceFamily?, appearance: MaterialAppearance)?
    @State private var isUpright = false
    @State private var isChoosing = false
    @State private var importer: UUID?
    @State private var drop: DropSession.ID?
    @State private var attempt = UUID()
    @State private var issued: (id: UUID, query: Query)?
    @State private var answer: (id: UUID, result: Result<MaterialResults.Rows, RenderingError>)?
    @State private var failure: (file: URL?, error: any Error)?

    var body: some View {
        let request = query
        let presentation = importer
        let policy = Photograph.policy
        let accepts = search.comparesLooks && isEnabled
        let browser = VStack(alignment: .leading, spacing: theme.spacing.sm) {
            HStack(spacing: theme.spacing.xs) {
                SearchField(text: $text).focused($isSearching).submitScope()
                if search.comparesLooks { photographs }
            }
            switch answer {
            case (let id, .success(let rows))?:
                MaterialResults(rows: rows, text: text, selection: $selection, search: search, open: open, isSearching: isSearching) { current == id }.overlay { if current == nil { progress } }
            case (let id, .failure(let error))? where id == current:
                MaterialFailure(error: error, title: LocalizedStringResource("Search failed", bundle: .module))
                Button(LocalizedStringResource("Retry", bundle: .module)) { attempt = UUID() }
            default: progress.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let failure {
                HStack {
                    failure.file.map { Text(verbatim: $0.lastPathComponent) }
                    MaterialFailure(error: failure.error, isBrief: true)
                }
            }
        }.task(id: request) { await find(request) }.task(id: candidate?.id) { [candidate] in await measure(candidate) }
        let target = browser.overlay {
            if drop != nil { theme.surfaceShape(.card).stroke(theme.colors.accent, lineWidth: focusRingWidth).padding(focusRingWidth / 2).allowsHitTesting(false).accessibilityHidden(true) }
        }.dropDestination(for: MaterialImage.self, isEnabled: accepts) { photos, session in receive(drop == session.id ? photos.first : nil) }.dropConfiguration { session in
            session.fileDropConfiguration(allowedOperationWhenLocal: .copy, policy: policy)
        }.onDropSessionUpdated { session in
            switch session.phase {
            case .entering where accepts: drop = session.id
            case .exiting, .ended(.cancel), .ended(.forbidden), .dataTransferCompleted: drop = drop == session.id ? nil : drop
            default: ()
            }
        }.pasteDestination(for: MaterialImage.self) { photos in
            receive(isSearching ? nil : photos.first)
        } validator: { photos in
            accepts && !isSearching ? Array(photos.prefix(1)) : []
        }
        return target.fileImporter(
            isPresented: $isChoosing, allowedContentTypes: policy.selectableTypes, allowsMultipleSelection: policy.allowsMultiple,
            onCompletion: { result in
                switch result {
                case _ where presentation == nil || presentation != importer || !accepts: ()
                case .success(let urls):
                    importer = nil
                    receive(urls.first.map(MaterialImage.init))
                case .failure(let error): (importer, failure) = (nil, (nil, error))
                }
            }, onCancellation: { importer = presentation == importer ? nil : importer }
        ).fileDialogConfirmationLabel(Text("Search by photograph", bundle: .module)).onChange(of: accepts) { (drop, importer, isChoosing) = (nil, nil, false) }.onDisappear {
            (answer, issued, candidate, importer, drop, isChoosing) = (nil, nil, nil, nil, nil, false)
        }
    }

    private var progress: some View { ProgressView { Text("Searching materials", bundle: .module) }.controlSize(.small) }

    private var query: Query? {
        candidate == nil
            ? Query(terms: UTF8Key(text), photograph: likeness?.photo.id, isUpright: likeness != nil && isUpright, threshold: options.threshold.flatMap { $0.isFinite ? $0 : nil }, attempt: attempt)
            : nil
    }

    private var current: UUID? { issued?.query == query && issued?.id == answer?.id ? issued?.id : nil }

    private func find(_ request: Query?) async {
        switch request {
        case let request? where !Task.isCancelled && request == query:
            let previous = issued?.query
            let id = UUID()
            issued = (id, request)
            switch previous {
            case let prior? where !request.terms.text.isEmpty && prior.terms != request.terms && prior.photograph == request.photograph && prior.attempt == request.attempt:
                do { try await Task.sleep(for: options.searchDelay ?? .seconds(theme.motion.micro.duration)) } catch { return }
            default: ()
            }
            switch await request.matches(in: search, appearance: likeness?.appearance, family: likeness?.family) {
            case _ where Task.isCancelled || issued?.id != id || request != query: ()
            case let outcome?: answer = (id, outcome.map { MaterialResults.Rows($0, id: id) })
            case nil: renew(request.photograph)
            }
        case nil where !Task.isCancelled && query == nil: issued = nil
        default: ()
        }
    }

    @ContentBuilder private var photographs: some View {
        let name = (candidate ?? likeness?.photo).map { photo in photo.source.url.map { Text(verbatim: $0.lastPathComponent) } ?? Text("Supplied picture", bundle: .module) }
        Button {
            (drop, importer, isChoosing) = (nil, UUID(), true)
        } label: {
            Label {
                Text("Search by photograph", bundle: .module)
            } icon: {
                switch (candidate, likeness) {
                case (.some, _): ProgressView().controlSize(.mini)
                case (nil, let held?):
                    MaterialSwatch(picture: .local(held.photo.source, held.family), renew: { renew(held.photo.id) }).task(id: held.photo.id) { await observe(held.photo, family: held.family) }.id(
                        held.photo.id)
                case (nil, nil): Image(systemName: "photo").accessibilityHidden(true)
                }
            }
        }.labelStyle(.iconOnly).disabled(importer != nil).accessibilityValue(name ?? Text(verbatim: ""), isEnabled: name != nil)
        if name != nil {
            Toggle(LocalizedStringResource("Keep upright", bundle: .module), isOn: $isUpright)
            Button(LocalizedStringResource("Search without the photograph", bundle: .module), systemImage: "xmark") {
                (likeness, candidate, failure, importer, drop, isChoosing) = (nil, nil, nil, nil, nil, false)
            }.labelStyle(.iconOnly)
        }
    }

    private func receive(_ input: MaterialImage?) {
        switch search.comparesLooks && isEnabled ? input?.image : nil {
        case .success(let source)?: (candidate, failure) = (Photograph(source: source), nil)
        case .failure(let error)?: (candidate, failure) = (nil, (nil, error))
        case nil: return
        }
        (importer, drop, isChoosing) = (nil, nil, false)
    }

    private func renew(_ id: UUID?) {
        switch likeness {
        case let held? where held.photo.id == id && candidate == nil: candidate = Photograph(source: held.photo.source)
        default: ()
        }
    }

    private func measure(_ requested: Photograph?) async {
        switch requested {
        case let photo? where !Task.isCancelled && candidate?.id == photo.id:
            let result = await photo.measured(in: search.library)
            let previous = result?.failure == nil ? nil : likeness?.family
            let keep = await previous?.current() ?? true
            switch result {
            case _ where Task.isCancelled || candidate?.id != photo.id: ()
            case .success(let (family, appearance))?: (likeness, candidate, failure) = ((photo, family, appearance), nil, nil)
            case .failure(let error)?: (likeness, candidate, failure) = (keep ? likeness : nil, nil, (photo.source.url, error))
            case nil: candidate = Photograph(source: photo.source)
            }
        default: ()
        }
    }

    private func observe(_ photo: Photograph, family: ImageSourceFamily?) async {
        switch (photo.source.url, family) {
        case (let url?, let family?) where family.isReusable:
            switch await family.change(at: url) {
            case _ where Task.isCancelled || candidate != nil || photo.id != likeness?.photo.id: ()
            case .success?: renew(photo.id)
            case .failure(let error)?: failure = (url, error)
            case nil: ()
            }
        default: ()
        }
    }
}

struct MaterialResults: View {
    struct Row: Hashable, Sendable {
        let results: UUID
        let index: Int

        func accepts(_ proof: ObjectIdentifier, in query: UUID?, selected: ObjectIdentifier?, hovered: ObjectIdentifier? = nil) -> Bool { query == results && (proof == selected || proof == hovered) }
    }

    @MainActor final class Rows {
        let id: UUID
        let matches: MaterialSearch.Matches
        private var decoded: [Int: MaterialSearch.Match] = [:]

        init(_ matches: MaterialSearch.Matches, id: UUID) { (self.matches, self.id) = (matches, id) }

        var items: some RandomAccessCollection<Row> { matches.indices.lazy.map { [id] in Row(results: id, index: $0) } }

        func match(_ row: Row) -> MaterialSearch.Match? {
            switch decoded[row.index] {
            case _ where row.results != id || !matches.indices.contains(row.index): return nil
            case let value?: return value
            case nil:
                let value = matches[row.index]
                decoded[row.index] = value
                return value
            }
        }
    }

    private struct Selection: Equatable, Sendable {
        let results: UUID
        let match: MaterialSearch.Match
        let missing: MaterialPicker.MissingSelection

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.results == rhs.results && lhs.missing == rhs.missing && lhs.includes(rhs.match) }

        func includes(_ other: MaterialSearch.Match) -> Bool {
            match.search === other.search && match.origin == other.origin && match.score == other.score && match.distance == other.distance && match.answers == other.answers
                && match.design.map(UTF8Key.init) == other.design.map(UTF8Key.init)
        }

        @concurrent func locate(in matches: MaterialSearch.Matches, of search: MaterialSearch) async -> Row? {
            match.search === search ? matches.firstIndex(of: match.origin).map { Row(results: results, index: $0) } : nil
        }
    }

    @MainActor @Observable final class Proof: Identifiable {
        let row: Row
        let match: MaterialSearch.Match
        var design: Result<MaterialDesign?, RenderingError>?

        init(_ row: Row, _ match: MaterialSearch.Match) {
            (self.row, self.match) = (row, match)
            design = match.design == nil ? .success(nil) : nil
        }

        @concurrent static func load(_ match: MaterialSearch.Match) async -> Result<MaterialDesign?, RenderingError> {
            Result { () throws(RenderingError) in
                try RenderingError.checkCancellation()
                return try match.search.design(of: match)
            }
        }
    }

    @Environment(\.theme) private var theme
    @Environment(\.materialPickerOptions) private var options
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    @State private var chosen: Proof?
    @State private var pointed: Proof?
    @State private var opening: Proof?
    @State private var failure: RenderingError?
    @State private var publication: (id: UUID, installed: Selection?)?

    let rows: Rows
    let text: String
    @Binding var selection: MaterialSearch.Match?
    let search: MaterialSearch
    let open: (@MainActor (MaterialDesign) -> Bool)?
    let isSearching: Bool
    let isCurrent: @MainActor () -> Bool

    var body: some View {
        let current = isCurrent()
        let request = current ? target : nil
        let selected = current ? self.selected : nil
        let hovered = current && isEnabled && pointed?.row.results == rows.id ? pointed : nil
        let shown = hovered?.row == selected?.row ? selected : hovered ?? selected
        let live = [selected, shown === selected ? nil : shown].compactMap(\.self)
        let canOpen = current && isEnabled && open != nil
        let ready = canOpen && opening === selected && opening?.design != nil ? opening?.id : nil
        VStack(alignment: .trailing, spacing: theme.spacing.sm) {
            HStack(alignment: .top, spacing: theme.spacing.md) {
                list(selected, obscured: shown !== selected)
                if let shown {
                    ZStack(alignment: .topLeading) { ForEach(live) { item in VStack { if item === shown { preview(of: item) } }.task(id: item.design == nil) { await prepare(item) } } }.frame(
                        maxWidth: .infinity
                    ).motionAnimation(.micro, value: shown.row, fallback: .fade)
                }
            }
            if selected != nil, let failure { MaterialFailure(error: failure, isBrief: true) }
            if open != nil {
                Button(LocalizedStringResource("Open", bundle: .module)) { activate(selected?.row) }.keyboardShortcut(canOpen && !isSearching ? .defaultAction : nil).disabled(
                    opening != nil || selected?.match.design == nil)
            }
        }.disabled(!current).accessibilityHidden(!current).task(id: request) { await reconcile(request) }.onChange(of: ready) { _, id in finish(id) }.onChange(of: canOpen) { opening = nil }.onChange(
            of: current ? rows.id : nil
        ) { previous, _ in
            pointed = pointed?.row.results == previous ? nil : pointed
            publication = publication?.installed?.results == previous ? nil : publication
            select(chosen.flatMap { $0.row.results == previous ? nil : $0 })
        }
    }

    private var target: Selection? { selection.map { Selection(results: rows.id, match: $0, missing: options.missingSelection) } }

    private var selected: Proof? { chosen.flatMap { $0.row.results == rows.id && target?.includes($0.match) == true ? $0 : nil } }

    private func list(_ visible: Proof?, obscured: Bool) -> some View {
        let dwell = options.hover ?? HoverDwell(enterDelay: .seconds(theme.motion.micro.duration))
        let picked = Binding(get: { selected?.row }, set: { row, transaction in choose(row, replacing: visible, transaction: transaction) })
        let hover = Binding(
            get: { pointed?.row },
            set: { row in
                switch row {
                case nil where pointed?.row.results == rows.id: pointed = nil
                case let row? where isCurrent() && isEnabled && row.results == rows.id: pointed = row == selected?.row ? selected : rows.match(row).map { Proof(row, $0) }
                default: ()
                }
            })
        let error = obscured ? visible?.design?.failure : nil
        return List(selection: picked) {
            ForEach(rows.items, id: \.self) { row in MaterialRow(rows: rows, row: row, failure: visible?.row == row ? error : nil).tag(row).onHoverIntent(row, tracking: hover, dwell: dwell) }
        }.overlay { if rows.matches.isEmpty, isCurrent() { ContentUnavailableView.search(text: text) } }.contextMenu(forSelectionType: Row.self) { _ in
            EmptyView()
        } primaryAction: { activated in
            activate(activated.count == 1 ? activated.first : nil)
        }
    }

    private func choose(_ row: Row?, replacing visible: Proof?, transaction: Transaction) {
        switch row {
        case _ where !isCurrent() || !isEnabled: ()
        case nil where visible != nil && visible === selected: publish(nil, transaction: transaction)
        case let row? where row != selected?.row && row.results == rows.id: publish(row, transaction: transaction)
        default: ()
        }
    }

    private func reconcile(_ request: Selection?) async {
        switch request {
        case _ where !isCurrent() || Task.isCancelled || request != target || selected != nil: ()
        case nil:
            publication = nil
            select(nil)
        case let request?:
            let readback = publication.take()?.installed == request
            select(nil)
            let row = await request.locate(in: rows.matches, of: search)
            switch row {
            case _ where Task.isCancelled || !isCurrent() || request != target || selected != nil: ()
            case let row? where readback || rows.match(row).map(request.includes) == true: select(proof(row, for: request))
            case .some: publish(row, transaction: _selection.transaction)
            case nil where !readback && request.missing == .clear: publish(nil, transaction: _selection.transaction)
            case nil: ()
            }
        }
    }

    private func proof(_ row: Row, for value: Selection) -> Proof { pointed.flatMap { $0.row == row && value.includes($0.match) ? $0 : nil } ?? Proof(row, value.match) }

    private func publish(_ row: Row?, transaction: Transaction) {
        let id = UUID()
        let proposal = row.flatMap(rows.match)
        publication = (id, nil)
        _selection.transaction(transaction).wrappedValue = proposal
        let installed = target
        switch (row, installed) {
        case _ where publication?.id != id || !isCurrent(): ()
        case (let row?, let value?) where value.match.search === search && value.match.origin == proposal?.origin:
            publication = nil
            select(proof(row, for: value))
        default:
            publication = installed.map { (id, $0) }
            select(selected)
        }
    }

    private func select(_ item: Proof?) { (opening, failure, chosen) = (chosen === item ? opening : nil, chosen === item ? failure : nil, item) }

    private func prepare(_ item: Proof) async {
        switch item.design {
        case nil where !Task.isCancelled && isCurrent():
            let result = await Proof.load(item.match)
            switch item.design {
            case nil where !Task.isCancelled && item.row.accepts(item.id, in: isCurrent() ? rows.id : nil, selected: selected?.id, hovered: pointed?.id): item.design = result
            default: ()
            }
        default: ()
        }
    }

    private func preview(of item: Proof) -> some View {
        let match = item.match
        var stage = options.preview
        stage.meters = stage.meters ?? match.width
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch item.design {
            case .success(let design?)? where design.library.device != nil: MaterialPreview(design, stage: stage)
            case .success?:
                switch match.look?.picture {
                case let url?: MaterialSwatch(picture: .init(url))
                case nil: Text("No preview", bundle: .module).foregroundStyle(.theme(.secondary))
                }
            case .failure(let error)?:
                MaterialFailure(error: error)
                Button(LocalizedStringResource("Retry", bundle: .module)) { item.design = nil }
            case nil: ProgressView { Text("Preparing material", bundle: .module) }.frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
            }
            Text(verbatim: match.title)
            match.width.map { width in
                Text(Measurement(value: Double(width), unit: UnitLength.meters), format: .measurement(width: .abbreviated, usage: .asProvided).locale(locale)).foregroundStyle(.theme(.secondary))
            }
            match.distance.map { distance in LabeledContent(LocalizedStringResource("Visual distance", bundle: .module)) { Text(distance, format: .number) }.font(theme.typography.caption2) }
            match.source.map { source in Text(verbatim: source).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)) }
        }
    }

    private func activate(_ row: Row?) {
        switch selected {
        case let item? where isCurrent() && isEnabled && !NSTextInputContext.isComposing && open != nil && opening == nil && item.row == row && item.match.design != nil:
            (opening, failure) = (item, nil)
            item.design = item.design?.failure == nil ? item.design : nil
        default: ()
        }
    }

    private func finish(_ id: ObjectIdentifier?) {
        switch opening {
        case let item? where item.id == id && item.row.accepts(item.id, in: isCurrent() ? rows.id : nil, selected: selected?.id):
            opening = nil
            let design: MaterialDesign? = isEnabled ? item.design?.success ?? nil : nil
            let declined = design.flatMap { open?($0) } == false
            switch opening {
            case nil where declined && isCurrent() && item === selected: failure = .refused(.init(.unfit, stating: String(localized: "The document declined the change", bundle: .module)))
            default: ()
            }
        default: ()
        }
    }
}

private struct MaterialRow: View {
    @Environment(\.theme) private var theme

    let rows: MaterialResults.Rows
    let row: MaterialResults.Row
    let failure: RenderingError?

    var body: some View {
        if let match = rows.match(row) {
            HStack(spacing: theme.spacing.sm) {
                match.look?.picture.map { MaterialSwatch(picture: .init($0)) }
                VStack(alignment: .leading) {
                    Text(verbatim: match.title)
                    ForEach(match.answers.filter { $0.kind != .name }, id: \.word) { answer in Text(verbatim: answer.text).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)) }
                    failure.map { MaterialFailure(error: $0, isBrief: true) }
                }
                Spacer(minLength: 0)
                if let distance = match.distance {
                    Text(distance, format: .number.precision(.fractionLength(2))).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)).accessibilityLabel(
                        Text("Visual distance", bundle: .module)
                    ).accessibilityValue(Text(distance, format: .number))
                }
            }.accessibilityElement(children: .combine)
        }
    }
}

private struct MaterialSwatch: View {
    enum Picture: Sendable {
        case remote(URL)
        case local(ImageSource, ImageSourceFamily?)

        init(_ url: URL) { self = url.isFileURL ? .local(.file(url), nil) : .remote(url) }
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.theme) private var theme
    @ScaledMetric private var multiplier: CGFloat = 1
    @State private var sample: (url: URL, family: ImageSourceFamily)?
    @State private var reading: UUID?

    let picture: Picture
    var renew: (@MainActor () -> Void)?

    var body: some View {
        let side = multiplier * theme.spacing.xxl
        let failed = Glyph(.system("photo.badge.exclamationmark"))
        let loading = ProgressView().controlSize(.mini)
        Group {
            switch picture {
            case .remote(let url):
                AsyncImage(url: url, scale: displayScale) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFill()
                    case .failure(let error): failed.help(Text(verbatim: error.localizedDescription))
                    default: loading
                    }
                }
            case .local(let source, let observed):
                let local = observed == nil ? source.url : nil
                let family = observed ?? sample.flatMap { $0.url == local ? $0.family : nil }
                let pixels = ImagePixelBucket.resolve(endpointSize: CGSize(width: side, height: side), displayScale: displayScale).maximumPixelDimension
                let request =
                    source.url == nil
                    ? ThumbnailRequest(source, maximumPixelDimension: pixels, allowsEmbedded: true)
                    : family.map { ThumbnailRequest(sourceFamily: $0, maximumPixelDimension: pixels, allowsEmbedded: true) }
                FetchedImage(request, scale: displayScale) { phase in
                    switch phase {
                    case .success(let image)?: image.resizable().scaledToFill()
                    case .failure(.cancelled)? where family?.isReusable == true: failed.task(id: family) { await read(source.url, replacing: family) }
                    case .failure(let error)?: failed.help(Text(verbatim: error.localizedDescription))
                    case nil: loading
                    }
                }.task(id: local) { await read(local, replacing: nil) }
            }
        }.frame(width: side, height: side).clipShape(.rect(cornerRadius: theme.radii.control)).accessibilityIgnoresInvertColors().accessibilityHidden(true)
    }

    private func read(_ url: URL?, replacing prior: ImageSourceFamily?) async {
        switch url {
        case let url? where !Task.isCancelled:
            let id = UUID()
            reading = id
            let family = await ImageSourceFamily.sampled(url)
            switch prior {
            case _ where Task.isCancelled || reading != id || prior == family: ()
            case .some where renew != nil: renew?()
            case let old? where old != sample?.family: ()
            default: sample = (url, family)
            }
        default: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageSourceFamily {
    @concurrent fileprivate func current() async -> Bool { isCurrent }

    @concurrent fileprivate func change(at url: URL) async -> Result<Void, FileError>? {
        await [url].withSecurityScope { await FileEvent.changes(of: [url]).results().first { $0.failure != nil || !isCurrent } }
    }
}
