internal import Canvas
internal import Color
internal import Concurrency
internal import Encoding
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
        let search: ObjectIdentifier
        var isRenewal = false
    }

    private struct Query: Equatable, Sendable {
        let search: ObjectIdentifier
        let text: String
        let photograph: UUID?
        let isUpright: Bool
        let attempt: Int
    }

    @Environment(\.theme.spacing) private var spacing

    @Binding private var selection: MaterialSearch.Match?

    @State private var text = ""
    @State private var candidate: Photograph?
    @State private var likeness: (photograph: Photograph, family: ImageSourceFamily, appearance: MaterialAppearance)?
    @State private var isUpright = false
    @State private var isChoosing = false
    @State private var acceptsImport: Bool?
    @State private var attempt = 0

    @State private var found: (query: Query, outcome: Result<MaterialSearch.Matches, RenderingError>)?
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
        VStack(alignment: .leading, spacing: spacing.sm) {
            HStack(spacing: spacing.xs) {
                SearchField(text: $text)
                search.comparesLooks ? photographs : nil
            }
            switch outcome {
            case .success(let matches)?:
                MaterialResults(matches: matches, text: text, selection: $selection, search: search, studio: studio, open: open, isCurrent: { matches === outcome?.success }).id(
                    ObjectIdentifier(matches))
            case .failure(let error)?:
                MaterialFailure(error: error, title: LocalizedStringResource("Search failed", bundle: .module))
                Button(LocalizedStringResource("Retry", bundle: .module)) { attempt += 1 }
            case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            failure.map { error in MaterialFailure(error: error, isBrief: true) }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).task(id: query) { [query] in await find(query) }.task(id: candidate) { [candidate] in await measure(candidate) }
            .dropDestination(for: URL.self, isEnabled: search.comparesLooks) { files, _ in choose(files.first { file in file.isFileURL }) }.fileImporter(
                isPresented: $isChoosing, allowedContentTypes: [.image], allowsMultipleSelection: false,
                onCompletion: { result in
                    switch (acceptsImport.take(), result) {
                    case (true?, .success(let files)): choose(files.first)
                    case (true?, .failure(let error)): failure = error
                    default: ()
                    }
                }, onCancellation: { acceptsImport = nil }
            ).onChange(of: ObjectIdentifier(search)) {
                found = nil
                clear()
            }
    }

    private var query: Query? { candidate == nil ? Query(search: ObjectIdentifier(search), text: text, photograph: likeness?.photograph.id, isUpright: isUpright, attempt: attempt) : nil }
    private var outcome: Result<MaterialSearch.Matches, RenderingError>? { found.flatMap { found in found.query == query ? found.outcome : nil } }

    private func find(_ query: Query?) async {
        switch query {
        case let query? where !Task.isCancelled:
            found = nil
            let like = likeness.map { held in material_likeness(held.appearance, isUpright: query.isUpright) }
            let result = await Self.matches(query.text, like: like, in: search)
            found = !Task.isCancelled && self.query == query ? (query, result) : found
        default: ()
        }
    }

    @concurrent private static func matches(_ text: String, like likeness: material_likeness?, in search: MaterialSearch) async -> Result<MaterialSearch.Matches, RenderingError> {
        Result { () throws(RenderingError) in try search.matches(text, like: likeness) }
    }

    // --- [LIKENESS]

    @ContentBuilder private var photographs: some View {
        Button {
            (acceptsImport, isChoosing) = (true, true)
        } label: {
            Label {
                Text("Search by photograph", bundle: .module)
            } icon: {
                candidate == nil ? nil : ProgressView().controlSize(.mini)
                candidate == nil
                    ? likeness.map { held in
                        MaterialSwatch(picture: held.photograph.url, observed: held.family) { (held.photograph == likeness?.photograph ? choose : nil)?(held.photograph.url) }.id(held.photograph.id)
                    } : nil
                candidate == nil && likeness == nil ? Image(systemName: "photo").accessibilityHidden(true) : nil
            }
        }.labelStyle(.iconOnly).disabled(acceptsImport != nil)
        (likeness != nil || candidate != nil)
            ? Group {
                Toggle(LocalizedStringResource("Keep upright", bundle: .module), isOn: $isUpright)
                Button(LocalizedStringResource("Search without the photograph", bundle: .module), systemImage: "xmark") { clear() }.labelStyle(.iconOnly)
            } : nil
    }

    private func clear() { (likeness, candidate, failure, acceptsImport) = (nil, nil, nil, acceptsImport.map { _ in false }) }

    private func choose(_ url: URL?) {
        switch url {
        case let url?: (candidate, failure, acceptsImport) = (Photograph(url: url, search: ObjectIdentifier(search)), nil, acceptsImport.map { _ in false })
        case nil: ()
        }
    }

    private func measure(_ selected: Photograph?) async {
        switch selected {
        case let held? where held.search == ObjectIdentifier(search):
            let result = await Self.appearance(held.url, in: search.library)
            switch result {
            case _ where Task.isCancelled || candidate != held: ()
            case .failure(.cancelled) where !held.isRenewal: candidate = Photograph(url: held.url, search: held.search, isRenewal: true)
            case .success(let measured): (likeness, candidate, failure) = ((held, measured.family, measured.appearance), nil, nil)
            case .failure(let error):
                let prior = likeness
                let isCurrent = await Self.current(prior?.family)
                switch candidate {
                case let current? where current == held && !Task.isCancelled: (likeness, candidate, failure) = (isCurrent ? prior : nil, nil, error)
                default: ()
                }
            }
        default: ()
        }
    }

    @concurrent private static func current(_ family: ImageSourceFamily?) async -> Bool { family?.isCurrent == true }

    @concurrent private static func appearance(_ url: URL, in library: MaterialLibrary) async -> Result<(family: ImageSourceFamily, appearance: MaterialAppearance), RenderingError> {
        await [url].withSecurityScope {
            await Result { () async throws(RenderingError) in
                let family = await ImageSourceFamily.sampled(url)
                try RenderingError.require(!family.isReusable || family.isCurrent, .cancelled)
                let appearance = try await library.appearance(of: .file(url))
                try RenderingError.require(!family.isReusable || family.isCurrent, .cancelled)
                return (family, appearance)
            }
        }
    }
}

