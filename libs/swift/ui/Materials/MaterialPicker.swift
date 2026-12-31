internal import Canvas
internal import Color
internal import Concurrency
internal import Files
public import Foundation
internal import Imaging
internal import Interface
public import Materials
internal import MaterialsLayout
internal import Rendering
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialPicker: View {
    private struct Photograph: Equatable, Sendable {
        let id = UUID()
        let url: URL
    }

    private struct Query: Hashable, Sendable {
        let search: ObjectIdentifier
        let text: String
        let photograph: UUID?
        let isUpright: Bool
        let attempt: Int
    }

    private struct Proof: Hashable, Sendable {
        let query: Query
        let row: Int
    }

    @Environment(\.theme) private var theme

    @Binding private var selection: MaterialSearch.Match?

    @State private var text = ""
    @State private var candidate: Photograph?
    @State private var likeness: (photograph: Photograph, appearance: MaterialAppearance)?
    @State private var isUpright = false
    @State private var isChoosing = false
    @State private var attempt = 0

    @State private var found: (query: Query, outcome: Result<MaterialSearch.Matches, RenderingError>)?
    @State private var chosen: Int?
    @State private var pointed: Int?
    @State private var opening: Proof?

    @State private var reads = SharedTasks<Proof, MaterialDesign?, RenderingError>()
    @State private var prepared: [Proof: Result<MaterialDesign?, RenderingError>] = [:]
    @State private var failure: (any Error)?

    private let title: LocalizedStringResource
    private let search: MaterialSearch
    private let studio: Studio?
    private let open: (@MainActor (MaterialDesign) -> Bool)?

    public init(_ title: LocalizedStringResource, selection: Binding<MaterialSearch.Match?>, in search: MaterialSearch, by studio: Studio? = nil) {
        self.init(title, selection: selection, in: search, by: studio, opening: nil)
    }

    init(_ title: LocalizedStringResource, selection: Binding<MaterialSearch.Match?>, in search: MaterialSearch, by studio: Studio?, opening open: (@MainActor (MaterialDesign) -> Bool)?) {
        (_selection, self.title, self.search, self.studio, self.open) = (selection, title, search, studio, open)
    }

    public var body: some View {
        let matches = try? outcome?.get()
        VStack(alignment: .trailing, spacing: theme.spacing.sm) {
            HStack(alignment: .top, spacing: theme.spacing.md) {
                VStack(alignment: .leading, spacing: theme.spacing.sm) {
                    HStack(spacing: theme.spacing.xs) {
                        SearchField(text: $text)
                        search.comparesLooks ? photographs : nil
                    }
                    switch outcome {
                    case .success(let matches)?: list(of: matches)
                    case .failure(let error)?:
                        MaterialFailure(error: error, title: LocalizedStringResource("Search failed", bundle: .module))
                        Button(LocalizedStringResource("Retry", bundle: .module)) { attempt += 1 }
                    case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    failure.map { error in MaterialFailure(error: error, isBrief: true) }
                }
                matches.flatMap { matches in proof(pointed ?? chosen).map { proof in MaterialProof(match: matches[proof.row], design: prepared[proof], studio: studio).frame(maxWidth: .infinity) } }
            }
            open.map { _ in
                Button(LocalizedStringResource("Open", bundle: .module)) { request(chosen) }.keyboardShortcut(.defaultAction).disabled(
                    opening != nil || matches.flatMap { matches in chosen.flatMap { row in matches[row].design } } == nil)
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).task(id: query) { await find(query) }.task(id: candidate) { await measure() }.task(id: proof(chosen)) {
            await prepare(proof(chosen))
        }.task(id: proof(pointed)) { await prepare(proof(pointed)) }.task(id: opening) { await take(opening) }.dropDestination(for: URL.self, isEnabled: search.comparesLooks) { files, _ in
            choose(files.first { file in file.isFileURL })
        }.fileImporter(isPresented: $isChoosing, allowedContentTypes: [.image], allowsMultipleSelection: false) { outcome in
            switch outcome {
            case .success(let files): choose(files.first)
            case .failure(let error): failure = error
            }
        }
    }

    private var query: Query { Query(search: ObjectIdentifier(search), text: text, photograph: likeness?.photograph.id, isUpright: isUpright, attempt: attempt) }
    private var outcome: Result<MaterialSearch.Matches, RenderingError>? { found.flatMap { found in found.query == query && candidate == nil ? found.outcome : nil } }

    // --- [ROWS]

    private func list(of matches: MaterialSearch.Matches) -> some View {
        let marked = Binding(get: { chosen }, set: { index in choose(index, in: matches) })
        let dwell = HoverDwell(enterDelay: .seconds(theme.motion.micro.duration))
        let rows = List(selection: marked) {
            ForEach(matches.enumerated(), id: \.offset) { index, match in MaterialRow(match: match).tag(index).onHoverIntent(index, tracking: $pointed, dwell: dwell) }
        }.id(found?.query).overlay { matches.isEmpty ? ContentUnavailableView.search(text: text) : nil }
        return rows.contextMenu(forSelectionType: Int.self) { _ in
            EmptyView()
        } primaryAction: { indices in
            request(indices.count == 1 ? indices.first : nil)
        }.onChange(of: selection?.origin) { chosen = row(of: selection, in: matches) }
    }

    private func choose(_ index: Int?, in matches: MaterialSearch.Matches) {
        let match = index.map { index in matches[index] }
        selection = match
        (chosen, opening) = (selection?.search === search && selection?.origin == match?.origin ? index : nil, nil)
    }

    private func find(_ query: Query) async {
        let appearance = likeness?.appearance
        let outcome = await Self.matches(query.text, like: appearance.map { appearance in material_likeness(appearance, isUpright: query.isUpright) }, in: search)
        switch outcome {
        case _ where Task.isCancelled: ()
        case .failure: (found, chosen, pointed) = ((query, outcome), nil, nil)
        case .success(let matches):
            (found, chosen, pointed) = ((query, outcome), nil, nil)
            choose(row(of: selection, in: matches), in: matches)
        }
    }

    private func row(of match: MaterialSearch.Match?, in matches: MaterialSearch.Matches) -> Int? {
        let isHeld = chosen.map { index in matches[index].origin == match?.origin } ?? false
        return isHeld ? chosen : match.flatMap { held in held.search === search ? matches.firstIndex { match in match.origin == held.origin } : nil }
    }

    @concurrent private static func matches(_ text: String, like likeness: material_likeness?, in search: MaterialSearch) async -> Result<MaterialSearch.Matches, RenderingError> {
        Result { () throws(RenderingError) in try search.matches(text, like: likeness) }
    }

    // --- [PROOFS]

    private func proof(_ row: Int?) -> Proof? { row.map { row in Proof(query: query, row: row) } }

    @discardableResult private func prepare(_ proof: Proof?) async -> MaterialDesign? {
        switch (proof, try? outcome?.get()) {
        case (let proof?, let matches?) where prepared[proof] == nil:
            let (match, search) = (matches[proof.row], search)
            let read = await reads.outcome(for: proof) { () async throws(RenderingError) in try search.design(of: match) }
            prepared = prepared.filter { held, _ in [self.proof(chosen), self.proof(pointed), opening].contains(held) }
            prepared[proof] = read ?? prepared[proof]
            return read.flatMap { read in try? read.get() }
        case (let proof?, _): return prepared[proof].flatMap { read in try? read.get() }
        case (nil, _): return nil
        }
    }

    private func request(_ row: Int?) {
        opening = proof(row)
        prepared = prepared.filter { held, found in held != opening || (try? found.get()) != nil }
    }

    private func take(_ proof: Proof?) async {
        let isOpen = await prepare(proof).flatMap { design in open?(design) }
        let refusal = RenderingError.refused(.init(.unfit, stating: String(localized: "The document declined the change", bundle: .module)))
        (opening, failure) = proof != nil && opening == proof ? (nil, isOpen == false ? refusal : nil) : (opening, failure)
    }

    // --- [LIKENESS]

    @ContentBuilder private var photographs: some View {
        Button {
            isChoosing = true
        } label: {
            Label {
                Text("Search by photograph", bundle: .module)
            } icon: {
                candidate == nil ? nil : ProgressView().controlSize(.mini)
                candidate == nil ? likeness.map { held in MaterialSwatch(picture: held.photograph.url).id(held.photograph.id) } : nil
                candidate == nil && likeness == nil ? Image(systemName: "photo") : nil
            }
        }.labelStyle(.iconOnly)
        likeness.map { _ in
            Group {
                Toggle(LocalizedStringResource("Keep upright", bundle: .module), isOn: $isUpright)
                Button(LocalizedStringResource("Search without the photograph", bundle: .module), systemImage: "xmark") { (likeness, candidate, failure) = (nil, nil, nil) }.labelStyle(.iconOnly)
            }
        }
    }

    private func choose(_ url: URL?) { candidate = url.map { url in Photograph(url: url) } ?? candidate }

    private func measure() async {
        switch candidate {
        case nil: ()
        case let held?:
            let (outcome, isCurrent) = await [held.url].withSecurityScope { () async -> (Result<MaterialAppearance, RenderingError>, Bool) in
                let family = await ImageSourceFamily.sampled(held.url)
                let outcome = await Result { () async throws(RenderingError) in try await search.library.appearance(of: .file(held.url)) }
                return (outcome, !family.isReusable || family.isCurrent)
            }
            switch outcome {
            case _ where Task.isCancelled: ()
            case _ where !isCurrent: candidate = Photograph(url: held.url)
            case .success(let appearance): (likeness, candidate, failure) = ((held, appearance), nil, nil)
            case .failure(let error): (candidate, failure) = (nil, error)
            }
        }
    }
}

private struct MaterialRow: View {
    @Environment(\.theme) private var theme

    let match: MaterialSearch.Match

    var body: some View {
        HStack(spacing: theme.spacing.sm) {
            match.look?.picture.map { picture in MaterialSwatch(picture: picture) }
            VStack(alignment: .leading) {
                Text(verbatim: match.title)
                ForEach(match.answers.filter { answer in answer.kind != .name }, id: \.self) { answer in Text(verbatim: answer.text).font(theme.typography.caption2).foregroundStyle(.theme(.secondary))
                }
            }
            Spacer(minLength: 0)
            match.distance.map { distance in Text(distance, format: .number.precision(.fractionLength(2))).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)) }
        }
    }
}

