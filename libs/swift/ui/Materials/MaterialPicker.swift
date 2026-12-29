internal import Color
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
    private struct Query: Equatable {
        let search: ObjectIdentifier
        let text: String
        let photograph: URL?
    }

    @Environment(\.theme) private var theme
    @Binding private var selection: MaterialSearch.Match?
    @State private var text = ""
    @State private var photograph: URL?
    @State private var measured: (library: ObjectIdentifier, photograph: URL, appearance: MaterialAppearance)?
    @State private var isChoosing = false
    @State private var matches: MaterialSearch.Matches?
    @State private var refusal: RenderingError?
    @State private var pointed: MaterialSearch.Match?
    private let title: LocalizedStringResource
    private let search: MaterialSearch
    private let studio: Studio?

    public init(_ title: LocalizedStringResource, selection: Binding<MaterialSearch.Match?>, in search: MaterialSearch, by studio: Studio? = nil) {
        _selection = selection
        self.title = title
        self.search = search
        self.studio = studio
    }

    public var body: some View {
        let chosen = Binding(get: { selection?.id }, set: { id in selection = id.flatMap { id in matches?.first { match in match.id == id } } })
        HStack(alignment: .top, spacing: theme.spacing.md) {
            VStack(alignment: .leading, spacing: theme.spacing.sm) {
                HStack(spacing: theme.spacing.xs) {
                    SearchField(text: $text)
                    search.comparesLooks ? likeness : nil
                }
                List(selection: chosen) {
                    matches.map { matches in ForEach(matches) { match in row(match).onHoverIntent { isInside in pointed = isInside ? match : pointed?.id == match.id ? nil : pointed } } }
                }.overlay { matches?.isEmpty == true ? ContentUnavailableView.search(text: text) : nil }
                refusal.map { error in MaterialFailure(error: error, isBrief: true) }
            }
            (pointed ?? selection).map { match in MaterialProof(match: match, search: search, studio: studio).id(match.id).id(ObjectIdentifier(search)).frame(maxWidth: .infinity) }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).task(id: Query(search: ObjectIdentifier(search), text: text, photograph: photograph)) {
            await find(text, like: photograph)
        }.dropDestination(for: URL.self, isEnabled: search.comparesLooks) { files, _ in photograph = files.first ?? photograph }.fileImporter(isPresented: $isChoosing, allowedContentTypes: [.image]) {
            outcome in photograph = (try? outcome.get()) ?? photograph
        }
    }

    private var likeness: some View {
        Button {
            (photograph, isChoosing) = (nil, photograph == nil)
        } label: {
            switch photograph {
            case let photograph?:
                Label {
                    Text("Search without the photograph", bundle: .module)
                } icon: {
                    MaterialSwatch(picture: photograph)
                }
            case nil:
                Label {
                    Text("Search by photograph", bundle: .module)
                } icon: {
                    Image(systemName: "photo")
                }
            }
        }.labelStyle(.iconOnly)
    }

    private func row(_ match: MaterialSearch.Match) -> some View {
        let reasons = match.answers.filter { answer in answer.kind != .name }.map(\.text)
        return HStack(spacing: theme.spacing.sm) {
            match.look?.picture.map { picture in MaterialSwatch(picture: picture) }
            VStack(alignment: .leading) {
                Text(verbatim: match.title)
                reasons.isEmpty ? nil : Text(verbatim: reasons.joined(separator: " · ")).font(theme.typography.caption2).foregroundStyle(.theme(.secondary))
            }
        }
    }

    private func find(_ text: String, like photograph: URL?) async {
        do throws(RenderingError) {
            let found = try await Self.matches(text, like: appearance(of: photograph).map { appearance in material_likeness(appearance) }, in: search)
            (matches, refusal) = Task.isCancelled ? (matches, refusal) : (found, nil)
        } catch { refusal = Task.isCancelled ? refusal : error }
    }

    private func appearance(of photograph: URL?) async throws(RenderingError) -> MaterialAppearance? {
        switch (photograph, measured) {
        case (nil, _): return nil
        case (let photograph?, let held?) where held.library == ObjectIdentifier(search.library) && held.photograph == photograph: return held.appearance
        case (let photograph?, _):
            let isScoped = photograph.startAccessingSecurityScopedResource()
            defer {
                switch isScoped {
                case true: photograph.stopAccessingSecurityScopedResource()
                case false: ()
                }
            }
            let appearance = try await search.library.appearance(of: .file(photograph))
            measured = (ObjectIdentifier(search.library), photograph, appearance)
            return appearance
        }
    }

    @concurrent private static func matches(_ text: String, like likeness: material_likeness?, in search: MaterialSearch) async throws(RenderingError) -> MaterialSearch.Matches {
        try search.matches(text, like: likeness)
    }
}

private struct MaterialSwatch: View {
    @ScaledMetric private var side = 28
    let picture: URL

    var body: some View {
        AsyncImage(url: picture) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            ProgressView().controlSize(.mini)
        }.frame(width: side, height: side).clipShape(.rect(cornerRadius: side / 6)).accessibilityHidden(true)
    }
}

private struct MaterialProof: View {
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var shown: (text: String?, outcome: Result<MaterialDesign?, RenderingError>)?
    let match: MaterialSearch.Match
    let search: MaterialSearch
    let studio: Studio?

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch shown.flatMap({ shown in shown.text == match.design ? shown.outcome : nil }) {
            case .success(let design)?: design.map { design in MaterialPreview(design, spanning: match.width, by: studio) }
            case .failure(let error)?: MaterialFailure(error: error)
            case nil: ProgressView { Text("Preparing material", bundle: .module) }.frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
            }
            Text(verbatim: match.title)
            match.width.map { width in
                Text(Measurement(value: Double(width), unit: UnitLength.meters), format: .measurement(width: .abbreviated, usage: .asProvided).locale(locale)).foregroundStyle(.theme(.secondary))
            }
            match.source.map { source in Text(verbatim: source).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)) }
        }.task(id: match.design) {
            do { try await Task.sleep(for: .seconds(theme.motion.micro.duration)) } catch { return }
            shown = (match.design, await Self.design(of: match, in: search))
        }
    }

    @concurrent private static func design(of match: MaterialSearch.Match, in search: MaterialSearch) async -> Result<MaterialDesign?, RenderingError> {
        Result { () throws(RenderingError) in try search.design(of: match) }
    }
}