private struct MaterialResults: View {
    @Environment(\.theme) private var theme

    @State private var chosen: Int?
    @State private var pointed: Int?
    @State private var opening: Int?
    @State private var retry: Int?
    @State private var failure: RenderingError?
    @State private var reads = SharedTasks<Int, MaterialDesign?, RenderingError>()
    @State private var prepared: [Int: Result<MaterialDesign?, RenderingError>] = [:]

    let matches: MaterialSearch.Matches
    let text: String
    @Binding var selection: MaterialSearch.Match?
    let search: MaterialSearch
    let studio: Studio?
    let open: (@MainActor (MaterialDesign) -> Bool)?
    let isCurrent: @MainActor () -> Bool

    var body: some View {
        let shown = pointed ?? chosen
        VStack(alignment: .trailing, spacing: theme.spacing.sm) {
            HStack(alignment: .top, spacing: theme.spacing.md) {
                list
                shown.map { row in MaterialProof(match: matches[row], design: prepared[row], studio: studio) { retry = row }.frame(maxWidth: .infinity) }.motionAnimation(
                    .micro, value: shown, fallback: .fade)
            }
            failure.map { error in MaterialFailure(error: error, isBrief: true) }
            open.map { _ in
                Button(LocalizedStringResource("Open", bundle: .module)) { request(chosen) }.keyboardShortcut(.defaultAction).disabled(
                    opening != nil || chosen.flatMap { row in matches[row].design } == nil)
            }
        }.onChange(of: selected, initial: true) { _, origin in
            switch origin {
            case nil: select(nil)
            case let origin? where chosen.map({ row in matches[row].origin }) != origin: choose(row(for: origin))
            default: ()
            }
        }.onChange(of: [chosen, pointed]) { _, live in prepared = prepared.filter { row, _ in live.contains(row) } }.task(id: chosen) { [chosen] in
            await Task.yield()
            await prepare(chosen)
        }.task(id: pointed) { [pointed] in await prepare(pointed) }.task(id: opening) { [opening] in await take(opening) }.task(id: retry) { [requested = retry] in
            switch requested {
            case let row? where row == (pointed ?? chosen):
                prepared[row] = nil
                await prepare(row)
                retry = Task.isCancelled ? retry : nil
            default: ()
            }
        }
    }

    private var selected: MaterialSearch.Origin? { selection?.search === search ? selection?.origin : nil }

    private func row(for origin: MaterialSearch.Origin?) -> Int? { origin.flatMap { target in matches.firstIndex { match in match.origin == target } } }

    private var list: some View {
        let dwell = HoverDwell(enterDelay: .seconds(theme.motion.micro.duration))
        let obscured = pointed != nil && pointed != chosen ? chosen.flatMap { row in prepared[row]?.failure } : nil
        return List(selection: Binding(get: { chosen }, set: choose)) {
            ForEach(matches.indices, id: \.self) { index in
                MaterialRow(matches: matches, index: index).tag(index).onHoverIntent(index, tracking: $pointed, dwell: dwell)
                chosen == index ? obscured.map { error in MaterialFailure(error: error, isBrief: true) } : nil
            }
        }.overlay { matches.isEmpty ? ContentUnavailableView.search(text: text) : nil }.contextMenu(forSelectionType: Int.self) { _ in
            EmptyView()
        } primaryAction: { indices in
            request(indices.count == 1 ? indices.first : nil)
        }
    }

    private func choose(_ row: Int?) {
        switch row {
        case _ where !isCurrent(): ()
        case let row? where !matches.indices.contains(row): ()
        default:
            let proposed = row.map { index in matches[index] }
            selection = proposed
            select(selected == proposed?.origin ? row : self.row(for: selected))
        }
    }

    private func select(_ row: Int?) { (opening, failure, chosen) = (chosen == row ? opening : nil, chosen == row ? failure : nil, row) }