private struct MaterialSwatch: View {
    @Environment(\.displayScale) private var displayScale

    @ScaledMetric private var side = 28

    @State private var family: ImageSourceFamily?

    let picture: URL

    var body: some View {
        let bucket = ImagePixelBucket.resolve(endpointSize: CGSize(width: side, height: side), displayScale: displayScale)
        Group {
            picture.isFileURL
                ? FetchedImage(family.map { family in ThumbnailRequest(sourceFamily: family, maximumPixelDimension: bucket.maximumPixelDimension, allowsEmbedded: true) }, scale: displayScale) {
                    phase in
                    switch phase {
                    case .success(let image)?: image.resizable().scaledToFill()
                    case .failure?: Image(systemName: "photo.badge.exclamationmark")
                    case nil: ProgressView().controlSize(.mini)
                    }
                } : nil
            picture.isFileURL
                ? nil
                : AsyncImage(url: picture) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    ProgressView().controlSize(.mini)
                }
        }.frame(width: side, height: side).clipShape(.rect(cornerRadius: side / 6)).accessibilityIgnoresInvertColors().accessibilityHidden(true).task(id: picture) {
            family = picture.isFileURL ? await .sampled(picture) : nil
        }
    }
}

private struct MaterialProof: View {
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    let match: MaterialSearch.Match
    let design: Result<MaterialDesign?, RenderingError>?
    let studio: Studio?

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch design {
            case .success(let design?)? where design.library.device != nil: MaterialPreview(design, spanning: match.width, by: studio)
            case .success?:
                match.look?.picture.map { picture in MaterialSwatch(picture: picture) }
                Text("No preview", bundle: .module).foregroundStyle(.theme(.secondary))
            case .failure(let error)?: MaterialFailure(error: error)
            case nil: ProgressView { Text("Preparing material", bundle: .module) }.frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
            }
            Text(verbatim: match.title)
            match.width.map { width in
                Text(Measurement(value: Double(width), unit: UnitLength.meters), format: .measurement(width: .abbreviated, usage: .asProvided).locale(locale)).foregroundStyle(.theme(.secondary))
            }
            match.source.map { source in Text(verbatim: source).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageSourceFamily {
    @concurrent fileprivate static func sampled(_ url: URL) async -> Self { [url].withSecurityScope { ThumbnailRequest(.file(url), maximumPixelDimension: 1).sourceFamily } }
}