    @discardableResult private func prepare(_ requested: Int?) async -> MaterialDesign? {
        switch requested {
        case let row? where prepared[row] == nil && !Task.isCancelled && isCurrent():
            let match = matches[row]
            let read = await reads.outcome(for: row) { () async throws(RenderingError) in try await Self.load(match) }
            switch read {
            case let result? where !Task.isCancelled && isCurrent() && (row == chosen || row == pointed):
                prepared[row] = result
                return result.success ?? nil
            default: return nil
            }
        case let row?: return prepared[row]?.success ?? nil
        case nil: return nil
        }
    }

    @concurrent private static func load(_ match: MaterialSearch.Match) async throws(RenderingError) -> MaterialDesign? {
        try RenderingError.checkCancellation()
        return try match.search.design(of: match)
    }

    private func request(_ row: Int?) {
        switch row {
        case let row? where open != nil && isCurrent() && opening == nil && row == chosen && matches[row].design != nil:
            opening = row
            prepared[row] = prepared[row]?.failure == nil ? prepared[row] : nil
        default: ()
        }
    }

    private func take(_ pending: Int?) async {
        let design = await prepare(pending)
        switch pending {
        case let row? where !Task.isCancelled && isCurrent() && row == opening && row == chosen && selected == matches[row].origin:
            opening = nil
            failure = design.flatMap { design in open?(design) } == false ? .refused(.init(.unfit, stating: String(localized: "The document declined the change", bundle: .module))) : nil
        default: ()
        }
    }
}

private struct MaterialRow: View {
    @Environment(\.theme) private var theme

    let matches: MaterialSearch.Matches
    let index: Int

    var body: some View {
        let match = matches[index]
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

    @Environment(\.theme) private var theme
    @ScaledMetric private var multiplier: CGFloat = 1
    @State private var sample: (url: URL, family: ImageSourceFamily)?

    let picture: URL
    var observed: ImageSourceFamily?
    var renew: (() -> Void)?

    var body: some View {
        let side = multiplier * theme.spacing.xxl
        let bucket = ImagePixelBucket.resolve(endpointSize: CGSize(width: side, height: side), displayScale: displayScale)
        let family = observed ?? sample.flatMap { sample in sample.url == picture ? sample.family : nil }
        Group {
            picture.isFileURL
                ? FetchedImage(family.map { family in ThumbnailRequest(sourceFamily: family, maximumPixelDimension: bucket.maximumPixelDimension, allowsEmbedded: true) }, scale: displayScale) {
                    phase in
                    switch phase {
                    case .success(let image)?: image.resizable().scaledToFill()
                    case .failure(let error)?:
                        Image(systemName: "photo.badge.exclamationmark").accessibilityHidden(true).task(id: family) {
                            switch family {
                            case let family? where family.isReusable && error == .cancelled:
                                let updated = await ImageSourceFamily.sampled(picture)
                                let changed = !Task.isCancelled && updated != family
                                sample = changed ? (picture, updated) : sample
                                (changed ? renew : nil)?()
                            default: ()
                            }
                        }
                    case nil: ProgressView().controlSize(.mini)
                    }
                } : nil
            picture.isFileURL
                ? nil
                : AsyncImage(url: picture) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFill()
                    case .failure: Image(systemName: "photo.badge.exclamationmark").accessibilityHidden(true)
                    default: ProgressView().controlSize(.mini)
                    }
                }
        }.frame(width: side, height: side).clipShape(.rect(cornerRadius: theme.radii.control)).accessibilityIgnoresInvertColors().accessibilityHidden(true).task(id: picture) {
            let family = picture.isFileURL && observed == nil ? await ImageSourceFamily.sampled(picture) : nil
            sample = Task.isCancelled ? sample : family.map { family in (picture, family) }
        }
    }
}

private struct MaterialProof: View {
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    let match: MaterialSearch.Match
    let design: Result<MaterialDesign?, RenderingError>?
    let studio: Studio?
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch design {
            case .success(let design?)? where design.library.device != nil: MaterialPreview(design, spanning: match.width, by: studio)
            case .success?:
                match.look?.picture.map { picture in MaterialSwatch(picture: picture) }
                Text("No preview", bundle: .module).foregroundStyle(.theme(.secondary))
            case .failure(let error)?:
                MaterialFailure(error: error)
                Button(LocalizedStringResource("Retry", bundle: .module), action: retry)
            case nil: ProgressView { Text("Preparing material", bundle: .module) }.frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
            }
            Text(verbatim: match.title)
            match.width.map { width in
                Text(Measurement(value: Double(width), unit: UnitLength.meters), format: .measurement(width: .abbreviated, usage: .asProvided).locale(locale)).foregroundStyle(.theme(.secondary))
            }
            match.distance.map { distance in Text(distance, format: .number).font(theme.typography.caption2) }
            match.source.map { source in Text(verbatim: source).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageSourceFamily {
    @concurrent fileprivate static func sampled(_ url: URL) async -> Self { ThumbnailRequest(.file(url), maximumPixelDimension: ImagePixelBucket.minimumBucketDimension).sourceFamily }
}
